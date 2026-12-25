defmodule Mix.Tasks.Samen.Gen.Indexes do
  @shortdoc "Write the migration that adds the (org_id, <keyset sort>, id) index to every org-scoped resource."

  @moduledoc """
  `mix samen.gen.indexes` — generate the retrofit migration for the tenant-index contract
  (ARCH-4, `Samen.Indexing`). Run it inside a host app (or an existing generated app) whose
  tables predate the contract, OR whose resources changed `keyset_sort` since the last run: it
  lists the index each org-scoped resource of the app's `:ash_domains` still lacks as a LITERAL
  `{table, columns, index name}` tuple — never a resource module — so an applied migration
  never changes meaning when a resource changes later. The index name carries the sort column,
  so a changed `keyset_sort` is a NEW name and this migration builds the new index
  (`CREATE INDEX CONCURRENTLY IF NOT EXISTS`, the repo's non-blocking carve-out
  `Samen.Migration.concurrent_index/3`, safe on a table that already holds tenant data; a
  same-named INVALID leftover of a failed build is dropped first). The old index is NOT dropped
  here: once the verifier is green, drop it in a follow-up (contract-phase) migration.

  It asks the app's database, so run it on a migrated one. A resource is left out when its table has the
  index, when a migration that has not run yet names it, or when the table does not exist yet (the
  task says so: migrate, then run it again). So this migration's rollback drops only indexes it built,
  never one of an earlier migration, nor one a framework migration also creates with the table
  (`Samen.Replay.Migration`). When nothing is missing it writes nothing.

  A re-run never collides with an earlier migration: the module name carries the timestamp, and so
  does the file name once the app has an `org_keyset_indexes` migration (Ecto refuses two migrations
  with one name, module or version).

  A freshly generated app does not need this: `mix samen.gen.app` creates the indexes inside
  the table-creating migrations (`create_org_keyset_indexes/1`).

  ## Usage

      mix samen.gen.indexes [--out path] [--timestamp 20261114100000] [--domain MyApp.Crm …]

  `--domain` (repeatable) replaces the app's `:ash_domains` (a test-fixture app, or one scope).
  `--out` defaults to the repo's migrations path; `--timestamp` pins the file name and module
  (tests, and the committed host migrations).
  """
  use Mix.Task

  @created_with_table [Samen.Replay.Session, Samen.Replay.Frame, Samen.AI.ModelCall, Samen.AI.EvalDataset]

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!("samen.gen.indexes", argv, [out: :string, timestamp: :string, domain: :keep])
    Mix.Task.run("app.config")
    Mix.Task.run("compile")

    otp_app = Mix.Project.config()[:app]
    domains =
      case Keyword.get_values(opts, :domain) do
        [] -> Application.get_env(otp_app, :ash_domains, [])
        names -> Enum.map(names, &Module.concat([&1]))
      end

    {resources, unclassified} = Samen.Indexing.org_scoped(domains)

    # Resources the host declared unmounted (`config :<app>, :index_unmounted`) have no table to index.
    unmounted = otp_app |> Application.get_env(:index_unmounted, %{}) |> Map.new()

    for {resource, reason} <- Enum.sort(unmounted), resource in resources do
      Mix.shell().info("samen.gen.indexes: skipping #{inspect(resource)} — declared unmounted: #{reason}")
    end

    resources = Enum.reject(resources, &Map.has_key?(unmounted, &1))

    if unclassified != [] do
      Mix.raise(
        "mix samen.gen.indexes: cannot inspect " <>
          Enum.map_join(unclassified, "; ", fn {_r, reason} -> reason end)
      )
    end

    if resources == [], do: Mix.raise("mix samen.gen.indexes: no org-scoped resources in #{inspect(domains)}")

    repo = AshPostgres.DataLayer.Info.repo(hd(resources), :read)
    out_dir = Keyword.get(opts, :out) || Ecto.Migrator.migrations_path(repo)
    timestamp = Keyword.get(opts, :timestamp) || Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")

    case lacking(repo, resources, out_dir) do
      [] ->
        Mix.shell().info("samen.gen.indexes: every table has its index — nothing written")
        nil

      lacking ->
        path = Path.join(out_dir, file_name(out_dir, timestamp))
        File.mkdir_p!(out_dir)
        File.write!(path, render(repo, lacking, timestamp))
        Mix.shell().info("samen.gen.indexes: wrote #{path} (#{length(lacking)} resources)")
        path
    end
  end

  # Ecto compares the part of a file name after the version, so a second migration needs another one.
  defp file_name(out_dir, timestamp) do
    taken? = out_dir |> Path.join("*_org_keyset_indexes.exs") |> Path.wildcard() |> Enum.any?()
    if taken?, do: "#{timestamp}_org_keyset_indexes_#{timestamp}.exs", else: "#{timestamp}_org_keyset_indexes.exs"
  end

  # The resources whose index neither the database has nor a migration still to run builds.
  defp lacking(repo, resources, out_dir) do
    result =
      Ecto.Migrator.with_repo(repo, fn repo ->
        waiting = waiting_migrations(repo, out_dir)
        Enum.filter(resources, &lacks_index?(repo, &1, waiting))
      end)

    case result do
      {:ok, lacking, _apps} -> lacking
      {:error, reason} -> Mix.raise("mix samen.gen.indexes: cannot start #{inspect(repo)}: #{inspect(reason)}")
    end
  end

  defp lacks_index?(repo, resource, waiting) do
    with {:ok, spec} <- Samen.Indexing.spec(resource),
         {:table, true} <- {:table, table?(repo, spec)},
         {:ok, indexes} <- Samen.Indexing.live_indexes(repo, spec.schema, spec.table) do
      not Enum.any?(indexes, &Samen.Indexing.serves?(&1, spec)) and not String.contains?(waiting, inspect(spec.name))
    else
      {:table, false} ->
        Mix.shell().info("samen.gen.indexes: skipping #{inspect(resource)} — its table is not in the database yet; migrate, then run this again")
        false

      {:error, reason} ->
        Mix.raise("mix samen.gen.indexes: cannot inspect #{inspect(resource)}: #{reason}")
    end
  end

  defp table?(repo, spec), do: repo.query!("SELECT to_regclass($1) IS NOT NULL", [~s("#{spec.schema}"."#{spec.table}")]).rows == [[true]]

  # The text of the migrations in `out_dir` the database has not run.
  defp waiting_migrations(repo, out_dir) do
    source = Keyword.get(repo.config(), :migration_source, "schema_migrations")

    ran =
      if repo.query!("SELECT to_regclass($1) IS NOT NULL", [source]).rows == [[true]],
        do: MapSet.new(repo.query!(~s(SELECT version FROM "#{source}")).rows, &hd/1),
        else: MapSet.new()

    for path <- Path.wildcard(Path.join(out_dir, "*.exs")),
        {version, "_" <> _} <- [Integer.parse(Path.basename(path))],
        version not in ran,
        into: "",
        do: File.read!(path)
  end

  @doc """
  The migration source for `resources` on `repo` at `timestamp` (pure; the test pins its shape).
  Raises when a resource's index cannot be derived. `opts[:keyset_sorts]`: see
  `Samen.Indexing.spec/2` (tests only).
  """
  @spec render(module(), [module()], String.t(), keyword()) :: String.t()
  def render(repo, resources, timestamp, opts \\ []) do
    entries =
      resources
      |> Enum.map(fn resource ->
        {:ok, spec} = Samen.Indexing.spec(resource, Keyword.take(opts, [:keyset_sorts]))
        {resource, spec}
      end)
      |> Enum.sort_by(fn {resource, _} -> inspect(resource) end)

    # A framework migration (`Samen.Replay.Migration`) builds its own tables' indexes when it
    # creates them; this migration still builds them for a host whose tables predate that, but
    # its `down` must not drop what another migration owns.
    {owned, own} = Enum.split_with(entries, fn {resource, _} -> resource in @created_with_table end)
    list = render_entries(own)
    owned_list = render_entries(owned)

    """
    defmodule #{inspect(repo)}.Migrations.OrgKeysetIndexes#{timestamp} do
      @moduledoc \"\"\"
      ARCH-4 — the tenant keyset index `(org_id, <keyset sort>, id)` on every org-scoped table, so an
      `org_id = $1 ORDER BY <sort>, id LIMIT n` page (`Samen.Web.Reads`) is an index scan, not a
      sequential scan. Generated by `mix samen.gen.indexes`; the shape is `Samen.Indexing`'s.

      The table, columns and index name are LITERAL: this migration means the same thing forever. A
      later change of a resource's `keyset_sort` is a new index name — run `mix samen.gen.indexes`
      again for a new migration, and drop the old index in a follow-up migration.

      Built `CONCURRENTLY` (no write lock on a populated table, hence `@disable_ddl_transaction true`
      and no `catalog_sync` — an index is not a catalogued object). Idempotent (`IF NOT EXISTS`); an
      INVALID leftover of the same name is dropped before the build.
      \"\"\"
      use Samen.Migration, phase: :expand
      @disable_ddl_transaction true
      @disable_migration_lock true

      @indexes [
    #{list}
      ]

      # Tables whose own creating migration also builds the index: built here when missing,
      # never dropped by this migration's `down`.
      @created_with_table [
    #{owned_list}
      ]

      def up, do: create_org_keyset_indexes(@indexes ++ @created_with_table, concurrently: true)
      def down, do: drop_org_keyset_indexes(@indexes, concurrently: true)
    end
    """
  end

  defp render_entries(entries) do
    Enum.map_join(entries, ",\n", fn {resource, spec} ->
      "    # #{inspect(resource)}\n    {#{inspect(spec.table)}, #{inspect(spec.columns)}, #{inspect(spec.name)}}"
    end)
  end
end
