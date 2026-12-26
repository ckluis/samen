defmodule Samen.Lint.Text.Template do
  @moduledoc """
  Reads a HEEx template for `Samen.Lint.Text` and `Samen.Lint.Text.Wrap`, with the parser of the LiveView the app has.

  LiveView has no public parser of HEEx, so this is the one place that calls the private one. samen_core does not depend on LiveView: an app
  that has a template has LiveView, and without it a template is an error and never "no findings".
  """

  alias Samen.Lint.Text

  @parser Phoenix.LiveView.TagEngine.Parser
  @handler Phoenix.LiveView.HTMLEngine

  # What stands in these is no language.
  @silent ~w(code pre kbd samp style script)

  # Attributes that a person sees or hears whatever they say, and attributes of components that carry a text or a name in code.
  @spoken ~w(title label placeholder alt aria-label aria-description aria-roledescription aria-valuetext aria-placeholder data-confirm phx-disable-with)
  @maybe ~w(subtitle heading description text hint message empty name caption prompt note help value sub confirm action summary body tooltip)
  @code ~w(class style id type href src for d phx-click phx-change phx-submit phx-target phx-hook)

  @doc "The tokens of a template, with positions, in order. Raises on a template that cannot be read."
  @spec tokens(String.t(), String.t()) :: [tuple()]
  def tokens(source, path) do
    unless Code.ensure_loaded?(@parser) and function_exported?(@parser, :tokenize, 2) do
      raise "#{path} has a template, and the parser of LiveView (#{inspect(@parser)}.tokenize/2) is not here: the app has no phoenix_live_view, or one this version of Samen does not know"
    end

    # `apply/3`: samen_core has no dependency on LiveView.
    apply(@parser, :tokenize, [source, [file: path, tag_handler: @handler, split_comments: true, trim_leading: &Function.identity/1]])
  end

  @doc "The findings of a template (`t:Samen.Lint.Text.finding/0`)."
  @spec findings(String.t(), String.t()) :: [Text.finding()]
  def findings(source, path) do
    {_, found} = source |> tokens(path) |> Enum.reduce({[], []}, &token/2)
    found
  end

  # The first element is the stack of open tags, each with whether what stands in it is silent.
  defp token({:close, _, name, _}, {stack, found}), do: {close(stack, name), found}

  defp token({:text, text, meta}, {stack, found}) do
    if silent?(stack) or comment?(text, meta) or not letters?(text), do: {stack, found}, else: {stack, [%{kind: :text, line: line_of(text, meta), text: Text.squish(text)} | found]}
  end

  defp token({:body_expr, code, meta}, {stack, found}), do: {stack, if(silent?(stack), do: found, else: expression(code, meta, "") ++ found)}
  defp token({:eex, :expr, code, meta}, {stack, found}), do: {stack, if(silent?(stack), do: found, else: expression(code, meta, "") ++ found)}
  defp token({:eex, :start_expr, code, meta}, {stack, found}), do: {stack, if(silent?(stack), do: found, else: expression(code, meta, "\nend") ++ found)}
  defp token({:eex, _, _, _}, acc), do: acc
  defp token({:eex_comment, _, _}, acc), do: acc

  defp token({_type, name, attrs, meta}, {stack, found}) do
    silent? = silent?(stack) or silent_tag?(name, attrs)
    found = if silent?, do: found, else: Enum.flat_map(attrs, &attribute/1) ++ found
    {if(open?(meta), do: [{name, silent?} | stack], else: stack), found}
  end

  defp token(_other, acc), do: acc

  @doc false
  # Whether a tag has a closing one, unlike `<br>` and `<.icon />`.
  def open?(meta), do: not Map.has_key?(meta, :closing)

  @doc false
  def comment?(text, meta), do: String.starts_with?(String.trim_leading(text), "<!--") or Enum.any?(meta[:context] || [], &(&1 in [:comment_start, :comment_end]))

  @doc false
  def silent_tag?(name, attrs), do: name in @silent or Enum.any?(attrs, &match?({"translate", {:string, "no", _}, _}, &1))

  @doc false
  # A word, once entities such as `&nbsp;` are out of the text.
  def letters?(text), do: text |> String.replace(~r/&#?\w+;/, "") |> String.match?(~r/\p{L}{2}/u)

  defp silent?([{_, silent?} | _]), do: silent?
  defp silent?([]), do: false

  defp close([{name, _} | rest], name), do: rest
  defp close(stack, _), do: stack

  defp line_of(text, meta) do
    after_first_word = text |> String.trim_leading() |> String.graphemes() |> Enum.count(&(&1 in ["\n", "\r\n"]))
    meta.line_end - after_first_word
  end

  @doc false
  # Whether a person reads the value of this attribute.
  def shown?(name, value) when name in @spoken, do: letters?(value) and not String.match?(value, ~r/\A\S*(:\/\/|@|\/)\S*\z/)
  def shown?(name, value), do: name in @maybe and Text.words?(value)

  defp attribute({name, {:string, value, _}, meta}) when is_binary(name) do
    if shown?(name, value), do: [%{kind: :attribute, line: meta.line, text: Text.squish(value)}], else: []
  end

  defp attribute({name, {:expr, _, _}, _}) when name in @code, do: []
  defp attribute({_name, {:expr, code, meta}, _}), do: expression(code, meta, "")
  defp attribute(_), do: []

  # The parts of a block that are no expression by themselves (`else`, `"open" ->`) hold no text to show.
  defp expression(code, meta, ending) do
    case Code.string_to_quoted(code <> ending, line: meta.line, emit_warnings: false) do
      {:ok, ast} -> Text.literals(ast, :expression, meta.line)
      {:error, _} -> []
    end
  end
end
