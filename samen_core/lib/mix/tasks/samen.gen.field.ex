defmodule Mix.Tasks.Samen.Gen.Field do
  @shortdoc "Add one field to a generated resource: module, migration, catalog, screens and test."

  @moduledoc """
  `mix samen.gen.field` adds one field to a resource that `mix samen.gen.resource` made.

      mix samen.gen.field Invoice paid_on:date
      mix samen.gen.field Crm.Invoice reviewer_email:email:vault --description "Who checks the bill before it is sent."

  The field is written as for `mix samen.gen.resource`: `name:type[:values|:Target][:required][:vault][:clear][:default=X]`.
  See there for the types and for the rules on personal data.

  It edits the resource and, when the app has the generated list, page and form, those three; it writes a migration and a
  test. All edits are computed first. When a file no longer has the lines the generator writes, or has them more than once,
  the command names the file and the line, and changes nothing.

  The migration only adds: the column is empty or holds the default. A `:required` field without a default needs a table
  without entries: the command asks the app's database, and the migration asks again wherever it runs.

  Then run `mix ecto.migrate`, `mix samen.catalog.dump --output schema.dict.json` and `mix test`.

  ## Options

    * `--description` (optional): what the field holds, for the catalog. Default: a sentence made of its type and rules.
    * `--no-live` (optional): leave the screens alone.
    * `--app-dir` (optional): the app's root. Defaults to the current directory.
  """

  use Mix.Task

  alias Samen.Gen.{Field, FieldSpec}

  @switches [description: :string, live: :boolean, app_dir: :string]

  @impl Mix.Task
  def run(argv) do
    {opts, args} = Samen.Gen.Args.parse!("samen.gen.field", argv, @switches, fn _ -> true end)

    {name, spec} =
      case args do
        [name, spec] -> {name, spec}
        _ -> Mix.raise("mix samen.gen.field: write the resource and one field, for example `mix samen.gen.field Invoice paid_on:date`. Nothing was written.")
      end

    app_dir = Path.expand(opts[:app_dir] || File.cwd!())
    field = %{FieldSpec.parse!(spec) | description: opts[:description]}
    plan = Field.plan!(app_dir, name, field, live: Keyword.get(opts, :live, true), rows: &rows(app_dir, &1))
    :ok = Field.write!(app_dir, plan)

    for note <- plan.notes ++ List.wrap(FieldSpec.clear_text_note([plan.field])), do: Mix.shell().info("samen.gen.field: " <> note)

    Mix.shell().info(
      "samen.gen.field: added #{field.name} to #{plan.resource.module}:\n" <>
        Enum.map_join(plan.files, "", fn {rel, _} -> "  #{rel}\n" end) <>
        "Run `mix ecto.migrate && mix samen.catalog.dump --output schema.dict.json && mix test`."
    )

    :ok
  end

  # Whether the table has entries. A table that is not there yet has none: its own migration has not run here.
  defp rows(app_dir, table) do
    if app_dir == File.cwd!() do
      Mix.Task.run("app.config")
      [repo | _] = Mix.Ecto.parse_repo([])

      case Ecto.Migrator.with_repo(repo, &has_rows(&1, table)) do
        {:ok, answer, _} -> answer
        {:error, reason} -> {:error, inspect(reason)}
      end
    else
      {:error, "run the command in the app's own directory"}
    end
  end

  defp has_rows(repo, table) do
    with {:ok, %{rows: [[name]]}} when is_binary(name) <- repo.query("SELECT to_regclass($1)::text", [table]),
         {:ok, %{rows: [[any?]]}} <- repo.query("SELECT EXISTS (SELECT 1 FROM #{table})") do
      {:ok, any?}
    else
      {:ok, %{rows: [[nil]]}} -> {:ok, false}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end
end
