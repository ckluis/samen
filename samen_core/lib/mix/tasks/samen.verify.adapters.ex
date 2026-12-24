defmodule Mix.Tasks.Samen.Verify.Adapters do
  @shortdoc "Fail build on an adapter callback that answers a literal ok for work it did not do."

  @moduledoc """
  `mix samen.verify.adapters` — no callback of a framework behaviour in this app is a stub that reports success. The rule,
  its exception (`# adapter-ok: <why>`) and what it does not see are in `Samen.Lint.StubbedAdapters`.

  It reads compiled modules and their source; no database. An app without an adapter of its own passes, and the output says
  so.

  ## Exit code (fail-closed)

  Exits 1 on a stub, on a stale `# adapter-ok:` comment, and on an adapter whose source cannot be read.
  """
  use Mix.Task

  alias Samen.Lint.{ModuleSource, StubbedAdapters}

  @task_name "samen.verify.adapters"

  @impl Mix.Task
  def run(argv) do
    Samen.Gen.Args.parse!(@task_name, argv, [])
    Mix.Task.run("app.config")

    otp_app = Mix.Project.config()[:app]
    modules = ModuleSource.app_modules(otp_app)
    report = StubbedAdapters.report(modules)

    for line <- report.exceptions, do: IO.puts("#{@task_name}: exception — #{line}")
    if report.violations == [], do: IO.puts("#{@task_name}: checked #{report.checked} adapter(s) of #{otp_app}")

    floor = if modules == [], do: ["no module found in #{otp_app} — nothing was checked, so this does not pass"], else: []
    Samen.Verifier.halt_if_violations(@task_name, floor ++ report.violations)
  end
end
