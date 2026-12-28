defmodule Samen.Languages do
  @moduledoc """
  Which languages an app offers, and which one a page or a mail uses.

      config :samen_core, Samen.Languages, default: "en", offered: ["en", "nl"]

  | Key | Meaning | Default |
  |---|---|---|
  | `default:` | the language when nobody chose one; it is one of `offered:` | `"en"` |
  | `offered:` | the languages a person can choose | `[default]` |
  | `words:` | the app's own Gettext backend for the texts of the framework (see `Samen.Languages.Backend`) | none |
  | `names:` | names that are the same in every language, such as the product's; `mix samen.verify.text` passes them | `[]` |

  A language is written as Gettext writes a locale and as its directory is named: `"nl"`, `"pt_BR"`. `tag/1` gives the form of HTML and
  HTTP (`"pt-BR"`). The configuration is checked when samen_core starts, and a mistake in it stops the boot.

  ## Who gets which language

  `resolve/1` takes what is known, the strongest first, and answers with the first language the app offers, else the default:

      Samen.Languages.resolve([user_language, organization_language])
      Samen.Languages.resolve([session_language, {:accept_language, header}])

  A stored language that the app no longer offers counts as not set.

  `put/1` sets the language of the calling process, for every Gettext backend. **A process does not inherit it**: a task, a job or a process
  that writes to a person sets the language of that person itself. Without it a text is in English.

  ## The pseudo-language

  `"en_XA"` is English in brackets, `[Renews on 3 May.]`, made at run time and without files. It shows which words on a page do not come
  from Gettext. An app offers it in development and tests; samen_core refuses to start with it in production.
  """

  @pseudo "en_XA"
  @keys [:default, :offered, :words, :names]
  # each in its own language
  @own_names %{
    "cs" => "Čeština", "da" => "Dansk", "de" => "Deutsch", "en" => "English", "es" => "Español", "fi" => "Suomi", "fr" => "Français",
    "it" => "Italiano", "ja" => "日本語", "ko" => "한국어", "nb" => "Norsk bokmål", "nl" => "Nederlands", "pl" => "Polski", "pt" => "Português",
    "ro" => "Română", "sv" => "Svenska", "tr" => "Türkçe", "uk" => "Українська", "zh" => "中文"
  }
  # A browser sends a handful of languages; what comes after these is not read.
  @header_entries 20

  @type language :: String.t()
  @type candidate :: language() | nil | {:accept_language, String.t() | nil}

  @doc "The app's default language."
  @spec default() :: language()
  def default, do: Keyword.get(config(), :default, "en")

  @doc "The languages a person can choose, in the order of the configuration."
  @spec offered() :: [language()]
  def offered, do: Keyword.get(config(), :offered, [default()])

  @doc "Whether there is something to choose. With one language no page shows a choice."
  @spec choice?() :: boolean()
  def choice?, do: length(offered()) > 1

  @doc "Whether the app offers this language."
  @spec offered?(term()) :: boolean()
  def offered?(language), do: language in offered()

  @doc "The pseudo-language, English in brackets."
  @spec pseudo() :: language()
  def pseudo, do: @pseudo

  @doc "The app's own backend for the texts of the framework, or `nil`."
  @spec words() :: module() | nil
  def words, do: Keyword.get(config(), :words)

  @doc "Names that no language translates."
  @spec names() :: [String.t()]
  def names, do: Keyword.get(config(), :names, [])

  @doc "The first of the candidates that the app offers, else the default."
  @spec resolve([candidate()]) :: language()
  def resolve(candidates) when is_list(candidates) do
    Enum.find_value(candidates, default(), fn
      {:accept_language, header} -> accepted(header)
      language -> if offered?(language), do: language
    end)
  end

  @doc "Set the language of the calling process, for every Gettext backend. A language that is not offered sets the default. Answers with what it set."
  @spec put(candidate()) :: language()
  def put(language) do
    language = resolve([language])
    Gettext.put_locale(language)
    language
  end

  @doc "Run `fun` in `language` and go back to the language before. A language that is not offered is the default. For a text to somebody else, such as a mail."
  @spec with_language(candidate(), (-> result)) :: result when result: term()
  def with_language(language, fun) when is_function(fun, 0), do: Gettext.with_locale(resolve([language]), fun)

  @doc "The language of the calling process."
  @spec current() :: language()
  def current, do: Gettext.get_locale()

  @doc "What a person reads in a list of languages: its own name, else the code."
  @spec name(language()) :: String.t()
  def name(language) do
    case language |> String.split("_") |> Enum.map(&Map.get(@own_names, &1)) do
      _ when language == @pseudo -> "[English]"
      [nil | _] -> language
      [name] -> name
      [name | _region] -> name <> " (" <> (language |> String.split("_") |> List.last()) <> ")"
    end
  end

  @doc "The language as HTML and HTTP write it: `\"pt_BR\"` is `\"pt-BR\"`."
  @spec tag(language()) :: String.t()
  def tag(language), do: String.replace(language, "_", "-")

  @doc false
  # samen_core's start calls this. `env` is the environment, `:prod` in a release.
  @spec validate!(keyword(), atom()) :: :ok
  def validate!(config \\ config(), env \\ Samen.AI.resolved_env()) do
    unless Keyword.keyword?(config), do: refuse!("it is a keyword list")

    case Keyword.keys(config) -- @keys do
      [] -> :ok
      unknown -> refuse!("#{Enum.map_join(unknown, ", ", &inspect/1)} is not a key of it; the keys are #{inspect(@keys)}")
    end

    default = Keyword.get(config, :default, "en")
    offered = Keyword.get(config, :offered, [default])
    unless is_list(offered) and offered != [] and Enum.all?(offered, &locale?/1), do: refuse!("`offered:` is a list of languages such as \"nl\" or \"pt_BR\"")
    unless offered == Enum.uniq(offered), do: refuse!("`offered:` names a language twice")
    unless default in offered, do: refuse!("the default #{inspect(default)} is not in `offered:`")
    if @pseudo in offered and env == :prod, do: refuse!("#{inspect(@pseudo)} is for development and tests, not for production")

    names = Keyword.get(config, :names, [])
    unless is_list(names) and Enum.all?(names, &(is_binary(&1) and &1 != "")), do: refuse!("`names:` is a list of names")
    unless backend?(Keyword.get(config, :words)), do: refuse!("`words:` is not a Gettext backend")
    :ok
  end

  defp refuse!(why), do: raise(ArgumentError, "config :samen_core, Samen.Languages: " <> why)

  @doc "Whether this is written as a language: `\"nl\"`, `\"pt_BR\"`."
  @spec locale?(term()) :: boolean()
  def locale?(language), do: is_binary(language) and String.match?(language, ~r/\A[a-z]{2,3}(_[A-Z][A-Za-z]{1,3})?\z/)

  defp backend?(nil), do: true
  defp backend?(module), do: is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, :lgettext, 5)

  defp config, do: Application.get_env(:samen_core, __MODULE__, [])

  # RFC 9110: the languages of the header, the most wanted first. A header that is no list of languages names none.
  defp accepted(header) when is_binary(header) do
    header
    |> String.split(",", parts: @header_entries + 1)
    |> Enum.take(@header_entries)
    |> Enum.map(&wanted/1)
    |> Enum.filter(fn {_, weight} -> weight > 0 end)
    |> Enum.sort_by(fn {_, weight} -> weight end, :desc)
    |> Enum.find_value(fn {language, _} -> closest(language) end)
  end

  defp accepted(_), do: nil

  defp wanted(entry) do
    [language | params] = entry |> String.split(";") |> Enum.map(&String.trim/1)

    weight =
      Enum.find_value(params, 1.0, fn
        "q=" <> q ->
          case Float.parse(q) do
            {weight, ""} -> weight
            _ -> 0.0
          end

        _ ->
          nil
      end)

    {language |> String.downcase() |> String.replace("-", "_"), weight}
  end

  # The same language, else the language without its region ("nl_be" takes "nl"), else one that has a region ("pt" takes "pt_BR").
  # The pseudo-language is never what a browser asked for.
  defp closest(wanted) do
    base = wanted |> String.split("_") |> hd()
    offered = Enum.map(offered() -- [@pseudo], &{String.downcase(&1), &1})

    Enum.find_value([&(&1 == wanted), &(&1 == base), &(String.split(&1, "_") |> hd() == base)], fn matches? ->
      Enum.find_value(offered, fn {down, language} -> if matches?.(down), do: language end)
    end)
  end
end
