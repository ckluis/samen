defmodule Samen.Lint.Text.Baseline do
  @moduledoc """
  How many texts each file still has outside Gettext, in `priv/text_baseline.tsv` of the app: a line per file with its count, and the total. The numbers only
  go down. A file that is not listed has none, so a new page is clean from its first day.

  `check/2` fails when a file has more than its count, and when it has fewer, until the count is lowered (`write/2`). `write/2` refuses a total above the
  one in the file; an app without a file gets one with what it has.
  """

  @file_name "priv/text_baseline.tsv"
  @head """
  # Texts for people that do not pass through Gettext, per file (mix samen.verify.text). The numbers only go down:
  # after a text went through Gettext, run `mix samen.verify.text --write-baseline`.
  """

  @doc "The file, relative to the app."
  def file_name, do: @file_name

  @doc "The counts of the file under `root`; no file is an empty baseline. A file that contradicts itself is an error."
  @spec read(String.t()) :: {:ok, %{String.t() => pos_integer()}} | {:error, String.t()}
  def read(root) do
    case File.read(Path.join(root, @file_name)) do
      {:ok, text} -> parse(text)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, "#{@file_name} cannot be read (#{reason})"}
    end
  end

  @doc false
  def parse(text) do
    rows = for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "#"), do: String.split(line, "\t")

    with {:ok, counts} <- counts(rows),
         {[{"total", total}], files} <- Enum.split_with(counts, &(elem(&1, 0) == "total")),
         true <- length(Enum.uniq_by(files, &elem(&1, 0))) == length(files),
         ^total <- files |> Enum.map(&elem(&1, 1)) |> Enum.sum() do
      {:ok, Map.new(files)}
    else
      _ -> {:error, "#{@file_name} is not what `mix samen.verify.text --write-baseline` writes: a line per file, each file once, and their total"}
    end
  end

  defp counts(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, counts} ->
      with [path, count] <- row, {count, ""} when count >= 0 <- Integer.parse(count) do
        {:cont, {:ok, [{path, count} | counts]}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  @doc "What is wrong with a scan (`Samen.Lint.Text.scan/2`) against the counts, as sentences. `[]` when nothing is."
  @spec check([{String.t(), [Samen.Lint.Text.finding()]}], %{String.t() => non_neg_integer()}) :: [String.t()]
  def check(scan, baseline) do
    {early, scan} = split_compile_time(scan)
    found = Map.new(scan)
    paths = Enum.uniq(Map.keys(found) ++ Map.keys(baseline)) |> Enum.sort()

    early ++
      Enum.flat_map(paths, fn path ->
        findings = Map.get(found, path, [])
        allowed = Map.get(baseline, path, 0)

        cond do
          length(findings) > allowed -> [more(path, findings, allowed)]
          length(findings) < allowed -> ["#{path}: #{length(findings)} text(s) outside Gettext, the baseline says #{allowed}. Lower it: mix samen.verify.text --write-baseline"]
          true -> []
        end
      end)
  end

  defp more(path, findings, allowed) do
    "#{path}: #{length(findings)} text(s) outside Gettext, #{allowed} allowed. Write {gettext(\"…\")}, or give the line a reason (# text: <why>):" <>
      Enum.map_join(findings, fn finding -> "\n      #{path}:#{finding.line} #{finding.kind} #{inspect(String.slice(finding.text, 0, 90))}" end)
  end

  # A gettext call that runs at compile time is wrong whatever the baseline says.
  defp split_compile_time(scan) do
    early = for {path, findings} <- scan, %{kind: :compile_time} = finding <- findings, do: "#{path}:#{finding.line}: #{finding.text} runs when the module compiles, before a language is known. Mark the text with gettext_noop/1 and look it up on the page"
    {early, for({path, findings} <- scan, rest = Enum.reject(findings, &(&1.kind == :compile_time)), rest != [], do: {path, rest})}
  end

  @doc "Write the counts of a scan. `{:error, why}` when the total would rise, or when the file there cannot be read."
  @spec write(String.t(), [{String.t(), [Samen.Lint.Text.finding()]}]) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def write(root, scan) do
    {_early, scan} = split_compile_time(scan)
    path = Path.join(root, @file_name)
    counts = for({file, findings} <- scan, do: {file, length(findings)}) |> Enum.sort()
    total = counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    with {:ok, before} <- read(root), allowed = before |> Map.values() |> Enum.sum(), true <- not File.exists?(path) or total <= allowed || {:rise, allowed} do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, [@head, Enum.map(counts, fn {file, count} -> "#{file}\t#{count}\n" end), "total\t#{total}\n"])
      {:ok, total}
    else
      {:rise, allowed} -> {:error, "there are #{total} texts outside Gettext and the baseline has #{allowed}: it only goes down"}
      {:error, why} -> {:error, why}
    end
  end
end
