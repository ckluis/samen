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

    * `bind_plan/2` and `bind!/4` bind the database to the key store (`Samen.Kms.Binding`) when it is not bound, the store is
      healthy and the key of every live subject first written at or before an as-of bound is present: `mix <app>.kms.bind` prints
      the count and the bound, `--count N --as-of BOUND` binds. It never re-binds.

  The report carries the binding (`binding`) and, while the database is not bound, the proof that the store belongs to it
  (`store_proof`: the key of at least one live subject is present). A store bound to another database is NOT USABLE (nothing is
  listed as lost) and both writers refuse. While the database is not bound (no row, or no table yet) the writers work as they did
  before the binding, with that proof as an added rule: with no live subject's key present `accept_lost_keys!` returns
  `{:error, :store_holds_no_key}` unless `store_holds_no_key: true` (`--store-holds-no-key`: a total loss), and `reshred!` has no
  such form. A binding that cannot be read refuses with `{:error, {:store_not_bound, _}}`.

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
          binding: Samen.Kms.Binding.state() | :not_read,
          store_proof: :present | :none | :no_live | :not_needed,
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

    {store, binding} = store_and_binding(repo, opts)

    base = %{
      store: store,
      binding: binding,
      store_proof: :not_needed,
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
        proof = store_proof(repo, binding, page, Kms.adapter())

        %{base | store_proof: proof, lost: lost, lost_digest: digest(lost), unknown: unknown, recorded_lost_key_present: present, reshred: reshred, reshred_digest: digest(reshred), truncated?: trunc1 or trunc2 or trunc3}

      {:error, _cause} ->
        base
    end
  end

  # While the database is not bound (no row, or the table is not there yet) the commands cannot compare identities, so the
  # store must prove it belongs to this database another way: the key of at least one LIVE subject attests present. `:present`;
  # `:none` (live subjects exist and the store holds none of their keys: a foreign or fresh store, or a total loss);
  # `:no_live` (nothing is live, so nothing is lost either); `:not_needed` where the database is bound or the adapter has no
  # identity.
  defp store_proof(repo, binding, page, adapter) do
    if binding == :no_table or match?({:unbound, _}, binding), do: proof_scan(repo, page, adapter, "", false), else: :not_needed
  end

  defp proof_scan(repo, page, adapter, after_id, any_live?) do
    ids = repo.all(from(v in VaultRow, where: v.state == "active" and v.subject_id > ^after_id, distinct: true, order_by: v.subject_id, limit: ^page, select: v.subject_id))

    cond do
      Enum.any?(ids, &match?({:ok, %{state: :active}}, adapter.attest(&1))) -> :present
      length(ids) < page -> if(any_live? or ids != [], do: :none, else: :no_live)
      true -> proof_scan(repo, page, adapter, List.last(ids), true)
    end
  end

  # A store that belongs to another database is not usable, in every environment: nothing is listed as lost.
  defp store_and_binding(repo, opts) do
    case store_state(opts) do
      :ok ->
        case Samen.Kms.Binding.state(repo, Keyword.take(opts, [:adapter, :env_reader])) do
          {:mismatch, _ids} = mismatch -> {{:error, :store_mismatch}, mismatch}
          binding -> {:ok, binding}
        end

      error ->
        {error, :not_read}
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
           :ok <- bound(report, :accept, opts),
           [] <- report.unknown |> unreadable(),
           :ok <- consent(report.lost, count, set) do
        write_lost(repo, report, opts)
      end
    end)
  end

  # One run: the lock, then the report computed once, then the action, all in one transaction; any error rolls it back.
  defp run(repo, opts, fun, input \\ :report) do
    result =
      repo.transaction(fn ->
        with :ok <- lock(repo),
             {:ok, done} <- fun.(if(input == :report, do: report(repo, opts), else: nil)) do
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

  # The dry run of `kms.bind`: how many subjects are live and the as-of bound, the latest time any of them was first written
  # (the least `inserted_at` of its live rows). One aggregate statement, no key store call. `bind!/4` takes both back: it
  # checks exactly the subjects first written at or before the bound; a subject first written later got its key from the store
  # that is being bound (the app that wrote it ran against it).
  @doc false
  @spec bind_plan(Ecto.Repo.t(), keyword()) :: %{count: non_neg_integer(), as_of: DateTime.t() | nil}
  def bind_plan(repo, _opts \\ []) do
    first = from(v in VaultRow, where: v.state == "active", group_by: v.subject_id, select: %{first: min(v.inserted_at)})
    {count, as_of} = repo.one(from(f in Ecto.Query.subquery(first), select: {count(f.first), type(max(f.first), :utc_datetime_usec)}))
    %{count: count, as_of: as_of}
  end

  # Bind the database to the store when it is not bound, the store is healthy and there, and the key of every live subject
  # inside the snapshot (`count` subjects first written at or before `as_of`) attests present.
  #
  # `{:ok, %{bound: :now | :already, store: id, subjects: n}}`; errors, all with nothing changed:
  # `{:error, {:store_not_healthy, cause}}`, `{:error, :not_supported}`, `{:error, :no_table}`,
  # `{:error, {:mismatch, %{database: id, store: id}}}`, `{:error, {:subjects_missing, n}}` (n live subjects whose key is not
  # present or cannot be read), `{:error, {:count_mismatch, n}}`, `{:error, {:blind_index_key_missing, "sys:bidx" | :unknown}}`
  # (no live subject, and the database holds blind-index values or cannot say), `{:error, :snapshot_changed}` and
  # `{:error, :another_run_in_progress}`.
  #
  # What is atomic: the keys are attested page by page BEFORE any transaction or lock, so a long scan holds neither. Then one
  # transaction takes the advisory lock, re-counts the subjects inside the bound with one aggregate statement (it must equal
  # the count that was scanned), and writes the binding row and the audit event together. No key store call is made under the
  # lock. What it does not cover: a key destroyed between its attest and the lock.
  @doc false
  @spec bind!(Ecto.Repo.t(), integer(), DateTime.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def bind!(repo, count, as_of, opts \\ []) do
    with :ok <- healthy(%{store: store_state(opts)}),
         {:ok, kind, store_id} <- bindable(repo, opts) do
      bind_checked(repo, kind, store_id, count, as_of, opts)
    end
  end

  defp bindable(repo, opts) do
    case Samen.Kms.Binding.state(repo, Keyword.take(opts, [:adapter, :env_reader])) do
      {:bound, id} -> {:ok, :already, id}
      {:unbound, _why} -> {:ok, :unbound, nil}
      {:mismatch, ids} -> {:error, {:mismatch, ids}}
      :unsupported -> {:error, :not_supported}
      :no_table -> {:error, :no_table}
      {:unknown, cause} when is_atom(cause) -> {:error, {:store_not_healthy, cause}}
      {:unknown, _cause} -> {:error, {:store_not_healthy, :unavailable}}
    end
  end

  defp bind_checked(_repo, :already, id, _count, _as_of, _opts), do: {:ok, %{bound: :already, store: id, subjects: 0}}

  defp bind_checked(repo, :unbound, _id, count, as_of, opts) do
    adapter = Keyword.get(opts, :adapter, Kms.adapter())
    {total, missing} = scan_within(repo, as_of, adapter, Keyword.get(opts, :page_size, @page_size))

    cond do
      missing > 0 ->
        {:error, {:subjects_missing, missing}}

      count != total ->
        {:error, {:count_mismatch, total}}

      true ->
        with :ok <- depends_on(total, adapter, opts) do
          Keyword.get(opts, :after_scan, fn -> :ok end).()
          locked_write(repo, as_of, total, opts)
        end
    end
  end

  # No live subject: the store must still hold what the database already depends on. When a registered blind-index column
  # holds a value, `sys:bidx` must attest present; when the database cannot say, the bind refuses naming that.
  defp depends_on(0, adapter, opts) do
    blind_index = Keyword.get(opts, :blind_index, Samen.Auth.BlindIndex)

    case blind_index.indexed_values(Keyword.take(opts, [:env_reader, :resources, :domains, :otp_app])) do
      :none -> :ok
      :values -> if match?({:ok, %{state: :active}}, adapter.attest("sys:bidx")), do: :ok, else: {:error, {:blind_index_key_missing, "sys:bidx"}}
      _unknown -> {:error, {:blind_index_key_missing, :unknown}}
    end
  end

  defp depends_on(_total, _adapter, _opts), do: :ok

  defp locked_write(repo, as_of, total, opts) do
    run(
      repo,
      opts,
      fn _none ->
        Keyword.get(opts, :in_lock, fn -> :ok end).()
        if within_count(repo, as_of) == total, do: write_binding(repo, total, opts), else: {:error, :snapshot_changed}
      end,
      :none
    )
  end

  defp write_binding(repo, total, opts) do
    case Samen.Kms.Binding.bind(repo, Keyword.take(opts, [:adapter, :env_reader, :before_write])) do
      :ok ->
        {:ok, store_id} = Kms.store_id(Keyword.get(opts, :adapter, Kms.adapter()), Keyword.take(opts, [:env_reader]))

        case Grants.write_audit(repo, %{event: "key_store_bound", subject_id: @audit_subject, actor_id: "server_command", detail: "store=#{Samen.Kms.Binding.short(store_id)} subjects=#{total} #{@by}"}, strict: true) do
          {:ok, _} -> {:ok, %{bound: :now, store: store_id, subjects: total}}
          {:error, reason} -> {:error, {:audit_failed, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The subjects with a live row, first written (the least `inserted_at` of their live rows) at or before the bound.
  defp within_count(_repo, nil), do: 0

  defp within_count(repo, as_of) do
    within = from(v in VaultRow, where: v.state == "active", group_by: v.subject_id, having: min(v.inserted_at) <= type(^as_of, :utc_datetime_usec), select: %{id: v.subject_id})
    repo.one(from(f in Ecto.Query.subquery(within), select: count(f.id)))
  end

  # `{subjects inside the bound, how many of them have no present key (absent, shredded or unreadable)}`, in keyset pages.
  defp scan_within(_repo, nil, _adapter, _page), do: {0, 0}
  defp scan_within(repo, as_of, adapter, page), do: scan_within(repo, as_of, adapter, page, "", {0, 0})

  defp scan_within(repo, as_of, adapter, page, after_id, {total, missing}) do
    query =
      from(v in VaultRow,
        where: v.state == "active" and v.subject_id > ^after_id,
        group_by: v.subject_id,
        having: min(v.inserted_at) <= type(^as_of, :utc_datetime_usec),
        order_by: v.subject_id,
        limit: ^page,
        select: v.subject_id
      )

    ids = repo.all(query)

    acc =
      Enum.reduce(ids, {total, missing}, fn id, {t, m} ->
        case adapter.attest(id) do
          {:ok, %{state: :active}} -> {t + 1, m}
          _ -> {t + 1, m + 1}
        end
      end)

    if length(ids) < page, do: acc, else: scan_within(repo, as_of, adapter, page, List.last(ids), acc)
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
           :ok <- bound(report, :reshred, opts),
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

  # The writers act on a store this database is bound to, or on an adapter that has no identity to bind to. While the
  # database is not bound (no row, or no table yet) they act as they did before the binding, with one added rule: the store
  # must hold the key of at least one live subject (`store_proof/4`). With none, `accept_lost_keys` names the extra consent
  # that allows a total loss (`store_holds_no_key: true`, the flag `--store-holds-no-key`); `reshred` has no such form (a
  # store that holds nothing has nothing to tombstone). A mismatch never gets here: the store is not usable.
  defp bound(%{binding: :unsupported}, _kind, _opts), do: :ok
  defp bound(%{binding: {:bound, _id}}, _kind, _opts), do: :ok

  defp bound(%{binding: binding, store_proof: proof}, kind, opts) when binding == :no_table or (is_tuple(binding) and elem(binding, 0) == :unbound),
    do: prove(proof, kind, opts)

  defp bound(%{binding: other}, _kind, _opts), do: {:error, {:store_not_bound, other}}

  defp prove(:present, _kind, _opts), do: :ok
  defp prove(:no_live, :accept, _opts), do: :ok
  defp prove(:none, :accept, opts), do: if(opts[:store_holds_no_key] == true, do: :ok, else: {:error, :store_holds_no_key})
  defp prove(_proof, _kind, _opts), do: {:error, :store_holds_no_key}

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
  @spec command(:report | :accept_lost_keys | :reshred | :bind, [String.t()], io(), keyword()) :: 0 | 1
  def command(task, argv, io, opts \\ []) do
    repo = Keyword.get(opts, :repo) || Application.fetch_env!(:samen_core, :vault_repo)
    opts = Keyword.put(opts, :repo, repo)
    do_command(task, OptionParser.parse(argv, strict: [count: :integer, set: :string, as_of: :string, store_holds_no_key: :boolean]), repo, io, opts)
  end

  defp do_command(:report, {[], [], []}, repo, io, opts) do
    print_report(report(repo, opts), io, opts)
    0
  end

  defp do_command(:report, _parsed, _repo, io, _opts) do
    io.err.("usage: kms.report")
    1
  end

  defp do_command(:bind, {parsed, [], []}, repo, io, opts) when is_list(parsed) do
    with false <- Keyword.has_key?(parsed, :set) or Keyword.has_key?(parsed, :store_holds_no_key),
         {:ok, count} <- Keyword.fetch(parsed, :count),
         {:ok, as_of} <- parse_as_of(Keyword.get(parsed, :as_of), count) do
      finish_bind(bind!(repo, count, as_of, opts), io, opts)
    else
      _ -> usage_bind(repo, io, opts)
    end
  end

  defp do_command(:bind, _parsed, repo, io, opts), do: usage_bind(repo, io, opts)

  defp do_command(task, {parsed, [], []}, repo, io, opts) when is_list(parsed) do
    opts = if parsed[:store_holds_no_key] == true, do: Keyword.put(opts, :store_holds_no_key, true), else: opts

    case {Keyword.fetch(parsed, :count), Keyword.fetch(parsed, :set), Keyword.has_key?(parsed, :as_of)} do
      {{:ok, count}, {:ok, set}, false} ->
        result = if task == :accept_lost_keys, do: accept_lost_keys!(repo, count, set, opts), else: reshred!(repo, count, set, opts)
        finish(task, result, io, opts)

      _ ->
        usage(task, repo, io, opts)
    end
  end

  defp do_command(task, _parsed, repo, io, opts), do: usage(task, repo, io, opts)

  # `--as-of` is the bound the dry run printed (ISO 8601); a database with no live subject has none, and `--count 0` stands alone.
  defp parse_as_of(nil, 0), do: {:ok, nil}
  defp parse_as_of(nil, _count), do: :error

  defp parse_as_of(text, _count) do
    case DateTime.from_iso8601(text) do
      {:ok, as_of, _offset} -> {:ok, as_of}
      _ -> :error
    end
  end

  # Without the count and the bound: say what would be bound and the exact line to run; nothing is changed.
  defp usage_bind(repo, io, opts) do
    plan = bind_plan(repo, opts)
    result = bind!(repo, -1, plan.as_of, opts)
    unless match?({:ok, %{bound: :already}}, result), do: io.err.("usage: kms.bind --count N --as-of BOUND")

    case result do
      {:error, {:count_mismatch, total}} ->
        io.err.("refused: #{total} live subject(s) first written up to #{iso(plan.as_of)}, every key present; the count and the bound must match what is printed here; nothing was changed")
        io.err.("to bind this database to its key store: " <> bind_line(total, plan.as_of, opts))
        1

      other ->
        finish_bind(other, io, opts)
    end
  end

  defp iso(nil), do: "(no live subject)"
  defp iso(as_of), do: DateTime.to_iso8601(as_of)

  defp bind_line(total, as_of, opts), do: command_line(:bind, total, nil, opts, if(as_of, do: ["--as-of #{DateTime.to_iso8601(as_of)}"], else: []))

  defp finish_bind({:ok, %{bound: :already, store: id}}, io, _opts) do
    io.out.("already bound to this key store (#{Samen.Kms.Binding.short(id)}); nothing was changed")
    0
  end

  defp finish_bind({:ok, %{bound: :now, store: id, subjects: n}}, io, _opts) do
    io.out.("bound this database to the key store #{Samen.Kms.Binding.short(id)}; the key of each of #{n} live subject(s) is present")
    0
  end

  defp finish_bind({:error, {:count_mismatch, total}}, io, opts) do
    io.err.("refused: #{total} live subject(s) counted now inside the bound; the count must match; nothing was changed")
    io.err.("to bind this database to its key store: " <> bind_line(total, bind_plan(opts[:repo], opts).as_of, opts))
    1
  end

  defp finish_bind({:error, {:subjects_missing, n}}, io, opts) do
    io.err.("refused: the key of #{n} live subject(s) is not present in this key store (or it cannot be read); nothing was changed")
    io.err.("if those keys are lost for good, record the loss first, then bind: " <> command_line(:report, nil, nil, opts) <> ", then " <> command_line(:accept_lost_keys, "<n>", "<digest>", opts) <> " (the line the report prints), then " <> command_line(:bind, nil, nil, opts))
    1
  end

  defp finish_bind({:error, :snapshot_changed}, io, _opts) do
    io.err.("refused: the live subjects changed while the keys were being checked; nothing was changed; run it again")
    1
  end

  defp finish_bind({:error, {:blind_index_key_missing, what}}, io, _opts) do
    io.err.("refused: no subject is live and this database depends on the blind-index key #{inspect(what)}, which this key store does not hold (or the database cannot say); nothing was changed")
    1
  end

  defp finish_bind({:error, {:mismatch, %{database: db, store: store}}}, io, _opts) do
    io.err.("refused: this database is bound to the key store #{Samen.Kms.Binding.short(db)}; this key directory is the key store #{Samen.Kms.Binding.short(store)}; " <> Samen.Kms.Binding.remedy())
    1
  end

  defp finish_bind({:error, :not_supported}, io, _opts) do
    io.err.("refused: this key store adapter has no identity to bind to (not supported); nothing was changed")
    1
  end

  defp finish_bind({:error, :no_table}, io, _opts) do
    io.err.("refused: " <> Samen.Kms.Binding.describe(:no_table))
    1
  end

  defp finish_bind({:error, error}, io, opts), do: finish(:bind, {:error, error}, io, opts)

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

  defp finish(_task, {:error, {:store_not_bound, why}}, io, opts) do
    io.err.("refused: this database is not bound to its key store (#{inspect(why)}); nothing was changed")
    io.err.("bind it first: " <> command_line(:bind, nil, nil, opts))
    1
  end

  defp finish(task, {:error, :store_holds_no_key}, io, opts) do
    io.err.("refused: this key store holds no key of this database (the key directory is another database's, or every key is lost for good); nothing was changed")

    if task == :accept_lost_keys do
      {n, digest, _ids} = computed_for(task, report(opts[:repo], opts))
      io.err.("if every key of this database is lost for good, record the total loss with: " <> command_line(task, n, digest, opts, ["--store-holds-no-key"]))
    end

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
  # the module). `extra` is further flags, each one word or `--flag value` (the as-of bound of `kms.bind`, the extra consent
  # `--store-holds-no-key`); they print in both forms.
  defp command_line(task, n, digest, opts, extra \\ []) do
    app = Keyword.get(opts, :app, "<app>")
    args = (for {flag, value} <- [count: n, set: digest], value != nil, do: "--#{flag} #{value}") ++ extra

    case Keyword.get(opts, :form, :mix) do
      :release ->
        release = Keyword.get(opts, :release, Macro.camelize(app) <> ".Release")
        list = args |> Enum.flat_map(&String.split/1) |> Enum.map_join(", ", &inspect/1)
        "bin/#{app} eval '#{release}.kms_#{task}([#{list}])'"

      _mix ->
        Enum.join(["mix #{app}.kms.#{task}" | args], " ")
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

    if report.binding != :not_read, do: io.out.("key store binding: " <> Samen.Kms.Binding.describe(report.binding))

    if report.store_proof == :none do
      io.out.("this key store holds no key of this database: either the key directory is another database's (check SAMEN_KMS_KEY_DIR first) or every key is lost for good")

      if report.lost != [],
        do: io.out.("  if every key is lost for good, record the total loss with: " <> command_line(:accept_lost_keys, length(report.lost), report.lost_digest, opts, ["--store-holds-no-key"]))
    end

    if match?({:unbound, _}, report.binding), do: io.out.("  to bind it: " <> command_line(:bind, "N", nil, opts, ["--as-of BOUND"]) <> " (N and BOUND are what `kms.bind` without arguments prints)")

    section(io, "subjects whose key is missing while their data is live", report.lost)
    if report.lost != [] and report.store_proof != :none,
      do: io.out.("  set #{report.lost_digest}; to record them as lost: " <> command_line(:accept_lost_keys, length(report.lost), report.lost_digest, opts))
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
