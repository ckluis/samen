defmodule Mix.Tasks.Samen.Text.Merge do
  @shortdoc "Bring new and changed texts into the files of every language, after an update of Samen or of the app."

  @moduledoc """
  `mix samen.text.merge` collects the app's texts (`mix gettext.extract`, which compiles the app again) and brings them, and those of the
  framework, into the files of each language the app has (`Samen.Languages.Files`). Translations stay. A new text is empty, and a text whose English
  changed is too, with its earlier translation in a comment above it: both are in English until somebody translates them. Then it says what
  `mix samen.text.status` says.

  Run it instead of `mix gettext.merge`, which goes on using the translation of a text that changed.
  """
  use Mix.Task

  alias Samen.Languages.Files

  @task_name "samen.text.merge"

  @impl Mix.Task
  def run(argv) do
    Samen.Gen.Args.parse!(@task_name, argv, [])
    Mix.Task.run("gettext.extract")

    sets = Files.sets(File.cwd!())
    languages = Files.languages(sets)
    for language <- languages, do: Files.merge!(sets, language)
    if languages == [], do: Mix.shell().info("#{@task_name}: there are no files of another language; `mix samen.text.language nl` makes them")
    for row <- Files.status(sets, languages), do: Mix.shell().info(Mix.Tasks.Samen.Text.Status.line(row))
    :ok
  end
end
