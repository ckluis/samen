defmodule Mix.Tasks.Samen.Abbrev.Extract do
  @shortdoc "Give an app an abbrev registry of its own, with the rows it has in a shared one."

  @moduledoc """
  `mix samen.abbrev.extract` writes `priv/abbrev_registry.json` of one app (ADR-062, upgrade step D85): every row the app has in the
  registry it shared, and no other. The database is not touched, and neither is the registry it reads.

      mix samen.abbrev.extract --from <old samen tree>/samen_core/priv/abbrev_registry.json --owner MyApp

  Then the app says where its file is, in `config/config.exs`:

      config :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)

  Options:

    * `--from` (required): the registry the app's abbrevs were reserved in.
    * `--owner` (required): the app's module. Its rows are those of the module and of everything below it. Give it again for modules
      the app has under another name.
    * `--app-dir`: the app's root. Defaults to the current directory. With it the command also runs in `samen_core`, before the app
      compiles.
    * `--leave-out`: an abbrev whose row is not taken over, because its table gets another one (step D85). It takes only a prefix of
      the framework's own tables. Give it again for a second one.

  It refuses, and writes nothing, when an owner has no row; when a row has a prefix of the framework's own tables (the message names
  both owners); when the file is there already and says something else; and, run in the app, when a compiled resource of the app has no
  row. A resource that is not compiled yet is checked by the build. Run again it adds what is missing and changes nothing else.
  """

  use Mix.Task

  alias Samen.Abbrev.Extract
  alias Samen.AbbrevRegistry

  @task_name "samen.abbrev.extract"

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!(@task_name, argv, from: :string, owner: :keep, app_dir: :string, leave_out: :keep)
    from = opts[:from] || Mix.raise("mix #{@task_name}: missing required --from")
    owners = Keyword.get_values(opts, :owner)
    if owners == [], do: Mix.raise("mix #{@task_name}: missing required --owner")

    app_dir = Path.expand(opts[:app_dir] || File.cwd!())
    here? = app_dir == File.cwd!()
    to = (here? && AbbrevRegistry.app_path()) || Path.join(app_dir, "priv/abbrev_registry.json")

    try do
      {_module, app} = Samen.Gen.Post.read_app_identity!(app_dir)
      rows = Extract.rows!(from, owners, Keyword.get_values(opts, :leave_out))
      all = Extract.write!(to, to_string(app), rows, if(here?, do: Extract.compiled(Mix.Project.compile_path()), else: %{}))

      Mix.shell().info("#{@task_name}: #{map_size(rows)} rows of #{Enum.join(owners, ", ")} from #{from}; #{to} has #{map_size(all)}.")
      if not here? or AbbrevRegistry.app_path() == nil, do: Mix.shell().info(AbbrevRegistry.config_line())
    rescue
      e in [ArgumentError, RuntimeError] -> Mix.raise("mix #{@task_name}: #{Exception.message(e)}. Nothing was written.")
    end

    :ok
  end
end
