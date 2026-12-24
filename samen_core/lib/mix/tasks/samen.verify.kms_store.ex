defmodule Mix.Tasks.Samen.Verify.KmsStore do
  @shortdoc "Fail build when the tables of the managed key store are not the framework's, or can be read past the store."

  @moduledoc """
  `mix samen.verify.kms_store [--repo MyApp.Repo]`

  Checks the tables of `Samen.Kms.DatabaseBacked` in the app's database (`Samen.Kms.StoreCheck` has the rules): their shape is
  the committed one, no publication carries them, and neither the catalog nor an Ash resource names them. A database without the
  store passes, and the output says that it is not installed.

  Repos come from `:ecto_repos`, resources from the app's `:ash_domains`. No repo at all fails: there was nothing to look at.
  Exit code 0 when clean, 1 on a finding.
  """

  use Mix.Task

  @task_name "samen.verify.kms_store"

  @impl Mix.Task
  def run(args) do
    opts = Samen.Gen.Args.parse!(@task_name, args, repo: :string)
    Mix.Task.run("app.start")
    otp_app = Mix.Project.config()[:app]

    repos = if opts[:repo], do: [Module.concat([opts[:repo]])], else: Application.get_env(otp_app, :ecto_repos, [])
    if repos == [], do: Mix.raise("#{@task_name}: no :ecto_repos configured; pass --repo MyApp.Repo")

    domains = Application.get_env(otp_app, :ash_domains, []) ++ Samen.HostDomains.registry()
    Samen.Verifier.halt_if_violations(@task_name, Enum.flat_map(repos, &check(&1, Samen.Catalog.resource_modules(Enum.uniq(domains)))))
  end

  @doc "The findings of one repo; prints a line when the store is not installed there."
  @spec check(module(), [module()]) :: [String.t()]
  def check(repo, resources) do
    case repo.start_link([]) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    case Samen.Kms.StoreCheck.run(repo, resources) do
      :not_installed ->
        Mix.shell().info("#{@task_name}: the managed key store is not installed in #{inspect(repo)}")
        []

      findings ->
        findings
    end
  end
end
