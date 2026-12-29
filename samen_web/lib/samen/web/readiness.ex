# text of this file: the readiness answer, which a monitor and the person on call read
defmodule Samen.Web.Readiness do
  @moduledoc """
  The READINESS probe backing the generated app's `GET /readyz` (WS-F1 / F1.2).

  `/healthz` is LIVENESS only — it proves the BEAM is up and can send a response;
  it says nothing about whether the app can actually serve a governed request.
  Fly's `[[http_service.checks]]` GATES TRAFFIC on its check, so a static-200
  `/healthz` behind that gate sends live traffic to a machine whose Postgres, KMS
  wrapped-DEK store, or Oban queue is unreachable — every real request then 500s.

  `check/1` is the readiness signal: it probes the dependencies a Samen app
  cannot serve a governed request without —

    * `:repo` — `SELECT 1` round-trips the app Postgres (data + queue + audit + catalog).
    * `:schema` — the database is at the kernel schema version this release needs (`Samen.Schema.Status.check/1`,
                ADR-055). Without it every reveal is denied and no audited write can chain; the 503 body says which
                version the database has, which it needs, and the command and upgrade-guide step that fix it.
    * `:kms`  — the configured `Samen.Kms` adapter's store is healthy (`Samen.Kms.store_status/1`: for the file-backed
                store, the directory that was verified at start-up, a 32-byte `master.key` and `subjects/`) and answers a
                cheap, READ-ONLY `attest/1` probe, proving the external wrapped-DEK store is reachable (no store →
                no vault decrypt → no governed read). A store that cannot be vouched for fails with its cause: an
                absent probe subject in a replaced or empty store is not "reachable".
    * `:oban` — the Oban instance is running (durable jobs/cron/workflows are Postgres rows).

  It returns `{:ok, checks}` only when ALL of them answer; otherwise `{:error, checks}`,
  where `checks` is a keyword list of `component => :ok | {:error, reason}` so the
  endpoint can report WHICH dependency is down — a 503, never a false 200.

  FAIL-CLOSED: any component that raises, exits, or times out is `{:error, _}`,
  never silently treated as ready.

  ## Advisories — what is wrong but does not take the node out of rotation

  `advisories/1` is a SECOND level, deliberately not part of `check/1`: a finding that every node shares and
  that draining a node cannot fix. Today: the audit-partition runway (`:partitions`, ARCH-9). A 503 for it would
  pull every machine out of rotation over a problem no machine can cure by restarting, while the writes it
  warns about still succeed (they land in the DEFAULT partition). So it is reported in the `/readyz` body and as
  telemetry, and paged on from there (docs/runbooks/alerts.md §7):

    * `:ok`
    * `{:warn, detail}` — fewer than `PartitionManager.runway_warn_days/0` days of partitions ahead, rows sit in
      the DEFAULT partition, or the DEFAULT partition is missing;
    * `{:critical, detail}` — runway zero or negative (the next audited write outside the existing months
      lands in DEFAULT, and with no DEFAULT would fail);
    * `{:unknown, reason}` — the runway could not be computed. NEVER `:ok`: a catalog query that fails is not a
      healthy table.

  The second advisory is `:single_node` (ADR-054, `Samen.SingleNode.advisory/1`): `:ok` while this instance is alone
  on its database or a rolling deploy's overlap is inside the grace period; `{:critical, detail}` once another
  instance has shared the database longer than that; `{:unknown, reason}` when the lease cannot read it. With
  `strict: true` the late instance additionally fails `check/1` with `single_node: FAIL` (503).

  ## Keys recorded lost

  When an operator has recorded subject keys lost (`mix <app>.kms.accept_lost_keys`), the body of `report/1` carries one
  line, `kms_keys: N subject keys recorded lost`, and the HTTP status does not change: a recorded loss is a fact about
  some subjects' data, not an outage, and no machine can cure it by restarting. The probe only reads a cached number
  (`Samen.Kms.RecordedLost`): the vault is read by a refresh in a supervised child with a deadline and a statement timeout,
  never in the probe, so a slow or failing read never blocks or fails a probe. After a failed or late refresh the line says
  `kms_keys: UNKNOWN ...`; a node that has not finished its first refresh shows no line.

  ## The key store and the database

  The body carries one line when the database is not bound to its key store (`Samen.Kms.Binding`): `kms_store: NOT BOUND ...`
  (a deployment that predates the binding; `mix <app>.kms.bind`), `kms_store: MISMATCH ...` (the first 8 hex digits of both
  identifiers and the remedy), `kms_store: NOT AVAILABLE ...` (the migration of step B24 is not applied),
  `kms_store: UNKNOWN ...` after a failed or late read. A bound, a not yet bound (no vault row), an unsupported and a not yet
  read state show no line; a node shows no line until its first read has finished. The HTTP status does not change. The probe reads only the cached state
  (`Samen.Kms.Binding.read/1`), never the database.

  ## A restored database

  With the managed key store (ADR-057) the body carries one line when this database is not the one the store has on record
  (`kms_restore: RESTORED ...`, with the command to run), `kms_restore: NOT AVAILABLE ...` when a value that shows a restore cannot be
  read here, and `kms_restore: UNKNOWN ...` after a failed look. The database on record shows no line. The app looks once a minute;
  the probe reads what it found (`Samen.Kms.Fingerprint.read/0`), and the HTTP status does not change: a running app goes on, and a
  production start is what is refused.

  `report/1` renders `check/1` + `advisories/1` as the `{status, body}` the controllers send.
  """

  alias Samen.AuditEvent.PartitionManager

  # A subject id that never exists — `attest/1` on it is a pure READ that proves the
  # wrapped-DEK store answered, without minting, unwrapping, or mutating any key.
  @kms_probe_subject "__samen_readiness_probe__"

  @type component :: :repo | :schema | :kms | :oban | :single_node
  @type status :: :ok | {:error, term()}

  @spec check(keyword()) ::
          {:ok, [{component(), status()}]} | {:error, [{component(), status()}]}
  def check(opts) do
    repo = Keyword.fetch!(opts, :repo)
    oban = Keyword.get(opts, :oban, Oban)

    checks = [repo: check_repo(repo), schema: check_schema(repo), kms: check_kms(), oban: check_oban(oban)] ++ strict_single_node()

    if Enum.all?(checks, fn {_component, status} -> status == :ok end),
      do: {:ok, checks},
      else: {:error, checks}
  end

  @type advisory :: :ok | {:warn, String.t()} | {:critical, String.t()} | {:unknown, String.t()}

  @doc """
  The non-gating findings: `[partitions: advisory]` (see the moduledoc). Emits the runway as telemetry too
  (`PartitionManager.emit_runway/1`), so the gauge is as fresh as the probe.
  """
  @spec advisories(keyword()) :: [{:partitions | :single_node, advisory()}]
  def advisories(opts) do
    repo = Keyword.fetch!(opts, :repo)
    [partitions: partitions_advisory(repo)] ++ single_node_advisory()
  end

  # No lease on this node (not serving, or no repo): no line, rather than a line that says nothing.
  defp single_node_advisory do
    case Samen.SingleNode.status() do
      :disarmed -> []
      _armed -> [single_node: Samen.SingleNode.advisory()]
    end
  end

  # `strict: true` (config :samen_core, Samen.SingleNode): the LATE instance of a database shared past the grace
  # period answers 503. Not armed (not serving / not strict) adds no line at all.
  defp strict_single_node do
    case Samen.SingleNode.strict_check() do
      :not_armed -> []
      status -> [single_node: status]
    end
  end

  # The probe must never block or slow `/readyz` (Fly's check has a 2 s budget, and every machine runs it):
  #
  #   * the advisory is CACHED for `@advisory_ttl_ms` (60 s) in `:persistent_term` under `{Readiness, :partitions, repo}`
  #     as `{read_at_ms, advisory}` — per node, not shared, and gone on restart;
  #   * past the TTL it is recomputed in a Task with a hard deadline (`@advisory_deadline_ms`, 500 ms), the query
  #     itself carrying `lock_timeout` (`@advisory_lock_ms`, 300 ms) so a partition move holding the exclusive lock
  #     fails the read fast instead of parking it;
  #   * a recompute that fails or misses its deadline is `{:unknown, _}` — NEVER the old cached value, however
  #     recent it was an hour ago: a stale `:ok` past its TTL is exactly the false health this advisory exists
  #     to prevent. Only a successful read is cached; UNKNOWN is not, so the next probe tries again.
  @advisory_ttl_ms 60_000
  @advisory_deadline_ms 500
  @advisory_lock_ms 300
  # a little under the deadline: the server stops a read the task was killed for
  @advisory_statement_ms 400

  defp partitions_advisory(repo) do
    key = {__MODULE__, :partitions, repo}
    now_ms = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {read_at, advisory} when now_ms - read_at < @advisory_ttl_ms ->
        advisory

      _expired_or_missing ->
        case read_partitions(repo) do
          {:unknown, _} = unknown ->
            unknown

          advisory ->
            :persistent_term.put(key, {now_ms, advisory})
            advisory
        end
    end
  end

  @doc "Forget the cached partition advisory and recorded-lost count of `repo` (tests; a deploy that wants the next probe to read)."
  @spec reset_advisory_cache(module()) :: :ok
  def reset_advisory_cache(repo) do
    :persistent_term.erase({__MODULE__, :partitions, repo})
    Samen.Kms.RecordedLost.reset(repo)
    Samen.Kms.Binding.reset(repo)
    :ok
  end

  # The recorded-lost line, from the cached count only (`Samen.Kms.RecordedLost.read/1`: no query, no wait; a refresh runs
  # in a supervised child). `[line]` when subject keys are recorded lost, a line saying the count is unknown after a failed
  # or late refresh, and nothing when none is recorded or none has been read yet.
  defp recorded_lost_lines(repo) do
    case Samen.Kms.RecordedLost.read(repo) do
      {:ok, count} when count > 0 -> ["kms_keys: #{count} subject keys recorded lost"]
      :failed -> ["kms_keys: UNKNOWN the count of subject keys recorded lost could not be read"]
      _none_or_not_read -> []
    end
  end

  # The binding line, from the cached state only (`Samen.Kms.Binding.read/1`).
  defp binding_lines(repo) do
    case Samen.Kms.Binding.read(repo) do
      {:ok, {:unbound, :rows}} -> ["kms_store: NOT BOUND " <> Samen.Kms.Binding.describe({:unbound, :rows})]
      {:ok, {:mismatch, _ids} = state} -> ["kms_store: " <> Samen.Kms.Binding.describe(state)]
      {:ok, :no_table} -> ["kms_store: NOT AVAILABLE " <> Samen.Kms.Binding.describe(:no_table)]
      :failed -> ["kms_store: UNKNOWN the binding of the key store could not be read"]
      _none -> []
    end
  end

  # what a key store that is restored with the database knows about a restore (`Samen.Kms.Fingerprint`); the file store has no line
  defp restore_lines do
    case Samen.Kms.Fingerprint.read() do
      {:changed, _} = state -> ["kms_restore: RESTORED " <> Samen.Kms.Fingerprint.describe(state)]
      {:not_available, _} = state -> ["kms_restore: NOT AVAILABLE " <> Samen.Kms.Fingerprint.describe(state)]
      :failed -> ["kms_restore: UNKNOWN " <> Samen.Kms.Fingerprint.describe(:failed)]
      _same_or_none -> []
    end
  end

  defp read_partitions(repo) do
    task = Task.async(fn -> compute_partitions(repo) end)

    case Task.yield(task, @advisory_deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, advisory} -> advisory
      # The refresh that emits the runway series was killed or crashed: the series would keep its last good value and
      # the `runway_unknown` alert would stay silent while /readyz says UNKNOWN. Say it on the metrics side too.
      {:exit, _reason} ->
        PartitionManager.emit_runway({:error, :task_exit})
        {:unknown, "runway unreadable (task_exit)"}

      nil ->
        PartitionManager.emit_runway({:error, :deadline_exceeded})
        {:unknown, "runway unreadable (deadline_exceeded)"}
    end
  end

  defp compute_partitions(repo) do
    result = PartitionManager.runway(repo, lock_timeout_ms: @advisory_lock_ms, statement_timeout_ms: @advisory_statement_ms)
    PartitionManager.emit_runway(result)

    case result do
      {:ok, rows} -> worst_advisory(rows)
      {:error, reason} -> {:unknown, unknown_detail(reason)}
    end
  rescue
    e -> {:unknown, unknown_detail(e)}
  catch
    :exit, reason -> {:unknown, unknown_detail(reason)}
  end

  # Value-free: module names only, never a message (a Postgres error can quote a value).
  defp unknown_detail(%{__struct__: module}), do: "runway unreadable (#{inspect(module)})"
  # A table NAME is not a row value, and "which table" is what an operator needs.
  defp unknown_detail({tag, table}) when is_atom(tag) and is_binary(table), do: "runway unreadable (#{tag} #{table})"
  defp unknown_detail({tag, _}) when is_atom(tag), do: "runway unreadable (#{tag})"
  defp unknown_detail(tag) when is_atom(tag), do: "runway unreadable (#{tag})"
  defp unknown_detail(_), do: "runway unreadable"

  defp worst_advisory(rows) do
    case Enum.reject(rows, &(&1.status == :ok)) do
      [] ->
        :ok

      bad ->
        level = if Enum.any?(bad, &(&1.status == :critical)), do: :critical, else: :warn

        detail =
          Enum.map_join(bad, "; ", fn r ->
            "#{r.table}: runway_days=#{r.runway_days} default_rows=#{r.default_rows} " <>
              Enum.join(r.reasons, ",")
          end)

        {level, detail}
    end
  end

  @doc """
  `check/1` + `advisories/1` as `{http_status, body}`: 200 `ready` (plus one `partitions: WARN|CRITICAL|UNKNOWN …`
  line per advisory that is not `:ok`) when every dependency answers, else 503 `not ready` + the component lines.
  """
  @spec report(keyword()) :: {200 | 503, String.t()}
  def report(opts) do
    advisory_lines =
      for {component, advisory} <- advisories(opts), advisory != :ok do
        {level, detail} = advisory
        "#{component}: #{level |> to_string() |> String.upcase()} #{detail}"
      end

    advisory_lines = advisory_lines ++ recorded_lost_lines(Keyword.fetch!(opts, :repo)) ++ binding_lines(Keyword.fetch!(opts, :repo)) ++ restore_lines()

    case check(opts) do
      {:ok, _checks} ->
        {200, Enum.join(["ready" | advisory_lines], "\n")}

      {:error, checks} ->
        lines =
          Enum.map(checks, fn
            {component, :ok} -> "#{component}: ok"
            # the schema line names the fix (component, versions, command, guide step): a missing table is not a mystery
            {:schema, {:error, {_, _} = reason}} -> "schema: FAIL " <> Samen.Schema.Status.describe(reason)
            # an unhealthy key store names its cause (an atom, never a path or a key)
            {:kms, {:error, {:key_store, cause}}} -> "kms: FAIL " <> Samen.Kms.describe_store_status(cause)
            {component, {:error, _reason}} -> "#{component}: FAIL"
          end)

        {503, Enum.join(["not ready" | lines ++ advisory_lines], "\n")}
    end
  end

  defp check_repo(repo) do
    case Ecto.Adapters.SQL.query(repo, "SELECT 1", []) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp check_schema(repo) do
    case Samen.Schema.Status.check(repo) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_kms do
    adapter = Samen.Kms.adapter()

    with :ok <- check_store_status(adapter) do
      probe_kms(adapter)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp check_store_status(adapter) do
    case Samen.Kms.store_status(adapter) do
      :ok -> :ok
      {:error, cause} -> {:error, {:key_store, cause}}
    end
  end

  defp probe_kms(adapter) do
    case adapter.attest(@kms_probe_subject) do
      # The store answered (absent/active/shredded are all "reachable").
      {:ok, _attestation} -> :ok
      # The adapter reports its store as unreachable — NOT ready.
      {:error, :unavailable} -> {:error, :unavailable}
      # Any other definitive answer still proves the store responded.
      {:error, _definitive} -> :ok
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp check_oban(oban) do
    _config = Oban.config(oban)
    :ok
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end
end
