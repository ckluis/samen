defmodule Samen.WebTest.Brackets do
  @moduledoc """
  A page in the pseudo-language `en_XA`, whose texts are English in brackets: a word outside brackets is one that nobody can translate. What a record
  holds is no text of a page; the test names those values.
  """
  import ExUnit.Assertions

  @shown ~w(title placeholder aria-label alt data-confirm label phx-disable-with)
  # An id, the initials of a name, the address and the key of an authenticator, the path of a page.
  @no_words ~r/[0-9a-f]{8}-[0-9a-f-]+|^\p{Lu}{2}$|otpauth:\S+|\b[A-Z2-7]{32}\b|\/[a-z\/]+ID\b/u

  @doc "The app offers only the pseudo-language until the test ends."
  def pseudo_only! do
    before = Application.fetch_env(:samen_core, Samen.Languages)
    Application.put_env(:samen_core, Samen.Languages, default: "en_XA", offered: ["en_XA"])
    locale = Gettext.get_locale()
    Gettext.put_locale("en_XA")

    ExUnit.Callbacks.on_exit(fn ->
      Gettext.put_locale(locale)
      with {:ok, value} <- before, do: Application.put_env(:samen_core, Samen.Languages, value), else: (:error -> Application.delete_env(:samen_core, Samen.Languages))
    end)
  end

  @doc "Every word of `html` is in brackets, or in `values`; the page has at least one text in brackets."
  def assert_translated!(html, values \\ []) do
    assert html =~ ~r/>\s*\[/
    assert english(html, values) == []
    html
  end

  @doc "Every sentence `message` has for a code its module writes out is in brackets. Answers how many."
  def assert_messages!(module) do
    source = module.module_info(:compile)[:source] |> to_string() |> File.read!()
    codes = ~r/def message\("([a-z_]+)"\)/ |> Regex.scan(source) |> Enum.map(&Enum.at(&1, 1))
    assert codes != []

    for code <- codes do
      text = with {_kind, text} <- module.message(code), do: text
      assert String.starts_with?(text, "[") and String.ends_with?(text, "]"), "#{inspect(module)} #{code}: #{text}"
    end

    length(codes)
  end

  @doc "`{where, text}` for each text with a word outside brackets. A bracket holds over the tags within a sentence, and no further than its block."
  def english(html, values) do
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
