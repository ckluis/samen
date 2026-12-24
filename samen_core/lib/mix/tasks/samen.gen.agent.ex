defmodule Mix.Tasks.Samen.Gen.Agent do
  @shortdoc "Scaffold a first-party Samen.AI.Agent definition + its AgentCase proof into a vertical."

  @moduledoc """
  `mix samen.gen.agent` — the framework-first agent scaffolder (ADR-047 §10 → A7). A new
  vertical adopts a first-party durable multi-step agent at ≈0 authored LOC: this generator
  emits the `use Samen.AI.Agent` definition and its `Samen.AgentCase` proof, and the vertical
  mounts the surfaces with one `samen_ai_routes` router call.

  It refuses to write over an agent that already exists, and then changes nothing.

  An agent definition owns no table and reserves no abbrev. The FIRST agent of an app also
  installs what every agent runs on (`Samen.Gen.AgentInstall`): `Samen.AI.Domain` in both domain
  lists, the `:samen_ai_*_repo` keys, the `ai_agent_write` approval kind and `Samen.Identity.ActiveMember`
  in `config/config.exs`, and one migration that delegates to `Samen.AI.Migration`. A second agent
  changes none of that. When `config/config.exs` was edited so far that an item has no place to go,
  the task names the line to add and writes nothing. It ends by printing the steps that remain;
  `mix samen.verify.agent_install` checks the result.

  ## Usage

      mix samen.gen.agent --scope Support --name Triage \\
        --tools search_records,fetch_record [--goal "..."] [--app-dir /path]

  Options:

    * `--scope` (required) — the vertical namespace (`<App>.<Scope>.<Name>Agent`).
    * `--name`  (required) — the agent's base name (module suffix + `<Name>Agent`).
    * `--tools` (optional) — a comma list of OPTED-IN registry tool kinds; each is validated
      against `Samen.Automation.Action.tool_kinds/0` (a bogus tool is a generate-time error —
      correct-by-construction). Defaults to none (`[]`).
    * `--goal`  (optional) — the compile-time-validated `goal_prompt` heredoc. Defaults to a
      generic step-by-step FINAL: prompt.
    * `--app-dir` (optional) — the app root. Defaults to the current directory.
  """

  use Mix.Task

  alias Samen.Gen.Agent
  alias Samen.Gen.AgentInstall

  @switches [scope: :string, name: :string, goal: :string, tools: :string, app_dir: :string]

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!("samen.gen.agent", argv, @switches)

    spec = Agent.build_spec(opts)
    Agent.validate!(spec)
    Agent.refuse_overwrite!(spec)
    # Planned before anything is written: a config the installation cannot edit refuses the whole command.
    plan = AgentInstall.plan!(spec)
    [agent_path, test_path] = Agent.write!(spec)
    installed = AgentInstall.apply!(plan)

    Mix.shell().info(
      "samen.gen.agent: wrote #{spec.agent_module} (#{Path.relative_to_cwd(agent_path)}) and its " <>
        "AgentCase proof (#{Path.relative_to_cwd(test_path)})."
    )

    Mix.shell().info(next_steps(installed, plan.notes))

    :ok
  end

  defp next_steps([], notes), do: Enum.join(["The AI plane is already set up in this app; nothing else was changed." | notes], "\n")

  defp next_steps(installed, notes) do
    Enum.join(
      [
        "It is this app's first agent, so the AI plane was set up: #{Enum.map_join(installed, ", ", &Path.relative_to_cwd/1)}."
        | notes
      ] ++
        [
          """
          What remains:
            1. mix deps.compile samen_core --force   (it reads the new repo keys when it compiles; also with MIX_ENV=test)
            2. mix ecto.migrate
            3. mix samen.catalog.dump --output schema.dict.json, and commit it
            4. choose a model provider (`config :samen_core, Samen.AI, provider: ...`); until then a run answers :not_configured
            5. to show the AI pages, add `samen_ai_routes(...)` to the router
          Check it with `mix samen.verify.agent_install`.
          """
        ],
      "\n"
    )
  end
end
