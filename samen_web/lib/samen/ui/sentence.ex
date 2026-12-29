defmodule Samen.UI.Sentence do
  @moduledoc false
  # A sentence with tags in it. A sentence is one text for whoever translates it, because another language puts the words in another order, so its tags stand in
  # the text and the page says what they become:
  #
  #     <.sentence text={gettext("Stopped at the budget: <b>this is not a partial answer</b>.")} />
  #
  #     <.sentence text={gettext("Charges appear on your <link>invoices</link>.")}>
  #       <:tag :let={words} name="link"><a href={@path}>{words}</a></:tag>
  #     </.sentence>
  #
  #     <.sentence text={gettext("Runs of <workflow/>")}>
  #       <:tag name="workflow"><b>{@workflow.title}</b></:tag>
  #     </.sentence>
  #
  # `<b>`, `<strong>`, `<em>` and `<code>` need no slot. Any other tag is the slot of that name, which gets the words inside; a tag without a slot shows its words.
  # Every word is escaped as in any template, so neither a translation nor a value can bring markup of its own into the page. A value that somebody typed goes
  # into a slot, as the title above: inside the text it would be read for tags.
  use Phoenix.Component

  @plain ~w(b strong em code)
  @tag ~r{<([a-z_]+)(?:/>|>(.*?)</\1>)}su

  attr :text, :string, required: true, doc: "the sentence, from Gettext"

  slot :tag, doc: "what a tag of the sentence becomes" do
    attr :name, :string, required: true
  end

  def sentence(assigns) do
    assigns = assign(assigns, :parts, parts(assigns.text))

    ~H"""
    <%= for {tag, words} <- @parts do %><.part tag={tag} words={words} slot={slot_of(@tag, tag)} /><% end %>
    """
  end

  # `slot` is the slot of the tag, or `[]`
  defp part(%{tag: nil} = assigns), do: ~H"{@words}"
  defp part(%{slot: [_ | _]} = assigns), do: ~H"{render_slot(@slot, @words)}"
  defp part(%{tag: tag} = assigns) when tag in @plain, do: ~H"<.dynamic_tag tag_name={@tag}>{@words}</.dynamic_tag>"
  defp part(assigns), do: ~H"{@words}"

  defp slot_of(slots, name), do: Enum.filter(slots, &(&1.name == name))

  @doc """
  The same for a text that is no component, a notice for example: the parts of `text` in order, with each empty tag replaced by its value. A value is any
  term a template prints, so a protected one stays what it is:

      fill(gettext("<person/> cancelled this run."), person: name)   # [name, " cancelled this run."]
  """
  @spec fill(String.t(), keyword()) :: [term()]
  def fill(text, values) do
    values = Map.new(values, fn {name, value} -> {Atom.to_string(name), value} end)
    text |> parts() |> Enum.flat_map(fn {tag, words} -> values |> Map.get(tag, words) |> List.wrap() end)
  end

  @doc false
  # `{tag or nil, words}` in the order of the sentence.
  def parts(text) do
    @tag
    |> Regex.split(text, include_captures: true)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn piece ->
      case Regex.run(@tag, piece) do
        [^piece, name] -> {name, ""}
        [^piece, name, words] -> {name, words}
        _ -> {nil, piece}
      end
    end)
  end
end
