defmodule Samen.UI.SentenceTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import Samen.UI

  defp html(rendered), do: rendered |> rendered_to_string() |> String.trim()

  test "the plain tags of a sentence are tags, and the words around them keep their spaces" do
    assigns = %{}
    assert html(~H|<p><.sentence text="Set <code>:repo</code> to <b>record</b> them." /></p>|) == "<p>Set <code>:repo</code> to <b>record</b> them.</p>"
  end

  test "a tag with a slot becomes what the slot says, wherever a translation puts it" do
    assigns = %{path: "/invoices"}

    for {text, expected} <- [
          {"Charges are on your <link>invoices</link>.", ~s(Charges are on your <a href="/invoices">invoices</a>.)},
          {"<link>Rechnungen</link> zeigen die Kosten.", ~s(<a href="/invoices">Rechnungen</a> zeigen die Kosten.)}
        ] do
      assigns = Map.put(assigns, :text, text)
      assert html(~H|<.sentence text={@text}><:tag :let={words} name="link"><a href={@path}>{words}</a></:tag></.sentence>|) == expected
    end
  end

  test "a tag without words takes its value from the slot, which nobody reads for tags" do
    assigns = %{title: "<b>Mine</b>"}
    assert html(~H|<.sentence text="Runs of <workflow/>"><:tag name="workflow"><i>{@title}</i></:tag></.sentence>|) == "Runs of <i>&lt;b&gt;Mine&lt;/b&gt;</i>"
  end

  test "no markup comes in with the text: an unknown tag shows its words, and the rest is escaped" do
    assigns = %{text: ~s|<other>one</other> <script src="x">two</script> <b onclick="x">three</b> & <b>four|}
    assert html(~H|<.sentence text={@text} />|) == "one &lt;script src=&quot;x&quot;&gt;two&lt;/script&gt; &lt;b onclick=&quot;x&quot;&gt;three&lt;/b&gt; &amp; &lt;b&gt;four"
    # CONTROL: the plain tag is one
    assert html(~H|<.sentence text="<b>four</b>" />|) == "<b>four</b>"
  end

  test "the parts of a notice hold each value as the term it is, so a protected one stays protected" do
    masked = %Samen.Masked{token: "vt_x", label: :v}
    assert Samen.UI.Sentence.fill("<person/> cancelled run <n/>.", person: masked, n: 3) == [masked, " cancelled run ", 3, "."]
    assert Samen.UI.Sentence.fill("It is for <person/>.", person: ["Ada", " (admin)"]) == ["It is for ", "Ada", " (admin)", "."]
    # a value is not read for tags
    assert Samen.UI.Sentence.fill("Now <a/>", a: "<b/>", b: "no") == ["Now ", "<b/>"]
  end
end
