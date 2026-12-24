defmodule Mix.Tasks.Samen.Verify.Routes do
  @shortdoc "Fail build on a route that is open to somebody who is not signed in and is not listed as public."

  @moduledoc """
  `mix samen.verify.routes` — every route of this app's Phoenix routers comes from a framework route macro, runs a gate before
  it answers, or is listed in `config :samen_core, :public_routes` with the reason it is public. What counts as a gate, and
  what the check does not see, is in `Samen.Lint.RouteGovernance`.

  It reads compiled modules and their source; no database, no running endpoint.

  ## Exit code (fail-closed)

  Exits 1 on an open route, on an entry of the config that excuses nothing or gives no reason, and when the app has no Phoenix
  router: an app without web pages leaves this step out of its gate.
  """
  use Mix.Task

  alias Samen.Lint.{ModuleSource, RouteGovernance}

  @task_name "samen.verify.routes"

  @impl Mix.Task
  def run(argv) do
    Samen.Gen.Args.parse!(@task_name, argv, [])
    Mix.Task.run("app.config")

    otp_app = Mix.Project.config()[:app]
    routers = otp_app |> ModuleSource.app_modules() |> RouteGovernance.routers()
    report = RouteGovernance.report(routers, Application.get_env(:samen_core, :public_routes, %{}))

    for {route, why} <- report.exceptions, do: IO.puts("#{@task_name}: public — #{route}: #{why}")
    if report.violations == [], do: IO.puts("#{@task_name}: checked #{report.checked} route(s) of #{otp_app}")

    floor = if routers == [], do: ["no Phoenix router found in #{otp_app} — nothing was checked, so this does not pass"], else: []
    Samen.Verifier.halt_if_violations(@task_name, floor ++ report.violations)
  end
end
