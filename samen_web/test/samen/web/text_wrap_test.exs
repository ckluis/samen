defmodule Samen.Web.TextWrapTest do
  @moduledoc """
  `mix samen.text.wrap` (`Samen.Lint.Text.Wrap`): plain texts of a template go into Gettext, and what needs a person stays as it is and is named.
  """
  # MUTATION_OWNS: samen_core/lib/samen/lint/text/wrap.ex
  use ExUnit.Case, async: true

  alias Samen.Lint.Text
  alias Samen.Lint.Text.Wrap

  defp page(template, uses \\ "  use Phoenix.Component\n") do
    body = template |> String.split("\n") |> Enum.map_join("\n", &if(&1 == "", do: "", else: "    " <> &1))
    "defmodule A do\n#{uses}\n  def render(assigns) do\n    ~H\"\"\"\n#{body}    \"\"\"\n  end\nend\n"
  end

  # The template after the change, and what is left: `{line in the template, text}`.
  defp wrap(template) do
    source = page(template)
    {changed, count, left} = Wrap.wrap(source, "lib/a.ex", "A.Gettext")
    assert (count > 0) == String.contains?(changed, "  use Phoenix.Component\n  use Gettext, backend: A.Gettext\n")
    {String.replace(changed, "  use Gettext, backend: A.Gettext\n", "") |> template_of(), Enum.map(left, &{&1.line - 5, &1.text})}
  end

  defp template_of(source) do
    [_, template] = Regex.run(~r/~H"""\n(.*)    """/s, source)
    template |> String.split("\n") |> Enum.map_join("\n", &String.replace_prefix(&1, "    ", ""))
  end

  test "a text that fills its tag, stands beside a block or beside an icon, and an attribute" do
    assert wrap("""
           <h1>Contacts</h1>
           <div>
             Nobody answered
             this week.
             <p title="Archive this contact"><.icon name="box" /> Archive</p>
           </div>
           <.button label='Save' disabled>Send it</.button>
           """) ==
             {"""
              <h1>{gettext("Contacts")}</h1>
              <div>
                {gettext("Nobody answered this week.")}
                <p title={gettext("Archive this contact")}><.icon name="box" /> {gettext("Archive")}</p>
              </div>
              <.button label={gettext("Save")} disabled>{gettext("Send it")}</.button>
              """, []}
  end

  test "the branches of a condition, and a list of links" do
    assert wrap("""
           <%= if @open do %>Still open<% else %>Closed now<% end %>
           <nav><a href="/a">First page</a> <a href="/b">Second page</a></nav>
           """) ==
             {"""
              <%= if @open do %>{gettext("Still open")}<% else %>{gettext("Closed now")}<% end %>
              <nav><a href="/a">{gettext("First page")}</a> <a href="/b">{gettext("Second page")}</a></nav>
              """, []}
  end

  test "a part of a sentence stays, with a value, with a tag, and inside the tag" do
    for template <- [
          "<p>Renews on {@date}</p>\n",
          "<p>{@count} replies</p>\n",
          "<p><%= @count %> replies</p>\n",
          "<p>Read <b>the terms</b> first</p>\n",
          "<p>Read <b>{@terms}</b> first</p>\n",
          "<p>Read this<br/>and that</p>\n",
          "<p>Read this <.link href=\"/a\">page</.link></p>\n"
        ] do
      {unchanged, left} = wrap(template)
      assert unchanged == template
      assert left != [], template
    end

    assert {_, [{1, "Read"}, {1, "the terms"}, {1, "first"}]} = wrap("<p>Read <b>the terms</b> first</p>\n")
  end

  test "signs of HTML are read, other entities are left, and a text is written as Elixir writes it" do
    assert wrap(~S"""
           <p>Terms &amp; "conditions" of 100% &lt;b&gt;</p>
           <p title="It costs #{5}, a \ b">x</p>
           <p>Add&nbsp;one</p>
           """) ==
             {~S"""
              <p>{gettext("Terms & \"conditions\" of 100% <b>")}</p>
              <p title={gettext("It costs \#{5}, a \\ b")}>x</p>
              <p>Add&nbsp;one</p>
              """, [{3, "Add&nbsp;one"}]}

    # `&amp;lt;` shows `&lt;`, not `<`.
    assert {~s|<p>{gettext("Write &lt; here")}</p>\n|, []} = wrap("<p>Write &amp;lt; here</p>\n")
  end

  test "a declaration is no text" do
    assert wrap("<!DOCTYPE html>\n<title>Contacts</title>\n") == {"<!DOCTYPE html>\n<title>{gettext(\"Contacts\")}</title>\n", []}
    assert wrap("<!DOCTYPE html> Some words\n") == {"<!DOCTYPE html> Some words\n", [{1, "<!DOCTYPE html> Some words"}]}
  end

  test "what the check passes, stays: code, a name with a reason, a value in Gettext" do
    template = """
    <code>mix run this</code>
    <%!-- text: the name of a standard --%>
    <p title="OpenID">OpenID Connect</p>
    <pre>some output</pre>
    <p title={gettext("Save")} class="a b">{gettext("Contacts")}</p>
    """

    assert wrap(template) == {template, []}
  end

  test "where {…} is switched off, and between quotes, the text is left" do
    assert {_, [{1, "Some words"}]} = wrap("<p phx-no-curly-interpolation>Some words</p>\n")
    assert {~s|<p><i phx-no-curly-interpolation>{</i></p><p>{gettext("Some words")}</p>\n|, []} = wrap("<p><i phx-no-curly-interpolation>{</i></p><p>Some words</p>\n")

    source = ~S"""
    defmodule A do
      def a(assigns), do: ~H"<p>Some words</p>"
      def b(assigns), do: ~H|<p title="Ünder">Some more</p>|
    end
    """

    assert {changed, 2, [%{line: 2, text: "Some words"}]} = Wrap.wrap(source, "lib/a.ex", "B.Gettext")

    assert changed == ~S"""
           defmodule A do
             use Gettext, backend: B.Gettext
             def a(assigns), do: ~H"<p>Some words</p>"
             def b(assigns), do: ~H|<p title={gettext("Ünder")}>{gettext("Some more")}</p>|
           end
           """
  end

  test "`use Gettext` stands below the last `use`, in the module of the template, and once" do
    uses = "  @moduledoc \"One\"\n  use Phoenix.LiveView,\n    layout: false\n\n  alias X\n"
    {changed, 1, []} = Wrap.wrap(page("<p>Contacts</p>\n", uses), "lib/a.ex", "A.Gettext")
    assert changed =~ "    layout: false\n  use Gettext, backend: A.Gettext\n\n  alias X\n"

    {changed, 1, []} = Wrap.wrap(page("<p>Contacts</p>\n", "  @moduledoc \"One\"\n"), "lib/a.ex", "A.Gettext")
    assert changed =~ "  @moduledoc \"One\"\n  use Gettext, backend: A.Gettext\n"

    {changed, 1, []} = Wrap.wrap(page("<p>Contacts</p>\n", "  use Gettext, backend: B\n"), "lib/a.ex", "A.Gettext")
    refute changed =~ "A.Gettext"

    two = page("<p>Contacts</p>\n") <> String.replace(page("<b>{@x}</b>\n"), "defmodule A", "defmodule B")
    {changed, 1, []} = Wrap.wrap(two, "lib/a.ex", "A.Gettext")
    assert [first, second] = String.split(changed, "defmodule B")
    assert first =~ "use Gettext" and not (second =~ "use Gettext")
  end

  test "the result compiles, says what it said, and a second run changes nothing" do
    source =
      page("""
      <h1 title="It's here">Contacts</h1>
      <p>Couldn't &amp; "wouldn't" ü</p>
      <p>Renews on {@date}</p>
      """)

    {changed, 3, [_]} = Wrap.wrap(source, "lib/a.ex", "Samen.Web.Gettext")
    assert {^changed, 0, [_]} = Wrap.wrap(changed, "lib/a.ex", "Samen.Web.Gettext")
    assert [{:text, 9, "Renews on"}] = for(finding <- Text.scan_source(changed, "lib/a.ex"), do: {finding.kind, finding.line, finding.text})

    before = said(source, "Before")
    assert said(changed, "After") == before
    assert before =~ ~s(<p>Couldn't &amp; "wouldn't" ü</p>)
  end

  # What the page of a source shows: its HTML with quotes read, which a value has escaped and fixed text has not.
  defp said(source, name) do
    [{module, _}] = Code.compile_string(String.replace(source, "defmodule A", "defmodule #{inspect(__MODULE__)}.#{name}"))
    html = %{date: "3 May", __changed__: nil} |> module.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
    html |> String.replace("&#39;", "'") |> String.replace("&quot;", ~s("))
  end
end
