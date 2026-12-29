defmodule Samen.Web.LanguageOfPagesTest do
  @moduledoc """
  No page has English left when a language is chosen: each page of the framework is opened in the pseudo-language, whose texts are in brackets, so a word
  outside brackets is one that nobody can translate. What a record holds is no text of a page: the records these pages show are known, and their values pass.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.WebTest.Pages

  @shown ~w(title placeholder aria-label alt data-confirm label phx-disable-with)
  # The code of a zone and of a currency, and the sample of an address.
  @signs ~w(UTC USD teammate@example.com)
  # What the seeds hold: values of one word, and the person who is signed in.
  @seeded ["growth", "basic", "bclear", "Ada Lovelace"]
  # Labels that the names of the app's own fields give, where it gave none.
  @own_fields ["Segment", "Insured", "Response time"]
  # An id, the initials of a name, the address and the key of an authenticator, the path of a page.
  @no_words ~r/[0-9a-f]{8}-[0-9a-f-]+|^\p{Lu}{2}$|otpauth:\S+|\b[A-Z2-7]{32}\b|\/[a-z\/]+ID\b/u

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
  defp code?(_label, text), do: text in @own_fields

  test "CONTROL: a word outside brackets is found, in a text, in an attribute and between two sentences" do
    html = ~s(<p title="Save">[Saved] now</p><p>[It is <b>ready</b> to go.] Next</p><style>.a { color: red }</style><p>Northwind [x]</p>)
    assert english(html, ["Northwind"]) == [{"title", "Save"}, {:text, "[Saved] now"}, {:text, "to go.] Next"}]
  end

  # `{where, text}` for each text with a word outside brackets. A bracket holds over the tags within a sentence, and no further than its block.
  defp english(html, values) do
    html = String.replace(html, ~r/<(style|script)\b.*?<\/\1>|<!--.*?-->/s, "")
    values = values |> Enum.uniq() |> Enum.sort_by(&(-String.length(&1)))

    {found, _depth} =
      ~r/<[^>]*>|[^<]+/
      |> Regex.scan(html)
      |> Enum.reduce({[], 0}, fn
        ["</" <> tag], {found, depth} -> {found, if(tag =~ ~r/^(td|th|div|p|section|h\d|li|label|button|option|summary|dd|dt)>/, do: 0, else: depth)}
        ["<" <> _ = tag], {found, depth} -> {attributes(tag, values) ++ found, depth}
        [text], {found, depth} -> text |> outside(depth) |> then(fn {rest, depth} -> {if(word?(rest, values), do: [{:text, plain(text)} | found], else: found), depth} end)
      end)

    Enum.reverse(found)
  end

  defp attributes(tag, values) do
    for [_, name, value] <- Regex.scan(~r/\b([a-z-]+)="([^"]*)"/, tag), name in @shown, {rest, _} = outside(value, 0), word?(rest, values), do: {name, plain(value)}
  end

  defp outside(text, depth) do
    {rest, depth} =
      text |> plain() |> String.graphemes() |> Enum.reduce({[], depth}, fn
        "[", {rest, depth} -> {rest, depth + 1}
        "]", {rest, depth} -> {rest, max(depth - 1, 0)}
        sign, {rest, 0} -> {[sign | rest], 0}
        _sign, inside -> inside
      end)

    {rest |> Enum.reverse() |> Enum.join(), depth}
  end

  defp word?(text, values), do: values |> Enum.reduce(String.replace(text, @no_words, " "), &String.replace(&2, &1, " ")) |> String.match?(~r/\p{L}{2,}/u)

  defp plain(text) do
    text |> String.replace("&#39;", "'") |> String.replace("&quot;", "\"") |> String.replace("&lt;", "<") |> String.replace("&gt;", ">") |> String.replace("&nbsp;", " ") |> String.replace("&amp;", "&")
    |> String.replace(~r/\s+/, " ") |> String.trim()
  end
end
