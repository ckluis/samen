defmodule Mix.Tasks.Samen.Names.ClearCopies do
  @shortdoc "Counts the contacts whose plain display name repeats their protected name; --apply gives them a neutral one."

  @moduledoc """
  `mix samen.names.clear_copies` compares the plain `display_name` of every stored contact with the full name in the vault
  (`docs/upgrade/from-v0.1.0.md` step D47). It is a dry run: it prints counts and changes nothing.

      mix samen.names.clear_copies
      mix samen.names.clear_copies --apply
      mix samen.names.clear_copies --repo MyApp.Repo

  `--apply` replaces the counted display names by a neutral text; the name in the vault stays. There is no way back other than a backup.
  No name is printed. On a release without Mix, call `Samen.ClearNames.run([])` in the running app, then `Samen.ClearNames.run(apply: true)`.

  The step opens the names, so it needs the key store the app uses.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [repo: :string, apply: :boolean])
    Mix.Task.run("app.config")
    Samen.Identity.AccountBoot.start!(Mix.Project.config()[:app], Status.resolve_repo(opts))

    [apply: opts[:apply] == true] |> Samen.ClearNames.run() |> format(opts[:apply] == true) |> Enum.each(fn line -> Mix.shell().info(line) end)
  end

  @doc "The report as lines."
  @spec format([{module(), Samen.ClearNames.counts()}], boolean()) :: [String.t()]
  def format([], _apply?), do: ["no resource holds a display name beside a protected name; nothing to do"]
  def format(report, apply?), do: Enum.map(report, &line(&1, apply?))

  defp line({resource, counts}, apply?) do
    "#{inspect(resource)}: #{counts.checked} checked, #{counts.copies} repeat the name, #{counts.erased} of an erased person, " <>
      "#{counts.unreadable} not readable; " <> if(apply?, do: "#{counts.changed} changed", else: "nothing was changed")
  end
end
