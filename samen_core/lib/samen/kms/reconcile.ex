defmodule Samen.Kms.Reconcile do
  @moduledoc """
  What an operator does when the key store and the data disagree. Server commands only: a generated app has
  `mix <app>.kms.report`, `mix <app>.kms.accept_lost_keys --count N` and `mix <app>.kms.reshred --count N`, started
  through `Samen.Identity.AccountBoot.start!/3` (the repo and the key store, nothing else). No web page, API route,
  MCP tool or automation calls this module (`Samen.AccountCreateReachTest` scans for it).

    * `report/2` says what disagrees:
        * `lost`: subjects whose vault rows are live while the key store, asked on a HEALTHY store, answers that it has no
          key. A subject with a tombstone is erased, not lost; an unhealthy or unknown store lists nothing as lost;
        * `unknown`: subjects whose key the store could not answer for (never counted as lost);
        * `recorded_lost`: how many subjects have rows recorded `key_lost`;
        * `recorded_lost_key_present`: subjects recorded lost whose key file is present again. Nothing acts on them: a
          recorded loss is not reopened by these commands;
        * `reshred`: subjects whose erasure completed as `shredded` and whose key the store holds again (a restored
          backup brought it back).
    * `accept_lost_keys!/3` records the keys of the `lost` subjects as lost for good: their live vault rows become
      `key_lost` (ciphertext and every other column untouched; nothing is decrypted or re-keyed), and one audit event
      says how many and which subjects. Erasing such a subject then completes with the outcome `key_lost`
      (`Samen.Erasure`).
    * `reshred!/3` shreds the keys of the `reshred` subjects again (tombstone first, as the store does), with one audit
      event.

  Both writers act only when the number passed equals the number they compute when they run. Any other number changes
  nothing and returns the computed number and the subjects' ids (ids only, never a field value). Both are idempotent:
  a second run computes 0.

  ## Bounds

  Subjects are read in keyset pages of 500 (`:page_size`), by `subject_id`, and a run takes at most 1,000 subjects
  of one class (`:max`; the report says `truncated?` when more exist: act, then run again). One run is one transaction
  (`accept_lost_keys!`) and one audit event, so its ids stay within the bound.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.Erasure.Report
  alias Samen.Kms
  alias Samen.Reveal.Grants
  alias Samen.Vault
  alias Samen.Vault.VaultRow

  @page_size 500
  @max 1000
  @audit_subject "kms:reconcile"
  @by "by=server_command"

  @type report :: %{
          store: :ok | {:error, atom()},
          lost: [String.t()],
          unknown: [String.t()],
          recorded_lost: non_neg_integer(),
          recorded_lost_key_present: [String.t()],
          reshred: [String.t()],
          truncated?: boolean()
        }

  @doc false
  @spec report(Ecto.Repo.t(), keyword()) :: report()
  def report(repo, opts \\ []) do
    page = Keyword.get(opts, :page_size, @page_size)
    max = Keyword.get(opts, :max, @max)

    base = %{
      store: Kms.store_status(),
      lost: [],
      unknown: [],
      recorded_lost: Vault.recorded_lost_count(repo),
      recorded_lost_key_present: [],
      reshred: [],
      truncated?: false
    }

    case base.store do
      :ok ->
        {lost, unknown, trunc1} = scan_live(repo, page, max)
        {present, trunc2} = scan_recorded_lost(repo, page, max)
        {reshred, trunc3} = scan_erased(repo, page, max)

        %{base | lost: lost, unknown: unknown, recorded_lost_key_present: present, reshred: reshred, truncated?: trunc1 or trunc2 or trunc3}

      {:error, _cause} ->
        base
    end
  end

  # Record the keys of the `lost` subjects as lost for good, when `count` equals the number computed now.
  #
  # `{:ok, %{count: n, subjects: ids, truncated?: boolean}}` when it acted (or `n` is 0: nothing to do, nothing written);
  # `{:error, {:count_mismatch, computed, ids}}` when `count` is another number; `{:error, {:store_not_healthy, cause}}`
  # on a store that cannot be vouched for; `{:error, {:store_unreadable, n}}` while the store cannot say for `n` subjects
  # whether their key is there. In every error nothing was changed.
  @doc false
  @spec accept_lost_keys!(Ecto.Repo.t(), integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def accept_lost_keys!(repo, count, opts \\ []) do
    report = report(repo, opts)

    with :ok <- healthy(report),
         [] <- report.unknown |> unreadable(),
         :ok <- consent(report.lost, count) do
      write_lost(repo, report)
    end
  end

  defp write_lost(_repo, %{lost: []} = report), do: {:ok, %{count: 0, subjects: [], truncated?: report.truncated?}}

  defp write_lost(repo, %{lost: ids} = report) do
    result =
      repo.transaction(fn ->
        repo.update_all(from(v in VaultRow, where: v.subject_id in ^ids and v.state == "active"), set: [state: "key_lost"])

        case audit(repo, "keys_recorded_lost", ids) do
          {:ok, _} -> :ok
          {:error, reason} -> repo.rollback({:audit_failed, reason})
        end
      end)

    case result do
      {:ok, :ok} -> {:ok, %{count: length(ids), subjects: ids, truncated?: report.truncated?}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Shred again the keys of the `reshred` subjects (erasure completed as `shredded`, key present again), when `count`
  # equals the number computed now. Results as `accept_lost_keys!/3`; a key the store fails to shred stops the run, and
  # the keys shredded before it are audited.
  @doc false
  @spec reshred!(Ecto.Repo.t(), integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def reshred!(repo, count, opts \\ []) do
    report = report(repo, opts)

    with :ok <- healthy(report),
         :ok <- consent(report.reshred, count) do
      shred_all(repo, report)
    end
  end

  defp shred_all(_repo, %{reshred: []} = report), do: {:ok, %{count: 0, subjects: [], truncated?: report.truncated?}}

  defp shred_all(repo, %{reshred: ids} = report) do
    {done, failure} =
      Enum.reduce_while(ids, {[], nil}, fn id, {done, nil} ->
        case Kms.shred(id) do
          {:ok, _attestation} -> {:cont, {[id | done], nil}}
          {:error, reason} -> {:halt, {done, {id, reason}}}
        end
      end)

    done = Enum.reverse(done)

    # the keys are already destroyed: an audit that cannot be written is loud, not a reason to hide the shreds
    if done != [] do
      case audit(repo, "keys_reshredded", done) do
        {:ok, _} -> :ok
        {:error, reason} -> raise "the keys of #{length(done)} subject(s) were shredded but the audit event could not be written: #{inspect(reason)}"
      end
    end

    case failure do
      nil -> {:ok, %{count: length(done), subjects: done, truncated?: report.truncated?}}
      {id, reason} -> {:error, {:shred_failed, id, reason, done}}
    end
  end

  defp healthy(%{store: :ok}), do: :ok
  defp healthy(%{store: {:error, cause}}), do: {:error, {:store_not_healthy, cause}}

  defp unreadable([]), do: []
  defp unreadable(unknown), do: {:error, {:store_unreadable, length(unknown)}}

  defp consent(ids, count) when is_integer(count) and count == length(ids), do: :ok
  defp consent(ids, _count), do: {:error, {:count_mismatch, length(ids), ids}}

  # One lifecycle event per run: the number and the subjects' ids (never a field value).
  defp audit(repo, event, ids) do
    Grants.write_audit(
      repo,
      %{event: event, subject_id: @audit_subject, actor_id: "server_command", detail: "count=#{length(ids)} subjects=#{Enum.join(ids, ",")} #{@by}"},
      strict: true
    )
  end

  # ---- the commands: what the generated mix tasks call ------------------------------------------------------------

  # Standard output and error as the commands' `io` map.
  @doc false
  @spec stdio() :: io()
  def stdio, do: %{out: &IO.puts/1, err: &IO.puts(:stderr, &1)}

  @type io :: %{required(:out) => (String.t() -> any()), required(:err) => (String.t() -> any()), optional(atom()) => any()}

  # The body of `mix <app>.kms.report`, `kms.accept_lost_keys` and `kms.reshred`: `task` is `:report`, `:accept_lost_keys`
  # or `:reshred`, `argv` the command's arguments (`--count N`), `io` the `:out` / `:err` line writers. The repo is the
  # one `Samen.Vault` reads (`:vault_repo`). Returns the exit code: 0, or 1 when nothing was done because the count was
  # missing or was not the computed number (the refusal prints the computed number and the ids).
  @doc false
  @spec command(:report | :accept_lost_keys | :reshred, [String.t()], io(), keyword()) :: 0 | 1
  def command(task, argv, io, opts \\ []) do
    repo = Keyword.get(opts, :repo) || Application.fetch_env!(:samen_core, :vault_repo)
    report = report(repo, opts)
    do_command(task, OptionParser.parse(argv, strict: [count: :integer]), report, repo, io, opts)
  end

  defp do_command(:report, {[], [], []}, report, _repo, io, _opts) do
    print_report(report, io)
    0
  end

  defp do_command(:report, _parsed, report, _repo, io, _opts), do: usage(:report, report, io)

  defp do_command(task, {[count: count], [], []}, report, repo, io, opts) do
    result = if task == :accept_lost_keys, do: accept_lost_keys!(repo, count, opts), else: reshred!(repo, count, opts)
    finish(task, result, report, io)
  end

  defp do_command(task, _parsed, report, _repo, io, _opts), do: usage(task, report, io)

  defp usage(task, report, io) do
    io.err.("usage: kms.#{task}#{if task == :report, do: "", else: " --count N"}")
    refuse(task, report, nil, io)
  end

  defp finish(task, {:ok, %{count: 0}}, _report, io) do
    io.out.("nothing to do: 0 subjects (#{task_noun(task)}); nothing was changed")
    0
  end

  defp finish(:accept_lost_keys, {:ok, %{count: n, subjects: ids} = done}, _report, io) do
    io.out.("recorded #{n} subject key(s) as lost; the vault rows are now key_lost, nothing was decrypted")
    Enum.each(ids, &io.out.("  " <> &1))
    if done.truncated?, do: io.out.("more subjects exist: run the report again")
    0
  end

  defp finish(:reshred, {:ok, %{count: n, subjects: ids} = done}, _report, io) do
    io.out.("shredded #{n} subject key(s) again")
    Enum.each(ids, &io.out.("  " <> &1))
    if done.truncated?, do: io.out.("more subjects exist: run the report again")
    0
  end

  defp finish(task, {:error, {:count_mismatch, computed, ids}}, _report, io), do: refuse(task, nil, {computed, ids}, io)

  defp finish(_task, {:error, {:store_not_healthy, cause}}, _report, io) do
    io.err.("refused: the key store is not healthy (#{Kms.describe_store_status(cause)}); nothing was changed")
    1
  end

  defp finish(_task, {:error, {:store_unreadable, n}}, _report, io) do
    io.err.("refused: the key store cannot say whether the key of #{n} subject(s) is there; nothing was changed")
    1
  end

  defp finish(_task, {:error, {:shred_failed, id, reason, done}}, _report, io) do
    io.err.("stopped: the key of #{id} could not be shredded (#{inspect(reason)}); #{length(done)} shredded before it")
    1
  end

  defp finish(_task, {:error, reason}, _report, io) do
    io.err.("failed: #{inspect(reason)}; nothing was changed")
    1
  end

  defp refuse(task, report, computed, io) do
    {n, ids} = computed || computed_for(task, report)

    io.err.("refused: the number of subjects #{task_noun(task)} computed now is #{n}; pass --count #{n} to act; nothing was changed")
    Enum.each(ids, &io.err.("  " <> &1))
    1
  end

  defp computed_for(:reshred, report), do: {length(report.reshred), report.reshred}
  defp computed_for(_task, report), do: {length(report.lost), report.lost}

  defp task_noun(:reshred), do: "whose erased key is present again"
  defp task_noun(_), do: "whose key is lost"

  defp print_report(report, io) do
    case report.store do
      :ok -> io.out.("key store: healthy")
      {:error, cause} -> io.out.("key store: NOT HEALTHY (#{Kms.describe_store_status(cause)}); nothing is listed as lost")
    end

    section(io, "subjects whose key is missing while their data is live", report.lost)
    section(io, "subjects whose key the store could not answer for (not counted as lost)", report.unknown)
    io.out.("subject keys recorded lost: #{report.recorded_lost}")
    section(io, "recorded lost, key present again (nothing acts on these)", report.recorded_lost_key_present)
    section(io, "erased subjects whose key is present again (kms.reshred)", report.reshred)
    if report.truncated?, do: io.out.("more subjects exist than are listed: act, then run the report again")
  end

  defp section(io, title, ids) do
    io.out.("#{title}: #{length(ids)}")
    Enum.each(ids, &io.out.("  " <> &1))
  end

  # ---- the scans: keyset pages by subject id --------------------------------------------------------------------

  # live subjects: {lost, unknown, truncated?}
  defp scan_live(repo, page, max) do
    query = fn after_id ->
      from(v in VaultRow, where: v.state == "active" and v.subject_id > ^after_id, distinct: true, order_by: v.subject_id, limit: ^page, select: v.subject_id)
    end

    {found, truncated?} =
      collect(repo, query, page, max, fn id ->
        case Kms.adapter().attest(id) do
          {:ok, %{state: :absent}} -> {:keep, {:lost, id}}
          {:ok, _} -> :skip
          {:error, _} -> {:keep, {:unknown, id}}
        end
      end)

    {for({:lost, id} <- found, do: id), for({:unknown, id} <- found, do: id), truncated?}
  end

  # subjects recorded lost whose key is present again: {ids, truncated?}
  defp scan_recorded_lost(repo, page, max) do
    query = fn after_id ->
      from(v in VaultRow, where: v.state == "key_lost" and v.subject_id > ^after_id, distinct: true, order_by: v.subject_id, limit: ^page, select: v.subject_id)
    end

    collect(repo, query, page, max, fn id ->
      case Kms.adapter().attest(id) do
        {:ok, %{state: :active}} -> {:keep, id}
        _ -> :skip
      end
    end)
  end

  # subjects with a completed `shredded` erasure whose key is present again, and which hold no live row: {ids, truncated?}
  defp scan_erased(repo, page, max) do
    query = fn after_id ->
      from(p in Report, where: p.outcome in ["shredded", "already_shredded"] and p.subject_id > ^after_id, distinct: true, order_by: p.subject_id, limit: ^page, select: p.subject_id)
    end

    collect(repo, query, page, max, fn id ->
      with {:ok, _} <- Kms.adapter().attest(id),
           true <- Kms.adapter().key_material_present?(id),
           state when state != :live <- Vault.vault_state(id, repo) do
        {:keep, id}
      else
        _ -> :skip
      end
    end)
  end

  # Walks `query.(after_id)` pages of `page` subjects until a short page or more than `max` kept. `classify.(id)` is
  # `{:keep, x}` or `:skip`. Returns `{kept (at most max), truncated?}`.
  defp collect(repo, query, page, max, classify), do: collect(repo, query, page, max, classify, "", [], 0)

  defp collect(repo, query, page, max, classify, after_id, acc, n) do
    ids = repo.all(query.(after_id))

    {acc, n, halted?} =
      Enum.reduce_while(ids, {acc, n, false}, fn id, {acc, n, _} ->
        case classify.(id) do
          {:keep, item} when n + 1 > max -> {:halt, {[item | acc], n + 1, true}}
          {:keep, item} -> {:cont, {[item | acc], n + 1, false}}
          :skip -> {:cont, {acc, n, false}}
        end
      end)

    cond do
      halted? -> {acc |> Enum.reverse() |> Enum.take(max), true}
      length(ids) < page -> {Enum.reverse(acc), false}
      true -> collect(repo, query, page, max, classify, List.last(ids), acc, n)
    end
  end
end
