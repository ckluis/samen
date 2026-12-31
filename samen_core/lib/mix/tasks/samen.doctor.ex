defmodule Mix.Tasks.Samen.Doctor do
  @shortdoc "Config-only environment preflight: one readiness table, zero network calls."

  @moduledoc """
  `mix samen.doctor` — the environment preflight (T189, WS-L). Prints ONE readiness
  table over the foundry's pluggable adapter seams, built **entirely from configuration** —
  it never dials a vendor, never opens a socket, never touches Postgres.

  ## Config-only, by construction (INV-4 / NARROWED scope)

  This task calls `Mix.Task.run("app.config")` and nothing else — config is loaded (so
  `Application.get_env/3` resolves), but the OTP application supervision tree is never
  started (`app.start` is never invoked). No `Ecto.Repo`, no `Oban`, no HTTP client, no
  socket of any kind comes up as a side effect of running this task. Contrast this
  deliberately with `Samen.Web.Readiness.check/1` (the generated app's live `/readyz`
  probe): that module DOES dial out — `SELECT 1` against Postgres, a live KMS `attest/1`
  read, a running `Oban.config/1` — because it is a runtime liveness check for a booted
  host. `mix samen.doctor` is the opposite: a preflight you run before anything is
  booted, so it MUST NOT require anything to be reachable. It asks each adapter's
  behaviour "are you configured?", never "are you reachable?".

  The **keystore-adapter check** is the sharpest version of this distinction: it never
  calls `Samen.Kms.unwrap/1`, `attest/1`, or any other vendor-shaped callback. It only
  asks the configured module, via the documented `__kms_skeleton__?/0` self-declaration
  marker (the same convention `Samen.Kms.assert_prod_adapter_ready!/1` dispatches on,
  `samen/kms.ex:169`), whether it declares itself an unimplemented skeleton. That is a
  **behaviour-dispatched, config-only** check — dispatched on the adapter's own declared
  shape, not a hardcoded module denylist, and it never reaches the network.

  The one exception to "configured, not reachable" is the key directory of the file-backed store: its read-only
  `store_status/0` reads the file metadata of the configured directory on this machine (it opens no key, writes nothing
  and never touches the network). This task runs in its own process, which holds no pin of the directory a running app
  verified at start, so it answers what a separate process can know about the configured directory: `NOT READY` when its
  `master.key` is not 32 bytes; in a production build also when `master.key` or `subjects/` is missing; in development
  also when `master.key` is missing beside subject keys (a development directory with no subject key and no `master.key`
  reads as created on first use). A directory replaced or renamed under a running app is found by that
  running node (`/readyz`, the key store's own answers).

  ## `--db`: the one row that reads the database (ADR-055)

  `mix samen.doctor --db` additionally starts the app's repo and adds rows (`kms_store_binding`: whether the database is bound to its key store, `Samen.Kms.Binding.describe/1`; `kms_restore`, for a key store kept in the database: whether this database is the one on record,
  `Samen.Kms.Fingerprint`; `kms_import`, while the key directory of an import still exists; and `kms_recorded_lost`, when an
  operator has recorded subject keys lost: the number): `kernel_schema` (`ready (version n)` or
  `NOT READY` with the component, the versions it has and needs, the command and the upgrade-guide step:
  `Samen.Schema.Status.check/1`) and, when the app role is a superuser or owns `aud_chain`, `append_only_role` (the
  append-only REVOKE cannot bind that role); with row-level security switched on, `row_security` (`Samen.RowSecurity.Check`). A key store kept in the database (`Samen.Kms.DatabaseBacked`, ADR-057) is
  checked only here: its `kms` row says what the start of the app would say. Without `--db` this task stays config-only and prints a note saying the
  database was not checked.

  Explicitly OUT OF SCOPE: the Postgres AI-embeddings extension pre-migration check.
  That belongs to T140 (`backlog.yaml:148`) — this task does not check, mention, or probe
  it in any form; taking that on here would be scope creep onto another item's work.

  ## The adapter-configuration walk

  First the app's repo (`repo`: `config :samen_core, :repo`, and any part key that names another one, `Samen.Repo`), then
  four pluggable seams, each with the same "adapter/0 defaults to a working local
  implementation" shape (`Samen.Auth.Hasher`'s moduledoc names this pattern explicitly):

    * `:kms` — `Samen.Kms.adapter/0` (default `Samen.Kms.FileBacked`)
    * `:anchor` — `Samen.Anchor.adapter/0` (default `Samen.Anchor.LocalWorm`)
    * `:auth_hasher` — `Samen.Auth.Hasher.adapter/0` (default `Samen.Auth.Hasher.Pbkdf2`)
    * `:delivery_provider` — `Application.get_env(:samen_core, :delivery_provider)`, no
      built-in default (ADR-014's honest "nothing wired" `nil`)

  For `:delivery_provider`, when an entry IS configured, the walk calls the adapter
  module's own `configured?/1` callback — a **pure presence check** over the config map
  (every shipped ESP adapter's `configured?/1` only checks for the presence of keys like
  `:api_key`/`:secret_key`, per `Samen.Delivery.Provider`'s ADR-014/038 contract; it is
  never `deliver/2`, never a live send). A malformed entry is reported as
  `"misconfigured"` rather than raising — this task never crashes a preflight run.

  ## Fail-honest table (never a green row it did not earn)

  Every row is one of: `ready` (a working default or a self-declared non-skeleton
  adapter), `NOT READY: <cause>` (KMS only: the adapter's read-only `store_status/0` says the configured key store
  cannot be vouched for, for example a key directory without `master.key` or `subjects/`), `skeleton (not production-ready)`
  (KMS only, behaviour-dispatched),
  `configured` / `not configured` (delivery provider), or `misconfigured` (malformed
  entry). An unconfigured plane is reported as unconfigured — never printed green.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [db: :boolean, repo: :string])

    # Config only. Deliberately NEVER `Mix.Task.run("app.start")` — that would boot the
    # supervision tree (Repo/Oban/etc). No process starts here, so no socket can open (only `--db` starts the repo).
    Mix.Task.run("app.config")

    if opts[:db] do
      {:ok, _} = Application.ensure_all_started(:ecto_sql)
      {:ok, _} = Application.ensure_all_started(:postgrex)
      repo = Mix.Tasks.Samen.Schema.Status.resolve_repo(opts)
      Mix.Tasks.Samen.Schema.Status.start_repo!(repo)
      Mix.shell().info(format_table(report(repo: repo)))
    else
      Mix.shell().info(format_table(report()))
      Mix.shell().info(not_checked_note())
    end
  end

  @doc "The line printed under a config-only table: the database was not read."
  @spec not_checked_note() :: String.t()
  def not_checked_note,
    do: "kernel schema: not checked (this table is config-only); run `mix samen.doctor --db` or `mix samen.schema.status` to read the database."

  @typedoc "One row of the readiness table."
  @type row :: %{plane: String.t(), adapter: String.t(), status: String.t()}

  @doc """
  Build the readiness rows. Config-only: `Application.get_env/3`, the adapter modules' own config-only callbacks
  (`configured?/1`, `__kms_skeleton__?/0`) and, for the file-backed key store, a read of the key directory's file
  metadata (`Samen.Kms.store_status/0`) — never a behaviour callback that could touch a vendor or the
  network. Exported (not `defp`) so tests can assert on the data directly.
  """
  @spec report(keyword()) :: [row()]
  def report(opts \\ []) do
    [
      repo_row(),
      kms_row(Keyword.get(opts, :repo)),
      anchor_row(),
      auth_hasher_row(),
      delivery_provider_row()
    ] ++ database_rows(Keyword.get(opts, :repo))
  end

  # The app's one repo key. A part key naming another repo is valid (it wins for its part), so it is told, not refused.
  defp repo_row do
    repo = Application.get_env(:samen_core, :repo)

    status =
      case {repo, Samen.Repo.differing()} do
        {nil, _} -> "not configured (`config :samen_core, :repo, MyApp.Repo`); the repo keys of the parts are used"
        {_, []} -> "ready"
        {_, others} -> "ready; other keys name another repo: " <> Enum.map_join(others, ", ", fn {k, r} -> "#{inspect(k)} (#{inspect(r)})" end)
      end

    %{plane: "repo", adapter: inspect(repo), status: status}
  end

  # Only with a repo (`--db`): the kernel schema version and the role the append-only REVOKE cannot bind.
  defp database_rows(nil), do: []

  defp database_rows(repo) do
    schema =
      case Samen.Schema.Status.check(repo) do
        {:ok, %{have: have}} -> %{plane: "kernel_schema", adapter: inspect(repo), status: "ready (version #{have})"}
        {:error, reason} -> %{plane: "kernel_schema", adapter: inspect(repo), status: "NOT READY: " <> Samen.Schema.Status.describe(reason)}
      end

    role =
      case Samen.Schema.Status.append_only_limitation(repo) do
        nil -> []
        limitation -> [%{plane: "append_only_role", adapter: inspect(repo), status: limitation}]
      end

    [schema | role] ++ row_security_rows(repo) ++ binding_rows(repo) ++ restore_rows(repo) ++ import_rows() ++ recorded_lost_rows(repo)
  end

  # Only with the second lock switched on (ADR-066): whether every table has it, and whether it binds the user connected with.
  defp row_security_rows(repo) do
    if Samen.RowSecurity.enabled?(), do: [%{plane: "row_security", adapter: inspect(repo), status: Samen.RowSecurity.Check.describe(repo)}], else: []
  rescue
    e -> [%{plane: "row_security", adapter: inspect(repo), status: "NOT READ: #{inspect(e.__struct__)}"}]
  end

  # The key store binding (`Samen.Kms.Binding`): always a row, read now (the doctor is not a request path).
  defp binding_rows(repo) do
    status =
      try do
        Samen.Kms.Binding.describe(Samen.Kms.Binding.state(repo))
      rescue
        e -> "NOT READ: #{inspect(e.__struct__)}"
      end

    [%{plane: "kms_store_binding", adapter: inspect(repo), status: status}]
  end

  # Only for a key store that is restored with the database: whether this one is the one on record (`Samen.Kms.Fingerprint`).
  defp restore_rows(repo) do
    adapter = Samen.Kms.adapter()

    if Samen.Kms.answers?(adapter, :restore_state, 0),
      do: [%{plane: "kms_restore", adapter: inspect(repo), status: Samen.Kms.Fingerprint.describe(adapter.restore_state())}],
      else: []
  end

  # Only while the key directory of an import still holds keys (`Samen.Kms.Move`).
  defp import_rows do
    with Samen.Kms.DatabaseBacked <- Samen.Kms.adapter(),
         line when is_binary(line) <- Samen.Kms.Move.Command.doctor(Application.get_env(:samen_core, :vault_repo)) do
      [%{plane: "kms_import", adapter: inspect(Samen.Kms.DatabaseBacked), status: line}]
    else
      _nothing_open -> []
    end
  rescue
    e -> [%{plane: "kms_import", adapter: inspect(Samen.Kms.DatabaseBacked), status: "NOT READ: #{inspect(e.__struct__)}"}]
  end

  # Only when an operator has recorded keys lost: the number, as a row (not a failure: a recorded loss is not an outage).
  defp recorded_lost_rows(repo) do
    case Samen.Vault.recorded_lost_count(repo) do
      0 -> []
      n -> [%{plane: "kms_recorded_lost", adapter: inspect(repo), status: "#{n} subject keys recorded lost"}]
    end
  rescue
    e -> [%{plane: "kms_recorded_lost", adapter: inspect(repo), status: "NOT READ: #{inspect(e.__struct__)}"}]
  end

  # --- the adapter-configuration walk -------------------------------------------------

  defp anchor_row do
    adapter = Samen.Anchor.adapter()
    %{plane: "anchor", adapter: inspect(adapter), status: "ready"}
  end

  defp auth_hasher_row do
    adapter = Samen.Auth.Hasher.adapter()
    %{plane: "auth_hasher", adapter: inspect(adapter), status: "ready"}
  end

  defp delivery_provider_row do
    case Application.get_env(:samen_core, :delivery_provider) do
      nil ->
        cond do
          # a provider the app wired through the per-worker config sends mail (the chokepoint falls back to it), so the
          # row names it, even when `:mail_declared_none` is also set
          adapter = Samen.Delivery.Lifecycle.EmailWorker.resolve_adapter() ->
            %{plane: "delivery_provider", adapter: inspect(adapter), status: "configured by the app (per-worker config)"}

          Application.get_env(:samen_core, :mail_declared_none) == true ->
            %{plane: "delivery_provider", adapter: "(none)", status: "mail: declared none"}

          true ->
            %{plane: "delivery_provider", adapter: "(none)", status: "not configured"}
        end

      {module, config} when is_atom(module) and is_map(config) ->
        status = delivery_configured_status(module, config)
        %{plane: "delivery_provider", adapter: inspect(module), status: status}

      other ->
        %{plane: "delivery_provider", adapter: inspect(other), status: "misconfigured"}
    end
  end

  # Pure presence check only — `configured?/1` per the `Samen.Delivery.Provider`
  # contract never performs I/O. Never calls `deliver/2` or any other callback.
  defp delivery_configured_status(module, config) do
    if Code.ensure_loaded?(module) and function_exported?(module, :configured?, 1) do
      if module.configured?(config), do: "configured", else: "configured (missing creds)"
    else
      "misconfigured (no configured?/1)"
    end
  rescue
    _ -> "misconfigured (configured?/1 raised)"
  end

  # --- the behaviour-dispatched keystore-adapter check --------------------------------

  defp kms_row(repo) do
    adapter = Samen.Kms.adapter()

    status =
      cond do
        kms_skeleton?(adapter) -> "skeleton (not production-ready)"
        # a key store that has something to check once the database is up (`c:Samen.Kms.start_check/1`): the managed one
        repo == nil and Samen.Kms.answers?(adapter, :start_check, 1) -> "not checked: this key store is in the database (run `mix samen.doctor --db`)"
        true -> kms_store_status(adapter)
      end

    %{plane: "kms", adapter: inspect(adapter), status: status}
  end

  # What the start of the app would say, in full, for a store that has a start check; else the adapter's own read-only health check
  # (`Samen.Kms.store_status/0`): for the file-backed store the file metadata
  # of the key directory on this machine, never a network call, a key read or a write.
  defp kms_store_status(adapter) do
    case if(Samen.Kms.answers?(adapter, :start_check, 1), do: adapter.start_check([]), else: Samen.Kms.store_status(adapter)) do
      :ok -> "ready"
      {:error, _cause, text} -> "NOT READY: " <> text
      {:error, cause} -> "NOT READY: " <> Samen.Kms.describe_store_status(cause)
    end
  rescue
    e -> "NOT READY: the adapter's store_status raised #{inspect(e.__struct__)}"
  catch
    kind, _reason -> "NOT READY: the adapter's store_status #{kind}"
  end

  # Dispatches on the adapter's OWN self-declaration — the same marker convention
  # `Samen.Kms.assert_prod_adapter_ready!/1` uses (kms.ex:227-234). Never calls
  # `unwrap/1`, `attest/1`, `generate_subject_key/1`, or any other vendor-shaped
  # callback — only the zero-arg marker getter, if the adapter chooses to export it.
  defp kms_skeleton?(adapter) when is_atom(adapter) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, :__kms_skeleton__?, 0) and
      adapter.__kms_skeleton__?()
  end

  defp kms_skeleton?(_), do: false

  # --- table rendering ------------------------------------------------------------------

  @spec format_table([row()]) :: String.t()
  def format_table(rows) do
    plane_w = width(rows, :plane, "PLANE")
    adapter_w = width(rows, :adapter, "ADAPTER")
    status_w = width(rows, :status, "STATUS")

    header = pad("PLANE", plane_w) <> "  " <> pad("ADAPTER", adapter_w) <> "  " <> "STATUS"
    sep = String.duplicate("-", plane_w) <> "  " <> String.duplicate("-", adapter_w) <> "  " <> String.duplicate("-", status_w)

    body =
      Enum.map(rows, fn %{plane: plane, adapter: adapter, status: status} ->
        pad(plane, plane_w) <> "  " <> pad(adapter, adapter_w) <> "  " <> status
      end)

    Enum.join(["samen.doctor — environment preflight (config-only, no network)", header, sep | body], "\n")
  end

  defp width(rows, key, label) do
    rows
    |> Enum.map(&String.length(Map.fetch!(&1, key)))
    |> Enum.max(fn -> 0 end)
    |> max(String.length(label))
  end

  defp pad(str, width), do: String.pad_trailing(str, width)
end
