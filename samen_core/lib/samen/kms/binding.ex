defmodule Samen.Kms.Binding do
  @moduledoc """
  The database and its key store belong together: the database records the identity of the key store it was bound to
  (`c:Samen.Kms.store_id/0`, a non-secret HMAC of a fixed label under the store's master key), and on a bound database a key
  directory that is a valid store of ANOTHER database is refused by name before it can do harm. A database that is not bound
  yet compares nothing until `kms.bind` binds it (or its first key does, when its vault holds no row).

  The record is one row of `kms_store_binding` (`id` = 1, `store_id`, `bound_at`), made by the migration of a generated app
  (`priv/repo/migrations/..._kms_store_binding.exs`; upgrade guide step B24 for an existing app). A restored dump carries the
  row with it, so a restored database started against a fresh key directory is refused as well.

  ## The states (`state/2`)

    * `{:bound, id}`: the row exists and equals the identity of the store: normal.
    * `{:mismatch, %{database: id, store: id}}`: the row exists and is another identity. Refused:
        * a production start (`boot_check!/2`, called by `Samen.Schema.Status.checked/4`, the pipe of upgrade step C11, which a
          generated `application.ex` runs after its supervision tree has started) stops that tree and raises, naming the first
          8 hex digits of both identifiers and the remedy; outside production it warns, naming what a developer does;
        * the server commands (`Samen.Identity.AccountBoot.start!/3`) refuse in production;
        * `Samen.Kms.Reconcile` reports the store NOT USABLE and its writers refuse, in every environment;
        * a key creation (`guard_key_creation/2`: the vault's subject keys, the blind-index key, the fleet keys) returns
          `{:error, :key_store_mismatch}` and makes no key, in every environment; a vault write under a key that is present
          refuses once this node has read the mismatch (`cached_mismatch?/1`).
    * `{:unbound, :empty}`: no row, and the vault holds no row at all. The first key creation binds
      (`guard_key_creation/2`).
    * `{:unbound, :rows}`: no row, and the vault already holds rows (a deployment that was running before the binding
      existed). The app starts and serves as it did and compares nothing; `/readyz`, `mix samen.doctor --db` and the start-up log
      say "key store not bound"; the Reconcile writers work as they did, with the rule that the store shows it holds this
      database's keys (a live subject's key is present and decrypts one of its values; the extra consent for a total loss);
      `mix <app>.kms.bind` (or `<App>.Release.kms_bind/1`) binds it, only when the store is healthy, the key of EVERY live subject
      is present, one live value decrypts and the live subjects at the lock are the ones that were attested.
    * `:unsupported`: the adapter has no `store_id` (`Samen.Kms.AwsKmsDynamo`, `Samen.Kms.InMemory`, which keeps no key across
      a restart): no binding, said as "not supported".
    * `:no_table`: the migration has not been applied: nothing is bound or compared; `/readyz`, the doctor and the start-up log
      say so, and the Reconcile writers work as in the unbound state.
    * `{:unknown, :database}`: the database could not answer (a failed read is reported, never raised into a request): the key
      creation guard returns `{:error, :unavailable}` and the start-up check refuses to start. `{:unknown, reason}`: the store cannot
      say what it is (it is not healthy).

  One thing changes the row of a bound database: moving its keys (`Samen.Kms.Import`, `Samen.Kms.Export`), which calls `rebind/3` in the
  transaction in which every key was compared in both stores. No command binds a database to a store that does not hold its keys. The way back from a mismatch is the directory the database was bound to (`SAMEN_KMS_KEY_DIR`), restored from its
  backup if it is gone. A copy of that directory is the same store.

  ## What is atomic

  The row is written by `guard_key_creation/2`, which `Samen.Vault.ensure_subject_key/3` calls before it makes a key: in the
  transaction of the caller when there is one (an action's transaction, so the row, the key's vault rows and the action commit
  or roll back together), else in its own statement. Only the database is transactional: the key file the adapter writes is
  never rolled back, so a rolled-back first write leaves a key in the store and no row in the database, and the next first
  write binds again to the same store. The row is written with `ON CONFLICT DO NOTHING` and read again: two first writes
  that race both end with the one row, and a writer whose store is not the one that won is refused.

  ## Cost

  A write that makes a key (once per subject) reads the binding (one primary key read) and, while unbound, asks whether the
  vault holds any row (`LIMIT 1`). Nothing on a request path reads the vault: the boot reads the state once; a probe reads
  the cached state (`read/1`, `refresh/2`: a supervised child with a deadline and a statement timeout, never in the process
  of a probe; `{:bound, _}`, mismatch and unsupported are final and never read again by the node, the unbound states are
  read again after 60 seconds).
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Samen.Kms
  alias Samen.Kms.StoreWords
  alias Samen.Vault.VaultRow

  @table "kms_store_binding"

  # The test seams (`:kms_binding_reader`, `:kms_binding_before_write`, `:kms_binding_deadline_ms`, `:kms_binding_ttl_ms`) are
  # read from the application environment only in a build that was compiled with `config :samen_core, :binding_test_seams,
  # true` (the test configuration of this app and of the host suites that prove the readiness lines): the runtime
  # configuration of a production node cannot alter the guard.
  if Application.compile_env(:samen_core, :binding_test_seams, false) do
    defp seam(key, default \\ nil), do: Application.get_env(:samen_core, key, default)
  else
    defp seam(_key, default \\ nil), do: default
  end
  @ttl_ms 60_000
  @deadline_ms 500
  @statement_ms 400
  @sup Samen.Kms.BindingTaskSupervisor
  @slots 2

  @type id :: String.t()
  @type state ::
          :unsupported
          | :no_table
          | {:bound, id()}
          | {:mismatch, %{database: id(), store: id()}}
          | {:unbound, :empty | :rows}
          | {:unknown, term()}

  @doc "The name of the table (the migration and the doctor use it)."
  @spec table() :: String.t()
  def table, do: @table

  @doc "The first 8 hex digits of an identifier (what a message prints)."
  @spec short(id()) :: String.t()
  def short(id) when is_binary(id), do: binary_part(id, 0, min(8, byte_size(id)))

  # ---- the state -----------------------------------------------------------------------------------------------------

  @doc """
  The state of `repo` against the configured store, read now (a primary key read; while unbound, one `LIMIT 1` on the vault).
  Options: `:adapter` (default `Samen.Kms.adapter/0`), `:create?` (ask a development store to be made, as its first use does),
  `:statement_timeout_ms`.
  """
  @spec state(module(), keyword()) :: state()
  def state(repo, opts \\ []) do
    {state, _id} = inspect_binding(repo, opts)
    state
  end

  # `{state, store_id | nil}`
  defp inspect_binding(repo, opts) do
    adapter = Keyword.get(opts, :adapter, Kms.adapter())

    case Kms.store_id(adapter, Keyword.take(opts, [:create?, :env_reader])) do
      {:error, :not_supported} -> {:unsupported, nil}
      {:error, reason} -> {{:unknown, reason}, nil}
      {:ok, store_id} -> {compare(repo, store_id, opts), store_id}
    end
  end

  # A database that cannot answer is `{:unknown, :database}`, reported by name: the key creation guard turns it into the
  # vault's `{:error, :unavailable}` and the start-up check into a refusal; nothing raises into a request.
  defp compare(repo, store_id, opts) do
    with_timeout(repo, opts[:statement_timeout_ms], fn ->
      cond do
        not table?(repo) -> :no_table
        true -> compare_row(repo, store_id, read_row(repo))
      end
    end)
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError] ->
      Samen.Observability.Failure.report(:kms_binding, nil, e)
      {:unknown, :database}
  end

  defp compare_row(_repo, store_id, store_id), do: {:bound, store_id}
  defp compare_row(_repo, store_id, database) when is_binary(database), do: {:mismatch, %{database: database, store: store_id}}
  defp compare_row(repo, _store_id, :none), do: {:unbound, if(repo.exists?(from(v in VaultRow, select: 1)), do: :rows, else: :empty)}

  # `to_regclass` answers instead of failing: a failed statement would abort the transaction a vault write runs in
  defp table?(repo), do: match?(%{rows: [[true]]}, repo.query!("SELECT to_regclass($1) IS NOT NULL", [@table]))

  defp read_row(repo) do
    case repo.query!("SELECT store_id FROM #{@table} WHERE id = 1") do
      %{rows: [[id]]} -> id
      %{rows: []} -> :none
    end
  end

  defp with_timeout(_repo, nil, fun), do: fun.()

  defp with_timeout(repo, ms, fun) do
    {:ok, value} =
      repo.transaction(fn ->
        repo.query!("SET LOCAL statement_timeout = #{ms}")
        value = fun.()
        # the limit ends with this read: under a caller's open transaction it would otherwise outlive the call
        repo.query!("SET LOCAL statement_timeout = DEFAULT")
        value
      end)

    value
  end

  @doc "The state as one line (the doctor, the report, the start-up log)."
  @spec describe(state()) :: String.t()
  def describe({:bound, id}), do: "bound to this key store (#{short(id)})"

  def describe({:mismatch, %{database: db, store: store}}),
    do:
      "MISMATCH: this database is bound to the key store #{short(db)}, the #{StoreWords.of().noun} configured now is the key store #{short(store)}; " <>
        remedy()

  def describe({:unbound, :rows}), do: "key store not bound: run mix <app>.kms.bind (docs/upgrade/from-v0.1.0.md step B24)"
  def describe({:unbound, :empty}), do: "not bound yet: the first key made binds this database to its key store"
  def describe(:unsupported), do: "not supported: this key store adapter has no identity to bind to"
  def describe(:no_table),
    do: "not available: the migration that makes the table #{@table} is not applied (docs/upgrade/from-v0.1.0.md step B24)"
  def describe({:unknown, :database}), do: "unknown: the binding could not be read from the database"
  def describe({:unknown, _reason}), do: "unknown: the key store cannot say which store it is"

  @doc "What a developer does about a mismatch: the key directory in use, and how to start over."
  @spec dev_remedy() :: String.t()
  def dev_remedy do
    noun = StoreWords.of().noun

    "In development the #{noun} is #{dev_key_dir()}; to start over, reset the development database " <>
      "(`mix ecto.drop`, then `mix setup`) so the next first key binds it to the #{noun} in use."
  end

  # the real directory of the file-backed store, and a plain word when the operating system may clean it
  defp dev_key_dir do
    if Kms.adapter() == Samen.Kms.FileBacked do
      dir = Samen.Kms.FileBacked.key_dir()
      temp = if String.starts_with?(dir, System.tmp_dir!()), do: " (under the system temporary directory, which the operating system can clean)", else: ""
      "`#{dir}`" <> temp
    else
      "the one the key store adapter keeps its keys in"
    end
  end

  @doc "What to do about a mismatch."
  @spec remedy() :: String.t()
  def remedy, do: StoreWords.of().remedy

  # ---- the key creation guard ---------------------------------------------------------------------------------------------

  @doc """
  Called before a key is made for a subject (`Samen.Vault.ensure_subject_key/3`): `:ok`, or the refusal.

    * bound, ids equal: `:ok`;
    * bound, ids differ: `{:error, :key_store_mismatch}` (the key is not made);
    * unbound and the vault holds no row: the row is written (this is the first key of the database) and `:ok`;
    * unbound and the vault holds rows: `:ok` (the deployment predates the binding; `kms.bind` binds it);
    * not supported, or the table missing: `:ok`;
    * the store cannot say what it is: `{:error, :unavailable}`.
  """
  @spec guard_key_creation(module(), keyword()) :: :ok | {:error, :key_store_mismatch | :unavailable}
  def guard_key_creation(repo, opts \\ []) do
    case inspect_binding(repo, Keyword.put_new(opts, :create?, true)) do
      {{:mismatch, _ids}, _id} -> {:error, :key_store_mismatch}
      {{:unbound, :empty}, store_id} -> with :ok <- depends_on(Keyword.get(opts, :adapter, Kms.adapter()), opts), do: bind_first(repo, store_id, opts)
      {{:unknown, _reason}, _id} -> {:error, :unavailable}
      {_bound_or_not_applicable, _id} -> :ok
    end
  end

  @doc """
  `guard_key_creation/2` for a caller that has no repo of its own (the blind-index key, the fleet keys): the repo is the one
  `Samen.Vault` reads (`config :samen_core, :vault_repo`). A development host with no such repo has no binding to ask (`:ok`); in production it is `{:error, :unavailable}`.
  """
  @spec guard_configured(keyword()) :: :ok | {:error, :key_store_mismatch | :unavailable}
  def guard_configured(opts \\ []) do
    case Application.get_env(:samen_core, :vault_repo) do
      # no repo to ask: a development host has no binding; a production build refuses to make a key it cannot check
      nil -> if Kms.prod?(Keyword.get(opts, :env_reader, &Mix.env/0)), do: {:error, :unavailable}, else: :ok
      repo -> guard_key_creation(repo, opts)
    end
  end

  @doc """
  What the database already depends on, that the key store must hold: when a registered blind-index column holds a value,
  `sys:bidx` must attest present (`{:error, {:blind_index_key_missing, "sys:bidx"}}` otherwise). A host that registers no
  blind-index column reads as `:unknown`: the automatic first bind goes on; `opts[:strict_unknown]` (the `kms.bind` command)
  refuses it. Options: `:blind_index` (a module with `indexed_values/1`) and those of `Samen.Auth.BlindIndex.indexed_values/1`.
  """
  @spec depends_on(module(), keyword()) :: :ok | {:error, term()}
  def depends_on(adapter, opts) do
    blind_index = Keyword.get(opts, :blind_index, Samen.Auth.BlindIndex)

    case blind_index.indexed_values(Keyword.take(opts, [:env_reader, :resources, :domains, :otp_app])) do
      :values -> if match?({:ok, %{state: :active}}, adapter.attest("sys:bidx")), do: :ok, else: {:error, {:blind_index_key_missing, "sys:bidx"}}
      :none -> :ok
      {:error, _} -> {:error, :unavailable}
      _unknown -> if opts[:strict_unknown], do: {:error, {:blind_index_key_missing, :unknown}}, else: :ok
    end
  end

  # The row is written once; a writer whose identity is not the one that is there is refused.
  defp bind_first(repo, store_id, opts) do
    case write(repo, store_id, opts) do
      ^store_id -> :ok
      :error -> {:error, :unavailable}
      _other -> {:error, :key_store_mismatch}
    end
  end

  @doc "The identity this database is bound to, or `:none`."
  @spec recorded(module()) :: id() | :none
  def recorded(repo), do: if(table?(repo), do: read_row(repo), else: :none)

  @doc """
  Bind the database, bound to the store `from`, to the store `to`. Only a move of the keys calls it, inside its transaction, after
  every key was found the same in both stores. `{:error, :binding_changed}` when the database is not bound to `from`.
  """
  @spec rebind(module(), id(), id()) :: :ok | {:error, :binding_changed}
  def rebind(repo, from, to) do
    case repo.query!("UPDATE #{@table} SET store_id = $2, bound_at = now() AT TIME ZONE 'utc' WHERE id = 1 AND store_id = $1", [from, to]).num_rows do
      1 -> :ok
      0 -> {:error, :binding_changed}
    end
  end

  # `ON CONFLICT DO NOTHING`, then the row as it is: the identity that won. `:before_write` (an option, or
  # `config :samen_core, :kms_binding_before_write`) is the test seam between the decision and the write.
  defp write(repo, store_id, opts) do
    before_write = opts[:before_write] || seam(:kms_binding_before_write) || fn _repo -> :ok end
    before_write.(repo)
    repo.query!("INSERT INTO #{@table} (id, store_id, bound_at) VALUES (1, $1, now() AT TIME ZONE 'utc') ON CONFLICT (id) DO NOTHING", [store_id])
    read_row(repo)
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError] ->
      Samen.Observability.Failure.report(:write, :kms_binding, nil, e, [])
      :error
  end

  @doc """
  `cached_mismatch?/1` for a caller that has no repo of its own (the audit chain, the erasure, the fleet keys): the repo is the
  one `Samen.Vault` reads (`config :samen_core, :vault_repo`); with none configured there is nothing cached to ask.
  """
  @spec cached_mismatch_configured?() :: boolean()
  def cached_mismatch_configured? do
    case Application.get_env(:samen_core, :vault_repo) do
      nil -> false
      repo -> cached_mismatch?(repo)
    end
  end

  @doc """
  Whether the state this node read at its start (or at its last refresh) is a mismatch: the cached value only, no query. The
  vault asks it before it writes under a key that is present; a mismatch is final for the life of the node (the pinned key
  directory does not change), so the cost of the question is one `:persistent_term` read.
  """
  @spec cached_mismatch?(module()) :: boolean()
  def cached_mismatch?(repo) do
    :atomics.get(cell(repo), 2) == 1 and match?({:mismatch, _}, :persistent_term.get({__MODULE__, :value, repo}, :none))
  end

  @doc """
  Bind `repo` to the configured store (the writer of `kms.bind`; its checks are `Samen.Kms.Reconcile.bind!/3`). `:ok` for a
  store that is not bound, or already bound to this one; `{:error, {:mismatch, ids}}` for a bound database of another
  store; `{:error, :not_supported | :no_table | term}` otherwise. It writes a row only where there is none.
  """
  @spec bind(module(), keyword()) :: :ok | {:error, term()}
  def bind(repo, opts \\ []) do
    case inspect_binding(repo, opts) do
      {{:bound, _}, _} -> :ok
      {{:unbound, _}, store_id} -> bind_row(repo, store_id, opts)
      {{:mismatch, ids}, _} -> {:error, {:mismatch, ids}}
      {:unsupported, _} -> {:error, :not_supported}
      {:no_table, _} -> {:error, :no_table}
      {{:unknown, :database}, _} -> {:error, :unavailable}
      {{:unknown, reason}, _} -> {:error, reason}
    end
  end

  defp bind_row(repo, store_id, opts) do
    case write(repo, store_id, opts) do
      ^store_id -> :ok
      :error -> {:error, :unavailable}
      other -> {:error, {:mismatch, %{database: other, store: store_id}}}
    end
  end

  # ---- the boot -------------------------------------------------------------------------------------------------------

  defmodule Refused do
    @moduledoc "Raised when a production node would start with a key store that belongs to another database."
    defexception [:message]
  end

  @doc """
  Called when an app starts, after its repo is up (`Samen.Schema.Status.checked/4`): reads the state once, caches it, writes
  the start-up line for an unbound database with rows, and, in production, raises `#{inspect(__MODULE__)}.Refused` for a
  mismatch, naming the first 8 hex digits of both identifiers and the remedy. Outside production a mismatch is a warning in
  the log (key creation and Reconcile still refuse). `opts[:env_reader]` is the seam of the environment.
  """
  @spec boot_check!(module(), keyword()) :: :ok
  def boot_check!(repo, opts \\ []) do
    state = state(repo, Keyword.take(opts, [:adapter, :env_reader]))
    unless match?({:unknown, _}, state), do: remember(repo, state)
    Samen.Kms.Binding.Refresher.watch(repo)
    log(state)
    assert_not_refused!(state, opts)
  end

  @doc "In production, raise for a mismatch (the server commands call this after their repo starts); nothing otherwise."
  @spec assert_matches!(module(), keyword()) :: :ok
  def assert_matches!(repo, opts \\ []) do
    env_reader = Keyword.get(opts, :env_reader, &Mix.env/0)
    if Kms.prod?(env_reader), do: assert_not_refused!(state(repo, Keyword.take(opts, [:adapter, :env_reader])), opts), else: :ok
  end

  defp assert_not_refused!({:mismatch, %{database: db, store: store}} = state, opts) do
    if Kms.prod?(Keyword.get(opts, :env_reader, &Mix.env/0)) do
      noun = StoreWords.of().noun

      text =
        "Samen.Kms refuses to boot: the #{noun} belongs to another database. This database is bound to the key store " <>
          "#{short(db)}; the #{noun} in use is the key store #{short(store)}. " <> upcase_first(remedy()) <> "."

      Logger.error(text)
      raise Refused, message: text
    else
      Logger.warning("[Samen.Kms] " <> describe(state) <> " " <> dev_remedy())
      :ok
    end
  end

  # a database that cannot answer is a boot that cannot finish, as every other boot read of the database is
  defp assert_not_refused!({:unknown, :database}, _opts) do
    text = "Samen.Kms refuses to boot: the binding of this database to its key store could not be read from the database."
    Logger.error(text)
    raise Refused, message: text
  end

  defp assert_not_refused!(_state, _opts), do: :ok

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp log({:unbound, :rows} = state), do: Logger.warning("[Samen.Kms] " <> describe(state))
  defp log(:no_table), do: Logger.warning("[Samen.Kms] " <> describe(:no_table))
  defp log(_state), do: :ok

  # ---- the cached state (probes) --------------------------------------------------------------------------------------

  @typedoc "`{:ok, state}`, `:failed` (the last refresh failed or missed its deadline), `:not_read` (no refresh has finished)."
  @type cached :: {:ok, state()} | :failed | :not_read

  @doc "The supervisor child spec of the refresh (at most one runs at a time)."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: Supervisor.child_spec({Task.Supervisor, name: @sup, max_children: 1}, id: @sup)

  @doc "The cached state of `repo`; asks for a refresh in the background when there is none or an unbound state is old. Never queries."
  @spec read(module()) :: cached()
  def read(repo) do
    cell = cell(repo)

    case :atomics.get(cell, 2) do
      1 ->
        value = :persistent_term.get({__MODULE__, :value, repo})
        if not final?(value) and stale?(:atomics.get(cell, 1)), do: refresh_async(repo)
        {:ok, value}

      2 ->
        if stale?(:atomics.get(cell, 1)), do: refresh_async(repo)
        :failed

      _ ->
        refresh_async(repo)
        :not_read
    end
  end

  @doc "Refresh in a supervised child and return at once (a refresh already running, or no supervisor, is not an error)."
  @spec refresh_async(module(), keyword()) :: :ok
  def refresh_async(repo, opts \\ []) do
    if Process.whereis(@sup), do: Task.Supervisor.start_child(@sup, fn -> refresh(repo, opts) end)
    :ok
  end

  @doc "Read the state now, with a deadline and a statement timeout, and cache the answer (`:failed` for a read that fails or misses its deadline)."
  @spec refresh(module(), keyword()) :: cached()
  def refresh(repo, opts \\ []) do
    deadline = Keyword.get(opts, :deadline_ms) || seam(:kms_binding_deadline_ms, @deadline_ms)
    reader = Keyword.get(opts, :reader) || seam(:kms_binding_reader) || __MODULE__

    task =
      Task.async(fn ->
        try do
          {:ok, reader.state(repo, statement_timeout_ms: @statement_ms)}
        rescue
          e -> {:raised, e}
        catch
          kind, reason -> {:raised, {kind, reason}}
        end
      end)

    case Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, state}} ->
        remember(repo, state)
        {:ok, state}

      {:ok, {:raised, reason}} ->
        Samen.Observability.Failure.report(:kms_binding, nil, reason)
        failed(repo)

      _deadline_or_exit ->
        Samen.Observability.Failure.report(:kms_binding, nil, :deadline_exceeded)
        failed(repo)
    end
  end

  # The value changes once in the life of a deployment (unbound -> bound): `:persistent_term.put` forces a global garbage
  # collection, so it runs only when the value differs; the time it was read at is an `:atomics` slot, mutated in place.
  defp remember(repo, state) do
    cell = cell(repo)
    if :persistent_term.get({__MODULE__, :value, repo}, :none) != state, do: :persistent_term.put({__MODULE__, :value, repo}, state)
    :atomics.put(cell, 1, System.monotonic_time(:millisecond))
    :atomics.put(cell, 2, 1)
    :ok
  end

  defp failed(repo) do
    cell = cell(repo)
    :atomics.put(cell, 1, System.monotonic_time(:millisecond))
    :atomics.put(cell, 2, 2)
    :failed
  end

  defp final?({:bound, _}), do: true
  defp final?({:mismatch, _}), do: true
  defp final?(:unsupported), do: true
  defp final?(_), do: false

  @doc """
  Forget the cached state of `repo` (tests). A refresh that is running is joined first (the refresh children, then the pass
  of `Samen.Kms.Binding.Refresher`, which stops watching the repo), so a state read before the reset is not remembered after
  it and no later pass reads it again.
  """
  @spec reset(module()) :: :ok
  def reset(repo) do
    if Process.whereis(@sup), do: await_idle()
    Samen.Kms.Binding.Refresher.unwatch(repo)
    cell = cell(repo)
    for slot <- 1..@slots, do: :atomics.put(cell, slot, 0)
    :persistent_term.erase({__MODULE__, :value, repo})
    :ok
  end

  @doc "Wait until no refresh child is running (tests: a deterministic join, no sleeping)."
  @spec await_idle() :: :ok
  def await_idle do
    for pid <- Task.Supervisor.children(@sup) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    :ok
  end

  # `config :samen_core, :kms_binding_ttl_ms` is the test seam of the age
  defp stale?(read_at), do: System.monotonic_time(:millisecond) - read_at >= ttl_ms()

  @doc "How old a cached state may be before it is read again, in milliseconds (the interval of `Samen.Kms.Binding.Refresher`)."
  @spec ttl_ms() :: non_neg_integer()
  def ttl_ms, do: seam(:kms_binding_ttl_ms, @ttl_ms)

  @doc "Whether the cached state of `repo` is missing, failed or can still change (`Samen.Kms.Binding.Refresher` reads those again)."
  @spec refresh_due?(module()) :: boolean()
  def refresh_due?(repo) do
    cell = cell(repo)

    case :atomics.get(cell, 2) do
      1 -> not final?(:persistent_term.get({__MODULE__, :value, repo}))
      _not_held_or_failed -> true
    end
  end

  defp cell(repo) do
    key = {__MODULE__, :cell, repo}

    case :persistent_term.get(key, nil) do
      nil ->
        cell = :atomics.new(@slots, signed: true)
        :persistent_term.put(key, cell)
        cell

      cell ->
        cell
    end
  end
end
