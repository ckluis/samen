defmodule Mix.Tasks.Samen.Verify.SuiteGates do
  @shortdoc "Fail build on a page, an API, a resource, a job or an action of a suite that does not ask whether the suite is on."

  @moduledoc """
  `mix samen.verify.suite_gates` — what this app serves of a suite of the framework stops when the suite is switched off
  (`Samen.Suites`, ADR-059). It checks, whether anything is off now or not:

    * every resource of the framework that the app lists refuses first while its suite is off;
    * every page of a suite in the app's routers stands behind a gate that asks, and `Samen.Web.SuiteGate` names a suite there is;
    * the app's JSON:API router stands behind the plug `Samen.Api.SuiteGate` when it serves a suite;
    * every worker and every workflow action of the framework names its suite, or that it is of none; an action of the app that names
      one names one there is.

  It cannot see that a page, a job or a tool the app wrote works with a suite and does not say so: name the suite there
  (`on_mount {Samen.Web.SuiteGate, :crm}`, `Samen.Suites.on?/1`, `suite/0`).

  It reads compiled modules and their source; no database, no running endpoint. Exits 1 on any finding.
  """
  use Mix.Task

  alias Samen.Lint.{ModuleSource, RouteGovernance, SuiteGates}

  @task_name "samen.verify.suite_gates"

  @impl Mix.Task
  def run(argv) do
    Samen.Gen.Args.parse!(@task_name, argv, [])
    Mix.Task.run("app.config")
    modules = ModuleSource.app_modules(Mix.Project.config()[:app])

    found = [
      {"framework resource(s)", SuiteGates.resources(Samen.HostDomains.registry())},
      {"page(s) of a suite", modules |> RouteGovernance.routers() |> SuiteGates.pages()},
      {"API router(s) that serve a suite", SuiteGates.api(modules)},
      {"framework worker(s)", [:samen_core, :samen_web] |> Enum.flat_map(&ModuleSource.app_modules/1) |> SuiteGates.workers()},
      {"framework action(s)", SuiteGates.actions()}
    ]

    IO.puts("#{@task_name}: checked " <> Enum.map_join(found, ", ", fn {what, {count, _}} -> "#{count} #{what}" end))
    Samen.Verifier.halt_if_violations(@task_name, Enum.flat_map(found, fn {_what, {_count, violations}} -> violations end))
  end
end
