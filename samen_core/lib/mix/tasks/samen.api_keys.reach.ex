defmodule Mix.Tasks.Samen.ApiKeys.Reach do
  @shortdoc "Lists the API keys whose scopes name a domain that moved, or nothing this app publishes, and what each opens."

  @moduledoc """
  `mix samen.api_keys.reach` lists the live API keys somebody has to look at after Billing and Support became one set of tables, with
  what each of their scopes opens now (`Samen.Scope.ApiKeyReach`; `docs/upgrade/from-v0.1.0.md` step D83). It reads, and changes
  nothing.

      mix samen.api_keys.reach
      mix samen.api_keys.reach --repo MyApp.Repo

  On a release without Mix: `bin/my_app eval 'Samen.Scope.ApiKeyReach.command(MyApp.Repo)'`.
  """
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, rest, bad} = OptionParser.parse(args, strict: [repo: :string])
    unless rest == [] and bad == [], do: Mix.raise("usage: mix samen.api_keys.reach [--repo MyApp.Repo]")
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:ash_postgres)
    Samen.Scope.ApiKeyReach.command(Mix.Tasks.Samen.Schema.Status.resolve_repo(opts), fn line -> Mix.shell().info(line) end)
  end
end
