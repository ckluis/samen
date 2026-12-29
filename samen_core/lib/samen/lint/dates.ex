defmodule Samen.Lint.Dates do
  @moduledoc """
  Finds a date or a time that a page or a mail writes by hand instead of through `Samen.Format`, which knows the reader's language and time zone.
  `mix samen.verify.dates` runs it and holds the number of findings per file to a baseline (`Samen.Lint.Text.Baseline`).

  It reads the files of `lib` that people see: those of a web layer (`lib/my_app_web`, `web/`, `ui/`), and any other with a template or the body of a mail.
  There it finds

    * `:format` — `Calendar.strftime`, `to_iso8601` or `to_string` of a date or a time, and a text put together from `.year` and `.month`
    * `:today` — `Date.utc_today`; the reader's day is `Samen.TimeZones.today/0`
    * `:day` — `DateTime.to_date` and `NaiveDateTime.to_date`; the day a moment has for its reader is the date of `Samen.TimeZones.shift/2`

  An attribute of a template that a program reads (`datetime={DateTime.to_iso8601(at)}`) passes. A line that must stay as it is gives its reason,
  `# date: <why>` on the line or on the one above it; in a template `<%!-- date: <why> --%>`.
  """

  alias Samen.Lint.Text

  @type finding :: %{kind: atom(), line: pos_integer(), text: String.t()}

  @modules ~w(Date DateTime NaiveDateTime Time)a
  @seen ~r{(_web|/web|/ui)/|_web\.ex$}
  @template ~r/\b(Calendar\.strftime|Date\.utc_today|(?:Naive)?DateTime\.to_date|(?:Date|DateTime|NaiveDateTime|Time)\.to_(?:iso8601|string))\b/
  # attributes of a template whose value a person reads
  @shown ~w(title alt label placeholder aria-label summary caption hint)

  @doc "`{path, findings}` of every file with a finding under `root`."
  @spec scan(String.t()) :: [{String.t(), [finding()]}]
  def scan(root), do: for({path, source} <- files(root), found = scan_source(source, path), found != [], do: {path, found})

  @doc "The files `scan/1` reads, with their source."
  @spec files(String.t()) :: [{String.t(), String.t()}]
  def files(root) do
    for path <- Text.files(root), source = File.read!(Path.join(root, path)), seen?(path, source), do: {path, source}
  end

  defp seen?(path, source), do: path =~ @seen or path =~ ~r/\.heex$/ or source =~ ~r/~H"|\b(text|html)_body\b/

  @doc "The findings of one file, by line."
  @spec scan_source(String.t(), String.t()) :: [finding()]
  def scan_source(source, path \\ "nofile.ex") do
    found = if String.ends_with?(path, ".heex"), do: template(source, 0), else: elixir(source, path)
    excused = Text.excused(source, ~r/(#|<%!--) date: \S/)
    found |> Enum.reject(&MapSet.member?(excused, &1.line)) |> Enum.uniq() |> Enum.sort_by(&{&1.line, &1.text})
  end

  defp elixir(source, path) do
    {_, found} = source |> Code.string_to_quoted!(file: path, token_metadata: true) |> Macro.prewalk([], &node/2)
    found
  end

  defp node({:sigil_H, meta, [{:<<>>, _, [template]}, _]}, found), do: {nil, template(template, Text.template_offset(meta)) ++ found}

  defp node({{:., _, [{:__aliases__, _, [module]}, name]}, meta, _} = node, found) do
    case kind(module, name) do
      nil -> {node, found}
      kind -> {node, [%{kind: kind, line: meta[:line], text: "#{module}.#{name}"} | found]}
    end
  end

  defp node({:<<>>, meta, parts} = node, found) do
    if reads?(parts, :year) and reads?(parts, :month), do: {node, [%{kind: :format, line: meta[:line], text: "a text of .year and .month"} | found]}, else: {node, found}
  end

  defp node(node, found), do: {node, found}

  defp kind(:Calendar, :strftime), do: :format
  defp kind(:Date, :utc_today), do: :today
  defp kind(module, :to_date) when module in [:DateTime, :NaiveDateTime], do: :day
  defp kind(module, name) when module in @modules and name in [:to_iso8601, :to_string], do: :format
  defp kind(_module, _name), do: nil

  defp reads?(parts, field) do
    {_, found?} = Macro.prewalk(parts, false, fn node, found? -> {node, found? or match?({{:., _, [_, ^field]}, _, []}, node)} end)
    found?
  end

  # the lines of a template; `offset` lines of the file stand above its first
  defp template(text, offset) do
    for {line, number} <- text |> String.split("\n") |> Enum.with_index(offset + 1),
        [{at, length} | _] <- Regex.scan(@template, line, return: :index),
        call = binary_part(line, at, length),
        not (call =~ "to_iso8601" and for_a_program?(binary_part(line, 0, at))) do
      [module, name] = String.split(call, ".")
      %{kind: kind(String.to_existing_atom(module), String.to_existing_atom(name)), line: number, text: call}
    end
  end

  # Does the call stand in the value of an attribute, and in none that is shown?
  defp for_a_program?(before) do
    case Regex.run(~r/.*[\s<]([\w:-]+)=\{(.*)$/, before) do
      [_, name, rest] -> name not in @shown and open?(rest, 0)
      nil -> false
    end
  end

  # Is the brace that stands before the text still open at its end?
  defp open?(_rest, depth) when depth < 0, do: false
  defp open?("", _depth), do: true
  defp open?("{" <> rest, depth), do: open?(rest, depth + 1)
  defp open?("}" <> rest, depth), do: open?(rest, depth - 1)
  defp open?(<<_, rest::binary>>, depth), do: open?(rest, depth)
end
