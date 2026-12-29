defmodule Samen.Lint.Text do
  @moduledoc """
  Finds text for people that is written into the code instead of passing through Gettext. `mix samen.verify.text` runs it and holds the
  result against a baseline (`Samen.Lint.Text.Baseline`).

  ## What it reads

    * **Templates** (`~H` and `.heex` files, read by `Samen.Lint.Text.Template`): text between tags; attributes a person sees or hears, such as
      `title`, `label`, `placeholder` and `aria-label`, and any attribute of a component that looks like words; strings in an expression that do. What stands in `<code>`, `<pre>`,
      `<style>`, `<script>`, or under `translate="no"`, passes.
    * **Code beside the templates**: the texts of `put_flash/3`; of `subject:`, `text_body:`, `html_body:` and `rendered_body:` (a notice); of `message:`; of `label:`,
      `title:` and the other keys a page shows; the page title; a default of a component's attribute; and what a function or a variable words whose name says so, such as `status_label/1`,
      `auth_content/4` or `subject = …`.
    * **`gettext(…)` where it runs at compile time**, in a module attribute or in the default of a component's attribute. The language is not known
      then, so everybody would get the default one. `gettext_noop/1` marks the text there, and the page looks it up.

  ## What passes

  A text inside a call of Gettext; a name listed in `config :samen_core, Samen.Languages, names: […]`; and a line with a reason, on the
  line itself or on the one above it: `# text: <why>`, in a template `<%!-- text: <why> --%>`. `# text of this file: <why>` covers the whole file, for one
  that writes no text for people at all, such as a format another program reads.

  ## What it cannot see

  A sentence that a function returns under no such key and no such name. `every: true` (`mix samen.verify.text --every`) finds that too: every string that
  looks like words, wherever it stands, but in a `raise`, a log, a comparison, a doc or a type. It asks a reason for each string that a program reads, so an
  app chooses it. A single word in lower case is found by neither; the pseudo-language shows it on the page (`Samen.Languages`).

  It reads source only. A template is read with the parser of the LiveView the app has, a private part of it: when that one changes, this check
  stops with an error, and no page of an app does.
  """

  alias Samen.Lint.Text.Template

  @type finding :: %{kind: atom(), line: pos_integer(), text: String.t()}

  @gettext ~w(gettext dgettext pgettext dpgettext ngettext dngettext pngettext dpngettext)a
  @noop ~w(gettext_noop dgettext_noop pgettext_noop dpgettext_noop ngettext_noop dngettext_noop pngettext_noop dpngettext_noop)a
  @wrapped @gettext ++ @noop

  # The keys of a keyword list or a map whose value a page or a mail shows.
  @shown ~w(label title subtitle heading page_title placeholder prompt hint help caption confirm empty subject text_body html_body message rendered_body)a

  # A function or a variable with such a name, or one that ends in it (`status_label/1`, `auth_content/4`), words something for a person.
  @worded ~w(label title subject body text message note hint caption heading sentence content copy crumbs)

  # What a developer or an operator at a shell reads, and formats of a date.
  @not_shown ~w(raise reraise strftime)a
  # and, for `every: true`, what the language itself takes as a string
  @code ~w(use import alias require fragment defexception @)a
  @docs ~w(moduledoc doc typedoc shortdoc deprecated)a

  @marker ~r/(#|<%!--) text: \S/
  @file_marker ~r/^\s*# text of this file: \S/m

  @doc """
  The findings of one file, by line. `path` says whether it is a template (`.heex`) or Elixir; `names` are the names that pass; with `every: true` the
  strings count that stand under no telling key or name.
  """
  @spec scan_source(String.t(), String.t(), [String.t()], keyword()) :: [finding()]
  def scan_source(source, path \\ "nofile.ex", names \\ [], opts \\ []) do
    found = if String.ends_with?(path, ".heex"), do: Template.findings(source, path), else: elixir(source, path, opts[:every] == true)
    excused = excused(source, @marker)

    found
    |> Enum.reject(&(&1.kind != :compile_time and (String.match?(source, @file_marker) or MapSet.member?(excused, &1.line) or passes?(&1.text, names))))
    |> Enum.sort_by(&{&1.line, &1.text})
  end

  @doc "`{path, findings}` of every file with a finding under `root`, in the directory `lib` without its mix tasks."
  @spec scan(String.t(), [String.t()], keyword()) :: [{String.t(), [finding()]}]
  def scan(root, names \\ [], opts \\ []) do
    for path <- files(root), found = scan_source(File.read!(Path.join(root, path)), path, names, opts), found != [], do: {path, found}
  end

  @doc "The files `scan/2` reads, relative to `root`."
  @spec files(String.t()) :: [String.t()]
  def files(root) do
    [root, "lib", "**", "*.{ex,heex}"] |> Path.join() |> Path.wildcard() |> Enum.map(&Path.relative_to(&1, root)) |> Enum.reject(&String.starts_with?(&1, "lib/mix/"))
  end

  @doc false
  # Does a string in code look like words for a person? A capitalised word, or two words; no path, class list, address or query.
  @spec words?(String.t()) :: boolean()
  def words?(text) do
    text = String.trim(text)

    String.match?(text, ~r/^\p{Lu}\p{L}+([ ,:!?…]|\.( |$)|\.\.|$)|\p{L}{2,} \p{L}+/u) and not code?(text)
  end

  # A query, a list of classes, CSS, a module, an address.
  defp code?(text) do
    String.match?(text, ~r/\b(SELECT|INSERT|UPDATE|DELETE|CREATE|ALTER|DROP|FROM|WHERE) |^[a-z0-9:_\/\[\].-]+-[a-z0-9:_\/\[\]. -]+$|var\(|^[^A-Z]*[a-z]: ?[^ ].*;|::|^\S+:\/\/|^Elixir\./)
  end

  @doc false
  # The literal texts in an expression that look like words, as findings of `kind`. What stands inside Gettext, a comparison, a raise or a log does not count.
  @spec literals(Macro.t(), atom(), pos_integer()) :: [finding()]
  def literals(ast, kind, line) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        node, found when is_binary(node) -> {node, add(found, node, kind, line)}
        {:<<>>, meta, parts}, found -> {nil, add(expressions(parts, kind, line) ++ found, joined(parts), kind, meta[:line] || line)}
        node, found -> {if(quiet?(node), do: nil, else: node), found}
      end)

    found
  end

  defp add(found, text, kind, line), do: if(words?(text), do: [%{kind: kind, line: line, text: squish(text)} | found], else: found)

  defp joined(parts), do: Enum.map_join(parts, fn part -> if is_binary(part), do: part, else: "…" end)

  defp expressions(parts, kind, line), do: Enum.flat_map(parts, fn part -> if is_binary(part), do: [], else: literals(part, kind, line) end)

  @doc false
  # How many lines of the file stand above the first line of a `~H`: the text of a heredoc starts on the line below the sigil.
  def template_offset(meta), do: if(meta[:delimiter] == ~s("""), do: meta[:line], else: meta[:line] - 1)

  @doc false
  def squish(text), do: text |> String.split() |> Enum.join(" ")

  defp quiet?({op, _, [_, _]}) when op in [:==, :!=, :===, :=~, :in], do: true
  defp quiet?({sigil, _, _}) when sigil in [:sigil_p, :sigil_H, :sigil_r], do: true
  defp quiet?({{:., _, [{:__aliases__, _, [:Logger]}, _]}, _, _}), do: true
  defp quiet?({call, _, args}) when is_list(args), do: name(call) in @wrapped or name(call) in @not_shown
  defp quiet?(_), do: false

  defp name({:., _, [_, name]}), do: name
  defp name(name), do: name

  # ---------- Elixir ----------

  defp elixir(source, path, every?) do
    ast = Code.string_to_quoted!(source, file: path, columns: true, token_metadata: true, literal_encoder: &{:ok, {:__block__, &2, [&1]}})
    {_, found} = Macro.prewalk(ast, [], &elixir_node(&1, &2, path))
    if every?, do: found ++ others(ast, MapSet.new(found, &{&1.line, &1.text})), else: found
  end

  # The strings that look like words and are not found yet.
  defp others(ast, seen) do
    {_, found} = Macro.prewalk(ast, [], &other/2)
    found |> Enum.uniq() |> Enum.reject(&MapSet.member?(seen, {&1.line, &1.text}))
  end

  defp other({:@, _, [{name, _, _}]}, found) when name in @docs or name in [:spec, :type, :typep, :opaque, :callback], do: {nil, found}
  defp other({:@, _, [attribute]}, found), do: {attribute, found}
  defp other({call, _, args}, found) when call in @code and is_list(args), do: {nil, found}
  defp other({{:__block__, _, [:doc]}, _}, found), do: {nil, found}
  defp other({sigil, _, _}, found) when sigil in [:sigil_w, :sigil_W], do: {nil, found}
  defp other({:<<>>, meta, parts}, found), do: {nil, add_other(expressions(plain(parts), :string, meta[:line]) ++ found, joined(parts), meta[:line])}
  defp other({:__block__, meta, [text]}, found) when is_binary(text), do: {nil, add_other(found, text, meta[:line])}
  defp other({def, _, [head | body]}, found) when def in [:def, :defp, :defmacro, :defmacrop], do: {[defaults(head) | body], found}
  defp other({:->, meta, [heads, body]}, found), do: {{:->, meta, [without_text(heads), body]}, found}
  defp other(node, found), do: {if(quiet?(node), do: nil, else: node), found}

  # Markup without a word between its tags, an icon for example, is no text, and neither is a code such as `GET` or `USD`.
  defp add_other(found, text, line) do
    if text |> String.replace(~r/<[^>]*>/, " ") |> words?() and not String.match?(text, ~r/^\s*[\p{Lu}\d_-]+\s*$/u), do: add(found, text, :string, line), else: found
  end

  # What a clause matches is read by the program.
  defp without_text(heads), do: Macro.prewalk(heads, fn node -> if(match?({:__block__, _, [text]} when is_binary(text), node), do: nil, else: node) end)

  defp defaults(head), do: head |> Macro.prewalker() |> Enum.flat_map(&with({:\\, _, [_, default]} <- &1, do: [default], else: (_ -> [])))

  defp elixir_node({:sigil_H, meta, [{:<<>>, _, [template]}, _]}, found, path) do
    {nil, Enum.map(Template.findings(template, path), &%{&1 | line: &1.line + template_offset(meta)}) ++ found}
  end

  defp elixir_node({:@, _, [{name, _, _}]}, found, _path) when name in @docs, do: {nil, found}

  # `attr :label, :string, default: "Save"` is evaluated when the module compiles, as a module attribute is.
  defp elixir_node({:attr, meta, [_ | _] = args} = node, found, _path), do: {node, default_of(args, meta) ++ compile_time(node, meta) ++ found}
  defp elixir_node({:@, meta, [{_, _, [value]}]} = node, found, _path), do: {node, compile_time(value, meta) ++ found}

  defp elixir_node({def, meta, [head, [_ | _] = body]} = node, found, path) when def in [:def, :defp] do
    if worded?(function_name(head)), do: {nil, worded(body, meta) ++ templates(body, path) ++ found}, else: {node, found}
  end

  defp elixir_node({:=, meta, [{name, _, context}, value]} = node, found, _path) when is_atom(context) do
    if worded?(name), do: {nil, worded(value, meta) ++ found}, else: {node, found}
  end

  defp elixir_node({call, meta, args} = node, found, _path) when is_list(args) do
    cond do
      quiet?(node) -> {nil, found}
      name(call) == :put_flash -> {nil, args |> plain() |> literals(:flash, meta[:line]) |> Kernel.++(found)}
      name(call) == :assign and match?([_, _], Enum.take(args, -2)) and unwrap(Enum.at(args, -2)) == :page_title -> {nil, literals(plain(List.last(args)), :title, meta[:line]) ++ found}
      true -> {node, found}
    end
  end

  defp elixir_node({key, value} = node, found, _path) do
    if unwrap(key) in @shown, do: {nil, literals(plain(value), kind(unwrap(key)), line(value, key)) ++ found}, else: {node, found}
  end

  defp elixir_node(node, found, _path), do: {node, found}

  # The templates inside a value whose literals are read above: `literals/3` leaves them out.
  defp templates(ast, path) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {:sigil_H, _, _} = node, found -> elixir_node(node, found, path)
        node, found -> {node, found}
      end)

    found
  end

  defp function_name({:when, _, [head, _]}), do: function_name(head)
  defp function_name({name, _, _}), do: name
  defp function_name(_), do: nil

  defp worded?(name) when is_atom(name) do
    name = Atom.to_string(name)
    Enum.any?(@worded, &(name == &1 or String.ends_with?(name, "_" <> &1)))
  end

  defp worded?(_), do: false

  # Of a function that is one word (`do: "urgent"`) that word counts too, which nowhere else looks like a text.
  defp worded(body, meta) do
    case plain(body) do
      [{:do, word}] when is_binary(word) -> if Template.letters?(word) and not code?(word), do: [%{kind: :worded, line: meta[:line], text: squish(word)}], else: []
      body -> literals(body, :worded, meta[:line])
    end
  end

  defp kind(key) when key in [:subject, :text_body, :html_body, :rendered_body], do: :mail
  defp kind(:message), do: :message
  defp kind(_), do: :label

  defp default_of(args, meta) do
    for options when is_list(options) <- Enum.map(args, &unwrap/1), {key, value} <- options, unwrap(key) == :default, found <- literals(plain(value), :default, line(value, key) || meta[:line]), do: found
  end

  defp compile_time(node, meta) do
    {_, found} =
      Macro.prewalk(node, [], fn
        {call, call_meta, args} = inner, found when is_list(args) ->
          if name(call) in @gettext, do: {nil, [%{kind: :compile_time, line: call_meta[:line] || meta[:line], text: "#{name(call)}(…)"} | found]}, else: {inner, found}

        inner, found ->
          {inner, found}
      end)

    found
  end

  defp line(value, key) do
    case {value, key} do
      {{_, meta, _}, _} when is_list(meta) -> meta[:line]
      {_, {_, meta, _}} -> meta[:line]
      _ -> nil
    end
  end

  defp unwrap({:__block__, _, [value]}), do: value
  defp unwrap(value), do: value

  # Literals come wrapped with their position (`literal_encoder`); `literals/3` reads them plain.
  defp plain(ast), do: Macro.prewalk(ast, &unwrap/1)

  # ---------- what passes ----------

  defp passes?(text, names) do
    rest = Enum.reduce(names, text, &String.replace(&2, &1, ""))
    not String.match?(rest, ~r/\p{L}{2}/u)
  end

  @doc false
  # The lines a reason covers, which `marker` finds: its own and the next.
  def excused(source, marker) do
    for {line, number} <- source |> String.split("\n") |> Enum.with_index(1), String.match?(line, marker), covered <- [number, number + 1], into: MapSet.new(), do: covered
  end
end
