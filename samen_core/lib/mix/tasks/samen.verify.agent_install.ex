defmodule Mix.Tasks.Samen.Verify.AgentInstall do
  @shortdoc "Fail build when the app has an agent and lacks the domain, repo settings or tables an agent runs on."

  @moduledoc """
  `mix samen.verify.agent_install` — an app that has an agent can run it.

  An app without an agent (no compiled module that `use`s `Samen.AI.Agent`) passes, and the output says that it has
  none. For an app with one, the task checks

    1. **the domain**: `Samen.AI.Domain` is in the app's `ash_domains` and in `config :samen_core, :host_domains`;
    2. **the repos**: every resource of that domain was compiled for a repo of this app (`:ecto_repos`). An unset
       `:samen_ai_*_repo` key leaves the resource on the framework's own test repo, which no app starts;
    3. **the tables**: every table of the domain exists in the app's database with every column the resource declares.

  Each violation names the missing item and its fix. `mix samen.gen.agent` writes all three with an app's first agent.
  Without them a run is refused `{:error, :not_installed}` (`Samen.AI.Agent.Breaker.check_start/2`).

  The model provider, the `ai_agent_write` approval kind and the approver membership are not checked: without them a run
  answers `:not_configured`, `:approval_unavailable` or `:approver_unresolvable`, and does nothing else.

  Exits 0 on success, 1 on any violation.
  """

  use Mix.Task

  alias Samen.AI.Install

  @task_name "samen.verify.agent_install"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    Samen.Gen.Args.parse!(@task_name, args, [])
    otp_app = Mix.Project.config()[:app]

    case Install.agents(otp_app) do
      [] ->
        IO.puts("#{@task_name}: OK — #{otp_app} has no agents, so there is nothing to check.")

      agents ->
        host = Install.host(otp_app)
        host.repos |> Enum.take(1) |> Enum.each(&ensure_repo_started!/1)
        IO.puts("#{@task_name}: checking the installation behind #{Enum.map_join(agents, ", ", &inspect/1)}")
        Samen.Verifier.halt_if_violations(@task_name, Install.problems(host))
    end
  end

  defp ensure_repo_started!(repo) do
    case repo.start_link([]) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> raise "Could not start repo #{inspect(repo)}: #{inspect(reason)}"
    end
  end
end
