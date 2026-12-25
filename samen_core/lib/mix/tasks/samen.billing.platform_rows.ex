defmodule Mix.Tasks.Samen.Billing.PlatformRows do
  @shortdoc "Lists what organisations pay the app's own company but have in their own books; --apply moves it to the operator's."

  @moduledoc """
  `mix samen.billing.platform_rows` finds the subscriptions an organisation has with the app's own company that are stored as the
  organisation's rows, and moves them to the operator's book (`Samen.Billing.PlatformRows`; `docs/upgrade/from-v0.1.0.md` step D80).
  It is a dry run: it lists them and changes nothing.

      mix samen.billing.platform_rows --operator MyApp.Operator --billing MyApp.Billing
      mix samen.billing.platform_rows --operator MyApp.Operator --billing MyApp.Billing --apply --count 2

  `--count` is the number the dry run gave. `--subscription <id>=<plan>` says which plan of the operator a subscription is that
  nothing ties to one. `--repo MyApp.Repo` names the repo when the app has several. On a release without Mix, call
  `Samen.Billing.PlatformRows.command/3`.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status

  @impl Mix.Task
  def run(args) do
    {opts, rest, bad} = OptionParser.parse(args, strict: [repo: :string, operator: :string, billing: :string, apply: :boolean, count: :integer, subscription: :keep])
    unless rest == [] and bad == [] and opts[:operator] && opts[:billing], do: Mix.raise("usage: mix samen.billing.platform_rows --operator MyApp.Operator --billing MyApp.Billing [--subscription ID=PLAN] [--apply --count N]")

    Mix.Task.run("app.config")
    app = Mix.Project.config()[:app]
    repo = Status.resolve_repo(opts)
    Samen.Identity.AccountBoot.start!(app, repo)
    platform = %{namespace: Module.concat([opts[:operator]]), repo: repo, otp_app: app}
    argv = opts |> Keyword.take([:apply, :count, :subscription]) |> OptionParser.to_argv()

    if Samen.Billing.PlatformRows.command(platform, Module.concat([opts[:billing]]), argv, fn line -> Mix.shell().info(line) end) != 0, do: exit({:shutdown, 1})
  end
end
