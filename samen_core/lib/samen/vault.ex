defmodule Samen.Vault do
  @moduledoc """
  The PII vault runtime: write → per-subject-encrypted ciphertext + FK token in
  domain rows; default read → `%Masked{}`; a single `:reveal` chokepoint →
  plaintext; crypto-shred via the `Samen.Kms` adapter (ADR-001; doc D3/D5/D6/D7).

  ## The single reveal chokepoint (D5)

  `reveal/3` is the ONLY function in this module that returns subject plaintext.
  It is the one place `Kms.Crypto.decrypt/2` is called for a read, and the one
  place `Samen.Kms.unwrap/1` is called per value. `unwrap_subjects/1` is the only
  other read-side unwrap: it returns raw DEKs in a `Samen.Vault.DekMemo` that
  `reveal/3` accepts as `deks:` (see its docs for the single-use contract).
  Everything else (`load_masked/3`, JSON, CSV, logs) sees `%Masked{}`,
  which holds no plaintext. Structural invariants:

    1. `Kms.Crypto.decrypt/2` for a vault read is called from exactly one private
       function body (`do_decrypt/2`), invoked only by `reveal/3`.
    2. `%Masked{}` never contains plaintext, so no serialization path can emit
       it "by omission."

  ## Crypto-shred (D7)

  `shred/1` calls `Samen.Kms.shred/1`, destroying the subject's DEK. After that,
  `reveal/3` returns `{:error, :shredded}` for every vault row of that subject —
  live, replica, backup/PITR, everywhere — because the *key* is gone, not the
  ciphertext (ADR-001 §7).

  ## Vault routing and the T1.3 DSL (what is actually wired)

  The vault runtime is wired to the DSL declarations via `Samen.Pii.Info`.

  **Write is transparent** and IS built: `Samen.Vault.Change` — a global
  `Ash.Resource.Change` that `Samen.Transformers.MaterializePii` injects into every
  resource with a `pii do` block — intercepts the real Ash `create`/`update`
  actions. In a `before_action`, for each `pii_attribute` the changeset sets, it:
    1. Resolves the subject_id (the resource's primary key) and ensures the
       subject has a wrapped DEK in the KMS adapter.
    2. Encrypts the plaintext field value into a `pii_vault` row via
       `store_fields/4`.
    3. Replaces the changeset attribute value with the opaque `vt_*` FK token
       (`force_change_attribute`), so the domain column receives ONLY the token.

  **Read presents `%Masked{}` by construction**, not by a per-resource hook: the
  vault-routed column is typed `Samen.Type.VaultField`, whose `cast_stored/2` turns
  the stored token into `%Masked{}`. So `Ash.read` returns `%Masked{}` as the
  field's normal value. `materialize/2` remains for callers holding a raw
  (non-Ash) struct, but the Ash read path is covered by the type. Plaintext is
  available only via `reveal/3`.

  **The last-line guard is fail-closed:** `Samen.Type.VaultField.dump_to_native/2`
  refuses to persist anything that is not a token-shaped value (`token?/1`), so even a bug
  that skipped `Samen.Vault.Change` cannot write plaintext to the domain column —
  the insert fails instead.

  ## Adapter configuration

  The KMS adapter is `Samen.Kms.adapter()` — configurable via
  `Application.put_env(:samen_core, :kms_adapter, SomeModule)`. Default is
  `Samen.Kms.FileBacked` for tests; switch to `Samen.Kms.InMemory` for
  unit tests that do not need the PITR physical proof.
  """

  alias Samen.Kms
  alias Samen.Kms.Crypto
  alias Samen.Masked
  alias Samen.Vault.{DekMemo, VaultRow}

  import Ecto.Query, only: [from: 2]

  @doc """
  What the vault holds for `subject_id`: one query over `pii_vault` (served by its `subject_id` indexes), grouped by row
  state. `:live` when any row is active, else `:erased` when any row is shredded, else `:lost` when any row is marked
  `key_lost`, else `:none`.
  """
  @spec vault_state(String.t(), Ecto.Repo.t()) :: :live | :erased | :lost | :none
  def vault_state(subject_id, repo) do
    states =
      repo.all(from(r in VaultRow, where: r.subject_id == ^subject_id, group_by: r.state, select: r.state))

    cond do
      "active" in states -> :live
      "shredded" in states -> :erased
      "key_lost" in states -> :lost
      true -> :none
    end
  end

  @doc """
  How many subjects have vault rows recorded `key_lost` (their key was recorded lost by an operator command). `doctor`,
  `/readyz` and the start-up log show it.
  """
  @spec recorded_lost_count(Ecto.Repo.t(), keyword()) :: non_neg_integer()
  def recorded_lost_count(repo, opts \\ []) do
    query = from(r in VaultRow, where: r.state == "key_lost", select: count(r.subject_id, :distinct))

    case Keyword.get(opts, :statement_timeout_ms) do
      ms when is_integer(ms) and ms in 1..3_600_000 ->
        # the server stops the read after `ms` (it is a refresh off the request path: a slow vault never holds a connection)
        {:ok, count} =
          repo.transaction(fn ->
            repo.query!("SET LOCAL statement_timeout = #{ms}")
            count = repo.one(query)
            # the limit ends with this read: under a caller's open transaction (a sandboxed test) it would otherwise
            # outlive the call, since `SET LOCAL` lasts until the OUTER transaction ends
            repo.query!("SET LOCAL statement_timeout = DEFAULT")
            count
          end)

        count

      _none ->
        repo.one(query)
    end
  end

  @doc """
  Ensure a subject has a wrapped DEK in the KMS adapter. Idempotent: if the subject already has an active key, this is
  a no-op. A subject with active rows in the vault table never gets a new key:

    * the key store holds an active key: `:ok`
    * the subject is erased (a tombstone in the store, or only shredded rows in the vault): `{:error, :shredded}`
    * the store holds no key and the vault holds no live row (none, or only `key_lost` rows): the key is created, in the
      store this database is bound to (`Samen.Kms.Binding`: a store bound to another database is `{:error, :key_store_mismatch}`
      and no key is made; the first key of a database that holds no vault row binds it)
    * the store holds no key and the vault holds live rows: the store is asked once more; still no key is
      `{:error, :key_missing}` (reported, never replaced by a new key)
    * the store answers with an error, or the vault cannot be read: `{:error, :unavailable}` (or the store's own
      error), reported, and no key is created

  Every refusal other than `:shredded` is reported through `Samen.Observability.Failure` as `write=vault_subject_key`
  with its cause and never a field value. Option `:locate` (`[resource: module, field: atom, record: id]`) names the resource
  and the record in the report; the record is rendered only as a canonical id.
  """
  @spec ensure_subject_key(String.t(), Ecto.Repo.t(), keyword()) :: :ok | {:error, term}
  def ensure_subject_key(subject_id, repo, opts \\ []) do
    locate = Keyword.get(opts, :locate, [])

    # a node that read a mismatch (at its start, or in a later refresh) writes nothing under a key either: the cached state,
    # one `:persistent_term` read, no query
    with :ok <- not_mismatched(repo, locate) do
      case Kms.adapter().attest(subject_id) do
        {:ok, %{state: :active}} -> :ok
        {:ok, %{state: :shredded}} -> {:error, :shredded}
        {:ok, %{state: :absent}} -> absent_key(subject_id, repo, locate)
        {:error, reason} = error -> refuse(error, reason, locate)
      end
    end
  end

  defp not_mismatched(repo, locate) do
    if Samen.Kms.Binding.cached_mismatch?(repo),
      do: refuse({:error, :key_store_mismatch}, :key_store_mismatch, locate),
      else: :ok
  end

  @doc false
  # For a writer outside the vault that encrypts under a subject's key (`Samen.AuditChain`): the same question the vault's writers ask.
  @spec not_erased(String.t(), Ecto.Repo.t()) :: :ok | {:error, :shredded | :unavailable}
  def not_erased(subject_id, repo), do: not_sealed(subject_id, repo, [])

  # A subject whose vault holds only sealed rows was erased, and so was one whose erasure completed over no vault row at all:
  # a key file that came back (a restored backup) takes no new data, exactly as a tombstoned subject takes none. Asked by
  # the writers after the key store has answered with a key. Cost: the vault-state query every write already made for an
  # absent key, once per write, plus ONE indexed existence query on the erasure reports (`era_subject_id`) when the subject
  # has no vault row yet (a subject's first write).
  defp not_sealed(subject_id, repo, locate) do
    case read_vault_state(subject_id, repo) do
      {:ok, :erased} -> {:error, :shredded}
      {:ok, :none} -> not_erased_without_rows(subject_id, repo, locate)
      {:ok, _state} -> :ok
      {:error, :unavailable} = error -> refuse(error, :unavailable, locate)
    end
  end

  defp not_erased_without_rows(subject_id, repo, locate) do
    erased? = repo.exists?(from(p in Samen.Erasure.Report, where: p.subject_id == ^subject_id and p.outcome in ["shredded", "already_shredded", "key_lost"]))
    if erased?, do: {:error, :shredded}, else: :ok
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> refuse({:error, :unavailable}, :unavailable, locate)
  end

  defp absent_key(subject_id, repo, locate) do
    case read_vault_state(subject_id, repo) do
      {:ok, state} when state in [:none, :lost] -> create_key_in_bound_store(subject_id, repo, locate)
      {:ok, :erased} -> {:error, :shredded}
      {:ok, :live} -> recheck_key(subject_id, locate)
      {:error, :unavailable} = error -> refuse(error, :unavailable, locate)
    end
  end

  # The vault could not be read (a missing table, an unreachable database): the answer is "unavailable", never a key.
  defp read_vault_state(subject_id, repo) do
    {:ok, vault_state(subject_id, repo)}
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :unavailable}
  end

  defp recheck_key(subject_id, locate) do
    case Kms.adapter().attest(subject_id) do
      {:ok, %{state: :active}} -> :ok
      {:ok, %{state: :shredded}} -> {:error, :shredded}
      {:ok, %{state: :absent}} -> refuse({:error, :key_missing}, :key_missing, locate)
      {:error, reason} = error -> refuse(error, reason, locate)
    end
  end

  # A key is made only in the store this database is bound to (`Samen.Kms.Binding.guard_key_creation/2`, which also binds
  # the first key of a database that holds no vault row).
  defp create_key_in_bound_store(subject_id, repo, locate) do
    with :ok <- bound_store(repo, locate), do: create_key(subject_id, locate)
  end

  defp create_key(subject_id, locate) do
    case Kms.adapter().generate_subject_key(subject_id) do
      {:ok, _wrapped} -> :ok
      {:error, :shredded} = error -> error
      {:error, reason} = error -> refuse(error, reason, locate)
    end
  end

  defp bound_store(repo, locate) do
    case Samen.Kms.Binding.guard_key_creation(repo) do
      :ok -> :ok
      {:error, reason} = error -> refuse(error, reason, locate)
    end
  end

  defp refuse(error, reason, locate) do
    Samen.Observability.Failure.report(:write, :vault_subject_key, nil, reason, locate: locate)
    error
  end

  @doc """
  Store a PII field value into the vault for `subject_id`. Returns the opaque
  FK token (a `"vt_*"` string) that goes into the domain row's token column.

  Encrypts under the subject's DEK per ADR-001 §2.
  """
  @spec store_field(String.t(), atom(), atom(), binary(), Ecto.Repo.t(), keyword()) ::
          {:ok, String.t()} | {:error, term}
  def store_field(subject_id, vault_name, field_name, plaintext, repo, opts \\ []) do
    with :ok <- ensure_subject_key(subject_id, repo, opts),
         :ok <- not_sealed(subject_id, repo, Keyword.get(opts, :locate, [])),
         {:ok, dek} <- Kms.adapter().unwrap(subject_id) do
      token = generate_token()
      ciphertext = Crypto.encrypt(dek, plaintext)

      %VaultRow{}
      |> Ecto.Changeset.change(
        token: token,
        subject_id: subject_id,
        vault_name: to_string(vault_name),
        field_name: to_string(field_name),
        ciphertext: ciphertext,
        label: "#{vault_name}/#{field_name}"
      )
      |> repo.insert!()

      {:ok, token}
    end
  end

  @doc """
  Store multiple PII field values for a subject in one call. Returns a map of
  `field_name => token` for all stored fields. Used by `Samen.Vault.Change` to
  process all pii_attributes in a changeset at once.
  """
  @spec store_fields(String.t(), atom(), [{atom(), binary()}], Ecto.Repo.t(), keyword()) ::
          {:ok, %{atom() => String.t()}} | {:error, term}
  def store_fields(subject_id, vault_name, fields, repo, opts \\ []) do
    with :ok <- ensure_subject_key(subject_id, repo, opts),
         :ok <- not_sealed(subject_id, repo, Keyword.get(opts, :locate, [])),
         {:ok, dek} <- Kms.adapter().unwrap(subject_id) do
      tokens =
        Map.new(fields, fn {field_name, plaintext} ->
          token = generate_token()
          ciphertext = Crypto.encrypt(dek, plaintext)

          %VaultRow{}
          |> Ecto.Changeset.change(
            token: token,
            subject_id: subject_id,
            vault_name: to_string(vault_name),
            field_name: to_string(field_name),
            ciphertext: ciphertext,
            label: "#{vault_name}/#{field_name}"
          )
          |> repo.insert!()

          {field_name, token}
        end)

      {:ok, tokens}
    end
  end

  # =====================================================================
  # THE SINGLE REVEAL CHOKEPOINT — the only path that returns plaintext.
  # =====================================================================

  @doc """
  Reveal the plaintext for a `%Masked{}` value.

  This is the **one** chokepoint. It:
    1. Looks up the vault row for the token.
    2. **Binds the caller-asserted subject to the token's REAL subject** — when a
       `:subject_id` opt is present (the accountability paths always thread it:
       `Samen.BreakGlass.reveal/1`, `Samen.Reveal.reveal/5`), it MUST equal the
       loaded `VaultRow.subject_id` or the reveal denies `{:error, :subject_mismatch}`
       BEFORE any decrypt. This closes the F4.1 accountability-evasion: without it,
       a caller could decrypt subject A's plaintext while the tamper-evident audit /
       breadth budget recorded subject B. The bind is at the single plaintext
       chokepoint, so every path through here is covered.
    3. Obtains the subject's DEK: a live `Samen.Kms.unwrap/1` (fails closed on shred /
       outage), or, when a `Samen.Vault.DekMemo` is passed as `:deks`, the DEK that memo
       already holds for this subject. The shred check IS the unwrap
       (`{:error, :shredded}`); `reveal/3` reads no other shred state. So the shred check
       runs once per SUBJECT per call when a memo is passed, once per value otherwise. A
       subject shredded after the memo was built can still be served for the remainder of
       THAT call, never by a later call. `reveal/3` has no audit or breadth ledger; the
       audited paths (`Samen.Reveal`, `Samen.BreakGlass`) never pass a memo.
    4. Decrypts the ciphertext.

  Returns `{:ok, plaintext}` or
  `{:error, :subject_mismatch | :shredded | :unavailable | :not_found}`.
  Post-shred and during a store outage it returns an error, never plaintext.

  `repo` is the Ecto repo to use for the vault row lookup. Must be provided.

  Options:
    * `:subject_id` — the subject the caller asserts this reveal is ABOUT. When
      present it is bound to the token's real subject (see step 2). When absent
      (raw internal callers, e.g. oracle scans), no bind is applied.
    * `:field` — `{vault_name, field_name}` (strings or atoms): the vault and logical field the
      caller expects this token to be FOR. Checked next to the subject bind, BEFORE any DEK is
      unwrapped; a token minted for another field is `{:error, :field_mismatch}`. Absent = no check.
    * `:prefetched` — a `prefetch_rows/2` map; a row in it is used instead of a repo read.
    * `:deks` — a `Samen.Vault.DekMemo` from `unwrap_subjects/1`. SINGLE-USE: it holds raw
      DEKs and is valid only inside the resolve call that built it. Never store it (assign,
      GenServer state, ETS, job args, cache), never hand it across a process or call
      boundary: a stored memo would serve plaintext for a subject shredded since it was
      built. A memo presented by a process other than the one that built it is ignored
      (live unwrap); that does not stop same-process storage, which the source-scan test
      `Samen.VaultDekCallSiteScanTest` pins by call site.
  """
  @spec reveal(Masked.t(), Ecto.Repo.t(), keyword()) ::
          {:ok, binary()}
          | {:error, :subject_mismatch | :field_mismatch | :shredded | :key_lost | :unavailable | :not_found | term}
  def reveal(%Masked{token: token}, repo, opts \\ []) do
    reveal_token(
      token,
      repo,
      {Keyword.get(opts, :subject_id), Keyword.get(opts, :field)},
      Keyword.get(opts, :prefetched),
      Keyword.get(opts, :deks)
    )
  end

  @doc """
  Does the vault row `row` (a `%VaultRow{}`, or nil) belong to `subject_id` and to the
  `{vault_name, field_name}` field? The in-memory twin of `check_bindings/3` for rows a caller
  already holds (`Samen.Api.PiiResolution` uses it to admit only matching rows to the DEK memo,
  so a foreign subject's key is never unwrapped).
  """
  @spec bound?(struct() | nil, String.t(), {term(), term()}) :: boolean()
  def bound?(%VaultRow{} = row, subject_id, {vault, field}) do
    row.subject_id == subject_id and row.vault_name == to_string(vault) and
      row.field_name == to_string(field)
  end

  def bound?(_row, _subject_id, _expected), do: false

  @doc """
  Are `pairs` (`[{field, token}]`, `field` anything with `:name` and `:vault`, i.e. a
  `Samen.Pii.Info.Field`) all bound to `subject_id`? ONE query for all tokens.

  A token is bound when its vault row's `subject_id` equals `subject_id` (the record's primary
  key), its `vault_name` equals the field's vault and its `field_name` equals the field's
  logical name: exactly what `store_fields/4` wrote. Returns `:ok` or
  `{:error, [{field_name, :not_found | :foreign_subject | :field_mismatch}]}`; the failures never
  carry a token. Used by `Samen.Vault.Change` for every `%Masked{}` a write sets that differs
  from the stored value.
  """
  @spec check_bindings([{map(), String.t()}], String.t(), Ecto.Repo.t()) ::
          :ok | {:error, [{atom(), :not_found | :foreign_subject | :field_mismatch}]}
  def check_bindings([], _subject_id, _repo), do: :ok

  def check_bindings(pairs, subject_id, repo) when is_list(pairs) do
    tokens = pairs |> Enum.map(fn {_field, token} -> token end) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    rows =
      case tokens do
        [] -> %{}
        _ -> repo.all(from(r in VaultRow, where: r.token in ^tokens)) |> Map.new(&{&1.token, &1})
      end

    failures =
      for {field, token} <- pairs,
          reason = binding_failure(Map.get(rows, token), subject_id, field),
          reason != nil,
          do: {field.name, reason}

    if failures == [], do: :ok, else: {:error, failures}
  end

  # nil = bound. Order matters: a missing row, then another subject's, then the right subject
  # but another vault/field.
  defp binding_failure(nil, _subject_id, _field), do: :not_found

  defp binding_failure(%VaultRow{subject_id: subject}, subject_id, _field) when subject != subject_id,
    do: :foreign_subject

  defp binding_failure(%VaultRow{vault_name: vault, field_name: name}, _subject_id, field) do
    if vault == to_string(field.vault) and name == to_string(field.name), do: nil, else: :field_mismatch
  end

  @doc """
  Read the vault rows of `tokens` in ONE query (ADR-052 §2.4.1 — no N+1 on a list or a replay
  frame): `%{token => %VaultRow{} | nil}`, a key for EVERY requested token (`nil` = no row).
  Ciphertext only — nothing is decrypted here. Pass the map to `reveal/3` as `prefetched:`;
  the decrypt and subject bind still happen per value in `reveal/3`; the shred check is the
  DEK unwrap, per value unless `deks:` is passed (see `unwrap_subjects/1`). Nothing is
  cached across calls: the caller holds the map for one resolve call.

  See `unwrap_subjects/1` for the per-call DEK reuse that rides on these rows.
  """
  @spec prefetch_rows([String.t()], Ecto.Repo.t()) :: %{String.t() => struct() | nil}
  def prefetch_rows(tokens, repo) when is_list(tokens) do
    tokens = tokens |> Enum.filter(&is_binary/1) |> Enum.uniq()

    found =
      case tokens do
        [] -> %{}
        _ -> repo.all(from(r in VaultRow, where: r.token in ^tokens)) |> Map.new(&{&1.token, &1})
      end

    Map.new(tokens, &{&1, Map.get(found, &1)})
  end

  @doc """
  Unwrap each DISTINCT subject of `rows` (a `prefetch_rows/2` map) ONCE: a `Samen.Vault.DekMemo`
  for one resolve call — one KMS unwrap per subject instead of per value (evaluation ARCH-2).
  Pass it to `reveal/3` as `deks:`.

  The memo is a value, not a cache: it lives in the caller's local `opts` for that one call and
  is unreachable after it (no process dictionary, ETS, `persistent_term` or TTL — a cross-call
  cache needs a shred-epoch invalidation design of its own). Only rows the caller already chose
  to decrypt should be passed, so a value the plane denies never triggers an unwrap. A failed
  unwrap is held as that subject's `{:error, _}` (denying only its values), never as a key.
  Entries are keyed `{adapter, subject_id}`; `reveal/3` takes a memoised DEK only for the
  subject of the row it is decrypting, under the adapter now configured. Subject binding and
  decryption stay per value in `reveal/3`. The shred check is the unwrap, so with a memo it runs
  once per subject per call: a subject shredded mid-call can still be served for the rest of
  THAT call, never after it. `reveal/3` and the `PiiResolution` path have no audit or breadth
  ledger (the audited `Samen.Reveal`/`BreakGlass` paths never take a memo).

  CONTRACT: the returned memo holds raw DEKs and is single-use. Use it inside the function
  that built it; never store it in an assign, process state, ETS, a job or a cache, and never
  pass it across a process or call boundary. The same holds for any `opts` that carry it
  (`Samen.Api.PiiResolution.prefetch/4`). `reveal/3` ignores a memo built by another process.
  """
  @spec unwrap_subjects(%{String.t() => struct() | nil}) :: DekMemo.t()
  def unwrap_subjects(rows) when is_map(rows) do
    adapter = Kms.adapter()

    # DISTINCT subjects first: the comprehension's `uniq` dedups results, not the unwrap calls.
    subjects =
      rows
      |> Enum.flat_map(fn
        {_token, %VaultRow{subject_id: subject_id}} when is_binary(subject_id) -> [subject_id]
        _ -> []
      end)
      |> Enum.uniq()

    entries = Map.new(subjects, &{{adapter, &1}, adapter.unwrap(&1)})

    DekMemo.new(entries)
  end

  # The subject's DEK: the call's memo when it holds THIS subject under the CURRENT adapter,
  # else a live unwrap (today's behaviour).
  defp unwrap_dek(subject_id, %DekMemo{} = memo) do
    adapter = Kms.adapter()

    # A memo built by another process is not this call's memo: ignore it (live unwrap).
    with true <- DekMemo.owned_by_caller?(memo),
         {:ok, result} <- DekMemo.fetch(memo, adapter, subject_id) do
      result
    else
      _ -> adapter.unwrap(subject_id)
    end
  end

  defp unwrap_dek(subject_id, _no_memo), do: Kms.adapter().unwrap(subject_id)

  defp reveal_token(token, repo, {asserted_subject_id, asserted_field}, prefetched, deks, sealed_refused? \\ true) do
    case fetch_row(token, repo, prefetched) do
      nil ->
        {:error, :not_found}

      # A row recorded `key_lost` is never decrypted: whatever key the store holds for the subject now, it is not the key
      # the row was written under. Answered before the DEK is touched (a subject asserted wrongly still gets the bind refusal).
      %VaultRow{state: "key_lost", subject_id: subject_id} when asserted_subject_id in [nil, subject_id] ->
        {:error, :key_lost}

      # A sealed row is never decrypted either, whatever the store answers for the subject now (a restored key file does
      # not read erased data).
      %VaultRow{state: "shredded", subject_id: subject_id} when sealed_refused? and asserted_subject_id in [nil, subject_id] ->
        {:error, :shredded}

      %VaultRow{subject_id: subject_id, ciphertext: ciphertext} = row ->
        with :ok <- bind_subject(asserted_subject_id, subject_id),
             :ok <- bind_field(asserted_field, row),
             {:ok, dek} <- unwrap_dek(subject_id, deks) do
          do_decrypt(dek, ciphertext)
        end
    end
  end

  # A prefetched row is used only when it IS the row for this token (`prefetch_rows/2`'s
  # shape); anything else in the map — or a token it does not cover — is read from the repo.
  defp fetch_row(token, repo, %{} = prefetched) do
    case Map.fetch(prefetched, token) do
      {:ok, %VaultRow{token: ^token} = row} -> row
      {:ok, nil} -> nil
      _ -> repo.get(VaultRow, token)
    end
  end

  defp fetch_row(token, repo, _prefetched), do: repo.get(VaultRow, token)

  # F4.1 accountability bind: a caller-asserted subject MUST match the token's
  # real subject. `nil` (no assertion) is allowed for internal/raw callers; a
  # present-but-mismatched assertion fails closed BEFORE the DEK is touched, so
  # no PII for the real subject is ever produced under a wrong subject's audit.
  defp bind_subject(nil, _real), do: :ok
  defp bind_subject(same, same), do: :ok
  defp bind_subject(_asserted, _real), do: {:error, :subject_mismatch}

  # The same accountability bind for the FIELD: a token minted for another vault/field is not
  # this field's value. Also BEFORE the DEK is touched; `nil` = no assertion (internal scans).
  defp bind_field(nil, _row), do: :ok

  defp bind_field({vault, field}, %VaultRow{vault_name: vault_name, field_name: field_name}) do
    if vault_name == to_string(vault) and field_name == to_string(field),
      do: :ok,
      else: {:error, :field_mismatch}
  end

  # The ONLY call site of Crypto.decrypt/2 for a vault read. A second decrypt
  # path anywhere else is a structural violation caught by the C3 pii_reads verifier
  # and by the plaintext-leak structural test in T1.4.
  defp do_decrypt(dek, ciphertext) do
    case Crypto.decrypt(dek, ciphertext) do
      {:ok, plaintext} -> {:ok, plaintext}
      {:error, _} -> {:error, :decrypt_failed}
    end
  end

  # =====================================================================
  # Crypto-shred (D7)
  # =====================================================================

  @doc """
  Crypto-shred a subject: destroy the DEK via the KMS adapter. All of that
  subject's vault ciphertext becomes permanently undecryptable across every
  tier at once, and the trace-sink pseudonym becomes unrecomputable (RQ5).
  Returns the KMS attestation.

  Rides `Samen.Kms.shred/1` — the governed chokepoint that refuses a RESERVED
  synthetic subject (ADR-035 §4.1, e.g. `"sys:bidx"`, the blind-index HMAC key)
  before it ever reaches the adapter: `{:error, :reserved_subject}`.
  """
  @spec shred(String.t()) :: {:ok, Kms.attestation()} | {:error, :reserved_subject | term}
  def shred(subject_id), do: Kms.shred(subject_id)

  @doc """
  Attestation for the destruction oracle (oracle check 3).

  Oracle semantics per ADR-001 §5:
  - `:shredded` with `destroyed_at` = PASS
  - `:active` when expected erased = FAIL (oracle exits 1)
  - `:absent` = FAIL — positive tombstone required (ADR-001 red path 3)
  """
  @spec attest(String.t()) :: {:ok, Kms.attestation()} | {:error, term}
  def attest(subject_id), do: Kms.adapter().attest(subject_id)

  @doc """
  The J2 trace-sink pseudonym `actor_id = HMAC(psk_S, subject_id)` for a
  subject, keyed off the SAME DEK. Fails `:shredded` after shred (RQ5).
  """
  @spec pseudonym(String.t()) :: {:ok, binary()} | {:error, :shredded | term}
  def pseudonym(subject_id), do: Kms.adapter().pseudonym(subject_id, subject_id)

  @doc """
  Oracle-style scan: does any decryptable plaintext remain for `subject_id`
  across the vault rows in `repo`? Returns `{:ok, :no_plaintext}` when every
  ciphertext row for the subject is undecryptable (post-shred), else lists the
  tokens that still decrypt.

  Used by the destruction oracle (T2.9) in its DB-tier content scan.
  """
  @spec scan_no_plaintext(String.t(), Ecto.Repo.t()) ::
          {:ok, :no_plaintext} | {:leaks, [String.t()]}
  def scan_no_plaintext(subject_id, repo) do
    rows =
      repo.all(from(r in VaultRow, where: r.subject_id == ^subject_id, select: r.token))

    # Same direction as `scan_pitr_key_absent/2`: a failed probe (KMS outage) is not "no plaintext".
    leaks =
      Enum.flat_map(rows, fn token ->
        case probe_token(token, repo) do
          :decryptable -> [token]
          :clean -> []
          {:failed, reason} -> [probe_failed_message(token, reason)]
        end
      end)

    if leaks == [], do: {:ok, :no_plaintext}, else: {:leaks, leaks}
  end

  @doc """
  Oracle backup/PITR-history probe (T2.9, check 2): is the subject key ABSENT
  from a given DB tier / PITR snapshot repo, and does no ciphertext there decrypt?

  ADR-001's load-bearing claim: the per-subject key is an external KMS handle,
  NOT a Postgres row, so a PITR restore of any DB tier brings back ciphertext but
  never the key. This probe proves it against a specific `repo` (the live DB, the
  simulated replica, or a restored pg_dump snapshot from the T2.5 drill):

    1. Every `pii_vault` row for the subject carries a `ciphertext` binary and NO
       plaintext DEK — a wrapped DEK is never stored in Postgres (the vault schema
       has no key column). We assert there is no `wrapped_dek`-shaped column on
       `pii_vault` (fail closed if the schema ever grew one).
    2. Reveal against THIS repo's ciphertext denies (the key is not resurrectable
       from the snapshot) — the same `reveal_token/5` path, which routes through
       the external KMS adapter and returns `:shredded`/`:absent`/`:unavailable`
       post-shred. A row already sealed (state `shredded`) is tried like any other: the probe asks whether the KEY still
       opens the ciphertext, so a key file that came back is a leak even though `reveal/3` refuses the sealed row.

    3. For a key store that keeps its keys in the database (`c:Samen.Kms.key_in_copy/2`, ADR-057), THIS copy holds no wrapped
       key of the subject. The live store answers for the live database only: a copy made before the erasure still
       holds the key, and a master key opens it.

  Returns `{:ok, :key_absent}` when the key is provably absent and no ciphertext
  decrypts; `{:leaks, details}` if a row decrypts or a key-shaped column exists.
  """
  @spec scan_pitr_key_absent(String.t(), Ecto.Repo.t()) ::
          {:ok, :key_absent} | {:leaks, [String.t()]}
  def scan_pitr_key_absent(subject_id, repo) do
    case key_shaped_columns(repo, "pii_vault") do
      {:ok, key_columns} ->
        scan_pitr_key_absent(subject_id, repo, key_columns)

      {:error, :unavailable} ->
        # A failed column probe is NOT "no key-shaped column": the old `rescue _ -> []` made this verifier answer
        # `{:ok, :key_absent}` (erasure proven) because the probe could not run. It fails closed instead.
        {:leaks, ["pii_vault key-material column probe FAILED — cannot prove the key is absent (fail closed)"]}
    end
  end

  defp scan_pitr_key_absent(subject_id, repo, key_columns) do
    # Only `:shredded` / `:absent` / `:not_found` prove the key is gone. `{:error, :unavailable}` (a KMS outage) or
    # any other failure is a PROBE failure, not "not decryptable": it used to read as proof of erasure.
    decryptable =
      repo.all(from(r in VaultRow, where: r.subject_id == ^subject_id, select: r.token))
      |> Enum.flat_map(fn token ->
        case probe_token(token, repo) do
          :decryptable -> ["decryptable ciphertext for token #{token}"]
          :clean -> []
          {:failed, reason} -> [probe_failed_message(token, reason)]
        end
      end)

    key_col_leaks =
      Enum.map(key_columns, fn col ->
        "pii_vault carries a key-material-shaped column '#{col}' — the wrapped DEK " <>
          "must NEVER be a Postgres row (ADR-001); a PITR restore would resurrect it."
      end)

    case decryptable ++ key_col_leaks ++ key_in_copy_leaks(subject_id, repo) do
      [] -> {:ok, :key_absent}
      leaks -> {:leaks, leaks}
    end
  end

  defp key_in_copy_leaks(subject_id, repo) do
    adapter = Kms.adapter()

    case if(Kms.answers?(adapter, :key_in_copy, 2), do: adapter.key_in_copy(repo, subject_id), else: {:ok, false}) do
      {:ok, false} ->
        []

      {:ok, true} ->
        ["this copy still holds the subject's wrapped key: an app that has the master key can read the subject's fields from it"]

      {:error, reason} ->
        ["the wrapped-key probe FAILED (#{inspect(reason)}) — cannot prove the key is absent (fail closed)"]
    end
  end

  @clean_reveal_reasons [:shredded, :absent, :not_found]

  # :decryptable | :clean | {:failed, reason}
  defp probe_token(token, repo) do
    # `sealed_refused?` is false only here: the oracle asks whether the KEY still opens the ciphertext, so a sealed row is
    # tried like any other. `reveal/3` has no such option (it always refuses a sealed row, whatever its caller passes).
    case reveal_token(token, repo, {nil, nil}, nil, nil, false) do
      {:ok, _plaintext} ->
        :decryptable

      {:error, reason} when reason in @clean_reveal_reasons ->
        :clean

      {:error, reason} ->
        Samen.Observability.Failure.report(:vault_reveal_probe, nil, reason)
        {:failed, reason}
    end
  end

  defp probe_failed_message(token, reason),
    do: "key-absence probe FAILED for token #{token} (#{inspect(reason)}) — cannot prove the key is absent (fail closed)"

  # Columns on `table` whose name looks like it could hold key material. The vault
  # schema stores only `ciphertext`; a `wrapped_dek` / `dek` / `key`-named column
  # would mean the key entered the Postgres/PITR surface — a fail-closed leak.
  defp key_shaped_columns(repo, table) do
    %{rows: rows} =
      repo.query!(
        "SELECT column_name FROM information_schema.columns " <>
          "WHERE table_schema = 'public' AND table_name = $1",
        [table]
      )

    rows
    |> List.flatten()
    |> Enum.filter(fn name ->
      n = String.downcase(to_string(name))
      String.contains?(n, "wrapped_dek") or n == "dek" or String.ends_with?(n, "_dek") or
        String.contains?(n, "master_key") or String.contains?(n, "key_material")
    end)
    |> then(&{:ok, &1})
  rescue
    e ->
      Samen.Observability.Failure.report(:vault_key_column_probe, nil, e)
      {:error, :unavailable}
  end

  @doc """
  Oracle wrong-key probe (T2.9): does any of `subject_id`'s vault ciphertext
  decrypt under a key OTHER than the (destroyed) subject key?

  The doc's DB-tier scan fails not only on plaintext / self-decryptable ciphertext
  but on "ciphertext that decrypts under any key other than the destroyed one" —
  the defence against a bug that re-wrapped a subject's ciphertext under a
  different, still-live subject key (which crypto-shred of the ORIGINAL key would
  not reach). This probe attempts every one of the subject's vault rows against
  every OTHER currently-active subject DEK in the store.

  Returns:
    * `{:ok, :no_cross_decrypt}` — no subject row decrypts under any foreign live
      key (the expected post-shred state);
    * `{:cross_decrypt, [%{token: t, under_subject: other_id}]}` — rows that DO
      decrypt under a foreign key (a violation);
    * `{:error, :unsupported}` — the adapter cannot enumerate its live keys; the caller records a documented seam, never a
      fake pass.
  """
  @spec scan_no_wrong_key(String.t(), Ecto.Repo.t()) ::
          {:ok, :no_cross_decrypt} | {:cross_decrypt, [map()]} | {:error, :unsupported | term}
  def scan_no_wrong_key(subject_id, repo) do
    adapter = Kms.adapter()

    if function_exported?(adapter, :list_active_subjects, 0) do
      case adapter.list_active_subjects() do
        {:ok, active_subjects} ->
          do_scan_no_wrong_key(subject_id, repo, active_subjects, adapter)

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :unsupported}
    end
  end

  defp do_scan_no_wrong_key(subject_id, repo, active_subjects, adapter) do
    rows =
      repo.all(
        from(r in VaultRow,
          where: r.subject_id == ^subject_id,
          select: {r.token, r.ciphertext}
        )
      )

    # Every currently-live key that is NOT the erased subject's own.
    # The scan continues only past a shredded or an absent other key; any other answer for a live key ("cannot tell",
    # a decrypt failure) halts it with that error: the scan has not looked under that key.
    foreign_keys =
      active_subjects
      |> Enum.reject(&(&1 == subject_id))
      |> Enum.reduce_while({:ok, []}, fn other, {:ok, keys} ->
        case adapter.unwrap(other) do
          {:ok, dek} -> {:cont, {:ok, [{other, dek} | keys]}}
          {:error, reason} when reason in [:shredded, :absent] -> {:cont, {:ok, keys}}
          {:error, reason} -> {:halt, {:error, reason}}
          other -> {:halt, {:error, other}}
        end
      end)

    case foreign_keys do
      {:error, _} = unreadable -> unreadable
      {:ok, keys} -> cross_decrypts(rows, keys)
    end
  end

  # Route every decrypt attempt through the SINGLE reveal chokepoint
  # (`do_decrypt/2`) — never a second Crypto.decrypt/2 call site
  # (Samen.Chokepoint enforces exactly one).
  defp cross_decrypts(rows, foreign_keys) do
    cross =
      for {token, ciphertext} <- rows,
          {other, dek} <- foreign_keys,
          match?({:ok, _}, do_decrypt(dek, ciphertext)),
          do: %{token: token, under_subject: other}

    if cross == [], do: {:ok, :no_cross_decrypt}, else: {:cross_decrypt, cross}
  end

  @doc """
  Whether the configured KMS adapter's backup/PITR is disabled (oracle check 2).

  For the dev adapters (InMemory, and FileBacked outside production) this is `true` by construction. A production
  `FileBacked` keeps its directory on durable storage the operator backs up, so it is `false`, and so is
  the managed store, whose wrapped keys are in every backup of the database. A store with backups is judged by `backup_exposure/2`.
  """
  @spec backups_disabled?() :: boolean()
  def backups_disabled?, do: Kms.adapter().backups_disabled?()

  @doc """
  When an erasure is complete with respect to backups of the key store: immediate for live decryption, complete once
  every backup holding the key has expired. The operator declares how long the key directory's backups are kept with
  `config :samen_core, :kms_key_backup_retention_days` (a non-negative integer).

    * `:complete` — the store has no backups (`backups_disabled?/0`), or `destroyed_at` plus the declared retention
      has passed (at that instant and after);
    * `{:pending, expiry}` — the key may still be restored from a backup until `expiry` (a `DateTime`);
    * `:retention_not_declared` — the store has backups and no retention is declared;
    * `:not_destroyed` — the attestation records no destruction time;
    * `:key_folder_open` — the key directory this key was imported from still exists (`c:Samen.Kms.copy_outside/1`). Once it is on
      record as destroyed, the retention counts from that time;
    * `{:error, reason}` — the store cannot say.

  `attestation` is what `attest/1` returned. Option `:now` is the clock (default `DateTime.utc_now/0`).
  """
  @spec backup_exposure(map(), keyword()) ::
          :complete | {:pending, DateTime.t()} | :retention_not_declared | :not_destroyed | :key_folder_open | {:error, term()}
  def backup_exposure(attestation, opts \\ []) do
    cond do
      backups_disabled?() ->
        :complete

      not match?(%DateTime{}, Map.get(attestation, :destroyed_at)) ->
        :not_destroyed

      true ->
        case copy_outside(attestation) do
          :none -> exposure_since(attestation.destroyed_at, opts)
          {:destroyed, at} -> exposure_since(Enum.max([attestation.destroyed_at, at], DateTime), opts)
          :open -> :key_folder_open
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp copy_outside(attestation) do
    adapter = Kms.adapter()
    if Kms.answers?(adapter, :copy_outside, 1), do: adapter.copy_outside(attestation), else: :none
  end

  defp exposure_since(gone_at, opts) do
    case Application.get_env(:samen_core, :kms_key_backup_retention_days) do
      days when is_integer(days) and days >= 0 ->
        expiry = DateTime.add(gone_at, days * 86_400, :second)
        now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
        if DateTime.compare(now, expiry) == :lt, do: {:pending, expiry}, else: :complete

      _not_declared ->
        :retention_not_declared
    end
  end

  @doc """
  `backup_exposure/2` for the key the store attests for `subject_id`; `{:error, reason}` when the store cannot attest.
  """
  @spec backup_exposure_for(String.t(), keyword()) ::
          :complete | {:pending, DateTime.t()} | :retention_not_declared | :not_destroyed | :key_folder_open | {:error, term()}
  def backup_exposure_for(subject_id, opts \\ []) do
    case attest(subject_id) do
      {:ok, attestation} -> backup_exposure(attestation, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The sentence for a `backup_exposure/2` verdict that is not `:complete`."
  @spec backup_exposure_message(:retention_not_declared | :not_destroyed | :key_folder_open | {:pending, DateTime.t()}) :: String.t()
  def backup_exposure_message({:pending, expiry}),
    do:
      "erasure not complete until #{expiry |> DateTime.truncate(:second) |> DateTime.to_iso8601()}: " <>
        "backups of #{Samen.Kms.StoreWords.of().backed_up} may still hold the key"

  def backup_exposure_message(:retention_not_declared),
    do:
      "erasure not complete with respect to backups of #{Samen.Kms.StoreWords.of().backed_up}: retention not declared " <>
        "(set config :samen_core, :kms_key_backup_retention_days)"

  def backup_exposure_message(:key_folder_open),
    do:
      "erasure not complete: the key directory its key was imported from still exists, and its files may still hold the key. Destroy it, " <>
        "then close the import (mix samen.kms.import close)"

  def backup_exposure_message(:not_destroyed), do: "the store records no destruction time for this key"

  # =====================================================================
  # Helpers
  # =====================================================================

  @doc false
  @spec generate_token() :: String.t()
  def generate_token do
    "vt_" <> (:crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower))
  end

  # The grammar `generate_token/0` mints: `"vt_"` + 32 lowercase hex. ONE definition: `token?/1` anchors it,
  # `tokens_in/1` scans for it, and `Samen.VaultTokenAssert` builds on `tokens_in/1`.
  @token_body "vt_[0-9a-f]{32}"
  @token_shape Regex.compile!("\\A" <> @token_body <> "\\z")
  @token_scan Regex.compile!(@token_body)

  @doc """
  Is `value` shaped like a token `generate_token/0` mints (`"vt_"` + 32 lowercase hex)?

  A grammar check ONLY: it says nothing about whether a `pii_vault` row exists or whom it
  belongs to (that is `check_bindings/3`). `Samen.Type.VaultField.dump_to_native/2` persists
  only token-shaped values, and `Samen.Vault.BindingScan` reads any other value in a vault
  column as plaintext at rest.
  """
  @spec token?(term()) :: boolean()
  def token?(value) when is_binary(value), do: Regex.match?(@token_shape, value)
  def token?(_other), do: false

  @doc """
  Every vault-token-shaped substring of `text` (`"vt_"` + 32 lowercase hex), in order. Unanchored:
  a token inside an attribute value, a JSON string or a log line is found.
  """
  @spec tokens_in(binary()) :: [String.t()]
  def tokens_in(text) when is_binary(text), do: @token_scan |> Regex.scan(text) |> List.flatten()
end
