defmodule Samen.Web.LanguageOfPagesTest do
  @moduledoc """
  No page has English left when a language is chosen: each page of the framework is opened in the pseudo-language, whose texts are in brackets, so a word
  outside brackets is one that nobody can translate. What a record holds is no text of a page: the records these pages show are known, and their values pass.
  """
  use Samen.WebTest.DataCase, async: false

  import Samen.WebTest.Brackets, only: [english: 2]

  alias Samen.WebTest.Pages

  # The code of a zone and of a currency, and the sample of an address.
  @signs ~w(UTC USD teammate@example.com)
  # What the seeds hold: values of one word, and the person who is signed in.
  @seeded ["growth", "basic", "bclear", "Ada Lovelace"]
  # Labels that the names of the app's own fields give, where it gave none.
  @own_fields ["Segment", "Insured", "Response time"]

  setup do
    ctx = Pages.seed!()
    Gettext.put_locale("en_XA")
    ctx
  end

  test "of the texts and the attributes a person reads, every word is in brackets or comes from a record", ctx do
    pages = Pages.all(ctx)
    values = [ctx.org, @signs, @seeded, Pages.shown_by_seeds(), labels_of_the_app(), zones()] |> List.flatten()

    left =
      for page <- pages, label = elem(page, 0), html = Pages.open(ctx, page), {where, text} <- english(html, values), not code?(label, text), uniq: true do
        {label, where, text}
      end

    assert left == [], inspect(left, limit: :infinity, printable_limit: :infinity, width: 200)
    assert length(pages) >= 60
  end

  # The fields the app of these tests declares itself have the labels it gave them.
  defp labels_of_the_app, do: ~r/label: "([^"]+)"/ |> Regex.scan(File.read!("config/config.exs")) |> Enum.map(&Enum.at(&1, 1))

  # A zone has the name of its city, the same in every language.
  defp zones, do: Enum.map(Samen.TimeZones.names(), &Samen.TimeZones.label/1)

  # The data map shows the names of the app's own modules and tables, one word each.
  defp code?("operator/data_map", text), do: text =~ ~r/^(🔒 )?[\w.]+$/u
  # The one of an organization shows the names and the descriptions of the catalog, which are in English (ADR-064, D2).
  defp code?("settings/privacy/data-map", text), do: MapSet.member?(catalog(), text)
  defp code?(_label, text), do: text in @own_fields

  defp catalog do
    for kind <- Samen.DataMap.Organization.kinds(), %{label: label, description: description} <- [kind | kind.fields], text <- [label, description, ": #{description}"], is_binary(text), into: MapSet.new(), do: text |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  test "CONTROL: a word outside brackets is found, in a text, in an attribute and between two sentences" do
    html = ~s(<p title="Save">[Saved] now</p><p>[It is <b>ready</b> to go.] Next</p><style>.a { color: red }</style><p>Northwind [x]</p>)
    assert english(html, ["Northwind"]) == [{"title", "Save"}, {:text, "[Saved] now"}, {:text, "to go.] Next"}]
  end
end
