defmodule Samen.Lint.Text.Wrap do
  @moduledoc """
  Puts the plain texts of a module's templates into Gettext: `<h1>Contacts</h1>` becomes `<h1>{gettext("Contacts")}</h1>`, and `title="Save"` becomes
  `title={gettext("Save")}`. `mix samen.text.wrap` runs it.

  It changes what needs no judgement, and leaves the rest, with the reason, for a person:

    * a text that stands beside a value or an inline tag is part of a sentence, and a sentence is one text (`gettext("Renews on %{date}.", date: d)`);
    * a text with an entity other than `&amp;`, `&lt;`, `&gt;` and `&quot;`;
    * strings in expressions, and texts outside templates.

  The page says the same as before. One difference is in its source: a quote or an apostrophe is now a value, which HEEx escapes (`couldn&#39;t`).
  """

  alias Samen.Lint.Text
  alias Samen.Lint.Text.Template

  # Tags that stand inside a sentence, and tags that carry no words and stand beside a label.
  @inline ~w(a abbr b br cite em i kbd code mark q s small span strong sub sup time u)
  @beside ~w(icon)
  @entities %{"&amp;" => "&", "&lt;" => "<", "&gt;" => ">", "&quot;" => ~s(")}

  @type left :: %{line: pos_integer(), text: String.t(), why: String.t()}

  @doc "The source with its plain texts in Gettext, how many those are, and what is left for a person. `backend` is the module of `use Gettext, backend:`."
  @spec wrap(String.t(), String.t(), String.t()) :: {String.t(), non_neg_integer(), [left()]}
  def wrap(source, path, backend) do
    counted = MapSet.new(Text.scan_source(source, path, Samen.Languages.names()), &{&1.line, &1.text})
    ast = Code.string_to_quoted!(source, file: path, columns: true, token_metadata: true)
    index = index(source)

    {edits, left} =
      for({module, sigil} <- sigils(ast), change <- template(sigil, path, counted), do: {module, change})
      |> Enum.split_with(&match?({_, {:edit, _, _, _}}, &1))

    texts = for {_, {:edit, from, to, text}} <- edits, do: {offset(index, from), offset(index, to), text}
    uses = for module <- edits |> Enum.map(&elem(&1, 0)) |> Enum.uniq(), at = use_line(module), do: {at_line(index, at), at_line(index, at), "  use Gettext, backend: #{backend}\n"}

    {replace(source, texts ++ uses), length(edits), for({_, {:left, line, text, why}} <- left, do: %{line: line, text: text, why: why})}
  end

  # ---------- the templates of a file, each with the module it stands in ----------

  defp sigils(ast), do: ast |> collect(nil, []) |> Enum.reverse()

  defp collect({:defmodule, _, [_, _]} = module, _outer, found), do: module |> elem(2) |> collect(module, found)
  defp collect({:sigil_H, _, [{:<<>>, _, [template]}, _]} = sigil, module, found) when is_binary(template), do: [{module, sigil} | found]
  defp collect({a, _, b}, module, found), do: collect(b, module, collect(a, module, found))
  defp collect({a, b}, module, found), do: collect(b, module, collect(a, module, found))
  defp collect(list, module, found) when is_list(list), do: Enum.reduce(list, found, &collect(&1, module, &2))
  defp collect(_, _, found), do: found

  # The line below the last `use` of the module, else below its moduledoc or its first line. `nil` when it uses Gettext already.
  defp use_line({:defmodule, meta, [_, [{:do, body}]]}) do
    body = with {:__block__, _, statements} <- body, do: statements
    statements = List.wrap(body)

    unless Enum.any?(statements, &match?({:use, _, [{:__aliases__, _, [:Gettext]} | _]}, &1)) do
      statement = List.last(Enum.filter(statements, &match?({:use, _, _}, &1))) || Enum.find(statements, &match?({:@, _, [{:moduledoc, _, _}]}, &1))
      if statement, do: end_line(statement) + 1, else: meta[:do][:line] + 1
    end
  end

  defp end_line({_, meta, _} = statement) do
    {_, last} = Macro.prewalk(statement, meta[:line], fn node, last -> {node, max(last, node_line(node))} end)
    max(last, meta[:end_of_expression][:line] || 0)
  end

  defp node_line({_, meta, _}) when is_list(meta), do: max(meta[:line] || 0, meta[:closing][:line] || 0)
  defp node_line(_), do: 0

  # ---------- one template ----------

  defp template({:sigil_H, meta, [{:<<>>, text_meta, [template]}, _]}, path, counted) do
    tokens = template |> Template.tokens(path) |> List.to_tuple()
    lines = index(template)
    at = position(meta, text_meta[:indentation] || 0)
    below = Text.template_offset(meta)
    quoted? = meta[:delimiter] == ~s(")

    # A text is changed when `Samen.Lint.Text` counts it: what passes there stays as it is.
    counts? = fn line, text -> MapSet.member?(counted, {line + below, Text.squish(text)}) end

    0..(tuple_size(tokens) - 1)//1
    |> Enum.flat_map(fn i ->
      case elem(tokens, i) do
        {:text, text, %{line_end: line, column_end: column}} ->
          to = offset(lines, {line, column})
          words = String.trim(text)
          from = to - byte_size(String.trim_leading(text))
          first = position_of(template, from)

          if words != "" and counts?.(elem(first, 0), text),
            do: [change(first, position_of(template, from + byte_size(words)), words, why_not(tokens, i, words, quoted?), at)],
            else: []

        {type, _name, attrs, %{} = _meta} when is_list(attrs) ->
          Enum.flat_map(attrs, &attribute(type, &1, template, lines, counts?, quoted?, at))

        _ ->
          []
      end
    end)
  end

  defp change({line, _} = from, to, words, why, at) do
    case why do
      nil -> {:edit, at.(from), at.(to), "{gettext(#{literal(words)})}"}
      why -> {:left, elem(at.({line, 1}), 0), Text.squish(words), why}
    end
  end

  defp attribute(type, {name, {:string, value, %{delimiter: delimiter}}, %{line: line, column: column}}, template, lines, counts?, quoted?, at) when is_binary(name) do
    from = offset(lines, {line, column})
    written = name <> "=" <> <<delimiter>> <> value <> <<delimiter>>

    cond do
      not (Template.shown?(type, name, value) and counts?.(line, value)) ->
        []

      binary_part(template, from, min(byte_size(written), byte_size(template) - from)) != written ->
        [{:left, elem(at.({line, 1}), 0), Text.squish(value), "the attribute is not written as name=\"value\""}]

      true ->
        value_at = from + byte_size(name) + 1
        [change(position_of(template, value_at), position_of(template, from + byte_size(written)), value, unreadable(value, quoted?), at)]
    end
  end

  defp attribute(_, _, _, _, _, _, _), do: []

  defp literal(words), do: @entities |> Enum.reduce(Text.squish(words), fn {entity, sign}, text -> if entity == "&amp;", do: text, else: String.replace(text, entity, sign) end) |> String.replace("&amp;", "&") |> inspect(printable_limit: :infinity)

  # ---------- what is left for a person ----------

  defp why_not(tokens, i, words, quoted?) do
    before = beside(tokens, i, -1)
    next = beside(tokens, i, 1)

    cond do
      why = unreadable(words, quoted?) -> why
      part?(before, :before) or part?(next, :next) -> "it is part of a sentence with a value or a tag"
      inside_sentence?(tokens, i) -> "it is part of a sentence with a value or a tag"
      no_curly?(tokens, i) -> "the template switches {…} off here"
      true -> nil
    end
  end

  defp unreadable(words, quoted?) do
    cond do
      words =~ "<!" -> "it has a declaration"
      Regex.scan(~r/&#?\w+;/, words) |> List.flatten() |> Enum.any?(&(not is_map_key(@entities, &1))) -> "it has an entity"
      quoted? -> "the template stands between quotes"
      true -> nil
    end
  end

  # The nearest token that is no blank and no comment.
  defp beside(tokens, i, step) do
    case at(tokens, i + step) do
      {:text, text, meta} = token -> if String.trim(text) == "" or Template.comment?(text, meta), do: beside(tokens, i + step, step), else: token
      {:eex_comment, _, _} -> beside(tokens, i + step, step)
      token -> token
    end
  end

  defp at(tokens, i) when i >= 0 and i < tuple_size(tokens), do: elem(tokens, i)
  defp at(_, _), do: nil

  # Does the neighbour belong to the sentence? The tag around the text does not, and neither does a tag that starts a block of its own.
  defp part?(nil, _), do: false
  defp part?({:text, _, _}, _), do: true
  defp part?({:body_expr, _, _}, _), do: true
  defp part?({:eex, kind, _, _}, :before), do: kind not in [:start_expr, :middle_expr]
  defp part?({:eex, kind, _, _}, :next), do: kind not in [:middle_expr, :end_expr]
  defp part?({:close, type, name, _}, :before), do: inline?(type, name)
  defp part?({:close, _, _, _}, :next), do: false
  defp part?({type, name, _, meta}, :before), do: not Template.open?(meta) and inline?(type, name)
  defp part?({type, name, _, _}, :next), do: inline?(type, name)

  defp inline?(:tag, name), do: name in @inline
  defp inline?(:slot, _), do: false
  defp inline?(_component, name), do: name not in @beside

  # `<b>two</b> of them`: the text fills its tag, and the tag stands in a sentence.
  defp inside_sentence?(tokens, i) do
    with {type, name, _, _} when type not in [:text, :close, :eex] <- beside(tokens, i, -1),
         true <- inline?(type, name),
         {:close, ^type, ^name, _} <- beside(tokens, i, 1) do
      open = index_beside(tokens, i, -1)
      close = index_beside(tokens, i, 1)
      sentence?(beside(tokens, open, -1), :before) or sentence?(beside(tokens, close, 1), :next)
    else
      _ -> false
    end
  end

  # Beside an inline tag, another inline tag is a list of links or badges; a text or a value makes it a sentence.
  defp sentence?({kind, _, _} = token, side) when kind in [:text, :body_expr], do: part?(token, side)
  defp sentence?({:eex, _, _, _} = token, side), do: part?(token, side)
  defp sentence?(_, _), do: false

  defp index_beside(tokens, i, step), do: if(at(tokens, i + step) == beside(tokens, i, step), do: i + step, else: index_beside(tokens, i + step, step))

  defp no_curly?(tokens, i) do
    Enum.reduce(0..(i - 1)//1, [], fn j, stack ->
      case elem(tokens, j) do
        {:close, _, _, _} -> Enum.drop(stack, 1)
        {_, _, attrs, meta} when is_list(attrs) -> if Template.open?(meta), do: [List.keymember?(attrs, "phx-no-curly-interpolation", 0) | stack], else: stack
        _ -> stack
      end
    end)
    |> Enum.any?()
  end

  # ---------- positions: lines and columns count from 1, columns in code points ----------

  # From a position in the template to one in the file.
  defp position(meta, indentation) do
    if meta[:delimiter] == ~s(""") do
      fn {line, column} -> {line + meta[:line], column + indentation} end
    else
      fn {line, column} -> {line + meta[:line] - 1, if(line == 1, do: column + meta[:column] + 2, else: column)} end
    end
  end

  # The byte at which each line starts.
  defp index(source) do
    {starts, _} = source |> String.split("\n") |> Enum.map_reduce(0, fn line, at -> {{at, line}, at + byte_size(line) + 1} end)
    List.to_tuple(starts)
  end

  defp offset(index, {line, column}) do
    {start, text} = elem(index, line - 1)
    start + (text |> String.codepoints() |> Enum.take(column - 1) |> Enum.join() |> byte_size())
  end

  defp at_line(index, line), do: index |> elem(line - 1) |> elem(0)

  defp position_of(source, byte) do
    lines = source |> binary_part(0, byte) |> String.split("\n")
    {length(lines), length(String.codepoints(List.last(lines))) + 1}
  end

  defp replace(source, edits) do
    edits
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.reduce(source, fn {from, to, text}, source -> binary_part(source, 0, from) <> text <> binary_part(source, to, byte_size(source) - to) end)
  end
end
