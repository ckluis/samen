defmodule Samen.Scopes.Support.SlaBreachWorker do
  @moduledoc """
  Oban cron worker that detects and marks SLA breaches on support tickets (T3.6).

  A run takes the 500 tickets that are due the longest. When there may be more it queues the next run at once, which goes on after the
  last of them (`"after"` in its args), so a morning with thousands of tickets due is done in one go and no run holds the queue for long. A
  ticket that could not be marked does not keep those after it waiting: the next run of the crontab begins with it.

  ## Design

  Runs on a configurable cron schedule (default: `"* * * * *"` — every minute).
  Each tick:

  1. Queries the configured ticket table for rows where:
     - `sla_breach_at` IS NOT NULL
     - `sla_breach_at <= now()`
     - `breached = false`
     - the ticket is not archived, and it is still open or was resolved after the deadline
  2. For each breached ticket: sets `breached = true` via SQL UPDATE.
  3. Emits a `support.ticket.breached` `aud_event` row per ticket via
     `Samen.Scopes.Support.Audit.ticket_breached/2`.

  ## E5 escalation client (ADR-039 §7.4 — T41 adoption seam)

  The scan, the `breached` flag flip, and the `aud_event` emission are UNCHANGED.
  The ONLY bespoke attention path — a direct `Samen.Notifications.Engine.emit/1`
  call — is REPLACED by `Samen.Automation.Escalate.open/2` (`kind: "sla_breach"`,
  `dedupe_key: ticket_id`, `deadline_at: breach_at`, `chain: nil` — the default
  single-step org chain, preserving the org-recipient notification this worker
  always sent). The escalation primitive now owns the attention/chain-walking;
  this worker owns ONLY the domain truth (the breach itself). The flag flip, its
  audit row and the escalation commit in ONE transaction: an escalation that cannot
  be opened (`{:error, :unavailable}`, a raise) rolls the flip back, is reported as a
  write failure, and the next tick retries -- the attention is never silently lost.
  An app that has no escalations (`Samen.Automation.Escalate.configured?/0`)
  gets the flag and its audit row; there is nothing to open.

  ## Why SQL rather than Ash actions

  The worker is mounted in `samen_core` but the ticket resource is a host-owned module
  resolved at runtime (the worker cannot `use` or compile-time-reference a host module).
  `Ash.Query.filter/2` is a compile-time macro that requires field names to be known at
  compile time — it cannot be used on a dynamically-resolved module. Using the raw repo
  + Ecto query directly is the correct seam: it is a maintenance worker, not a tenant-
  plane action, and the SQL it issues is dead simple (no policy evaluation needed —
  this is a system actor with explicit `authorize?: false` semantics baked in).

  The table name and column prefix are the ones of the suite Support, in an app that lists
  it, and are otherwise derived from the configured abbrev (or the default `stk`). This is the same convention `Samen.Migration.catalog_sync/1` uses.

  ## Configuration

  Mount by adding to your Oban crontab:

      {Oban.Plugins.Cron, crontab: [
        {"* * * * *", Samen.Scopes.Support.SlaBreachWorker}
      ]}

  Configure via app config:

      # Required: the repo to use for the breach scan
      config :samen_core, :support_sla_breach_repo, Demo.Repo

      # Optional: the abbrev prefix for the ticket table (default "stk"). An app that lists
      # the suite `Samen.Scopes.Support` leaves it out.
      config :samen_core, :support_sla_ticket_abbrev, "stk"

  Or pass per-job args:

      Samen.Scopes.Support.SlaBreachWorker.new(%{
        "ticket_abbrev" => "stk"
      })

  ## Queue

  `:maintenance` queue (concurrency 1) — SLA breach detection is a low-frequency,
  sequential scan. One concurrent worker per node avoids duplicate-breach races
  (bounded by Oban's SKIP LOCKED + the idempotent `breached = false` WHERE clause).
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  require Logger

  @default_abbrev "stk"
  @batch 500

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    repo = resolve_repo(args)

    case repo do
      nil ->
        Logger.error(
          "[SlaBreachWorker] no repo configured — " <>
            "set config :samen_core, :support_sla_breach_repo, MyApp.Repo"
        )
        {:error, :no_repo_configured}

      repo ->
        with {:ok, last} <- scan_and_mark_breached(repo, resolve_abbrev(args), args["after"]), do: go_on(args, last)
    end
  end

  defp batch, do: Application.get_env(:samen_core, :support_sla_batch, @batch)

  defp go_on(_args, nil), do: :ok
  defp go_on(args, last), do: with({:ok, _job} <- args |> Map.put("after", last) |> new() |> Oban.insert(), do: :ok)

  # Resolve the repo from args["repo"] → config → oban_config repo → nil.
  defp resolve_repo(%{"repo" => repo_str}) when is_binary(repo_str) do
    mod = String.to_existing_atom("Elixir.#{repo_str}")
    if Code.ensure_loaded?(mod), do: mod, else: nil
  rescue
    ArgumentError -> nil
  end

  defp resolve_repo(_args) do
    Samen.Repo.configured([:support_sla_breach_repo, :reveal_grant_repo, :non_pii_repo, :verify_repo]) ||
      resolve_oban_repo()
  end

  defp resolve_oban_repo do
    case Application.get_env(:samen_core, Oban) do
      conf when is_list(conf) -> Keyword.get(conf, :repo)
      _ -> nil
    end
  end

  # The abbrev of the ticket table: what the job says, then the config. An app that lists the suite Support has one ticket table, and
  # needs neither: a job or a config that names the table which moved into it means that one.
  defp resolve_abbrev(args) do
    named = args["ticket_abbrev"] || Application.get_env(:samen_core, :support_sla_ticket_abbrev)

    case suite() do
      %{prefixes: %{ticket: abbrev}} = entry -> if named in [nil, entry[:merged_prefixes][:ticket]], do: abbrev, else: named
      nil -> named || @default_abbrev
    end
  end

  defp suite, do: Enum.find_value(Samen.Suite.Names.suites(), fn suite -> with %{prefixes: %{ticket: _}} = entry <- suite.__samen_suite__(), do: entry, else: (_ -> nil) end)

  # Whose tickets count: everybody's, and while Support is off (`Samen.Suites`) the operator organisation's alone. The deadline of
  # another organisation's ticket stays as it is and is found when Support is on again.
  defp whose(repo, org_col) do
    cond do
      Samen.Suites.on?(:support) -> {"", []}
      operator = Samen.Suites.operator_org_id(repo) -> {"AND #{org_col} = $2::uuid", [Ecto.UUID.dump!(operator)]}
      true -> {"AND false", []}
    end
  end

  # Mark the tickets of one batch. Answers `{:ok, id}` with the last of them when there may be more, and `{:ok, nil}` at the end.
  defp scan_and_mark_breached(repo, abbrev, last) do
    table = "#{abbrev}_ticket"
    id_col = "#{abbrev}_id"
    breach_col = "#{abbrev}_sla_breach_at"
    breached_col = "#{abbrev}_breached"
    org_col = "#{abbrev}_org_id"
    now = DateTime.utc_now()
    {whose, params} = whose(repo, org_col)
    batch = batch()
    {later, params} = later(last, table, breach_col, id_col, params)

    # Find tickets past their SLA deadline, not yet flagged. breach_col is
    # selected BOTH as text (the log-message form) and natively (untyped —
    # decodes as whatever the column's declared PG type is, so
    # Escalate.open/2's deadline_at gets a real DateTime/NaiveDateTime instead
    # of re-parsing the text form).
    query_sql = """
    SELECT #{id_col}::text, #{org_col}::text, #{breach_col}::text, #{breach_col}
    FROM #{table}
    WHERE #{breach_col} IS NOT NULL
      AND #{breach_col} <= $1
      AND #{breached_col} = false
      AND #{abbrev}_archived_at IS NULL
      AND (#{abbrev}_status NOT IN ('resolved', 'closed')
           OR COALESCE(#{abbrev}_resolved_at, #{abbrev}_closed_at) > #{breach_col})
      #{whose}
      #{later}
    ORDER BY #{table}.#{breach_col}, #{table}.#{id_col}
    LIMIT #{batch}
    """

    case repo.query(query_sql, [now | params]) do
      {:ok, %{rows: rows}} ->
        Logger.debug("[SlaBreachWorker] found #{length(rows)} breached tickets in #{table}")

        Enum.each(rows, fn [id_bin, org_id_bin, breach_at_str, breach_at_native] ->
          mark_breached(repo, table, id_col, breached_col, id_bin, org_id_bin, breach_at_str, breach_at_native)
        end)

        {:ok, if(length(rows) == batch, do: rows |> List.last() |> hd())}

      {:error, reason} ->
        Logger.error("[SlaBreachWorker] query failed on #{table}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # the tickets after the one the run before ended with; one that is gone since ends the scan, and the crontab begins again
  defp later(nil, _table, _breach_col, _id_col, params), do: {"", params}

  defp later(last, table, breach_col, id_col, params) do
    n = length(params) + 2
    {"AND (#{breach_col}, #{id_col}) > (SELECT #{breach_col}, #{id_col} FROM #{table} WHERE #{id_col} = $#{n}::uuid)", params ++ [Ecto.UUID.dump!(last)]}
  end

  defp mark_breached(repo, table, id_col, breached_col, id_bin, org_id_bin, breach_at_str, breach_at_native) do
    update_sql = """
    UPDATE #{table}
    SET #{breached_col} = true
    WHERE #{id_col} = $1::uuid
      AND #{breached_col} = false
    """

    # The `$1::uuid` cast makes Postgrex expect a 16-byte uuid binary — the
    # `::text`-selected id string from the scan would raise a DBConnection
    # EncodeError here (the flip NEVER landed against a real DB; the deeper half
    # of the H-9 "silent state flip" finding, caught by the A4 source tests).
    id_param =
      case Ecto.UUID.dump(id_bin) do
        {:ok, dumped} -> dumped
        :error -> id_bin
      end

    # The flag, its audit row and the escalation commit TOGETHER: an escalation that could not be opened (its
    # active-escalation lookup failed: `{:error, :unavailable}`) rolls the flag back, so the next tick finds the
    # ticket un-flagged and retries. Flagging first and dropping the failure lost the attention for good.
    result =
      repo.transaction(fn ->
        case repo.query(update_sql, [id_param]) do
          {:ok, %{num_rows: n}} when n > 0 ->
            # Emit the audit event. Build a minimal ticket map for the audit writer.
            ticket = %{id: id_bin, org_id: org_id_bin, sla_breach_at: breach_at_str}
            Samen.Scopes.Support.Audit.ticket_breached(repo, ticket, breach_at_str)

            # WS-A A4 event source (design §2.3; fixes H-9): the breach is no longer a
            # SILENT state flip. ADR-039 §7.4 (T41): attention routes through the
            # E5 escalation primitive instead of a bespoke direct notify — Escalate.open
            # is idempotent-by-dedupe (a concurrent duplicate tick just advances the
            # SAME escalation, never opens a second one) and, with chain: nil, sends
            # the SAME org-recipient in_app notification this worker always sent (the
            # default single-step org chain).
            case escalate_breach(org_id_bin, id_bin, breach_at_native) do
              :ok -> :marked
              {:error, reason} -> repo.rollback({:escalation_unavailable, reason})
            end

          {:ok, %{num_rows: 0}} ->
            # Already marked by a concurrent tick — idempotent, ignore.
            :already_marked

          {:error, reason} ->
            repo.rollback({:update_failed, reason})
        end
      end)

    case result do
      {:ok, :marked} ->
        Logger.info("[SlaBreachWorker] marked ticket #{id_bin} as breached (breach_at=#{breach_at_str})")

      {:ok, :already_marked} ->
        :ok

      {:error, {:update_failed, reason}} ->
        Logger.error("[SlaBreachWorker] UPDATE failed for #{id_bin}: #{inspect(reason)}")

      {:error, {:escalation_unavailable, reason}} ->
        # The breach stays un-flagged (rolled back) so the next tick retries; reported, never a debug line.
        Samen.Observability.Failure.report_write(:sla_breach_escalation, org_id_bin, reason)

      {:error, reason} ->
        # The transaction was rolled back by something else (an Ash action inside `Escalate.open` rolls its own
        # failed read back through the shared connection): nothing committed, the next tick retries. Same report.
        Samen.Observability.Failure.report_write(:sla_breach_escalation, org_id_bin, reason)
    end
  end

  # An escalation that could not be opened is an ERROR to the caller (which rolls the breach flag back), never a
  # swallowed `:ok`: the attention it carries must not be lost.
  defp escalate_breach(org_id_bin, id_bin, breach_at_native) do
    case Samen.Automation.Escalate.open(%{
           org_id: org_id_bin,
           kind: "sla_breach",
           dedupe_key: id_bin,
           subject_ref: "samen:support.ticket:#{id_bin}",
           deadline_at: to_deadline(breach_at_native),
           chain: nil
         }) do
      {:ok, _escalation} -> :ok
      # Automation is off (`Samen.Suites`): nobody is told, and the ticket is marked
      {:error, :suite_off} -> :ok
      # the app mounts no escalations: the flag is all there is to set
      {:error, :no_automation_module} -> if Samen.Automation.Escalate.configured?(), do: {:error, :no_automation_module}, else: :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  # Normalize whatever the DB handed back for the untyped breach_col select
  # (a real DateTime for timestamptz, a NaiveDateTime for timestamp-without-tz,
  # or — defensively — a string) into a UTC DateTime for Escalate.open/2.
  defp to_deadline(%DateTime{} = dt), do: dt
  defp to_deadline(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp to_deadline(str) when is_binary(str) do
    normalized = String.replace(str, " ", "T", global: false)

    case NaiveDateTime.from_iso8601(normalized) do
      {:ok, ndt} -> DateTime.from_naive!(ndt, "Etc/UTC")
      _ -> DateTime.utc_now()
    end
  end

  defp to_deadline(_other), do: DateTime.utc_now()
end
