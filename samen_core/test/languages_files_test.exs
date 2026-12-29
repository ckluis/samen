defmodule Samen.Languages.FilesTest do
  @moduledoc "The translation files of an app: a new language, new and changed texts, and what is counted (`Samen.Languages.Files`)."
  # not async: the commands under test silence the shell of Mix, which is one for all tests
  use ExUnit.Case, async: false

  alias Expo.PO
  alias Mix.Tasks.Samen.Text
  alias Samen.Languages.Files

  setup do
    dir = Path.join(System.tmp_dir!(), "samen_files_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp set(dir, texts), do: %{name: "app", dir: dir, pots: %{"default" => PO.parse_string!(texts)}}

  @texts """
  msgid "Save"
  msgstr ""

  msgid "Delete this company?"
  msgstr ""

  msgid "%{count} entry"
  msgid_plural "%{count} entries"
  msgstr[0] ""
  msgstr[1] ""
  """

  defp file(dir, language \\ "nl"), do: Path.join([dir, language, "LC_MESSAGES", "default.po"])

  defp translate(dir, pairs) do
    text = Enum.reduce(pairs, File.read!(file(dir)), fn {msgid, msgstr}, text -> String.replace(text, ~s(msgid "#{msgid}"\nmsgstr ""), ~s(msgid "#{msgid}"\nmsgstr "#{msgstr}")) end)
    File.write!(file(dir), text)
  end

  defp entry(dir, msgid), do: Enum.find(PO.parse_file!(file(dir)).messages, &(IO.iodata_to_binary(&1.msgid) == msgid))

  test "a new language has every text, empty, with as many plurals as the language has", %{dir: dir} do
    sets = [set(dir, @texts)]
    assert Files.languages(sets) == []
    assert Files.merge!(sets, "pl") == [file(dir, "pl")]

    assert Files.languages(sets) == ["pl"]
    assert [%{language: "pl", total: 3, missing: missing, unknown: []}] = Files.status(sets, ["pl"])
    assert Enum.sort(missing) == ["%{count} entry", "Delete this company?", "Save"]
    assert File.read!(file(dir, "pl")) =~ "msgstr[2]"
    # Only the file of the language is left behind.
    assert dir |> Path.join("**/*") |> Path.wildcard() |> Enum.filter(&File.regular?/1) == [file(dir, "pl")]
  end

  test "a translation stays, a new text is empty, and one that nothing asks for goes", %{dir: dir} do
    Files.merge!([set(dir, @texts)], "nl")
    translate(dir, %{"Save" => "Opslaan", "Delete this company?" => "Dit bedrijf verwijderen?"})

    sets = [set(dir, ~s(msgid "Save"\nmsgstr ""\n\nmsgid "Something else altogether"\nmsgstr ""\n))]
    assert [%{total: 2, missing: ["Something else altogether"], unknown: ["Delete this company?", "%{count} entry"]}] = Files.status(sets, ["nl"])

    Files.merge!(sets, "nl")
    assert entry(dir, "Save").msgstr == ["Opslaan"]
    assert [%{missing: ["Something else altogether"], unknown: []}] = Files.status(sets, ["nl"])
  end

  test "a text whose English changed is in English again, and its earlier translation stands above it", %{dir: dir} do
    Files.merge!([set(dir, @texts)], "nl")
    translate(dir, %{"Save" => "Opslaan", "Delete this company?" => "Dit bedrijf verwijderen?"})
    sets = [set(dir, String.replace(@texts, "Delete this company?", "Delete this contact?"))]
    Files.merge!(sets, "nl")

    changed = entry(dir, "Delete this contact?")
    assert changed.msgstr == [""]
    refute Expo.Message.has_flag?(changed, "fuzzy")
    assert Enum.any?(changed.comments, &(&1 =~ "Dit bedrijf verwijderen?"))
    # The control: the text beside it did not change.
    assert entry(dir, "Save").msgstr == ["Opslaan"]

    # The comment is there once, also after the next merge.
    Files.merge!(sets, "nl")
    assert length(entry(dir, "Delete this contact?").comments) == 1
    assert [%{missing: missing}] = Files.status(sets, ["nl"])
    assert "Delete this contact?" in missing
  end

  test "a text with several forms is translated when each of them is", %{dir: dir} do
    sets = [set(dir, @texts)]
    Files.merge!(sets, "nl")
    write = fn from, to -> File.write!(file(dir), String.replace(File.read!(file(dir)), from, to)) end

    write.(~s(msgstr[0] ""), ~s(msgstr[0] "%{count} regel"))
    assert "%{count} entry" in hd(Files.status(sets, ["nl"])).missing
    write.(~s(msgstr[1] ""), ~s(msgstr[1] "%{count} regels"))
    refute "%{count} entry" in hd(Files.status(sets, ["nl"])).missing
  end

  test "in English nothing is missing, and a replaced word whose text is gone is named", %{dir: dir} do
    File.mkdir_p!(Path.dirname(file(dir, "en")))
    File.write!(file(dir, "en"), ~s(msgid "Save"\nmsgstr "Keep"\n\nmsgid "Gone"\nmsgstr "Went"\n))
    sets = [set(dir, @texts)]
    assert [%{missing: [], unknown: ["Gone"]} = row] = Files.status(sets, ["en"])
    assert Text.Status.line(row) =~ "1 that belong to no text"
    assert Files.languages(sets) == []
  end

  test "the framework's texts are those of its packages, each once", %{dir: dir} do
    assert [%{name: "app", pots: app}, %{name: "samen", dir: words, pots: pots}] = Files.sets(dir)
    assert app == %{}
    assert words == Path.join(dir, Files.words_dir())
    assert %{"default" => default, "mail" => mail} = pots
    keys = Enum.map(default.messages, &Expo.Message.key/1)
    assert length(keys) > 10 and keys == Enum.uniq(keys)
    assert Enum.any?(mail.messages, &(IO.iodata_to_binary(&1.msgid) =~ "password"))
  end

  test "the task takes one language, written as one, that is not made from the texts themselves" do
    for {argv, why} <- [{[], "name one language"}, {["nl", "fr"], "name one language"}, {["nl-BE"], "not written as a language"}, {["../nl"], "not written as a language"}, {["en"], "no files to translate"}, {["en_XA"], "no files to translate"}] do
      assert_raise Mix.Error, ~r/#{why}/, fn -> Text.Language.run(argv) end
    end
  end

  test "after a new language the task says what is still to do" do
    steps = Text.Language.steps("nl")
    assert Enum.any?(steps, &(&1 =~ ~s(add "nl" to `offered:`)))
    refute Enum.any?(Text.Language.steps("en"), &(&1 =~ "offered:"))
  end
end
