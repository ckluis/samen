defmodule Samen.LanguagesTest do
  @moduledoc """
  The languages an app offers and how one is chosen (`Samen.Languages`), and what a text says in each (`Samen.Languages.Backend`).
  Not async: the offered languages are application config.
  """
  use ExUnit.Case, async: false

  alias Samen.Languages
  alias SamenCore.Test.{AppOwnPages, AppWords, Texts}

  setup do
    before = Application.fetch_env(:samen_core, Languages)

    on_exit(fn ->
      case before do
        {:ok, config} -> Application.put_env(:samen_core, Languages, config)
        :error -> Application.delete_env(:samen_core, Languages)
      end
    end)
  end

  defp config(config), do: Application.put_env(:samen_core, Languages, config)

  describe "without configuration" do
    test "an app offers English only, and there is nothing to choose" do
      Application.delete_env(:samen_core, Languages)
      assert {Languages.default(), Languages.offered(), Languages.choice?()} == {"en", ["en"], false}
      assert Languages.words() == nil
      assert Languages.names() == []
      assert Languages.resolve(["nl", {:accept_language, "nl"}]) == "en"
    end
  end

  describe "resolve/1" do
    setup do: config(default: "nl", offered: ["en", "nl", "pt_BR", "en_XA"])

    test "the first candidate that the app offers wins" do
      assert Languages.choice?()
      assert Languages.resolve(["en", "pt_BR"]) == "en"
      assert Languages.resolve([nil, "pt_BR"]) == "pt_BR"
    end

    test "a language that is not offered counts as not set, and the default is last" do
      assert Languages.resolve(["fr", "en"]) == "en"
      assert Languages.resolve(["fr"]) == "nl"
      assert Languages.resolve([]) == "nl"
      assert Languages.resolve([:en, 7, "EN"]) == "nl"
    end

    test "the header of a browser goes by its weights, and a region gives way to the language" do
      assert Languages.resolve([{:accept_language, "fr, en;q=0.5, nl;q=0.4"}]) == "en"
      assert Languages.resolve([{:accept_language, "nl;q=0.4, en;q=0.5"}]) == "en"
      assert Languages.resolve([{:accept_language, "en-GB"}]) == "en"
      assert Languages.resolve([{:accept_language, "pt"}]) == "pt_BR"
      assert Languages.resolve([{:accept_language, "PT-br"}]) == "pt_BR"
    end

    test "a language the header refuses is not taken, and a header that is no list of languages names none" do
      assert Languages.resolve([{:accept_language, "en;q=0, pt;q=0.1"}]) == "pt_BR"

      for header <- [nil, "", "*", ";;,,", "en;q=x", "en;q=-1", String.duplicate("x,", 5000)] do
        assert Languages.resolve([{:accept_language, header}]) == "nl", "#{inspect(header)} named a language"
      end
    end

    test "only the first twenty entries of a header are read" do
      others = fn n -> String.duplicate("fr,", n) end
      assert Languages.resolve([{:accept_language, others.(19) <> "en"}]) == "en"
      assert Languages.resolve([{:accept_language, others.(20) <> "en"}]) == "nl"
    end

    test "a browser never gets the pseudo-language, and a choice can" do
      assert Languages.resolve([{:accept_language, "en-XA, pt"}]) == "en"
      config(default: "nl", offered: ["nl", "en_XA"])
      assert Languages.resolve([{:accept_language, "en-XA"}]) == "nl"
      assert Languages.resolve(["en_XA"]) == "en_XA"
    end
  end

  describe "put/1" do
    test "sets the language of this process, answers with it, and another process has its own" do
      config(default: "en", offered: ["en", "nl"])
      assert Languages.put("nl") == "nl"
      assert Languages.current() == "nl"
      assert Task.await(Task.async(&Languages.current/0)) == "en"
      assert Languages.put("fr") == "en"
      assert Languages.current() == "en"
    end

    test "tag/1 is the form of HTML" do
      assert Languages.tag("pt_BR") == "pt-BR"
      assert Languages.tag("nl") == "nl"
    end
  end

  test "a text to somebody else is worded in their language, and the process keeps its own, also when wording it fails" do
    config(default: "en", offered: ["en", "nl", "en_XA"])
    Languages.put("nl")
    assert Languages.with_language("en_XA", &Languages.current/0) == "en_XA"
    assert Languages.with_language("fr", &Languages.current/0) == "en"
    assert_raise RuntimeError, fn -> Languages.with_language("en_XA", fn -> raise "no words" end) end
    assert Languages.current() == "nl"
  end

  test "a language is listed by its own name, with the region when it has one, and by its code when the name is not known" do
    assert Enum.map(["en", "nl", "pt_BR", "eo", "en_XA"], &Languages.name/1) == ["English", "Nederlands", "Português (BR)", "eo", "[English]"]
  end

  describe "validate!/2" do
    test "a right configuration passes" do
      assert Languages.validate!([], :prod) == :ok
      assert Languages.validate!([default: "nl", offered: ["nl", "pt_BR"], words: AppWords, names: ["Acme"]], :prod) == :ok
      assert Languages.validate!([offered: ["en", "en_XA"]], :dev) == :ok
      assert Languages.validate!([offered: ["en", "en_XA"]], :test) == :ok
    end

    test "each mistake is refused with what is wrong" do
      for {config, words} <- [
            {%{default: "en"}, "keyword list"},
            {[defualt: "nl"], ":defualt is not a key"},
            {[default: "nl", offered: ["en"]], "\"nl\" is not in `offered:`"},
            {[offered: []], "`offered:` is a list"},
            {[offered: "en"], "`offered:` is a list"},
            {[offered: ["en", "pt-BR"]], "`offered:` is a list"},
            {[offered: ["en", "../x"]], "`offered:` is a list"},
            {[offered: ["en", "en"]], "twice"},
            {[names: [""]], "`names:`"},
            {[names: "Acme"], "`names:`"},
            {[words: Enum], "`words:`"},
            {[words: NoSuchBackend], "`words:`"}
          ] do
        assert_raise ArgumentError, ~r/Samen\.Languages: .*#{Regex.escape(words)}/, fn -> Languages.validate!(config, :dev) end
      end
    end

    test "the pseudo-language is refused in production" do
      assert_raise ArgumentError, ~r/not for production/, fn -> Languages.validate!([offered: ["en", "en_XA"]], :prod) end
    end

    test "samen_core does not start with a wrong configuration" do
      config(offered: ["nl"])
      assert_raise ArgumentError, ~r/the default "en"/, fn -> SamenCore.Application.start(:normal, []) end
    end
  end

  describe "a text" do
    setup do
      config(default: "en", offered: ["en", "nl", "fr", "en_XA"])
    end

    test "is English in English, and in a language that has no translation of it" do
      for language <- ["en", "fr"] do
        Languages.put(language)
        assert Texts.contacts() == "Contacts"
        assert Texts.renews("3 May") == "Renews on 3 May."
        assert {Texts.calls(1), Texts.calls(2)} == {"1 call", "2 calls"}
      end

      Languages.put("nl")
      assert Texts.untranslated() == "Nobody translated this"
    end

    test "is the framework's translation where there is one" do
      Languages.put("nl")
      assert Texts.contacts() == "Contacten"
      assert Texts.renews("3 mei") == "Verlengt op 3 mei."
      assert {Texts.calls(1), Texts.calls(2)} == {"1 gesprek", "2 gesprekken"}
    end

    test "is the app's word before the framework's, in English too, and the framework's where the app has none" do
      config(default: "en", offered: ["en", "nl"], words: AppWords)
      assert Texts.contacts() == "People"
      assert Texts.renews("3 May") == "Renews on 3 May."
      assert Texts.calls(2) == "2 calls"

      Languages.put("nl")
      assert Texts.contacts() == "Relaties"
      assert Texts.renews("3 mei") == "Verlengt op 3 mei."
      assert {Texts.calls(1), Texts.calls(2)} == {"1 belletje", "2 belletjes"}
    end

    test "of the app's own pages does not come from its words for the framework" do
      config(default: "en", offered: ["en", "nl"], words: AppWords)
      Languages.put("nl")
      assert Gettext.gettext(AppOwnPages, "Contacts") == "Contacten"
      assert Gettext.ngettext(AppOwnPages, "1 call", "%{count} calls", 2) == "2 gesprekken"
    end

    test "is in brackets in the pseudo-language, with its values, whatever the app's words say" do
      config(default: "en", offered: ["en", "en_XA"], words: AppWords)
      Languages.put("en_XA")
      assert Texts.contacts() == "[Contacts]"
      assert Texts.renews("3 May") == "[Renews on 3 May.]"
      assert {Texts.calls(1), Texts.calls(2)} == {"[1 call]", "[2 calls]"}
      assert Gettext.gettext(AppOwnPages, "Contacts") == "[Contacts]"
    end

    test "that misses a value says so in every language, and is not put in brackets" do
      for language <- ["en", "nl", "en_XA"] do
        Languages.put(language)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            refute Gettext.gettext(SamenCore.Test.OwnWords, "Renews on %{date}.") =~ "["
          end)

        assert log =~ "missing Gettext bindings: [:date]"
      end
    end

    test "of samen_core itself has a backend that takes the app's words" do
      config(default: "en", offered: ["en"], words: AppWords)
      assert Gettext.gettext(Samen.Gettext, "Contacts") == "People"
    end
  end
end
