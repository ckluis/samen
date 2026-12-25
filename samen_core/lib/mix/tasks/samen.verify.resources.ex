defmodule Mix.Tasks.Samen.Verify.Resources do
  @shortdoc "Fail build on an Ash resource outside the framework's guarantees (unregistered, unextended, no tenant policy, unscoped API)."

  @moduledoc """
  `mix samen.verify.resources` — every Ash resource of this app is registered, declared with `use Samen.Resource`, has
  policies, narrows each read and write to its tenant, and is bounded by API-key scopes when it is served. The rules, and what each
  one does not see, are in `Samen.ResourceGovernance`.

  It reads compiled modules only — no database.

  ## The role an action needs

  It also names each action of the app's own resources that needs no role, or a lower one than the framework's own resources ask for
  (`Samen.ResourceGovernance.role_problems/1`): a read for less than a viewer, a write or a reveal for less than a member. Without a
  flag these are printed and do not fail; with `--role-floors` they do. A new app's gate passes the flag.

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
    opts = Samen.Gen.Args.parse!(@task_name, argv, role_floors: :boolean)
    Mix.Task.run("app.config")

    otp_app = Mix.Project.config()[:app]
    domains = Enum.uniq(Application.get_env(otp_app, :ash_domains, []) ++ Application.get_env(:ash, :domains, []))
    {resources, unloadable} = otp_app |> Samen.Lint.ModuleSource.app_modules() |> resources_of()
    report = Samen.ResourceGovernance.report(resources, domains, Application.get_env(:samen_core, :ungoverned_resources, %{}))

    for {resource, why} <- report.exceptions, do: IO.puts("#{@task_name}: exception — #{inspect(resource)}: #{why}")

    for {resource, actions, why} <- report.open,
        do: IO.puts("#{@task_name}: open — #{inspect(resource)} #{Enum.map_join(actions, ", ", &inspect/1)}: #{why}")

    if report.violations == [], do: IO.puts("#{@task_name}: checked #{report.checked} resource(s) of #{otp_app}")

    {failing, printed} = resources |> Enum.reject(&List.keymember?(report.exceptions, &1, 0)) |> role_findings() |> judged(opts)
    print_roles(printed)

    Samen.Verifier.halt_if_violations(@task_name, floor(resources, otp_app) ++ unloadable ++ report.violations ++ failing)
  end

  @doc "What `--role-floors` fails on: each action of `resources` that needs no role or too low a one, with its fix."
  @spec role_findings([module()]) :: [String.t()]
  def role_findings(resources), do: for(resource <- Enum.sort(resources), problem <- Samen.ResourceGovernance.role_problems(resource), do: "#{inspect(resource)}: #{problem}")

  @doc "`{fails, printed}`: the findings about roles fail with `--role-floors` and are printed without it."
  @spec judged([String.t()], keyword()) :: {[String.t()], [String.t()]}
  def judged(findings, opts), do: if(opts[:role_floors], do: {findings, []}, else: {[], findings})

  defp print_roles([]), do: :ok

  defp print_roles(roles) do
    for problem <- roles, do: IO.puts("#{@task_name}: role — #{problem}")
    IO.puts("#{@task_name}: #{length(roles)} finding(s) about roles, printed only; `--role-floors` fails on them")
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

  defp floor([], otp_app), do: ["no Ash resource found in #{otp_app} — nothing was checked, so this does not pass"]
  defp floor(_, _), do: []
end
