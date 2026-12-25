defmodule Samen.Suites.UnauthorizedCalls do
  @moduledoc false
  # The calls of the framework that pass `authorize?: false`. The policy of a suite that is off (`Samen.Policy.SuiteOff`) does not see
  # them, so `priv/suites/unauthorized_calls.tsv` says of each what it does then. One line for each function, tab-separated:
  #
  #     file   function/arity   calls   suite   when off   by   part
  #
  # `suite` is an id of `Samen.Suites`, several with a comma, `any` for a call that takes whatever resource it is given, or `none`. The rows of
  # `none` are of no suite that can be off; a file that has only such calls is one line with `*`. `when off` is
  #
  #   * `closed`: it is only reached through an action that the policy refuses, or a scan that finds no row; `by` names the module;
  #   * `asks`: the module in `by` asks `Samen.Suites` before;
  #   * `open`: it goes on, and `by` says why;
  #   * `wire`: nothing stops it yet, and the module in `by` is where the question belongs. A suite with such a line is not complete. Only
  #     these lines have the last field, the part of ADR-059 §9 that adds the question.
  #
  # `problems/1` compares the list with the source, both ways.

  @answers ~w(closed asks open wire)
  @parts ~w(S5.3)

  @type row :: %{file: String.t(), function: String.t(), calls: pos_integer(), suites: [String.t()], when_off: String.t() | nil, by: String.t() | nil, part: String.t() | nil}

  @doc "The list, as rows."
  @spec listed() :: [row()]
  def listed do
    for line <- :samen_core |> :code.priv_dir() |> Path.join("suites/unauthorized_calls.tsv") |> File.read!() |> String.split("\n", trim: true),
        not String.starts_with?(line, "#"),
        do: line |> String.split("\t") |> row()
  end

  defp row([file, function, calls, "none"]), do: %{file: file, function: function, calls: String.to_integer(calls), suites: [], when_off: nil, by: nil, part: nil}

  defp row([_file, _function, _calls, _suites, _when_off, _by] = line), do: row(line ++ [nil])

  defp row([file, function, calls, suites, when_off, by, part]),
    do: %{file: file, function: function, calls: String.to_integer(calls), suites: String.split(suites, ","), when_off: when_off, by: by, part: part}

  defp row(other), do: raise(ArgumentError, "a line of unauthorized_calls.tsv has four fields for `none` and six for a suite, or seven with a part, got: #{inspect(other)}")

  @doc "The suites that still have a call nothing stops."
  @spec incomplete() :: [String.t()]
  def incomplete, do: for(%{when_off: "wire", suites: suites} <- listed(), id <- suites, uniq: true, do: id) |> Enum.sort()

  @typedoc "What `sources/1` read: the modules, each with whether it asks for a suite, and the calls."
  @type sources :: %{asking: %{String.t() => boolean()}, sites: %{{String.t(), String.t()} => pos_integer()}}

  @doc "The sources under `root`, read once, for several calls of `problems/2`."
  @spec sources(Path.t()) :: sources()
  def sources(root), do: %{asking: modules(root), sites: sites(root)}

  @doc "Every disagreement between the list and the sources under `root`, a checkout of the framework; `[]` when there is none."
  @spec problems(Path.t() | sources(), [row()] | nil) :: [String.t()]
  def problems(root, rows \\ nil)
  def problems(root, rows) when is_binary(root), do: root |> sources() |> problems(rows)

  def problems(%{asking: asking, sites: sites}, rows) do
    rows = rows || listed()
    whole = for %{function: "*", file: file} <- rows, into: MapSet.new(), do: file
    found = for {{file, function}, calls} <- sites, reduce: %{}, do: (acc -> Map.update(acc, {file, if(file in whole, do: "*", else: function)}, calls, &(&1 + calls)))
    said = Map.new(rows, &{{&1.file, &1.function}, &1.calls})

    twice = for {key, [_, _ | _]} <- Enum.group_by(rows, &{&1.file, &1.function}), do: "#{name(key)} is listed twice"
    new = for {key, calls} <- found, calls != said[key], do: "#{name(key)} has #{calls} call(s) with `authorize?: false`, the list says #{said[key] || "nothing"}"
    gone = for {key, _calls} <- said, not is_map_key(found, key), do: "#{name(key)} is listed and has no such call"
    Enum.sort(twice ++ new ++ gone) ++ Enum.flat_map(rows, &answer(&1, asking))
  end

  defp name({file, function}), do: "#{file} #{function}"

  defp answer(%{suites: []}, _asking), do: []

  defp answer(%{suites: suites, when_off: when_off, by: by, part: part} = row, asking) do
    ids = ["any" | Enum.map(Samen.Suites.ids(), &to_string/1)]
    here = name({row.file, row.function})

    cond do
      suites -- ids != [] -> ["#{here}: no suite #{Enum.join(suites -- ids, ", ")} can be off"]
      when_off not in @answers -> ["#{here}: `#{when_off}` is none of #{Enum.join(@answers, ", ")}"]
      when_off == "wire" and to_string(part) not in @parts -> ["#{here}: nothing stops it, and the list does not name the part that will (one of #{Enum.join(@parts, ", ")})"]
      when_off != "wire" and part != nil -> ["#{here}: `#{when_off}` is an answer, so no part is to come"]
      when_off == "open" -> if String.length(by) > 15, do: [], else: ["#{here}: it goes on, and the list does not say why"]
      true -> by |> String.split(",") |> Enum.flat_map(&named(here, when_off, &1, asking))
    end
  end

  # what the list names has to be there, and to ask or not to ask as it says
  defp named(here, when_off, by, asking) do
    case {when_off, asking[by]} do
      {_, nil} -> ["#{here}: there is no module #{by}"]
      {"asks", false} -> ["#{here}: #{by} does not ask Samen.Suites"]
      {"wire", true} -> ["#{here}: #{by} asks Samen.Suites now: write `asks`"]
      _ -> []
    end
  end

  # module => whether its file asks for a suite, itself or for a caller
  defp modules(root) do
    for path <- paths(root), source = File.read!(path), [_, name] <- Regex.scan(~r/^\s*defmodule ([\w.]+) do/m, source), into: %{},
        do: {name, source =~ ~r/Suites\.(on\?|on_for\?)\(/}
  end

  defp paths(root), do: for(package <- ~w(samen_core samen_web), path <- Path.wildcard("#{root}/#{package}/lib/**/*.ex"), do: path)

  @doc "`%{{file, function/arity} => calls}` of the packages under `root`. Read from the syntax, so a comment or a text is no call."
  @spec sites(Path.t()) :: %{{String.t(), String.t()} => pos_integer()}
  def sites(root) do
    for path <- paths(root), function <- path |> File.read!() |> functions(), reduce: %{} do
      acc -> Map.update(acc, {Path.relative_to(path, root), function}, 1, &(&1 + 1))
    end
  end

  @doc "The function around each `authorize?: false` of `source`, one entry for each call."
  @spec functions(String.t()) :: [String.t()]
  def functions(source), do: source |> Code.string_to_quoted!() |> walk("-")

  defp walk({kind, _, [head | _] = args}, _in) when kind in [:def, :defp, :defmacro, :defmacrop], do: walk(args, called(head))
  defp walk({:@, _, [{doc, _, _}]}, _in) when doc in [:doc, :moduledoc, :typedoc], do: []
  defp walk({:authorize?, given}, function) when given == false, do: [function]
  defp walk({one, _, other}, function), do: walk(one, function) ++ walk(other, function)
  defp walk({one, other}, function), do: walk(one, function) ++ walk(other, function)
  defp walk(list, function) when is_list(list), do: Enum.flat_map(list, &walk(&1, function))
  defp walk(_leaf, _function), do: []

  defp called({:when, _, [head | _]}), do: called(head)
  defp called({name, _, args}) when is_atom(name), do: "#{name}/#{length(List.wrap(args))}"
  defp called(_computed), do: "unquote/0"
end
