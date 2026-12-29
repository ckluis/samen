defmodule Mix.Tasks.Samen.Text.Language do
  @shortdoc "Write the files for one more language, with every text of the app and of the framework."

  @moduledoc """
  `mix samen.text.language nl` writes the files in which the app is translated, each text empty (`Samen.Languages.Files`):

      priv/gettext/nl/LC_MESSAGES/default.po          the app's own texts
      priv/samen_gettext/nl/LC_MESSAGES/default.po    the framework's pages and notices
      priv/samen_gettext/nl/LC_MESSAGES/mail.po       its mails

  Then name the language in `offered:` of `config :samen_core, Samen.Languages`, and people can choose it on their profile. A text without a
  translation is in English. A language that has files already gets the texts it does not have yet, as with `mix samen.text.merge`.

  The app is compiled again to collect its texts (`mix gettext.extract`).
  """
  use Mix.Task

  alias Samen.Languages
  alias Samen.Languages.Files

  @task_name "samen.text.language"

  @impl Mix.Task
  def run(argv) do
    language =
      case Samen.Gen.Args.parse!(@task_name, argv, [], fn _ -> true end) do
        {_, [language]} -> language
        _ -> Mix.raise("mix #{@task_name}: name one language, such as nl or pt_BR")
      end

    cond do
      not Languages.locale?(language) -> Mix.raise("mix #{@task_name}: #{inspect(language)} is not written as a language: nl, pt_BR")
      language in ["en", Languages.pseudo()] -> Mix.raise("mix #{@task_name}: #{language} is made from the texts themselves and has no files to translate")
      true -> :ok
    end

    Mix.Task.run("gettext.extract")
    root = File.cwd!()
    sets = Files.sets(root)
    for path <- Files.merge!(sets, language), do: Mix.shell().info("#{@task_name}: wrote #{Path.relative_to(path, root)}")
    for row <- Files.status(sets, [language]), do: Mix.shell().info(Mix.Tasks.Samen.Text.Status.line(row))
    for step <- steps(language), do: Mix.shell().info("#{@task_name}: " <> step)
    :ok
  end

  @doc false
  def steps(language) do
    words =
      unless Languages.words(),
        do:
          "the framework's texts are read from #{Files.words_dir()} once the app has a backend for them: a module with " <>
            "`use Gettext.Backend, otp_app: :my_app, priv: #{inspect(Files.words_dir())}`, named as `words:` in `config :samen_core, Samen.Languages`"

    offered = unless Languages.offered?(language), do: "add #{inspect(language)} to `offered:` in `config :samen_core, Samen.Languages` when people may choose it"
    Enum.filter([words, offered], & &1)
  end
end
