defmodule Samen.Languages.Backend do
  @moduledoc """
  A Gettext backend that also speaks the pseudo-language, and that lets an app replace the framework's words.

      defmodule MyApp.Gettext do
        use Samen.Languages.Backend, otp_app: :my_app
      end

  It is `use Gettext.Backend` with the same options, so `use Gettext, backend: MyApp.Gettext`, `mix gettext.extract` and
  `mix gettext.merge` work as Gettext describes them. Two things are added:

    * in the language `Samen.Languages.pseudo/0` every text is its English in brackets, with the values filled in;
    * with `app_words: true`, which the framework's own backends have (`Samen.Gettext`, `Samen.Web.Gettext`), a text is looked up in the
      backend the app configured as `words:` (`Samen.Languages`) before the framework's translation. An app changes a word, or adds a
      language, in its own files and keeps the framework as it is:

          defmodule MyApp.SamenWords do
            use Gettext.Backend, otp_app: :my_app, priv: "priv/samen_gettext"
          end

          config :samen_core, Samen.Languages, words: MyApp.SamenWords

          # priv/samen_gettext/en/LC_MESSAGES/default.po
          msgid "Contacts"
          msgstr "People"

  The directory stands beside `priv/gettext`, not in it: Gettext takes every directory in there for a language. `mix samen.text.language` writes the
  files of a language for both (`Samen.Languages.Files`). A text without a translation is in English.
  """

  defmacro __using__(opts) do
    {app_words, opts} = Keyword.pop(opts, :app_words, false)

    quote do
      use Gettext.Backend, unquote(opts)
      @samen_app_words unquote(app_words)
      # After `Gettext.Compiler`, which `use Gettext.Backend` registered: the functions it writes are the ones wrapped here.
      @before_compile Samen.Languages.Backend
    end
  end

  defmacro __before_compile__(_env) do
    quote do
      defoverridable lgettext: 5, lngettext: 7

      def lgettext(locale, domain, msgctxt, msgid, bindings) do
        Samen.Languages.Backend.look_up(
          locale,
          @samen_app_words,
          &handle_missing_translation(&1, domain, msgctxt, msgid, bindings),
          & &1.lgettext(locale, domain, msgctxt, msgid, bindings),
          fn -> super(locale, domain, msgctxt, msgid, bindings) end
        )
      end

      def lngettext(locale, domain, msgctxt, msgid, msgid_plural, n, bindings) do
        Samen.Languages.Backend.look_up(
          locale,
          @samen_app_words,
          &handle_missing_plural_translation(&1, domain, msgctxt, msgid, msgid_plural, n, bindings),
          & &1.lngettext(locale, domain, msgctxt, msgid, msgid_plural, n, bindings),
          fn -> super(locale, domain, msgctxt, msgid, msgid_plural, n, bindings) end
        )
      end
    end
  end

  @doc false
  # `english` gives the text itself with its values, `of_app` asks a backend, `own` is the lookup Gettext wrote.
  def look_up(locale, app_words?, english, of_app, own) do
    cond do
      locale == Samen.Languages.pseudo() ->
        case english.(locale) do
          {:default, text} -> {:ok, "[" <> text <> "]"}
          other -> other
        end

      app_words? ->
        case Samen.Languages.words() do
          nil -> own.()
          words -> with({:default, _} <- of_app.(words), do: own.())
        end

      true ->
        own.()
    end
  end
end
