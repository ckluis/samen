defmodule Samen.Kms.StoreCheck do
  @moduledoc false
  # Whether the tables of the managed key store (`Samen.Kms.StoreSchema`, ADR-057) are what the framework laid, and whether nothing
  # but the store can reach them: the engine of `mix samen.verify.kms_store`. It reads the catalog of the database only, never a
  # row of a key table.
  #
  # A finding is one line. The rules:
  #
  #   * the tables equal the committed snapshot: the checks and triggers that keep an erasure on record are there and enabled;
  #   * no rewrite rule is on them;
  #   * they are in no publication: a wrapped key in a change stream is a copy no erasure reaches;
  #   * the catalog has no row for them, and no Ash resource reads one.

  alias Samen.Kms.StoreSchema
  alias Samen.Schema.{Diff, Introspect, Snapshot}

  @doc "`:not_installed` for a database without the component, else the findings (`[]` when there are none)."
  @spec run(module(), [module()]) :: :not_installed | [String.t()]
  def run(repo, resources) do
    tables = StoreSchema.tables()
    present = Enum.filter(tables, &MapSet.member?(Introspect.table_names(repo), &1))

    case {StoreSchema.installed(repo), present} do
      {0, []} -> :not_installed
      {0, _} -> ["#{Enum.join(present, ", ")}: the table exists, and samen_schema_version has no row for #{StoreSchema.id()}"]
      {version, _} -> shape(repo, tables, version) ++ published(repo, tables) ++ catalogued(repo, tables) ++ resources(resources, tables)
    end
  end

  defp shape(repo, tables, version) do
    expected = Snapshot.load!(version, StoreSchema.id())
    # a database at an earlier version has the tables of that version
    differences = Diff.compare(expected, Introspect.snapshot(repo, Map.keys(expected)))

    Enum.map(differences, &Diff.format/1) ++
      for(table <- tables, {rule, _definition} <- Introspect.rules(repo, table), do: "#{table}: the rewrite rule #{rule} is not the framework's")
  end

  defp published(repo, tables) do
    sql = "SELECT tablename, pubname FROM pg_publication_tables WHERE schemaname = current_schema() AND tablename = ANY($1) ORDER BY 1, 2"
    for [table, publication] <- repo.query!(sql, [tables]).rows, do: "#{table}: the publication #{publication} sends it out of the database"
  end

  defp catalogued(repo, tables) do
    case repo.query!("SELECT to_regclass('tam_table') IS NOT NULL").rows do
      [[true]] ->
        for [table] <- repo.query!("SELECT tam_table_name FROM tam_table WHERE tam_table_name = ANY($1) ORDER BY 1", [tables]).rows,
            do: "#{table}: the catalog lists it"

      [[false]] ->
        []
    end
  end

  defp resources(resources, tables) do
    for resource <- resources, table = AshPostgres.DataLayer.Info.table(resource), table in tables, do: "#{table}: the resource #{inspect(resource)} reads it"
  end
end
