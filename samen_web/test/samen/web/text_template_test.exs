defmodule Samen.Web.TextTemplateTest do
  @moduledoc """
  What `mix samen.verify.text` finds in a template (`Samen.Lint.Text.Template`). It stands in samen_web because the template is read with
  LiveView's own parser, which samen_core does not have.
  """
  # MUTATION_OWNS: samen_core/lib/samen/lint/text/template.ex
  use ExUnit.Case, async: true

  alias Samen.Lint.Text

  defp heex(template, names \\ []), do: for(finding <- Text.scan_source(template, "lib/a.html.heex", names), do: {finding.kind, finding.line, finding.text})

  describe "a finding is" do
    test "text between tags, on the line it starts, and through line breaks as one text" do
      assert heex("""
             <h1>Contacts</h1>
             <p>
               Nobody answered
               this week.
             </p>
             <.card>Open<:col>Name</:col></.card>
             """) == [{:text, 1, "Contacts"}, {:text, 3, "Nobody answered this week."}, {:text, 6, "Name"}, {:text, 6, "Open"}]
    end

    test "an attribute a person sees or hears, of a tag and of a component" do
      assert heex("""
             <input placeholder="email" aria-label="Search" data-role="Search field" />
             <.button title="Archive this contact" phx-disable-with="Saving…">x</.button>
             <.empty nothing="No contacts yet." row_class="Two words" id="Two words" />
             <div data-note="Two words"></div>
             """) == [
               {:attribute, 1, "Search"},
               {:attribute, 1, "email"},
               {:attribute, 2, "Archive this contact"},
               {:attribute, 2, "Saving…"},
               {:attribute, 3, "No contacts yet."}
             ]
    end

    test "a string in an expression that looks like words, also with values in it" do
      assert heex(~S"""
             <p>{if @open, do: "Still open", else: "closed"}</p>
             <p title={"Renews on #{@date}"}><%= @name || "No name" %></p>
             <%= if @all or "Every one" do %>x<% else %>y<% end %>
             """) == [{:expression, 1, "Still open"}, {:expression, 2, "No name"}, {:expression, 2, "Renews on …"}, {:expression, 3, "Every one"}]
    end

    test "text in a tag that stands beside a silent one" do
      assert heex("<p><code>mix help me</code> Run it</p>") == [{:text, 1, "Run it"}]
      assert heex(~S(<p translate="no">Acme Freight</p><p>Our freight</p>)) == [{:text, 1, "Our freight"}]
      assert heex("<br><style>.a { color: red }</style><img alt=\"\"/><b>Bold one</b>") == [{:text, 1, "Bold one"}]
    end

    test "a template inside a module, with the line of the file" do
      source = ~S'''
      defmodule A do
        def render(assigns) do
          ~H"""
          <div>
            <p>Hello there</p>
          </div>
          """
        end

        def small(assigns), do: ~H"<p>Hello again</p>"

        def empty_text(assigns), do: ~H"<p>And here</p>"
      end
      '''

      assert for(finding <- Text.scan_source(source, "lib/a.ex"), do: {finding.line, finding.text}) == [{5, "Hello there"}, {10, "Hello again"}, {12, "And here"}]
    end
  end

  describe "no finding is" do
    test "a text of Gettext, a value, a sign, an entity, a comment, a path and an address" do
      assert heex("""
             <p title={gettext("Archive this contact")}>{gettext("Contacts")} {@name} · &nbsp;&middot; 42 x</p>
             <!DOCTYPE html>
             <!-- Written for a developer -->
             <%!-- Written for a developer --%>
             <a href="/a page/b" title="/contacts/new" class={if @on, do: "is active"} id="Some id here">&rarr;</a>
             <input placeholder="you@example.com" />
             <input placeholder="https://example.com" />
             """) == []
    end

    test "what stands in code, pre, style or script, however deep" do
      assert heex("""
             <pre><span title="A title">Some output here</span></pre>
             <script>const a = "Some words here"</script>
             <code>{"Some words here"}</code>
             """) == []
    end

    test "a line with a reason, and a name of the app" do
      assert heex("""
             <%!-- text: the name of a standard --%>
             <p>OpenID Connect</p>
             <p>Not this one</p>
             """) == [{:text, 3, "Not this one"}]

      assert heex("<h1>Acme</h1>", ["Acme"]) == []
    end
  end

  test "a template that cannot be read is an error, never no findings" do
    assert_raise Phoenix.LiveView.TagEngine.Tokenizer.ParseError, fn -> heex("<p title=>x</p>") end
  end
end
