defmodule Samen.Languages.Files do
  @moduledoc """
  The translation files of an app: which there are, what is missing in them, and how new texts get in. `mix samen.text.language`,
  `mix samen.text.merge` and `mix samen.text.status` run it.

  An app has two sets, each a directory with `<language>/LC_MESSAGES/<domain>.po`:

  | Set | Directory | Its texts |
  |---|---|---|
  | `app` | `priv/gettext` | the app's own, which `mix gettext.extract` collects in its `.pot` files |
  | `samen` | that of the backend named as `words:` in `config :samen_core, Samen.Languages`, else `priv/samen_gettext` | the framework's, from the `.pot` files of samen_core and samen_web |

  The directory of the framework's texts is not below `priv/gettext`: Gettext takes every directory there for a language.

  ## A text that changed

  When the English of a text changes a little, Gettext keeps its translation, marks it `fuzzy`, and goes on showing it. Such a translation can say
  something else than the text does now. `merge!/2` therefore takes it out of use and keeps it as a comment above the text, so the page is in English
  until somebody has translated it again.
  """

  alias Expo.{Message, Messages, PO}

  @type set :: %{name: String.t(), dir: String.t(), pots: %{String.t() => Messages.t()}}
  @type row :: %{language: String.t(), set: String.t(), domain: String.t(), total: non_neg_integer(), missing: [String.t()], unknown: [String.t()]}

  @app_dir "priv/gettext"
  @samen_dir "priv/samen_gettext"
  @earlier "Translation before the English changed: "

  @doc "The two sets of the app under `root`."
  @spec sets(String.t()) :: [set()]
  def sets(root) do
    app = Path.join(root, @app_dir)

    [
      %{name: "app", dir: app, pots: pots([app])},
      %{name: "samen", dir: Path.join(root, words_dir()), pots: pots(framework_dirs())}
    ]
  end

  @doc "The directory of the framework's texts, relative to the app."
  @spec words_dir() :: String.t()
  def words_dir do
    words = Samen.Languages.words()
    if words && Code.ensure_loaded?(words), do: words.__gettext__(:priv), else: @samen_dir
  end

  defp framework_dirs do
    for app <- [:samen_core, :samen_web], dir = :code.priv_dir(app), is_list(dir), do: Path.join(to_string(dir), "gettext")
  end

  # The texts of each domain. samen_core and samen_web have a `default` each, and an app has one file for both.
  defp pots(dirs) do
    for(dir <- dirs, path <- dir |> Path.join("*.pot") |> Path.wildcard() |> Enum.sort(), do: {Path.basename(path, ".pot"), PO.parse_file!(path)})
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {domain, files} -> {domain, %{hd(files) | messages: files |> Enum.flat_map(& &1.messages) |> Enum.uniq_by(&Message.key/1)}} end)
  end

  @doc "The languages that have files in one of the sets, without English."
  @spec languages([set()]) :: [String.t()]
  def languages(sets) do
    for(set <- sets, path <- Path.wildcard(Path.join(set.dir, "*/LC_MESSAGES")), do: path |> Path.dirname() |> Path.basename())
    |> Enum.uniq()
    |> Enum.reject(&(&1 == "en"))
    |> Enum.sort()
  end

  @doc """
  Bring the texts of the sets into the files of `language`, which are made when they are not there. A translation stays as it is, a new text is empty,
  and one that no text asks for any more goes. The English files, in which an app replaces words, are not touched. Answers with the files.
  """
  @spec merge!([set()], String.t()) :: [String.t()]
  def merge!(sets, language) when language != "en" do
    for set <- sets, {domain, pot} <- Enum.sort(set.pots) do
      path = po(set, language, domain)
      File.mkdir_p!(Path.dirname(path))
      merge_file!(path, pot, language)
      path
    end
  end

  # Gettext's own task does the merge. It reads the texts from a file beside the languages, which is there for the merge only: `mix gettext.extract`
  # would empty one of the framework's, because the app's code does not use those texts.
  defp merge_file!(path, pot, language) do
    work = Path.join(System.tmp_dir!(), "samen_text_#{System.unique_integer([:positive])}")
    copy = Path.join([work, language, "LC_MESSAGES", Path.basename(path)])

    try do
      File.mkdir_p!(Path.dirname(copy))
      if File.regular?(path), do: File.cp!(path, copy)
      File.write!(Path.join(work, Path.basename(path) <> "t"), PO.compose(pot))
      quietly(fn -> Mix.Task.rerun("gettext.merge", [work, "--locale", language]) end)
      File.write!(path, copy |> PO.parse_file!() |> set_aside() |> PO.compose())
    after
      File.rm_rf!(work)
    end
  end

  defp quietly(fun) do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Quiet)

    try do
      fun.()
    after
      Mix.shell(shell)
    end
  end

  defp set_aside(%Messages{} = file), do: %{file | messages: Enum.map(file.messages, &if(Message.has_flag?(&1, "fuzzy"), do: aside(&1), else: &1))}

  defp aside(message) do
    earlier = for text <- texts(message), text != "", do: " " <> @earlier <> inspect(text, printable_limit: :infinity)
    flags = for line <- message.flags, rest = line -- ["fuzzy"], rest != [], do: rest
    %{message | msgstr: empty(message.msgstr), flags: flags, comments: message.comments ++ earlier}
  end

  defp empty(forms) when is_map(forms), do: Map.new(forms, fn {form, _} -> {form, [""]} end)
  defp empty(_text), do: [""]

  defp texts(%{msgstr: forms}) when is_map(forms), do: forms |> Enum.sort() |> Enum.map(fn {_, text} -> IO.iodata_to_binary(text) end)
  defp texts(%{msgstr: text}), do: [IO.iodata_to_binary(text)]

  @doc "What each language has of each file: the texts without a translation, and the translations that belong to no text."
  @spec status([set()], [String.t()]) :: [row()]
  def status(sets, languages) do
    for language <- languages, set <- sets, {domain, pot} <- Enum.sort(set.pots) do
      path = po(set, language, domain)
      written = if File.regular?(path), do: Enum.reject(PO.parse_file!(path).messages, & &1.obsolete), else: []
      wanted = MapSet.new(pot.messages, &Message.key/1)
      done = for message <- written, Enum.all?(texts(message), &(&1 != "")), into: MapSet.new(), do: Message.key(message)

      %{
        language: language,
        set: set.name,
        domain: domain,
        total: MapSet.size(wanted),
        # in the default language a text is as the code has it
        missing: if(language == "en", do: [], else: for(message <- pot.messages, Message.key(message) not in done, do: IO.iodata_to_binary(message.msgid))),
        unknown: for(message <- written, Message.key(message) not in wanted, do: IO.iodata_to_binary(message.msgid))
      }
    end
  end

  defp po(set, language, domain), do: Path.join([set.dir, language, "LC_MESSAGES", domain <> ".po"])
end
