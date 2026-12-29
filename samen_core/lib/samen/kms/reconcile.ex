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
    * `mix <app>.kms.after_restore` and `mix <app>.kms.erasure_list` (`Samen.Kms.AfterRestore`) apply again the erasures a
      restored database lacks; `command/4` hands them over. `unrecorded` in the report counts the subjects the key store says are
      erased while this database holds no completed erasure of them.

    * `bind_plan/2` and `bind!/4` bind the database to the key store (`Samen.Kms.Binding`) when it is not bound, the store is
      healthy, the key of every live subject is present and the store proves it holds this database's keys: `mix <app>.kms.bind`
      attests every key and prints the count, `--count N` binds. It never re-binds.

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
  alias Samen.Kms.AfterRestore
  alias Samen.Kms
  alias Samen.Kms.StoreWords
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
          store_proof: :present | :foreign | :none | :unknown | :no_live | :not_needed,
          proof_counts: %{present: non_neg_integer(), checked: non_neg_integer(), truncated?: boolean()} | nil,
          lost: [String.t()],
          lost_digest: String.t(),
          unknown: [String.t()],
          recorded_lost: non_neg_integer(),
          recorded_lost_key_present: [String.t()],
          reshred: [String.t()],
          reshred_digest: String.t(),
          unrecorded: non_neg_integer() | :unknown,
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
      proof_counts: nil,
      lost: [],
      lost_digest: digest([]),
      unknown: [],
      recorded_lost: Vault.recorded_lost_count(repo),
      recorded_lost_key_present: [],
      reshred: [],
      reshred_digest: digest([]),
      unrecorded: :unknown,
      truncated?: false
    }

    case base.store do
      :ok ->
        {lost, unknown, trunc1} = scan_live(repo, page, max)
        {present, trunc2} = scan_recorded_lost(repo, page, max)
        {reshred, trunc3} = scan_erased(repo, page, max)
        {proof, counts} = store_proof(repo, binding, page, max, Kms.adapter())

        %{base | store_proof: proof, proof_counts: counts, lost: lost, lost_digest: digest(lost), unknown: unknown, recorded_lost_key_present: present, reshred: reshred, reshred_digest: digest(reshred), unrecorded: AfterRestore.unrecorded_count(repo), truncated?: trunc1 or trunc2 or trunc3}

      {:error, _cause} ->
        base
    end
  end

  # `:ok` when a writer may act on this store for this database: the rule `reshred!/4` applies (healthy, there, bound, or
  # with the proof while the database is not bound). `Samen.Kms.AfterRestore` asks it before it computes anything.
  @doc false
  @spec usable(Ecto.Repo.t(), keyword()) :: :ok | {:error, term()}
  def usable(repo, opts) do
    {store, binding} = store_and_binding(repo, opts)
    standing = %{store: store, binding: binding, store_proof: :not_needed}

    with :ok <- healthy(standing) do
      {proof, _counts} = store_proof(repo, binding, Keyword.get(opts, :page_size, @page_size), Keyword.get(opts, :max, @max), Kms.adapter())
      bound(%{standing | store_proof: proof}, :reshred, opts)
    end
  end

  # While the database is not bound (no row, or the table is not there yet) the commands cannot compare identities, so the
  # store must prove it belongs to this database another way: the key of a LIVE subject is present AND decrypts one of that
  # subject's vault values (the vault's own decrypt path; nothing of the value is kept or shown). At most `max` live subjects
  # are looked at, as in the live scan. `:present` (the proof holds); `:foreign` (a key is present and does not decrypt this
  # database's value: another database's store); `:none` (live subjects exist and the store holds none of their keys: a fresh
  # store, or a total loss); `:no_live` (nothing is live, so nothing is lost either); `:unknown` (the proof could not be made:
  # more live subjects than `max` and no key among them, or no value to decrypt); `:not_needed` where the database is bound or
  # the adapter has no identity. The counts are `%{present: keys present, checked: live subjects looked at, truncated?: ...}`.
  defp store_proof(repo, binding, page, max, adapter) do
    if binding == :no_table or match?({:unbound, _}, binding) do
      {checked, present, first, truncated?} = proof_scan(repo, page, max, adapter, "", {0, 0, nil})
      {proof_of(repo, checked, present, first, truncated?), %{present: present, checked: checked, truncated?: truncated?}}
    else
      {:not_needed, nil}
    end
  end

  defp proof_of(_repo, 0, _present, _first, _truncated?), do: :no_live
  defp proof_of(_repo, _checked, 0, _first, true), do: :unknown
  defp proof_of(_repo, _checked, 0, _first, false), do: :none
  defp proof_of(repo, _checked, _present, first, _truncated?), do: if(decrypts?(repo, first), do: :present, else: :foreign)

  # `{live subjects looked at, how many keys are present, the first subject whose key is present, truncated?}`
  defp proof_scan(repo, page, max, adapter, after_id, {checked, present, first}) do
    ids = repo.all(from(v in VaultRow, where: v.state == "active" and v.subject_id > ^after_id, distinct: true, order_by: v.subject_id, limit: ^page, select: v.subject_id))
    ids = Enum.take(ids, max - checked)

    acc =
      Enum.reduce(ids, {checked, present, first}, fn id, {c, p, f} ->
        if match?({:ok, %{state: :active}}, adapter.attest(id)), do: {c + 1, p + 1, f || id}, else: {c + 1, p, f}
      end)

    {c, p, f} = acc

    cond do
      c >= max and length(ids) > 0 and more_after?(repo, List.last(ids)) -> {c, p, f, true}
      length(ids) < page -> {c, p, f, false}
      true -> proof_scan(repo, page, max, adapter, List.last(ids), acc)
    end
  end

  defp more_after?(repo, id), do: repo.exists?(from(v in VaultRow, where: v.state == "active" and v.subject_id > ^id, select: 1))

  # One live value of the subject decrypted through the vault; only whether it did is kept.
  defp decrypts?(repo, subject_id) do
    token = repo.one(from(v in VaultRow, where: v.subject_id == ^subject_id and v.state == "active", order_by: v.token, limit: 1, select: v.token))
    token != nil and match?({:ok, _plaintext}, Vault.reveal(%Samen.Masked{token: token, label: nil}, repo, subject_id: subject_id))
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

  @doc false
  def lock_key, do: @lock_key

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

  # The dry run of `kms.bind`: the key of EVERY live subject is attested. `%{count: live subjects, missing: those whose key is not
  # present (absent, destroyed or unreadable), set: the digest of the ordered ids}`. `bind!/3` takes the count back.
  @doc false
  @spec bind_plan(Ecto.Repo.t(), keyword()) :: %{count: non_neg_integer(), missing: non_neg_integer(), set: String.t()}
  def bind_plan(repo, opts \\ []) do
    scan = scan_all(repo, Keyword.get(opts, :adapter, Kms.adapter()), Keyword.get(opts, :page_size, @page_size))
    %{count: scan.total, missing: scan.missing, set: scan.set}
  end

  # Bind the database to the store when it is not bound, the store is healthy and there, the key of EVERY live subject attests
  # present, and the store proves it holds this database's keys (one live value decrypts).
  #
  # `{:ok, %{bound: :now | :already, store: id, subjects: n}}`; errors, all with nothing changed:
  # `{:error, {:store_not_healthy, cause}}`, `{:error, :not_supported}`, `{:error, :no_table}`,
  # `{:error, {:mismatch, %{database: id, store: id}}}`, `{:error, {:subjects_missing, n}}` (n live subjects whose key is not
  # present or cannot be read), `{:error, {:count_mismatch, n}}` (`count` is not the number of live subjects, so `--count 0` is
  # refused while any subject is live), `{:error, :store_not_this_database}`, `{:error, :store_proof_unknown}`,
  # `{:error, {:blind_index_key_missing, "sys:bidx" | :unknown}}` (no live subject, and the database holds blind-index values or
  # cannot say), `{:error, :snapshot_changed}` (the live subjects are not the ones that were attested) and
  # `{:error, :another_run_in_progress}`.
  #
  # What is atomic: the keys are attested page by page BEFORE any transaction or lock, so a long scan holds neither. Then one
  # transaction takes the advisory lock, reads the ids of the live subjects again (no key store call) and requires that their
  # digest and number equal the attested ones, and writes the binding row and the audit event together. What it does not cover:
  # a key destroyed between its attest and the lock.
  @doc false
  @spec bind!(Ecto.Repo.t(), integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def bind!(repo, count, opts \\ []) do
    with :ok <- healthy(%{store: store_state(opts)}),
         {:ok, kind, store_id} <- bindable(repo, opts) do
      bind_checked(repo, kind, store_id, count, opts)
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

  defp bind_checked(_repo, :already, id, _count, _opts), do: {:ok, %{bound: :already, store: id, subjects: 0}}

  defp bind_checked(repo, :unbound, _id, count, opts) do
    adapter = Keyword.get(opts, :adapter, Kms.adapter())
    scan = scan_all(repo, adapter, Keyword.get(opts, :page_size, @page_size))

    cond do
      scan.missing > 0 ->
        {:error, {:subjects_missing, scan.missing}}

      count != scan.total ->
        {:error, {:count_mismatch, scan.total}}

      true ->
        with :ok <- owned(repo, scan),
             :ok <- depends_on_when_empty(scan.total, adapter, opts) do
          Keyword.get(opts, :after_scan, fn -> :ok end).()
          locked_write(repo, scan, opts)
        end
    end
  end

  # The store proves it holds this database's keys: the first live subject's key decrypts one of its values. No live subject:
  # nothing to prove here (the blind-index rule below decides).
  defp owned(_repo, %{total: 0}), do: :ok

  defp owned(repo, %{first_present: first}) do
    if decrypts?(repo, first), do: :ok, else: {:error, :store_not_this_database}
  end

  # No live subject: the store must still hold what the database already depends on (`Samen.Kms.Binding.depends_on/2`); here a
  # database that cannot say refuses.
  defp depends_on_when_empty(0, adapter, opts), do: Samen.Kms.Binding.depends_on(adapter, Keyword.put(opts, :strict_unknown, true))
  defp depends_on_when_empty(_total, _adapter, _opts), do: :ok

  defp locked_write(repo, scan, opts) do
    run(
      repo,
      opts,
      fn _none ->
        Keyword.get(opts, :in_lock, fn -> :ok end).()
        live = fold_live(repo, Keyword.get(opts, :page_size, @page_size), new_acc(), fn _id, acc -> acc end)

        if live.total == scan.total and live.set == scan.set, do: write_binding(repo, scan.total, opts), else: {:error, :snapshot_changed}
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

  # Every live subject, in keyset pages: how many, the digest of their ids in that order, how many have no present key
  # (absent, shredded or unreadable) and the first whose key is present.
  defp scan_all(repo, adapter, page) do
    fold_live(repo, page, new_acc(), fn id, acc ->
      case adapter.attest(id) do
        {:ok, %{state: :active}} -> %{acc | first_present: acc.first_present || id}
        _ -> %{acc | missing: acc.missing + 1}
      end
    end)
  end

  defp new_acc, do: %{total: 0, missing: 0, first_present: nil, hash: :crypto.hash_init(:sha256), set: nil}

  defp fold_live(repo, page, acc, fun) do
    acc = fold_live(repo, page, "", acc, fun)
    set = acc.hash |> :crypto.hash_final() |> Base.encode16(case: :lower) |> binary_part(0, 12)
    %{acc | set: set}
  end

  defp fold_live(repo, page, after_id, acc, fun) do
    ids = repo.all(from(v in VaultRow, where: v.state == "active" and v.subject_id > ^after_id, distinct: true, order_by: v.subject_id, limit: ^page, select: v.subject_id))

    acc =
      Enum.reduce(ids, acc, fn id, a ->
        a = %{a | total: a.total + 1, hash: :crypto.hash_update(a.hash, id <> "\n")}
        fun.(id, a)
      end)

    if length(ids) < page, do: acc, else: fold_live(repo, page, List.last(ids), acc, fun)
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

    # an audit that cannot be written is loud: in a store outside the database the keys are destroyed all the same, in one
    # that is part of it the transaction takes the shreds back
    if done != [] do
      case audit(repo, "keys_reshredded", done) do
        {:ok, _} -> :ok
        {:error, reason} -> raise "the keys of #{length(done)} subject(s) #{unaudited()}: #{inspect(reason)}"
      end
    end

    case failure do
      nil -> {:ok, %{count: length(done), subjects: done, truncated?: report.truncated?}}
      # keys are destroyed and cannot be un-destroyed: the audit event of the ones that were commits with the run
      {id, reason} when done != [] -> {:commit_then_error, {:shred_failed, id, reason, done}}
      {id, reason} -> {:error, {:shred_failed, id, reason, done}}
    end
  end

  defp unaudited do
    if StoreWords.of().shred_rolls_back?,
      do: "were not shredded, because the audit event could not be written; nothing was changed",
      else: "were shredded but the audit event could not be written"
  end

  # The writers act on a store this database is bound to, or on an adapter that has no identity to bind to. While the
  # database is not bound (no row, or no table yet) they act as they did before the binding, with one added rule: the store
  # must prove it holds this database's keys (`store_proof/5`). With none, `accept_lost_keys` names the extra consent
  # that allows a total loss (`store_holds_no_key: true`, the flag `--store-holds-no-key`); `reshred` has no such form (a
  # store that holds nothing has nothing to tombstone). A mismatch never gets here: the store is not usable.
  defp bound(%{binding: :unsupported}, _kind, _opts), do: :ok
  defp bound(%{binding: {:bound, _id}}, _kind, _opts), do: :ok

  defp bound(%{binding: binding, store_proof: proof}, kind, opts) when binding == :no_table or (is_tuple(binding) and elem(binding, 0) == :unbound),
    do: prove(proof, kind, opts)

  defp bound(%{binding: other}, _kind, _opts), do: {:error, {:store_not_bound, other}}

  defp prove(:present, _kind, _opts), do: :ok
  defp prove(:no_live, :accept, _opts), do: :ok
  defp prove(:no_live, :reshred, _opts), do: {:error, :nothing_live_to_prove}
  defp prove(:foreign, _kind, _opts), do: {:error, :store_not_this_database}
  defp prove(:unknown, _kind, _opts), do: {:error, :store_proof_unknown}
  defp prove(:none, :accept, opts), do: if(opts[:store_holds_no_key] == true, do: :ok, else: {:error, :store_holds_no_key})
  defp prove(_proof, _kind, _opts), do: {:error, :store_holds_no_key}

  defp healthy(%{store: :ok}), do: :ok
  defp healthy(%{store: {:error, cause}}), do: {:error, {:store_not_healthy, cause}}

  defp unreadable([]), do: []
  defp unreadable(unknown), do: {:error, {:store_unreadable, length(unknown)}}

  @doc false
  @spec consent([String.t()], integer(), String.t()) :: :ok | {:error, {:count_mismatch, non_neg_integer(), String.t(), [String.t()]}}
  def consent(ids, count, set) when is_integer(count) and count == length(ids) do
    if set == digest(ids), do: :ok, else: {:error, {:count_mismatch, length(ids), digest(ids), ids}}
  end

  def consent(ids, _count, _set), do: {:error, {:count_mismatch, length(ids), digest(ids), ids}}

  # One lifecycle event per run: the number and the subjects' ids (never a field value).
  @doc false
  @spec audit(Ecto.Repo.t(), String.t(), [String.t()], String.t()) :: {:ok, term()} | {:error, term()}
  def audit(repo, event, ids, extra \\ "") do
    Grants.write_audit(
      repo,
      %{event: event, subject_id: @audit_subject, actor_id: "server_command", detail: "count=#{length(ids)} subjects=#{Enum.join(ids, ",")}#{extra} #{@by}"},
      strict: true
    )
  end

  # ---- the commands: what the generated mix tasks call ------------------------------------------------------------

  @doc "Standard output and error, as the `io` of `command/4`."
  @spec stdio() :: io()
  def stdio, do: %{out: &IO.puts/1, err: &IO.puts(:stderr, &1)}

  @type io :: %{required(:out) => (String.t() -> any()), required(:err) => (String.t() -> any()), optional(atom()) => any()}

  @doc """
  What the key-store commands of an app do: `mix <app>.kms.report`, `kms.accept_lost_keys`, `kms.reshred` and the others, and the
  functions of its release module. `task` names the command, `argv` is its arguments (`--count N --set DIGEST`), `io` the `:out`
  and `:err` line writers (`stdio/0`).

  `opts[:app]` names the app in the commands the report prints; `opts[:form]` (`:mix`, the default, or `:release`) and
  `opts[:release]` (the release module's name) choose the form of those commands. The repo is the one `Samen.Vault` reads (`:vault_repo`).

  Returns the exit code: 0, or 1 when nothing was done because the count or the digest was missing or was not the
  computed one (the refusal prints the computed number, digest, ids and the exact command to run).
  """
  @spec command(:report | :accept_lost_keys | :reshred | :bind | :after_restore | :erasure_list | :rotation | :import | :export, [String.t()], io(), keyword()) :: 0 | 1
  def command(task, argv, io, opts \\ [])

  def command(task, argv, io, opts) when task in [:after_restore, :erasure_list] do
    repo = Keyword.get(opts, :repo) || Application.fetch_env!(:samen_core, :vault_repo)
    AfterRestore.command(task, argv, io, Keyword.put(opts, :repo, repo))
  end

  def command(task, argv, io, opts) when task in [:import, :export] do
    repo = Keyword.get(opts, :repo) || Application.fetch_env!(:samen_core, :vault_repo)
    Samen.Kms.Move.Command.run(task, argv, io, Keyword.put(opts, :repo, repo))
  end

  def command(:rotation, argv, io, opts) do
    repo = Keyword.get(opts, :repo) || Application.fetch_env!(:samen_core, :vault_repo)
    Samen.Kms.Rotation.Command.run(argv, io, Keyword.put(opts, :repo, repo))
  end

  def command(task, argv, io, opts) do
    repo = Keyword.get(opts, :repo) || Application.fetch_env!(:samen_core, :vault_repo)
    opts = Keyword.put(opts, :repo, repo)
    do_command(task, OptionParser.parse(argv, strict: [count: :integer, set: :string, store_holds_no_key: :boolean]), repo, io, opts)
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
         {:ok, count} <- Keyword.fetch(parsed, :count) do
      finish_bind(bind!(repo, count, opts), io, opts)
    else
      _ -> usage_bind(repo, io, opts)
    end
  end

  defp do_command(:bind, _parsed, repo, io, opts), do: usage_bind(repo, io, opts)

  defp do_command(task, {parsed, [], []}, repo, io, opts) when is_list(parsed) do
    opts = if parsed[:store_holds_no_key] == true, do: Keyword.put(opts, :store_holds_no_key, true), else: opts

    case {Keyword.fetch(parsed, :count), Keyword.fetch(parsed, :set), false} do
      {{:ok, count}, {:ok, set}, false} ->
        result = if task == :accept_lost_keys, do: accept_lost_keys!(repo, count, set, opts), else: reshred!(repo, count, set, opts)
        finish(task, result, io, opts)

      _ ->
        usage(task, repo, io, opts)
    end
  end

  defp do_command(task, _parsed, repo, io, opts), do: usage(task, repo, io, opts)

  # Without the count: the dry run. It attests every live subject's key; when all are present it prints the line to run, and it
  # exits 1 either way (nothing is bound); with a key missing it says how many and names the order.
  defp usage_bind(repo, io, opts) do
    result = bind!(repo, -1, opts)
    unless match?({:ok, %{bound: :already}}, result), do: io.err.("usage: kms.bind --count N")

    case result do
      {:error, {:count_mismatch, total}} ->
        io.err.("#{total} live subject(s), the key of every one present: nothing was changed")
        io.err.("to bind this database to its key store: " <> command_line(:bind, total, nil, opts))
        1

      other ->
        finish_bind(other, io, opts)
    end
  end

  defp finish_bind({:ok, %{bound: :already, store: id}}, io, _opts) do
    io.out.("already bound to this key store (#{Samen.Kms.Binding.short(id)}); nothing was changed")
    0
  end

  defp finish_bind({:ok, %{bound: :now, store: id, subjects: n}}, io, _opts) do
    io.out.("bound this database to the key store #{Samen.Kms.Binding.short(id)}; the key of each of #{n} live subject(s) is present")
    0
  end

  defp finish_bind({:error, {:count_mismatch, total}}, io, opts) do
    io.err.("refused: #{total} live subject(s) counted now; the count must match; nothing was changed")
    io.err.("to bind this database to its key store: " <> command_line(:bind, total, nil, opts))
    1
  end

  defp finish_bind({:error, {:subjects_missing, n}}, io, opts) do
    io.err.("refused: the key of #{n} live subject(s) is not present in this key store (or it cannot be read); nothing was changed")
    io.err.("if those keys are lost for good, record the loss first, then bind: " <> command_line(:report, nil, nil, opts) <> ", then " <> command_line(:accept_lost_keys, "<n>", "<digest>", opts) <> " (the line the report prints), then " <> command_line(:bind, nil, nil, opts))
    1
  end

  defp finish_bind({:error, :snapshot_changed}, io, _opts) do
    io.err.("refused: a subject was written or erased while the keys were being checked; nothing was changed; run it again")
    1
  end

  defp finish_bind({:error, {:blind_index_key_missing, what}}, io, _opts) do
    io.err.("refused: no subject is live and this database depends on the blind-index key #{inspect(what)}, which this key store does not hold (or the database cannot say); nothing was changed")
    1
  end

  defp finish_bind({:error, {:mismatch, %{database: db, store: store}}}, io, _opts) do
    io.err.("refused: this database is bound to the key store #{Samen.Kms.Binding.short(db)}; this #{StoreWords.of().noun} is the key store #{Samen.Kms.Binding.short(store)}; " <> Samen.Kms.Binding.remedy())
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

  # what a command says for its result, and the exit code. `Samen.Kms.AfterRestore` answers the refusals it shares with these
  # commands through it.
  @doc false
  @spec finish(atom(), {:ok, map()} | {:error, term()}, io(), keyword()) :: 0 | 1
  def finish(task, {:ok, %{count: 0}}, io, _opts) do
    io.out.("nothing to do: 0 subjects (#{task_noun(task)}); nothing was changed")
    0
  end

  def finish(:accept_lost_keys, {:ok, %{count: n, subjects: ids} = done}, io, _opts) do
    io.out.("recorded #{n} subject key(s) as lost; the vault rows are now key_lost, nothing was decrypted")
    Enum.each(ids, &io.out.("  " <> &1))
    if done.truncated?, do: io.out.("more subjects exist: run the report again")
    0
  end

  def finish(:reshred, {:ok, %{count: n, subjects: ids} = done}, io, _opts) do
    io.out.("shredded #{n} subject key(s) again")
    Enum.each(ids, &io.out.("  " <> &1))
    if done.truncated?, do: io.out.("more subjects exist: run the report again")
    0
  end

  def finish(task, {:error, {:count_mismatch, computed, digest, ids}}, io, opts), do: refuse(task, {computed, digest, ids}, :ok, io, opts)

  def finish(_task, {:error, {:store_not_healthy, cause}}, io, _opts) do
    io.err.("refused: the key store is not usable (#{Kms.describe_store_status(cause)}); nothing was changed")
    1
  end

  def finish(_task, {:error, {:store_not_bound, why}}, io, opts) do
    io.err.("refused: this database is not bound to its key store (#{inspect(why)}); nothing was changed")
    io.err.("bind it first: " <> command_line(:bind, nil, nil, opts))
    1
  end

  def finish(_task, {:error, :store_not_this_database}, io, _opts) do
    io.err.("refused: a key this key store holds for a live subject does not decrypt this database's value: it is another database's key store, not this database's; nothing was changed")
    io.err.(Samen.Kms.Binding.remedy())
    1
  end

  def finish(_task, {:error, :store_proof_unknown}, io, _opts) do
    io.err.("refused: this key store could not be shown to hold this database's keys (no key present among the live subjects looked at, or no value to decrypt); nothing was changed")
    1
  end

  def finish(_task, {:error, :nothing_live_to_prove}, io, opts) do
    io.err.("refused: no subject is live, so nothing shows the key store holds this database's keys; bind the key store first: " <> command_line(:bind, 0, nil, opts))
    1
  end

  def finish(task, {:error, :store_holds_no_key}, io, opts) do
    io.err.("refused: this key store holds no key of this database (the #{StoreWords.of().noun} is another database's, or every key is lost for good); nothing was changed")

    if task == :accept_lost_keys do
      {n, digest, _ids} = computed_for(task, report(opts[:repo], opts))
      io.err.("if every key of this database is lost for good, record the total loss with: " <> command_line(task, n, digest, opts, ["--store-holds-no-key"]))
    end

    1
  end

  def finish(_task, {:error, {:store_unreadable, n}}, io, _opts) do
    io.err.("refused: the key store cannot say whether the key of #{n} subject(s) is there; nothing was changed")
    1
  end

  def finish(_task, {:error, :another_run_in_progress}, io, _opts) do
    io.err.("refused: another kms command is running; nothing was changed")
    1
  end

  def finish(_task, {:error, {:shred_failed, id, reason, done}}, io, _opts) do
    io.err.("stopped: the key of #{id} could not be shredded (#{inspect(reason)}); #{length(done)} shredded before it")
    1
  end

  def finish(_task, {:error, reason}, io, _opts) do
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
    io.err.("to act on exactly this set: " <> command_line(task, n, digest, opts, Keyword.get(opts, :extra_args, [])))
    1
  end

  # The exact command to run next, in the caller's form: `opts[:form]` is `:mix` (the default: `mix <app>.kms.<task> ...`) or
  # `:release` (`bin/<app> eval '<Release module>.kms_<task>(["--count", "N", "--set", "DIGEST"])'`, `opts[:release]` naming
  # the module). `extra` is further arguments, each one word of the command line (the extra consent
  # `--store-holds-no-key`, or a value with spaces); they print in both forms, quoted for the shell.
  @doc false
  @spec command_line(atom(), term(), term(), keyword(), [String.t()]) :: String.t()
  def command_line(task, n, digest, opts, extra \\ []) do
    app = Keyword.get(opts, :app, "<app>")
    args = (for {flag, value} <- [count: n, set: digest], value != nil, arg <- ["--#{flag}", to_string(value)], do: arg) ++ extra

    case Keyword.get(opts, :form, :mix) do
      :release ->
        release = Keyword.get(opts, :release, Macro.camelize(app) <> ".Release")
        list = args |> Enum.map_join(", ", &inspect/1) |> String.replace("'", "'\\''")
        "bin/#{app} eval '#{release}.kms_#{task}([#{list}])'"

      _mix ->
        Enum.join(["mix #{app}.kms.#{task}" | Enum.map(args, &shell_word/1)], " ")
    end
  end

  @doc false
  # The same for a command that is a task of the framework (`mix samen.kms.<task>`) and not of the app.
  @spec framework_line(atom(), [String.t()], keyword()) :: String.t()
  def framework_line(task, args, opts) do
    if Keyword.get(opts, :form, :mix) == :release,
      do: command_line(task, nil, nil, opts, args),
      else: Enum.join(["mix samen.kms.#{task}" | Enum.map(args, &shell_word/1)], " ")
  end

  # `<n>` and `<digest>` are the places a message leaves for the reader; anything else outside the plain characters is quoted
  defp shell_word(word) do
    if word =~ ~r/\A(?:<\w+>|[\w.,:\/=@%+-]+)\z/, do: word, else: "'" <> String.replace(word, "'", "'\\''") <> "'"
  end

  defp computed_for(:reshred, report), do: {length(report.reshred), report.reshred_digest, report.reshred}
  defp computed_for(_task, report), do: {length(report.lost), report.lost_digest, report.lost}

  defp task_noun(:reshred), do: "whose erased key is present again"
  defp task_noun(:after_restore), do: "whose erasure this database does not hold"
  defp task_noun(_), do: "whose key is lost"

  defp print_report(report, io, opts) do
    case report.store do
      :ok -> io.out.("key store: healthy")
      {:error, cause} -> io.out.("key store: NOT USABLE (#{Kms.describe_store_status(cause)}); nothing is listed as lost")
    end

    if report.binding != :not_read, do: io.out.("key store binding: " <> Samen.Kms.Binding.describe(report.binding))

    if report.proof_counts do
      c = report.proof_counts
      io.out.("keys present for #{c.present} of #{c.checked} live subjects" <> if(c.truncated?, do: " (the first #{c.checked} were looked at)", else: ""))
    end

    if report.store_proof == :foreign do
      io.out.("a key this store holds for a live subject does not decrypt this database's value: this is another database's key store, not this database's (#{StoreWords.of().check})")
    end

    if report.store_proof == :none do
      io.out.("this key store holds no key of this database: either the #{StoreWords.of().noun} is another database's (#{StoreWords.of().check} first) or every key is lost for good")

      if report.lost != [],
        do: io.out.("  if every key is lost for good, record the total loss with: " <> command_line(:accept_lost_keys, length(report.lost), report.lost_digest, opts, ["--store-holds-no-key"]))
    end

    if match?({:unbound, _}, report.binding), do: io.out.("  to bind it: " <> command_line(:bind, "N", nil, opts) <> " (N is the number `kms.bind` without arguments prints)")

    section(io, "subjects whose key is missing while their data is live", report.lost)
    if report.lost != [] and report.store_proof != :none,
      do: io.out.("  set #{report.lost_digest}; to record them as lost: " <> command_line(:accept_lost_keys, length(report.lost), report.lost_digest, opts))
    section(io, "subjects whose key the store could not answer for (not counted as lost)", report.unknown)
    io.out.("subject keys recorded lost: #{report.recorded_lost}")
    section(io, "recorded lost, a key is present now (it may be the original or one made for new data; nothing acts on these)", report.recorded_lost_key_present)
    section(io, "erased subjects whose key is present again (kms.reshred)", report.reshred)
    if report.reshred != [], do: io.out.("  set #{report.reshred_digest}; to shred them again: " <> command_line(:reshred, length(report.reshred), report.reshred_digest, opts))
    io.out.("subjects erased in the key store with no completed erasure in this database: #{report.unrecorded}")
    if report.unrecorded not in [0, :unknown], do: io.out.("  after a database restore, apply their erasures again: " <> command_line(:after_restore, nil, nil, opts))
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
