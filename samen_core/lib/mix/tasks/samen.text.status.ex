defmodule Mix.Tasks.Samen.Text.Status do
  @shortdoc "Count the texts of each language that have no translation yet."

  @moduledoc """
  `mix samen.text.status` prints, for each language and each file, how many texts are translated. The languages are those the app offers and those
  it has files for.

      mix samen.text.status            # the counts
      mix samen.text.status --list     # with each text that has no translation, and each translation that belongs to no text
      mix samen.text.status --check    # exits 1 when a language the app offers misses a text, for a gate

  The app's own texts are those of the last `mix gettext.extract` (`mix samen.text.merge` runs it). A translation that belongs to no text does nothing: in
  the English files, where an app replaces words of the framework, it is a word whose text has changed.
  """
  use Mix.Task

  alias Samen.Languages
  alias Samen.Languages.Files

  @task_name "samen.text.status"

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!(@task_name, argv, list: :boolean, check: :boolean)
    Mix.Task.run("compile")

    sets = Files.sets(File.cwd!())
    languages = Enum.uniq(["en" | Languages.offered()] ++ Files.languages(sets)) -- [Languages.pseudo()]
    rows = for row <- Files.status(sets, languages), row.language != "en" or row.unknown != [], do: row

    for row <- rows do
      Mix.shell().info(line(row))
      if opts[:list], do: list(row)
    end

    if rows == [], do: Mix.shell().info("#{@task_name}: the app is in English only; `mix samen.text.language nl` adds a language")
    if opts[:check], do: Samen.Verifier.halt_if_violations(@task_name, for(row <- rows, row.missing != [], Languages.offered?(row.language), do: line(row)))
    :ok
  end

  @doc false
  def line(row) do
    counts = if row.language == "en", do: "words replaced", else: "#{row.total - length(row.missing)} of #{row.total} translated"
    unknown = if row.unknown == [], do: "", else: ", #{length(row.unknown)} that belong to no text"
    "#{@task_name}: #{row.language}  #{row.set}/#{row.domain}  #{counts}#{unknown}"
  end

  defp list(row) do
    for text <- row.missing, do: Mix.shell().info("    not translated: #{inspect(text)}")
    for text <- row.unknown, do: Mix.shell().info("    belongs to no text: #{inspect(text)}")
  end
end
