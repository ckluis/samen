defmodule Samen.SchemaScratch do
  @moduledoc """
  Test infra for `Samen.Schema` (ADR-055): a scratch database with its own repo, the catalog tables a kernel step
  writes rows into, and a runner that applies delegate migrations through `Ecto.Migrator` the way a host's deploy does.
  The scratch database is created and dropped through `Samen.TestDb` (never a database this module did not create).
  """

  defmodule Repo do
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  defmodule CatalogPrereq do
    use Samen.Migration

    def up, do: create_catalog_tables()
    def down, do: :ok
  end

  @prereq_version 20_300_101_000_000

  # The test host's own migrations end with its kernel delegate (ADR-055). The adoption tests build the host WITHOUT it
  # (what a host looked like before) and then run a delegate of their own.
  @host_migrations Path.expand("../../priv/test_repo/migrations", __DIR__)
  @host_delegate_version 20_261_201_100_000

  @doc "Run the test host's copied migrations, stopping before its kernel delegate."
  def migrate_host!(repo \\ Repo), do: migrate(repo, @host_migrations, :up, to_exclusive: @host_delegate_version)

  @doc "The role a delegate's `otp_app: :samen_core` derives: the scratch repo connects as the test repo's user."
  def role, do: Keyword.fetch!(SamenCore.TestRepo.config(), :username)

  @doc """
  `setup_all`: create a scratch database named for `label`, start `Repo` on it (supervised by the module) and register
  the database's cleanup.
  """
  def start_all!(label) do
    base = SamenCore.TestRepo.config()
    db = "#{Keyword.fetch!(base, :database)}_scratch_#{label}_#{:rand.uniform(1_000_000)}"
    config = base |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 5) |> Keyword.put(:database, db)
    # each test builds its schema anew: a plan prepared for the former one must not be used again
    config = Keyword.put(config, :prepare, :unnamed)

    :ok = Samen.TestDb.reset!(config)
    previous_role = Application.fetch_env(:samen_core, :aud_event_app_role)
    Application.put_env(:samen_core, :aud_event_app_role, role())

    ExUnit.Callbacks.on_exit(fn ->
      case previous_role do
        {:ok, value} -> Application.put_env(:samen_core, :aud_event_app_role, value)
        :error -> Application.delete_env(:samen_core, :aud_event_app_role)
      end

      # a boot check of this repo made the refresher watch it; its database is gone from here on
      Samen.Kms.Binding.reset(Repo)
      Samen.TestDb.drop!(config)
    end)

    ExUnit.Callbacks.start_supervised!({Repo, config})
    config
  end

  @doc "Per test: wipe the schema, then (unless `catalog?: false`) lay the catalog tables a kernel step writes rows into."
  def reset!(opts \\ []) do
    Repo.query!("DROP SCHEMA public CASCADE")
    Repo.query!("CREATE SCHEMA public")
    if Keyword.get(opts, :catalog?, true), do: migrate(Repo, [{@prereq_version, CatalogPrereq}])
    :ok
  end

  @doc "Apply `[{version, module}]` (or run `dir`) in `direction` against `repo`, tolerating a module compiled twice."
  def migrate(repo, source, direction \\ :up, opts \\ []) do
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      opts = if Keyword.has_key?(opts, :to_exclusive), do: opts, else: Keyword.put_new(opts, :all, true)
      Ecto.Migrator.run(repo, source, direction, [log: false, migration_lock: false] ++ opts)
    after
      Code.put_compiler_option(:ignore_module_conflict, previous || false)
    end
  end

  @doc "The table of a later step (V13) that writing a contact or a billing customer needs, for a test that writes them into an older database."
  def fingerprints! do
    Repo.query!("CREATE TABLE pii_lookup (subject_id UUID, field TEXT, org_id UUID NOT NULL, fingerprints TEXT[], updated_at TIMESTAMPTZ NOT NULL, PRIMARY KEY (subject_id, field))")
    :ok
  end

  @doc "Every base table of the scratch database's schema, as `Samen.Schema.Introspect` shapes (the whole database at a glance)."
  def everything(repo \\ Repo) do
    names = Samen.Schema.Introspect.table_names(repo) |> MapSet.to_list()
    Samen.Schema.Introspect.snapshot(repo, names, app_role: role())
  end
end
