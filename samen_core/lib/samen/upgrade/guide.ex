defmodule Samen.Upgrade.Guide do
  @moduledoc false
  # The upgrade guides (`docs/upgrade/from-v*.md`) as data, for `mix samen.upgrade`. The guide is the only source: a comment at its top says which
  # releases it lies between, and one under each heading says for which app the step is.
  #
  #     <!-- upgrade: 0.1.0 to 0.9.0 -->
  #
  #     ### D46. A campaign is sent in the background
  #
  #     **Operator part.** The person …
  #     <!-- applies: `use Samen\.Scopes\.Marketing` in lib -->
  #
  # `applies:` has conditions joined by "and". Each is one of
  #
  #     every                       every app
  #     choice                      nobody has to do it: whoever has the app decides
  #     `<regex>` in <path> …       a line of a file below one of the paths of the app matches
  #     no `<regex>` in <path> …    no line does
  #
  # Two or more of them joined by "or" are one condition: one is enough ("a and b or c" is a, and one of b and c).
  #
  # It says whether the step is about this kind of app, not whether it was done. So an operator step has no condition that doing the
  # step in the app makes false: it would leave the list before the person did it on the deployment. Where the step is for an app without
  # something, "or" with what the step itself adds keeps it.

  defstruct [:file, :from, :to, steps: []]

  @type condition :: :every | :choice | {:some | :none, String.t(), [String.t()]} | {:any, [condition()]}
  @type step :: %{id: String.t(), title: String.t(), who: :app | :both | :person, person: String.t() | nil, applies: [condition()]}
  @type t :: %__MODULE__{file: String.t(), from: Version.t(), to: Version.t(), steps: [step()]}

  @text_files ~w(.ex .exs .eex .heex .leex .sh .yml .yaml .toml .json)

  @doc "The guides in `dir`, the oldest first."
  @spec all!(Path.t()) :: [t()]
  def all!(dir) do
    case Path.wildcard(Path.join(dir, "from-v*.md")) do
      [] -> raise ArgumentError, "#{dir} has no upgrade guide. An app has them with Samen as a git dependency or from a checkout; a copy of the packages alone does not"
      files -> files |> Enum.map(&parse!(File.read!(&1), &1)) |> Enum.sort_by(& &1.from, Version)
    end
  end

  @doc "The guide in `text`. A step that does not say for whom it is raises, because a list without it would look complete."
  @spec parse!(String.t(), String.t()) :: t()
  def parse!(text, file) do
    {from, to} =
      case Regex.run(~r/^<!-- upgrade: (\S+) to (\S+) -->$/m, text) do
        [_, from, to] -> {Version.parse!(from), Version.parse!(to)}
        nil -> raise ArgumentError, "#{file} does not say between which releases it lies: <!-- upgrade: X.Y.Z to X.Y.Z -->"
      end

    # a heading ends a step; one inside a block of code is no heading
    steps =
      ~r/^```.*?^```/ms
      |> Regex.replace(text, "")
      |> String.split(~r/^(?=\#{2,3} )/m)
      |> Enum.flat_map(fn part ->
        case Regex.run(~r/\A### ([A-Z]\d+)\. ([^\n]+)\n(.*)\z/s, part) do
          [_, id, title, body] -> [step!(id, title, body, file)]
          nil -> []
        end
      end)

    if steps == [], do: raise(ArgumentError, "#{file} has no step")
    %__MODULE__{file: file, from: from, to: to, steps: steps}
  end

  defp step!(id, title, body, file) do
    {who, person} =
      case Regex.run(~r/^\*\*Operator (step|part)\.\*\* (.+)$/m, body) do
        [_, "step", text] -> {:person, text}
        [_, "part", text] -> {:both, text}
        nil -> {:app, nil}
      end

    applies =
      case Regex.scan(~r/^<!-- applies: (.+) -->$/m, body) do
        [[_, text]] -> conditions!(text, "#{file} #{id}")
        [] -> raise ArgumentError, "#{file} #{id} does not say for which app it is: <!-- applies: … --> under its heading"
        _ -> raise ArgumentError, "#{file} #{id} says twice for which app it is"
      end

    %{id: id, title: title, who: who, person: person, applies: applies}
  end

  defp conditions!(text, where) do
    # a space inside a regex joins nothing
    parts = Regex.scan(~r/`[^`]+`|[^`]+/, text) |> List.flatten() |> Enum.map_join(&if(String.starts_with?(&1, "`"), do: String.replace(&1, " ", "\0"), else: &1))

    for part <- String.split(parts, " and ") do
      case part |> String.split(" or ") |> Enum.map(&condition!(String.replace(&1, "\0", " "), where)) do
        [one] -> one
        several -> {:any, several}
      end
    end
  end

  defp condition!(part, where) do
    case {part, Regex.run(~r/\A(no )?`([^`]+)` in (\S+(?: \S+)*)\z/, part)} do
      {"every", _} -> :every
      {"choice", _} -> :choice
      {_, [_, no, regex, paths]} -> {if(no == "", do: :some, else: :none), tap(regex, &Regex.compile!/1), String.split(paths)}
      _ -> raise ArgumentError, "#{where}: `applies:` cannot be read at #{inspect(part)}"
    end
  end

  @doc """
  Whether `step` is about the app in `app_dir`, and why: `{:yes, reason}`, `{:choice, reason}` or `{:no, reason}`. The reason is the first line
  found (`lib/shop/crm.ex:3`), or what was not found; `nil` for a step every app has.
  """
  @spec applies(step(), Path.t()) :: {:yes | :choice | :no, String.t() | nil}
  def applies(step, app_dir) do
    checked = for condition <- step.applies, do: check(condition, app_dir)
    why = Enum.find_value(checked, fn {_, reason} -> reason end)

    cond do
      no = List.keyfind(checked, false, 0) -> {:no, elem(no, 1)}
      :choice in step.applies -> {:choice, why}
      true -> {:yes, why}
    end
  end

  defp check(whole, _app_dir) when whole in [:every, :choice], do: {true, nil}

  defp check({:any, conditions}, app_dir) do
    checked = Enum.map(conditions, &check(&1, app_dir))
    List.keyfind(checked, true, 0) || hd(checked)
  end

  defp check({kind, regex, paths}, app_dir) do
    compiled = Regex.compile!(regex)
    found = Enum.find_value(paths, &find(Path.join(app_dir, &1), compiled, app_dir))

    case {kind, found} do
      {:some, nil} -> {false, "no `#{regex}` in #{Enum.join(paths, ", ")}"}
      {:some, at} -> {true, at}
      {:none, nil} -> {true, nil}
      {:none, at} -> {false, at}
    end
  end

  defp find(path, regex, app_dir) do
    path |> files() |> Enum.find_value(fn file ->
      # a file that is no text has no line to find
      with {:ok, text} <- File.read(file), true <- String.valid?(text), at when at != nil <- text |> String.split("\n") |> Enum.find_index(&(&1 =~ regex)) do
        "#{Path.relative_to(file, app_dir)}:#{at + 1}"
      else
        _ -> nil
      end
    end)
  end

  defp files(path) do
    cond do
      File.regular?(path) -> [path]
      File.dir?(path) -> path |> Path.join("**/*") |> Path.wildcard() |> Enum.filter(&(Path.extname(&1) in @text_files and File.regular?(&1)))
      true -> []
    end
  end
end
