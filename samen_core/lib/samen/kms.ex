defmodule Samen.Kms do
  @moduledoc """
  The per-subject key hierarchy contract (ADR-001).

  This is the single behaviour the vault runtime, the erasure path, and the
  destruction oracle program against. The production store (AWS KMS + DynamoDB
  with PITR off) is swappable with zero-dependency local adapters, and *no
  spike, test, or CI run may require a live AWS account* (ADR-001 §8.1).

  ## The wrap hierarchy (ADR-001 §2)

      KMS master keys (small fixed set)  ── never per-subject
             │ Wrap / Unwrap
             ▼
      per subject S:  DEK_S = 32 random bytes generated ONCE
                      wrapped = KMS.Encrypt(KM_vN, DEK_S)
             │
             ▼
      WRAPPED-DEK STORE  (a key directory outside the database, or a table of it: `Samen.Kms.DatabaseBacked`)

  `DEK_S` is never persisted in the clear anywhere: only (a) wrapped, in the
  store, and (b) transiently in memory during an active decrypt.

  `shred/1` records the tombstone, removes the wrapped copy the app reads and confirms it is gone. A key directory is outside the
  database, so a database backup holds no copy to restore. A backup of the managed store's database does hold one, wrapped,
  until it expires (ADR-057 §2).

  ## Available adapters

  - `Samen.Kms.InMemory` — Agent-backed; used for unit/property tests.
  - `Samen.Kms.FileBacked` — directory-backed; used for the load-bearing PITR
    red-path tests that require `pg_dump` / `psql` round-trips.
  - `Samen.Kms.DatabaseBacked` — the managed key store (ADR-057): wrapped keys in the app's database, the master keys
    outside it. `mix samen.gen.app --key-store database` makes an app on it.

  Amazon's key service is not an adapter of its own: it keeps the master keys of `Samen.Kms.DatabaseBacked`
  (`SamenKmsAws.Wrapper`, the package `samen_kms_aws`).

  ## No plaintext-key cache in T1.4 (ADR-001 §6, Gate-0 report caveats)

  ADR-001 §6 permits a short-TTL in-memory unwrapped-DEK cache to amortize
  KMS Decrypt calls, but explicitly notes it must carry its own red path
  (shred/outage evicts/denies a warm cache). T1.4 ships WITHOUT the cache —
  this is the spike's safer stance. A documented seam is left here:

      # SEAM: TTL cache for unwrapped DEKs
      # If added, it MUST:
      #   - be process-memory only, never persisted
      #   - be evicted on shred/1 (via PubSub broadcast)
      #   - deny on outage (TTL expiry, not a fallback path)
      #   - carry a red-path test: shred must deny even a warm cache entry
      # Red path (ADR-001 §8.2 addendum):
      #   assert {:error, :shredded} = adapter.unwrap(subject) # after shred, even within TTL
      # Until this is implemented, each decrypt is a live KMS call.
  """

  require Logger

  @type subject_id :: String.t()
  @type plaintext :: binary()
  @type ciphertext :: binary()
  @type key_state :: :active | :shredded | :absent

  @typedoc """
  The store-agnostic attestation the destruction oracle reads as
  system-of-record (ADR-001 §5). `:shredded` is the terminal, attested state.

  Oracle semantics (ADR-001 §5):
  - `:shredded` + `destroyed_at` = PASS for post-shred check
  - `:active` when expected erased = FAIL (exit 1)
  - `:absent` for post-shred assertion = FAIL — requires a POSITIVE tombstone,
    not mere absence, so "the row was silently dropped" cannot masquerade as
    "the key was destroyed" (ADR-001 red path 3).
  """
  @type attestation :: %{
          subject_id: subject_id,
          state: key_state,
          destroyed_at: DateTime.t() | nil,
          attestation_id: String.t() | nil,
          km_version: String.t() | nil,
          checked_at: DateTime.t()
        }

  @typedoc """
  A RESERVED SYNTHETIC subject — a KMS-purpose key, not a real PII subject (ADR-035
  §4.1). `"sys:bidx"` provisions `k_bidx`, the org-independent HMAC key the blind-index
  email lookup is keyed under, through the ordinary `generate_subject_key/1` +
  `unwrap/1` callbacks (no new behaviour callback, no adapter change). Reserved
  subjects are permanently EXCLUDED from erasure sweeps and the destruction oracle:
  shredding one would break a shared mechanism (every login lookup), not destroy one
  subject's data. See `reserved_subject?/1` and `shred/1` below.
  """
  @type reserved_subject :: subject_id

  # --- wrap hierarchy ---
  @doc """
  Create the subject's wrapped key if it has none, and return it.

  Two rules bind every adapter: a store creates a subject's key once and never replaces it (a subject that already
  has a key gets the stored wrapped key back, and concurrent first calls for one subject all end with the same
  key), and an erased subject never gets a new key (`{:error, :shredded}` for a subject with a tombstone).
  """
  @callback generate_subject_key(subject_id) :: {:ok, wrapped :: ciphertext} | {:error, :shredded | :invalid_subject | term}
  @callback unwrap(subject_id) :: {:ok, dek :: plaintext} | {:error, :shredded | :unavailable | term}

  # --- crypto-shred (destruction) ---
  @doc """
  Destroy the subject's key. Every adapter takes the steps in one order: the positive tombstone first, then the
  removal of the wrapped key, then the check that it is gone. Live decryption is denied from the first step, and
  `key_material_present?/1` stays `true` until the removal, which the erasure checks read as "not erased yet".
  The tombstone is the record of erasure: a store that starts again finishes any removal an interrupted shred (or a
  writer overtaken by one) left pending, so a tombstone is never left beside a key across a restart.
  Shredding a subject that already has a tombstone finishes any removal still pending and returns the attestation
  recorded the first time (same id, same time). A subject without a key and without a tombstone is
  `{:error, :absent}`.

  The erasure and the destruction oracle rely on exactly these facts: a `:shredded` attestation is a recorded
  tombstone, never the mere absence of a key; after a successful `shred/1`, `key_material_present?/1` is `false`;
  an erased subject is never given a key again; and an id that is not a valid subject name
  (`Samen.Kms.valid_subject?/1`) is `{:error, :invalid_subject}` from every callback, with
  `key_material_present?/1` answering `true` for it (fail closed: it is never read as destroyed).
  """
  @callback shred(subject_id) :: {:ok, attestation} | {:error, term}

  # --- attestation (oracle check 3) ---
  # `{:ok, %{state: :absent}}` means the store looked and found no key. A store that looked and could not tell (an
  # error other than "not there", a name that is not a regular file, a tombstone it cannot read) answers
  # `{:error, :unavailable}`; it never answers `:absent` for it. `Samen.Kms.FileBacked` states its rule in its moduledoc.
  @callback attest(subject_id) :: {:ok, attestation} | {:error, term}

  # --- PITR/backup posture assertion (oracle check 2) ---
  @callback backups_disabled?() :: boolean()

  # --- key-material presence (shred defence-in-depth, oracle check 2b) ---
  @doc """
  Whether the wrapped DEK for `subject_id` STILL EXISTS in the store.

  This is the ground-truth for "is the key actually destroyed?" — independent of
  the tombstone. Post-shred it MUST be `false`: a tombstone written while the
  wrapped DEK is left behind is NOT a real shred (the key is still recoverable).
  The erasure orchestrator and the T2.9 oracle assert `key_material_present?/1 ==
  false` after shred, so a tombstone-only "shred" fails closed rather than being
  trusted (Gate-0 vault-stack fix, P2 shred defence-in-depth).
  """
  @callback key_material_present?(subject_id) :: boolean()

  # --- pseudonym key derivation (J2 / §runs 4b), same DEK ---
  @callback pseudonym(subject_id, subject_id) :: {:ok, binary()} | {:error, :shredded | term}

  # --- (OPTIONAL) the wrong-key-decrypt oracle probe (T2.9) ---
  @doc """
  The subject ids whose DEK is CURRENTLY LIVE (state `:active`) in the store.

  OPTIONAL — used ONLY by the destruction oracle's wrong-key probe (T2.9): to
  prove no ciphertext for an erased subject decrypts "under any key other than
  the destroyed one", the oracle attempts each of the subject's vault rows under
  every OTHER live key. A store that cannot cheaply enumerate its keys may
  return `{:error, :unsupported}`; the oracle then records the wrong-key probe as
  a documented seam (operator TODO) rather than faking a pass. The local dev
  adapters (`InMemory`, `FileBacked`) implement it so the red path is real in the
  demo/kernel suites.
  """
  @callback list_active_subjects() :: {:ok, [subject_id]} | {:error, :unsupported | term}

  # --- the erasures the store has on record ---
  @doc """
  The subject ids the store holds a tombstone for. OPTIONAL. A key store outside the database keeps its tombstones through a
  database restore, so `Samen.Kms.AfterRestore` reads from it which erasures a restored database lacks. A store that cannot
  list them answers `{:error, :unsupported}`, the same as an adapter without this callback; one that cannot be read answers
  another error, never an empty list.
  """
  @callback list_shredded_subjects() :: {:ok, [subject_id]} | {:error, :unsupported | term}

  # --- health of the store ---
  @doc """
  Whether the store can be vouched for: `:ok`, or `{:error, cause}` (an atom naming what is wrong, for the readiness
  check and the doctor command). OPTIONAL; an adapter without it is read as healthy. A store that answers
  `{:error, _}` here also answers `{:error, :unavailable}` to `attest/1`, `shred/1`, `unwrap/1` and
  `list_active_subjects/0`, and `true` to `key_material_present?/1`: unknown is never "no key" (`Samen.Kms.FileBacked`
  states its own checks). `Samen.Kms.DatabaseBacked` keeps the rows apart from the master keys: a finding about a master key
  makes `unwrap/1` unavailable, while a row still says whether the subject has a key or a tombstone.
  """
  @callback store_status() :: :ok | {:error, atom()}

  # --- identity of the store (the binding of a database to its key store) ---
  @doc """
  A non-secret identifier of this key store: the same for every process that reads the same store, different for another
  store, and not computable without the store's master key (for `Samen.Kms.FileBacked`, the HMAC-SHA256 of a fixed label
  under `master.key`, in lower-case hex; it reveals nothing of the key). `Samen.Kms.Binding` records it in the database
  the first time a key is made, and compares it afterwards. OPTIONAL; an adapter without it has no binding, and every
  surface says so ("not supported"): there is no made-up identifier. A store that cannot be read answers `{:error, reason}`.
  """
  @callback store_id() :: {:ok, binary()} | {:error, term()}

  # --- starting on the store ---
  @doc """
  Whether an app may start on this store, asked after its database is up (`start_check!/1`): `:ok`, or the cause and a text that
  tells the operator what is wrong and what puts it right, without a key or a part of one. OPTIONAL: for a store whose state is
  in the database, which `assert_prod_adapter_ready!/2` cannot see. It changes no key. Options: `:env_reader`, the `prod?/1` seam.
  """
  @callback start_check(keyword()) :: :ok | {:error, atom(), String.t()}

  # --- a copy of the database ---
  @doc """
  Whether the database `repo`, a restored copy or the one in use, holds the subject's wrapped key. OPTIONAL: for a store that keeps
  its keys in the database, so that the destruction oracle asks the copy and not only the live store
  (`Samen.Vault.scan_pitr_key_absent/2`). An adapter without it keeps no key in a database.
  """
  @callback key_in_copy(repo :: module(), subject_id) :: {:ok, boolean()} | {:error, term()}

  # --- a copy of the key elsewhere ---
  @doc """
  Whether the key of an erased person is still somewhere this store does not reach: `:none`; `:open`, while the key directory the
  app's keys were imported from exists; or `{:destroyed, at}`, once that directory is on record as destroyed, whose backups expire
  counted from `at`. OPTIONAL: `Samen.Vault.backup_exposure/2` asks it, for a store that keys were moved into.
  """
  @callback copy_outside(attestation) :: :none | :open | {:destroyed, DateTime.t()} | {:error, term()}

  # --- a restored database ---
  @doc """
  Whether the database is the one the store last recorded (`Samen.Kms.Fingerprint.state/1`), or `:failed` when it cannot be read.
  OPTIONAL: for a store that is restored together with the database, and so loses the erasures made since the backup. It is asked
  once a minute by a running app (`Samen.Kms.Fingerprint.refresh/1`); a start asks through `c:start_check/1`.
  """
  @callback restore_state() :: Samen.Kms.Fingerprint.state() | :failed

  @doc """
  Record the database as the one in use, after a run of `kms.after_restore` that left nothing undone. OPTIONAL, with `c:restore_state/0`.
  `run` says what the run did: no subject id and no free text.
  """
  @callback restore_settled(run :: map()) :: :ok | {:error, term()}

  # --- its words ---
  @doc "The words the shared messages use for this store, where they differ from those of a key directory (`Samen.Kms.StoreWords`). OPTIONAL."
  @callback store_words() :: map()

  @optional_callbacks [list_active_subjects: 0, list_shredded_subjects: 0, store_status: 0, store_id: 0, start_check: 1, key_in_copy: 2, copy_outside: 1, restore_state: 0, restore_settled: 1, store_words: 0]

  defmodule StartRefused do
    @moduledoc "Raised when an app would start on a key store that cannot serve this database (`Samen.Kms.start_check!/1`)."
    defexception [:message]
  end

  @doc """
  Raise `Samen.Kms.StartRefused` when the configured adapter says that the app cannot start on its store (`c:start_check/1`), with
  the reason in the log; `:ok` for an adapter without the callback. The server asks it when its database is up
  (`Samen.Schema.Status.checked/4`), and so does a server command (`Samen.Identity.AccountBoot.start!/3`), except the key store
  commands: they are the way out.
  """
  @spec start_check!(keyword()) :: :ok
  def start_check!(opts \\ []) do
    adapter = adapter()

    case if(answers?(adapter, :start_check, 1), do: adapter.start_check(opts), else: :ok) do
      :ok ->
        :ok

      {:error, _cause, text} ->
        text = "Samen.Kms refuses to start: " <> text
        Logger.error(text)
        raise StartRefused, message: text
    end
  end

  @doc false
  # whether `adapter` has an optional callback; each caller names the callback it then calls
  @spec answers?(term(), atom(), arity()) :: boolean()
  def answers?(adapter, callback, arity), do: is_atom(adapter) and Code.ensure_loaded?(adapter) and function_exported?(adapter, callback, arity)

  @doc """
  The identity of the configured adapter's store (`c:store_id/0`). `{:error, :not_supported}` for an adapter that does not
  export it. An adapter that exports `store_id/1` (options as `Samen.Kms.FileBacked.store_id/1`) is asked with `opts`.
  """
  @spec store_id(term(), keyword()) :: {:ok, String.t()} | {:error, :not_supported | term()}
  def store_id(adapter \\ adapter(), opts \\ []) do
    cond do
      not (is_atom(adapter) and Code.ensure_loaded?(adapter)) -> {:error, :not_supported}
      function_exported?(adapter, :store_id, 1) -> check_store_id(adapter.store_id(opts))
      function_exported?(adapter, :store_id, 0) -> check_store_id(adapter.store_id())
      true -> {:error, :not_supported}
    end
  end

  defp check_store_id({:ok, id}) when is_binary(id) and byte_size(id) > 0, do: {:ok, id}
  defp check_store_id({:error, reason}), do: {:error, reason}
  defp check_store_id(_other), do: {:error, :unavailable}

  @doc """
  The health of the configured adapter's store (`c:store_status/0`); `:ok` for an adapter that does not export it. An
  answer that is neither `:ok` nor `{:error, atom}` is `{:error, :unavailable}`.
  """
  @spec store_status(term()) :: :ok | {:error, atom()}
  def store_status(adapter \\ adapter()) do
    if is_atom(adapter) and Code.ensure_loaded?(adapter) and function_exported?(adapter, :store_status, 0) do
      case adapter.store_status() do
        :ok -> :ok
        {:error, cause} when is_atom(cause) -> {:error, cause}
        _other -> {:error, :unavailable}
      end
    else
      :ok
    end
  end

  @doc "One line naming why a store is unhealthy (`c:store_status/0`), for the readiness body and the doctor table."
  @spec describe_store_status(atom()) :: String.t()
  def describe_store_status(:directory_replaced),
    do: "the key directory at the pinned path is not the directory that was verified at start-up (replaced or re-created)"

  def describe_store_status(:directory_missing), do: "the verified key directory is gone"
  def describe_store_status(:master_missing), do: "the key directory has no master.key"
  def describe_store_status(:master_wrong_size), do: "master.key is not 32 bytes"
  def describe_store_status(:subjects_missing), do: "the key directory has no subjects/ directory"
  def describe_store_status(:not_configured), do: "no key directory is configured"
  def describe_store_status(:store_missing), do: "the key directory has no master.key and subjects/ yet (nothing to read keys from)"
  def describe_store_status(:unreadable), do: "the key directory cannot be read"
  def describe_store_status(:store_mismatch),
    do: "the key store belongs to another database than this one (the binding line of the report names both identifiers)"
  def describe_store_status(:vault_repo_missing), do: "the managed key store has no database (config :samen_core, :vault_repo)"
  def describe_store_status(:database_unreadable), do: "the managed key store cannot be read: the database does not answer"
  def describe_store_status(:tables_missing), do: "the tables of the managed key store are not in this database"
  def describe_store_status(:keys_missing), do: "the managed key store is empty, and the keys of this database's data are in another key store"
  def describe_store_status(:master_key_version_missing), do: "a master key that keys are wrapped under is not among the master keys of this app"
  def describe_store_status(:master_key_mismatch), do: "a master key is not the one this database recorded under its name"
  def describe_store_status(:master_key_retired), do: "a retired master key is still among the master keys of this app"
  def describe_store_status(:keys_exported), do: "the keys of this database went back to the key directory"
  def describe_store_status(:store_key_unreadable), do: "the managed key store's own key does not open"

  def describe_store_status(other) when is_atom(other), do: "the key store is not healthy (#{other})"
  def describe_store_status(_other), do: "the key store is not healthy (unavailable)"

  @doc """
  The configured KMS adapter for this runtime.

  Configured via `Application.put_env(:samen_core, :kms_adapter, SomeModule)`.
  Defaults to the file-backed adapter (the load-bearing PITR red-path adapter).
  """
  @spec adapter() :: term()
  # `term()`, not `module()`: the value is whatever the host configured, and the production boot guard refuses a
  # value that is not a loadable module.
  def adapter do
    Application.get_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
  end

  @doc """
  FAIL-SECURE KMS boot guard (ADR-045 §4.2, O5) — the crypto-keystore twin of the `--deploy` `runtime.exs` prod-secret
  raise and the tenant-gate boot guard (`Samen.Web.TenantGate.assert_prod_armed!/1`). In production it refuses to
  boot unless the keystore is ready:

    * an adapter that declares itself an UNIMPLEMENTED SKELETON (`__kms_skeleton__?/0 == true`)
      is refused;
    * an adapter that exports `prod_readiness/0` must return `:ok`. A production build keeps its master key in a
      directory you configure, and refuses to start without it: for `Samen.Kms.FileBacked` the directory
      (`:kms_key_dir`, else `SAMEN_KMS_KEY_DIR`) must satisfy `Samen.Kms.KeyDir.check/2`, and the verified path is
      pinned for the running app. `Samen.Kms.InMemory` keeps no keys across restarts and is refused.

  Dev/test NEVER raise (the guard is a no-op unless the runtime is production). Call it at the framework boot seam —
  a host's `Application.start/2`, alongside the prod-secret raise and the tenant-gate boot guard — so it fires before
  the endpoint accepts a request. `env_reader` is a test-only seam (default `&Mix.env/0`) so a suite can prove the
  prod refusal inside a `:test` run.
  """
  @spec assert_prod_adapter_ready!((-> atom()), keyword()) :: :ok
  def assert_prod_adapter_ready!(env_reader \\ &Mix.env/0, opts \\ []) do
    adapter = adapter()

    if prod?(env_reader) do
      if skeleton_adapter?(adapter), do: refuse_boot!(skeleton_refusal(adapter))

      case readiness(adapter, Keyword.put_new(opts, :env_reader, env_reader)) do
        :ok ->
          :ok

        {:error, rule, message} ->
          refuse_boot!(refusal(adapter, rule, message))
      end
    end

    :ok
  end

  # The refusal is written to the log in full before it is raised, so a release that fails to start shows readable
  # lines, not an escaped one-line exit reason.
  defp refuse_boot!(text) do
    Logger.error(text)
    raise text
  end

  defp readiness(adapter, _opts) when not is_atom(adapter),
    do: {:error, :invalid_adapter, "The configured KMS adapter #{inspect(adapter)} is not a module."}

  defp readiness(adapter, opts) do
    cond do
      not Code.ensure_loaded?(adapter) ->
        {:error, :invalid_adapter, "The configured KMS adapter #{inspect(adapter)} cannot be loaded."}

      function_exported?(adapter, :prod_readiness, 1) ->
        adapter.prod_readiness(opts)

      function_exported?(adapter, :prod_readiness, 0) ->
        adapter.prod_readiness()

      true ->
        :ok
    end
  end

  @key_dir_instructions "If this app already stores vaulted data, restore or copy its key directory to durable " <>
                          "storage and point SAMEN_KMS_KEY_DIR at it: restore master.key from its backup " <>
                          "(docs/upgrade/from-v0.1.0.md, step A9). Only a NEW deployment with no vaulted data creates " <>
                          "a key, once: `bin/<app> eval 'Samen.Kms.KeyDir.create_master_key!(\"/path\")'` or " <>
                          "`MIX_ENV=prod mix samen.kms.create_master_key --dir /path`. A production build keeps its " <>
                          "master key in a directory you configure: SAMEN_KMS_KEY_DIR is an absolute path on durable " <>
                          "storage (a mounted volume in a container), owned by the user the app runs as, mode 0700."

  @adapter_instructions "Set `config :samen_core, :kms_adapter` to an adapter that keeps its keys across restarts, " <>
                          "such as Samen.Kms.FileBacked or Samen.Kms.DatabaseBacked (docs/runbooks/deploy.md)."

  defp refusal(_adapter, rule, message) when rule in [:ephemeral, :invalid_adapter],
    do: Enum.join(["Samen.Kms refuses to boot: " <> message, @adapter_instructions], "\n\n")

  # advice about a key directory is for a store that has one
  defp refusal(adapter, rule, message) do
    advice = if answers?(adapter, :store_words, 0), do: [], else: [@key_dir_instructions | earlier_directory_hint(rule)]
    Enum.join(["Samen.Kms refuses to boot: " <> message | advice], "\n\n")
  end

  # A key directory from an earlier release (under the system temp directory) is named so the operator can move it
  # following the upgrade guide.
  defp earlier_directory_hint(rule) when rule in [:not_configured, :subjects_missing, :master_missing] do
    earlier = Path.join(System.tmp_dir!(), "samen_core_keystore")

    if File.regular?(Path.join(earlier, "master.key")) do
      ["A key directory exists at #{earlier}. To keep using its keys, copy it to your configured directory as " <>
         "described in docs/upgrade/from-v0.1.0.md (\"Keep the key store in a directory you configure\")."]
    else
      []
    end
  end

  defp earlier_directory_hint(_rule), do: []

  defp skeleton_refusal(adapter) do
    """
    Samen.Kms refuses to boot: the configured KMS adapter #{inspect(adapter)} is an
    UNIMPLEMENTED SKELETON in PRODUCTION.

    This host was started in a production environment with

        config :samen_core, :kms_adapter, #{inspect(adapter)}

    but that adapter's real keystore calls are NOT wired — it would boot green and then FAIL
    every vault operation (encrypt / decrypt / shred). A vaulted Samen SaaS must NEVER come up
    with a non-functional keystore (ADR-045 §4.2 O5; the crypto twin of the ADR-024 prod-secret
    raise). It refuses to boot rather than 500 on the first PII read.

    To fix, EITHER:

      1. Implement #{inspect(adapter)}'s ADR-001 §8.2 obligations (see its @moduledoc) and then
         REMOVE its `__kms_skeleton__?/0` marker (or make it return false):
           a. A restored backup cannot bring a key back; backups_disabled?/0.
           b. Post-shred unwrap/1 raises :shredded.
           c. attest/1 returns a POSITIVE :shredded tombstone (not mere :absent).
           d. pseudonym/2 unlinks on shred.
           e. KMS/store outage fails closed (:unavailable, never plaintext).
           f. key_material_present?/1 is false after shred (the wrapped DEK is DELETED).
           g. list_active_subjects/0 (the oracle wrong-key probe) wired or documented.
           h. generate_subject_key/1 creates a key once and never replaces it.
           i. generate_subject_key/1 returns {:error, :shredded} for a subject with a tombstone.
           j. shred/1 writes the tombstone first, then deletes the key, then confirms it is gone.
           k. every callback returns {:error, :invalid_subject} for an id Samen.Kms.valid_subject?/1 refuses.

      2. OR select the file-backed keystore and keep its master key in a directory you configure:
           config :samen_core, :kms_adapter, Samen.Kms.FileBacked
         then set SAMEN_KMS_KEY_DIR (see docs/runbooks/deploy.md).

    See docs/runbooks/deploy.md, section "Operator TODO — the human prerequisites", item 1 (the key directory).
    """
  end

  @doc """
  Whether this build is a production one. A release has no Mix to ask and counts as production. An adapter asks it before it takes a setting that
  is only for development, such as an address without TLS. `env_reader` stands in for `Mix.env/0` in a test.
  """
  @spec prod?((-> atom())) :: boolean()
  def prod?(env_reader \\ &Mix.env/0), do: resolved_env(env_reader) == :prod

  # Release-safe env resolution (the `Samen.AI.resolved_env/0` precedent, mirrored in
  # `Samen.Web.TenantGate`): a compiled release has no `:mix` application, so Mix is absent at
  # boot — treat an unknowable environment as :prod (fail-SECURE: the guard ARMS rather than
  # silently admitting an unimplemented adapter).
  defp resolved_env(env_reader) do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) do
      env_reader.()
    else
      :prod
    end
  rescue
    _ -> :prod
  end

  # An adapter is an unimplemented skeleton iff it opts IN by exporting `__kms_skeleton__?/0`
  # returning true. A fully-wired / working adapter never carries the marker, so the guard
  # admits it. This keeps the refusal a property the adapter declares about ITSELF, not a
  # hardcoded denylist the boot guard has to keep in sync.
  defp skeleton_adapter?(adapter) when is_atom(adapter) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, :__kms_skeleton__?, 0) and
      adapter.__kms_skeleton__?()
  end

  defp skeleton_adapter?(_), do: false

  @max_subject_bytes 200
  @store_suffixes [".dek", ".tombstone", ".tmp"]

  @doc """
  Whether `subject_id` is a plain name a key store can hold: a non-empty text of at most #{@max_subject_bytes} bytes,
  without `/`, `\\` or a NUL byte, without a leading dot, and not ending in the store's own file suffixes
  (`#{Enum.join(@store_suffixes, "`, `")}`). Every adapter applies the same rule, because the file-backed store uses
  the id as a file name.
  """
  @spec valid_subject?(term()) :: boolean()
  def valid_subject?(subject_id) when is_binary(subject_id) do
    byte_size(subject_id) in 1..@max_subject_bytes and String.valid?(subject_id) and
      not String.contains?(subject_id, ["/", "\\", <<0>>]) and not String.starts_with?(subject_id, ".") and
      not String.ends_with?(subject_id, @store_suffixes)
  end

  def valid_subject?(_), do: false

  @doc "`:ok` for a valid subject id, else `{:error, :invalid_subject}` (see `valid_subject?/1`)."
  @spec check_subject(term()) :: :ok | {:error, :invalid_subject}
  def check_subject(subject_id), do: if(valid_subject?(subject_id), do: :ok, else: {:error, :invalid_subject})

  # ADR-035 §4.1 — the reserved synthetic subject set. "sys:bidx" is the blind-index
  # HMAC purpose key (Samen.Auth.BlindIndex). Adding a future FIXED reserved subject
  # is a one-line append here — every caller routes through `shred/1` below, so the
  # refusal is structural, not per-caller discipline. "sys:store" is the managed key
  # store's own key (Samen.Kms.DatabaseBacked): its identity is an HMAC under it.
  @reserved_subjects MapSet.new(["sys:bidx", "sys:store"])

  # ADR-044 §16.2 (T82) — the fleet's PER-PRODUCT `fleet_subject_key(app_id)` HMAC
  # purpose keys, one per registered app, namespaced "flt:subject:<app_id>". Same
  # class as "sys:bidx": a purpose key gating a shared per-product mechanism (every
  # tenant's fleet_handle in that product), never a real PII subject — shredding one
  # would break the whole product's handle relation, not destroy one subject's data.
  # A PREFIX match (not a fixed set) because app_id is per-app, not enumerable here.
  @reserved_subject_prefixes ["flt:subject:"]

  @doc """
  Whether `subject_id` is a RESERVED SYNTHETIC subject (ADR-035 §4.1) — a KMS-purpose
  key, never a real PII subject. `"sys:bidx"` is the blind-index HMAC key; `"sys:store"`
  is the key the managed key store derives its identity from (ADR-057); every
  `"flt:subject:<app_id>"` id (ADR-044 §16.2) is a per-product fleet-handle HMAC key.
  All are provisioned like any other subject (`generate_subject_key/1` / `unwrap/1`)
  but are never a valid `shred/1` target (see below).
  """
  @spec reserved_subject?(subject_id) :: boolean()
  def reserved_subject?(subject_id) when is_binary(subject_id) do
    MapSet.member?(@reserved_subjects, subject_id) or
      Enum.any?(@reserved_subject_prefixes, &String.starts_with?(subject_id, &1))
  end

  def reserved_subject?(_), do: false

  @doc """
  The GOVERNED shred chokepoint (ADR-035 §4.1). Refuses a reserved synthetic subject
  BEFORE delegating to the configured adapter, so no caller — the erasure
  orchestrator, the destruction oracle, an ad-hoc script — can shred `"sys:bidx"` by
  construction: shredding it would break every login lookup, not erase one subject.
  Every other subject delegates unchanged to `adapter().shred/1`.

  `Samen.Vault.shred/1` and `Samen.Erasure.shred/2` both ride this chokepoint (they no
  longer call `adapter().shred/1` directly) — this is the ONE place the refusal lives.
  """
  @spec shred(subject_id) :: {:ok, attestation} | {:error, :reserved_subject | :invalid_subject | term}
  def shred(subject_id) do
    with :ok <- check_subject(subject_id) do
      cond do
        reserved_subject?(subject_id) -> {:error, :reserved_subject}
        # a node that read the database bound to another key store destroys no key in it
        Samen.Kms.Binding.cached_mismatch_configured?() -> {:error, :key_store_mismatch}
        true -> adapter().shred(subject_id)
      end
    end
  end
end
