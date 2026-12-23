defmodule Mix.Tasks.Samen.Verify.Resources do
  @shortdoc "Fail build on an Ash resource outside the framework's guarantees (unregistered, unextended, no tenant policy, unscoped API)."

  @moduledoc """
  `mix samen.verify.resources` — every Ash resource of this app is registered, declared with `use Samen.Resource`, has
  policies, narrows each read and write to its tenant, and is bounded by API-key scopes when it is served. The rules, and what each
  one does not see, are in `Samen.ResourceGovernance`.

  It reads compiled modules only — no database.

  ## Exceptions

      config :samen_core, :ungoverned_resources, %{MyApp.Import.Row => "why it is safe"}

  Each is printed with its reason; an entry that no longer excuses anything fails. A single action that is open on purpose says
  so in its policy (`description "open: <why>"`), and is printed too.

  Resources compiled from the app's `test/` directory are fixtures no deployment carries; they are left out.

  ## Exit code (fail-closed)

  Exits 0 only when every resource passes or carries a written reason. Exits 1 on a violation, and when it finds no resource
  at all or a module it cannot load: a check that saw nothing does not pass.
  """
  use Mix.Task

  @task_name "samen.verify.resources"

  @impl Mix.Task
  def run(argv) do
    Samen.Gen.Args.parse!(@task_name, argv, [])
    Mix.Task.run("app.config")

    otp_app = Mix.Project.config()[:app]
    domains = Enum.uniq(Application.get_env(otp_app, :ash_domains, []) ++ Application.get_env(:ash, :domains, []))
    {resources, unloadable} = otp_app |> app_modules() |> Enum.reject(&fixture?/1) |> resources_of()
    report = Samen.ResourceGovernance.report(resources, domains, Application.get_env(:samen_core, :ungoverned_resources, %{}))

    for {resource, why} <- report.exceptions, do: IO.puts("#{@task_name}: exception — #{inspect(resource)}: #{why}")

    for {resource, actions, why} <- report.open,
        do: IO.puts("#{@task_name}: open — #{inspect(resource)} #{Enum.map_join(actions, ", ", &inspect/1)}: #{why}")

    if report.violations == [], do: IO.puts("#{@task_name}: checked #{report.checked} resource(s) of #{otp_app}")

    Samen.Verifier.halt_if_violations(@task_name, floor(resources, otp_app) ++ unloadable ++ report.violations)
  end

  @doc "The Ash resources among `modules` (embedded ones hold no rows of their own and are left out), and the modules that do not load."
  @spec resources_of([module()]) :: {[module()], [String.t()]}
  def resources_of(modules) do
    Enum.reduce(Enum.sort(modules), {[], []}, fn module, {resources, bad} ->
      case Code.ensure_loaded(module) do
        {:module, _} ->
          if Ash.Resource.Info.resource?(module) and not Ash.Resource.Info.embedded?(module),
            do: {[module | resources], bad},
            else: {resources, bad}

        {:error, reason} ->
          {resources, ["#{inspect(module)} could not be loaded (#{inspect(reason)}) — it was not checked" | bad]}
      end
    end)
  end

  @doc "Was `module` compiled from the `test/` directory of the project the task runs in?"
  @spec fixture?(module()) :: boolean()
  def fixture?(module) do
    source = if Code.ensure_loaded?(module), do: module.module_info(:compile)[:source]
    source != nil and source |> to_string() |> Path.relative_to(File.cwd!()) |> String.starts_with?("test/")
  end

  defp app_modules(otp_app) do
    Application.load(otp_app)

    case :application.get_key(otp_app, :modules) do
      {:ok, modules} -> modules
      _ -> []
    end
  end

  defp floor([], otp_app), do: ["no Ash resource found in #{otp_app} — nothing was checked, so this does not pass"]
  defp floor(_, _), do: []
end
