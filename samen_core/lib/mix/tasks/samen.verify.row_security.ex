defmodule Mix.Tasks.Samen.Verify.RowSecurity do
  @shortdoc "FAIL when row-level security is on and a table with an organization column has no policy."

  @moduledoc """
  `mix samen.verify.row_security` - the second lock covers every table it should (ADR-066).

  With `config :samen_core, Samen.RowSecurity, enabled: true` it looks in the migrated database: every table with an organization
  column (`<abbrev>_org_id`) has the policy or is named in `except:`, and the repo names whose rows a statement works on. A
  table that a later migration made without one is found here. With the switch off it says so and passes.

  It does not ask which user the app connects with, as a test database is reached as its owner: the start of the app does
  (`Samen.RowSecurity.Check.boot_check!/2`), and `mix samen.doctor --db` prints it.

  Usage: `mix samen.verify.row_security [--repo MyApp.Repo]`
  """
  use Mix.Task

  alias Samen.RowSecurity

  @task_name "samen.verify.row_security"

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [repo: :string])
    Mix.Task.run("app.config")

    if RowSecurity.enabled?() do
      {:ok, _} = Application.ensure_all_started(:ecto_sql)
      {:ok, _} = Application.ensure_all_started(:postgrex)
      repo = Mix.Tasks.Samen.Schema.Status.resolve_repo(opts)
      Mix.Tasks.Samen.Schema.Status.start_repo!(repo)
      report(repo, RowSecurity.Check.problems(repo))
    else
      Mix.shell().info("#{@task_name}: OK (the switch is off: nothing to check)")
    end
  end

  defp report(repo, []) do
    except = RowSecurity.excepted()
    covered = length(RowSecurity.Migration.tables(repo)) - length(except)
    left_out = if except == [], do: "", else: ", without: #{Enum.join(except, ", ")}"
    Mix.shell().info("#{@task_name}: OK (#{covered} tables have the policy#{left_out})")
  end

  defp report(_repo, problems) do
    for problem <- problems, do: Mix.shell().error("#{@task_name}: #{problem}")
    Mix.raise("#{@task_name}: FAILED")
  end
end
