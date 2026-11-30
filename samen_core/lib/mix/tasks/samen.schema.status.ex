defmodule Mix.Tasks.Samen.Schema.Status do
  @shortdoc "Dry run: what the kernel schema delegate migration would do to this database."

  @moduledoc """
  `mix samen.schema.status` - run this BEFORE `mix ecto.migrate` when you add (or upgrade) the framework's kernel schema
  delegate migration (ADR-055, `docs/upgrade/from-v0.1.0.md` step C11). It reads the database's catalog and changes nothing.

  For each group of kernel tables it prints one line:

      absent -> will create
      matches the framework definition -> will adopt
      known variant <name> -> will converge   (then the changes the converge makes)
      differs ... -> will refuse              (then every difference)

  followed by the grant report (who owns each table, who else can reach it, and whether the app role is the table's owner or
  a superuser, which the append-only REVOKE cannot bind). The task exits non-zero when the migration would refuse.

      mix samen.schema.status
      mix samen.schema.status --repo MyApp.Repo
  """
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [repo: :string])
    Mix.Task.run("app.config")
    Samen.Schema.Status.exempt_boot_check!()
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)

    repo = resolve_repo(opts)
    start_repo!(repo)

    report = Samen.Schema.Status.dry_run(repo, app_role: app_role(repo))
    Enum.each(Samen.Schema.Status.format(report), fn line -> Mix.shell().info(line) end)

    if report.refuses?, do: exit({:shutdown, 1}), else: :ok
  end

  @doc false
  def resolve_repo(opts) do
    case Keyword.get(opts, :repo) do
      nil ->
        app = Mix.Project.config()[:app]

        case Application.get_env(app, :ecto_repos, []) do
          [repo | _] -> repo
          [] -> Application.get_env(:samen_core, :verify_repo) || Mix.raise("no repo: pass --repo MyApp.Repo")
        end

      repo ->
        Module.concat([repo])
    end
  end

  @doc false
  def start_repo!(repo) do
    config = repo.config() |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 2)

    case repo.start_link(config) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      {:error, reason} -> Mix.raise("cannot start #{inspect(repo)}: #{inspect(reason)}")
    end
  end

  defp app_role(repo) do
    Samen.OperatorPlane.Migration.app_role!(Application.get_application(repo) || Mix.Project.config()[:app], repo)
  rescue
    e ->
      Samen.Observability.Failure.report(:schema_status_app_role, nil, e)
      nil
  end
end
