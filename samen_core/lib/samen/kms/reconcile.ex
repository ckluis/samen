defmodule Samen.Kms.Reconcile do
  @moduledoc """
  What an operator does when the key store and the data disagree. Server commands only: a generated app has
  `mix <app>.kms.report`, `mix <app>.kms.accept_lost_keys --count N --set DIGEST` and
  `mix <app>.kms.reshred --count N --set DIGEST` (on a packaged release, the `<App>.Release` functions `kms_report/1`,
  `kms_accept_lost_keys/1` and `kms_reshred/1`, called with `bin/<app> eval`), started through `Samen.Identity.AccountBoot.start!/3` (the repo and the
  key store, nothing else). No web page, API route, MCP tool or automation calls this module
  (`Samen.AccountCreateReachTest` scans for it).

    * `report/2` says what disagrees:
        * `lost`: subjects whose vault rows are live while the key store, asked on a HEALTHY store that is there, answers
          that it has no key. A subject with a tombstone is erased, not lost; a store that is unhealthy, unknown or not
          there (in any environment) lists nothing as lost;
        * `unknown`: subjects whose key the store could not answer for (never counted as lost);
        * `recorded_lost`: how many subjects have rows recorded `key_lost`;
        * `recorded_lost_key_present`: subjects recorded lost for which the store holds a key now. It does not say whether
          that key is the original one or a new one the app made for new data. Nothing acts on them: a recorded loss is not
          reopened by these commands;
        * `reshred`: subjects whose erasure completed as `shredded` or `key_lost` and whose key the store holds again (a
          restored backup brought it back), with no live row;
        * `lost_digest` and `reshred_digest`: a short digest of the sorted ids of `lost` and of `reshred`.
    * `accept_lost_keys!/4` records the keys of the `lost` subjects as lost for good: their live vault rows become
      `key_lost` (ciphertext and every other column untouched; nothing is decrypted or re-keyed), and one audit event
      says how many and which subjects. Erasing such a subject then completes with the outcome `key_lost`
      (`Samen.Erasure`).
    * `reshred!/4` shreds the keys of the `reshred` subjects again (tombstone first, as the store does), with one audit
      event.

  Both writers act only when the number AND the digest passed equal the number and the digest of the set they compute
  inside the run, under a transaction-level advisory lock (a second run while one holds it answers
  `{:error, :another_run_in_progress}` and changes nothing). Any other number or digest changes nothing and returns the
  computed number, digest and ids (ids only, never a field value). A write that touched other subjects than the computed
  ones is rolled back. Both are idempotent: a second run computes 0.

  ## Bounds

  A run reads, in keyset pages of 500 subject ids (`:page_size`): every subject with live vault rows (one `attest` of the key
  store each), every subject recorded lost (one `attest` each) and every subject with a completed erasure report (one
  `attest`, one key-presence check and one vault-state query each). It does not stop at the bound: a class is read to its end
  unless more than `:max` (1,000) of its ids are found, which stops that class (the report says `truncated?`: act, then run
  again). What is bounded is the ids kept in memory per class, and with them the ids of an audit event; the work is
  proportional to those three populations, not to the rows of the vault. One run is one transaction and one audit event.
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
  @lock_key "samen_kms_reconcile"

  @type report :: %{
          store: :ok | {:error, atom()},
          lost: [String.t()],
          lost_digest: String.t(),
          unknown: [String.t()],
          recorded_lost: non_neg_integer(),
          recorded_lost_key_present: [String.t()],
          reshred: [String.t()],
          reshred_digest: String.t(),
          truncated?: boolean()
        }

  # A short digest of a set of subject ids (the first 12 hex digits of the SHA-256 of the sorted ids, one per line): it
  # binds a `--count` to the set the report listed.
  @doc false
  @spec digest([String.t()]) :: String.t()
  def digest(ids) do
    :sha256 |> :crypto.hash(ids |> Enum.sort() |> Enum.join("\n")) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  end

  @doc false
  @spec report(Ecto.Repo.t(), keyword()) :: report()
  def report(repo, opts \\ []) do
    page = Keyword.get(opts, :page_size, @page_size)
    max = Keyword.get(opts, :max, @max)

    base = %{
      store: store_state(opts),
      lost: [],
      lost_digest: digest([]),
      unknown: [],
      recorded_lost: Vault.recorded_lost_count(repo),
      recorded_lost_key_present: [],
      reshred: [],
      reshred_digest: digest([]),
      truncated?: false
    }

    case base.store do
      :ok ->
        {lost, unknown, trunc1} = scan_live(repo, page, max)
        {present, trunc2} = scan_recorded_lost(repo, page, max)
        {reshred, trunc3} = scan_erased(repo, page, max)

        %{base | lost: lost, lost_digest: digest(lost), unknown: unknown, recorded_lost_key_present: present, reshred: reshred, reshred_digest: digest(reshred), truncated?: trunc1 or trunc2 or trunc3}

      {:error, _cause} ->
        base
    end
  end

  # The store the commands may trust: healthy (`Samen.Kms.store_status/0`, read-only, with the production rules when the
  # environment is production) AND there. Outside production a store that does not exist yet reads as healthy (it is
  # created by its first use) and answers `:absent` for every subject; here that is no answer: it is `:store_missing`, in
  # every environment. `opts[:env_reader]` is the test seam of the environment.
  defp store_state(opts) do
    adapter = Kms.adapter()

    status =
      if is_atom(adapter) and Code.ensure_loaded?(adapter) and function_exported?(adapter, :store_status, 1),
        do: normalize_status(adapter.store_status(Keyword.merge([read_only: true], Keyword.take(opts, [:env_reader])))),
        else: Kms.store_status(adapter)

    with :ok <- status, do: store_there(adapter, opts)
  end

  defp normalize_status(:ok), do: :ok
  defp normalize_status({:error, cause}) when is_atom(cause), do: {:error, cause}
  defp normalize_status(_other), do: {:error, :unavailable}

  defp store_there(adapter, opts) do
    cond do
      not (is_atom(adapter) and Code.ensure_loaded?(adapter)) -> :ok
      function_exported?(adapter, :store_present?, 1) -> present(adapter.store_present?(Keyword.get(opts, :env_reader, &Mix.env/0)))
      function_exported?(adapter, :store_present?, 0) -> present(adapter.store_present?())
      true -> :ok
    end
  end

  defp present(true), do: :ok
  defp present(_), do: {:error, :store_missing}

  # Record the keys of the `lost` subjects as lost for good, when `count` and `set` (the digest of the sorted ids) equal
  # the number and the digest of the set computed inside this run, under the advisory lock.
  #
  # `{:ok, %{count: n, subjects: ids, truncated?: boolean}}` when it acted (or `n` is 0: nothing to do, nothing written);
  # `{:error, {:count_mismatch, computed, digest, ids}}` when the count or the digest is another one;
  # `{:error, {:store_not_healthy, cause}}` on a store that cannot be vouched for;
  # `{:error, {:store_unreadable, n}}` while the store cannot say for `n` subjects whether their key is there;
  # `{:error, :another_run_in_progress}` while another run holds the lock;
  # `{:error, {:write_mismatch, ...}}` when the write touched other subjects than the computed ones (rolled back).
  # In every error nothing was changed.
  @doc false
  @spec accept_lost_keys!(Ecto.Repo.t(), integer(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def accept_lost_keys!(repo, count, set, opts \\ []) do
    run(repo, opts, fn report ->
      with :ok <- healthy(report),
           [] <- report.unknown |> unreadable(),
           :ok <- consent(report.lost, count, set) do
        write_lost(repo, report, opts)
      end
    end)
  end

  # One run: the lock, then the report computed once, then the action, all in one transaction; any error rolls it back.
  defp run(repo, opts, fun) do
    result =
      repo.transaction(fn ->
        with :ok <- lock(repo),
             {:ok, done} <- fun.(report(repo, opts)) do
          {:done, done}
        else
          # an error that must still commit what was done before it (the audit event of keys already destroyed)
          {:commit_then_error, reason} -> {:failed, reason}
          {:error, reason} -> repo.rollback(reason)
        end
      end)

    case result do
      {:ok, {:done, done}} -> {:ok, done}
      {:ok, {:failed, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp lock(repo) do
    case repo.query!("SELECT pg_try_advisory_xact_lock(hashtext($1))", [@lock_key]) do
      %{rows: [[true]]} -> :ok
      _ -> {:error, :another_run_in_progress}
    end
  end

  defp write_lost(_repo, %{lost: []} = report, _opts), do: {:ok, %{count: 0, subjects: [], truncated?: report.truncated?}}

  defp write_lost(repo, %{lost: ids} = report, opts) do
    Keyword.get(opts, :after_report, fn _report -> :ok end).(report)

    {_n, touched} =
      repo.update_all(from(v in VaultRow, where: v.subject_id in ^ids and v.state == "active", select: v.subject_id), set: [state: "key_lost"])

    touched = touched |> Enum.uniq() |> Enum.sort()

    cond do
      touched != Enum.sort(ids) ->
        {:error, {:write_mismatch, length(touched), length(ids)}}

      true ->
        case audit(repo, "keys_recorded_lost", ids) do
          {:ok, _} -> {:ok, %{count: length(ids), subjects: ids, truncated?: report.truncated?}}
          {:error, reason} -> {:error, {:audit_failed, reason}}
        end
    end
  end

  # Shred again the keys of the `reshred` subjects (erasure completed as `shredded` or `key_lost`, key present again),
  # when `count` and `set` equal the number and digest computed inside this run. Results as `accept_lost_keys!/4`; a key the
  # store fails to shred stops the run with `{:error, {:shred_failed, id, reason, done}}`, and the audit event of the keys
  # destroyed before it (`done`) is committed, not rolled back.
  @doc false
  @spec reshred!(Ecto.Repo.t(), integer(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reshred!(repo, count, set, opts \\ []) do
    run(repo, opts, fn report ->
      with :ok <- healthy(report),
           :ok <- consent(report.reshred, count, set) do
        shred_all(repo, report)
      end
    end)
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
      # keys are destroyed and cannot be un-destroyed: the audit event of the ones that were commits with the run
      {id, reason} when done != [] -> {:commit_then_error, {:shred_failed, id, reason, done}}
      {id, reason} -> {:error, {:shred_failed, id, reason, done}}
    end
  end

  defp healthy(%{store: :ok}), do: :ok
  defp healthy(%{store: {:error, cause}}), do: {:error, {:store_not_healthy, cause}}

  defp unreadable([]), do: []
  defp unreadable(unknown), do: {:error, {:store_unreadable, length(unknown)}}

  defp consent(ids, count, set) when is_integer(count) and count == length(ids) do
    if set == digest(ids), do: :ok, else: {:error, {:count_mismatch, length(ids), digest(ids), ids}}
  end

  defp consent(ids, _count, _set), do: {:error, {:count_mismatch, length(ids), digest(ids), ids}}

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
  # or `:reshred`, `argv` the command's arguments (`--count N --set DIGEST`), `io` the `:out` / `:err` line writers.
  # `opts[:app]` names the app in the commands the report prints; `opts[:form]` (`:mix`, the default, or `:release`) and
  # `opts[:release]` (the release module's name) choose the form of those commands. The repo is the one `Samen.Vault` reads (`:vault_repo`).
  # Returns the exit code: 0, or 1 when nothing was done because the count or the digest was missing or was not the
  # computed one (the refusal prints the computed number, digest, ids and the exact command to run).
  @doc false
  @spec command(:report | :accept_lost_keys | :reshred, [String.t()], io(), keyword()) :: 0 | 1
  def command(task, argv, io, opts \\ []) do
    repo = Keyword.get(opts, :repo) || Application.fetch_env!(:samen_core, :vault_repo)
    do_command(task, OptionParser.parse(argv, strict: [count: :integer, set: :string]), repo, io, opts)
  end

  defp do_command(:report, {[], [], []}, repo, io, opts) do
    print_report(report(repo, opts), io, opts)
    0
  end

  defp do_command(:report, _parsed, _repo, io, _opts) do
    io.err.("usage: kms.report")
    1
  end

  defp do_command(task, {parsed, [], []}, repo, io, opts) when is_list(parsed) do
    case {Keyword.fetch(parsed, :count), Keyword.fetch(parsed, :set)} do
      {{:ok, count}, {:ok, set}} ->
        result = if task == :accept_lost_keys, do: accept_lost_keys!(repo, count, set, opts), else: reshred!(repo, count, set, opts)
        finish(task, result, io, opts)

      _ ->
        usage(task, repo, io, opts)
    end
  end

  defp do_command(task, _parsed, repo, io, opts), do: usage(task, repo, io, opts)

  defp usage(task, repo, io, opts) do
    io.err.("usage: kms.#{task} --count N --set DIGEST")
    report = report(repo, opts)
    {n, digest, ids} = computed_for(task, report)
    refuse(task, {n, digest, ids}, report.store, io, opts)
  end

  defp finish(task, {:ok, %{count: 0}}, io, _opts) do
    io.out.("nothing to do: 0 subjects (#{task_noun(task)}); nothing was changed")
    0
  end

  defp finish(:accept_lost_keys, {:ok, %{count: n, subjects: ids} = done}, io, _opts) do
    io.out.("recorded #{n} subject key(s) as lost; the vault rows are now key_lost, nothing was decrypted")
    Enum.each(ids, &io.out.("  " <> &1))
    if done.truncated?, do: io.out.("more subjects exist: run the report again")
    0
  end

  defp finish(:reshred, {:ok, %{count: n, subjects: ids} = done}, io, _opts) do
    io.out.("shredded #{n} subject key(s) again")
    Enum.each(ids, &io.out.("  " <> &1))
    if done.truncated?, do: io.out.("more subjects exist: run the report again")
    0
  end

  defp finish(task, {:error, {:count_mismatch, computed, digest, ids}}, io, opts), do: refuse(task, {computed, digest, ids}, :ok, io, opts)

  defp finish(_task, {:error, {:store_not_healthy, cause}}, io, _opts) do
    io.err.("refused: the key store is not usable (#{Kms.describe_store_status(cause)}); nothing was changed")
    1
  end

  defp finish(_task, {:error, {:store_unreadable, n}}, io, _opts) do
    io.err.("refused: the key store cannot say whether the key of #{n} subject(s) is there; nothing was changed")
    1
  end

  defp finish(_task, {:error, :another_run_in_progress}, io, _opts) do
    io.err.("refused: another kms command is running; nothing was changed")
    1
  end

  defp finish(_task, {:error, {:shred_failed, id, reason, done}}, io, _opts) do
    io.err.("stopped: the key of #{id} could not be shredded (#{inspect(reason)}); #{length(done)} shredded before it")
    1
  end

  defp finish(_task, {:error, reason}, io, _opts) do
    io.err.("failed: #{inspect(reason)}; nothing was changed")
    1
  end

  defp refuse(_task, {_n, _digest, _ids}, {:error, cause}, io, _opts) do
    io.err.("refused: the key store is not usable (#{Kms.describe_store_status(cause)}); nothing was changed")
    1
  end

  defp refuse(task, {n, digest, ids}, :ok, io, opts) do
    io.err.("refused: #{n} subjects #{task_noun(task)} computed now (set #{digest}); the count and the set must both match; nothing was changed")
    Enum.each(ids, &io.err.("  " <> &1))
    io.err.("to act on exactly this set: " <> command_line(task, n, digest, opts))
    1
  end

  # The exact command to run next, in the caller's form: `opts[:form]` is `:mix` (the default: `mix <app>.kms.<task> ...`) or
  # `:release` (`bin/<app> eval '<Release module>.kms_<task>(["--count", "N", "--set", "DIGEST"])'`, `opts[:release]` naming
  # the module).
  defp command_line(task, n, digest, opts) do
    app = Keyword.get(opts, :app, "<app>")

    case Keyword.get(opts, :form, :mix) do
      :release ->
        release = Keyword.get(opts, :release, "<App>.Release")
        ~s|bin/#{app} eval '#{release}.kms_#{task}(["--count", "#{n}", "--set", "#{digest}"])'|

      _mix ->
        "mix #{app}.kms.#{task} --count #{n} --set #{digest}"
    end
  end

  defp computed_for(:reshred, report), do: {length(report.reshred), report.reshred_digest, report.reshred}
  defp computed_for(_task, report), do: {length(report.lost), report.lost_digest, report.lost}

  defp task_noun(:reshred), do: "whose erased key is present again"
  defp task_noun(_), do: "whose key is lost"

  defp print_report(report, io, opts) do
    case report.store do
      :ok -> io.out.("key store: healthy")
      {:error, cause} -> io.out.("key store: NOT USABLE (#{Kms.describe_store_status(cause)}); nothing is listed as lost")
    end

    section(io, "subjects whose key is missing while their data is live", report.lost)
    if report.lost != [], do: io.out.("  set #{report.lost_digest}; to record them as lost: " <> command_line(:accept_lost_keys, length(report.lost), report.lost_digest, opts))
    section(io, "subjects whose key the store could not answer for (not counted as lost)", report.unknown)
    io.out.("subject keys recorded lost: #{report.recorded_lost}")
    section(io, "recorded lost, a key is present now (it may be the original or one made for new data; nothing acts on these)", report.recorded_lost_key_present)
    section(io, "erased subjects whose key is present again (kms.reshred)", report.reshred)
    if report.reshred != [], do: io.out.("  set #{report.reshred_digest}; to shred them again: " <> command_line(:reshred, length(report.reshred), report.reshred_digest, opts))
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

  # subjects with a completed `shredded` or `key_lost` erasure whose key is present again, and which hold no live row:
  # {ids, truncated?}
  defp scan_erased(repo, page, max) do
    query = fn after_id ->
      from(p in Report, where: p.outcome in ["shredded", "already_shredded", "key_lost"] and p.subject_id > ^after_id, distinct: true, order_by: p.subject_id, limit: ^page, select: p.subject_id)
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
