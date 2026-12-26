defmodule Mix.Tasks.Samen.Gen.Scope do
  @shortdoc "Scaffold a new authored scope (Ash domain) into an existing Samen app."

  @moduledoc """
  `mix samen.gen.scope` — the POST-APP scope generator (WS-D D7a; AC-G4-7). Adds a new
  authored **scope** (an `Ash.Domain` namespace the vertical author owns) to an app that
  already exists (one scaffolded by `mix samen.gen.app`). The scope starts EMPTY;
  `mix samen.gen.resource --scope <Scope> …` lands Tier-0 resources into it.

  Automates the scope half of scope-authoring §10: emits the domain module and registers
  it in BOTH domain config lists (the app's own `ash_domains` + `:samen_core, :host_domains`) so the verifier
  gate scans every resource mounted there — no hand-edit of config.

  ## Usage

      mix samen.gen.scope --scope Crm [--app-dir /path/to/app]

      mix samen.gen.scope --workflows [--app-dir /path/to/app]

  Options:

    * `--scope`   (required without `--workflows`) — the scope base name, e.g. `Crm` (module `<App>.Crm`).
    * `--workflows` — instead of a scope of your own, the workflows of the framework (ADR-061): the domain `Samen.Scopes.Automation` in the
      config, one migration, the pages under `/automation` and a test in which a workflow runs to its decision
      (`Samen.Gen.Workflows`). `mix samen.gen.app` leaves them out; this adds them to a new app or an old one. An app that has
      Automation already is refused.
    * `--app-dir` (optional) — the existing app root. Defaults to the current directory.
  """

  use Mix.Task

  alias Samen.Gen.{Post, Workflows}

  @switches [scope: :string, workflows: :boolean, app_dir: :string]

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!("samen.gen.scope", argv, @switches)
    app_dir = Path.expand(opts[:app_dir] || File.cwd!())

    cond do
      !opts[:workflows] -> scope(opts, app_dir)
      opts[:scope] -> Mix.raise("mix samen.gen.scope: give --scope or --workflows, not both")
      true -> workflows(app_dir)
    end
  end

  defp workflows(app_dir) do
    plan = Workflows.plan!(app_dir)
    Workflows.reserve_abbrevs!(plan)
    written = Workflows.apply!(plan)

    Mix.shell().info("""
    samen.gen.scope --workflows: wrote #{Enum.map_join(written, ", ", &Path.relative_to(&1, app_dir))}.

    Next, in the app:

        mix ecto.migrate
        mix samen.catalog.dump --output schema.dict.json
        mix test test/workflows_test.exs

    An admin makes a workflow at /automation. `event_resources` in config/config.exs says which resources can start one.
    """)

    :ok
  end

  defp scope(opts, app_dir) do
    scope =
      case Keyword.get(opts, :scope) do
        nil -> Mix.raise("mix samen.gen.scope: missing required --scope")
        "" -> Mix.raise("mix samen.gen.scope: --scope may not be empty")
        val -> val
      end

    spec = Post.build_scope_spec(app_dir: app_dir, scope: scope)

    Post.validate_scope!(spec)
    Post.write_scope!(spec)

    Mix.shell().info(
      "samen.gen.scope: wrote #{spec.scope_module} + registered it in both domain lists (ash_domains + host_domains) " <>
        "+ emitted the authn-coverage guard test/tenant_authn_coverage_test.exs. " <>
        "Add resources with `mix samen.gen.resource --scope #{scope} --resource <Name> --abbrev <abc> --description \"<what it is>\"`.\n\n" <>
        Post.scope_router_guidance(spec)
    )

    :ok
  end
end
