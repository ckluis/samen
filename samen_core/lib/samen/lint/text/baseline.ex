defmodule Samen.Lint.Text.Baseline do
  @moduledoc """
  How many texts each file still has outside Gettext, in `priv/text_baseline.tsv` of the app: a line per file with its count, and the total. The numbers only
  go down. A file that is not listed has none, so a new page is clean from its first day.

  `check/2` fails when a file has more than its count, and when it has fewer, until the count is lowered (`write/2`). `write/2` refuses a total above the
  one in the file; an app without a file gets one with what it has.

  `mix samen.verify.dates` holds the dates written by hand (`Samen.Lint.Dates`) to such a file too, `priv/dates_baseline.tsv`: `:dates` as the last argument.
  """

  @text %{
    file: "priv/text_baseline.tsv",
    task: "mix samen.verify.text",
    what: "text(s) outside Gettext",
    all: "texts outside Gettext",
    how: "Write {gettext(\"…\")}, or give the line a reason (# text: <why>)",
    head: """
    # Texts for people that do not pass through Gettext, per file (mix samen.verify.text). The numbers only go down:
    # after a text went through Gettext, run `mix samen.verify.text --write-baseline`.
    """
  }
  @dates %{
    file: "priv/dates_baseline.tsv",
    task: "mix samen.verify.dates",
    what: "date(s) written by hand",
    all: "date(s) written by hand",
    how: "Write Samen.Format.date(…) or datetime(…), Samen.TimeZones.today() for the reader's day, or give the line a reason (# date: <why>)",
    head: """
    # Dates and times that a page or a mail writes without Samen.Format, per file (mix samen.verify.dates). The numbers only go down:
    # after a date went through Samen.Format, run `mix samen.verify.dates --write-baseline`.
    """
  }

  @type check :: :text | :dates
  defp words(:text), do: @text
  defp words(:dates), do: @dates

  @doc "The file, relative to the app."
  @spec file_name(check()) :: String.t()
  def file_name(check \\ :text), do: words(check).file

  @doc "The counts of the file under `root`; no file is an empty baseline. A file that contradicts itself is an error."
  @spec read(String.t(), check()) :: {:ok, %{String.t() => pos_integer()}} | {:error, String.t()}
  def read(root, check \\ :text) do
    case File.read(Path.join(root, file_name(check))) do
      {:ok, text} -> parse(text, check)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, "#{file_name(check)} cannot be read (#{reason})"}
    end
  end

  @doc false
  def parse(text, check \\ :text) do
    rows = for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "#"), do: String.split(line, "\t")

    with {:ok, counts} <- counts(rows),
         {[{"total", total}], files} <- Enum.split_with(counts, &(elem(&1, 0) == "total")),
         true <- length(Enum.uniq_by(files, &elem(&1, 0))) == length(files),
         ^total <- files |> Enum.map(&elem(&1, 1)) |> Enum.sum() do
      {:ok, Map.new(files)}
    else
      _ -> {:error, "#{file_name(check)} is not what `#{words(check).task} --write-baseline` writes: a line per file, each file once, and their total"}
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
  @spec check([{String.t(), [Samen.Lint.Text.finding()]}], %{String.t() => non_neg_integer()}, check()) :: [String.t()]
  def check(scan, baseline, check \\ :text) do
    {early, scan} = split_compile_time(scan)
    found = Map.new(scan)
    paths = Enum.uniq(Map.keys(found) ++ Map.keys(baseline)) |> Enum.sort()

    early ++
      Enum.flat_map(paths, fn path ->
        findings = Map.get(found, path, [])
        allowed = Map.get(baseline, path, 0)

        cond do
          length(findings) > allowed -> [more(path, findings, allowed, words(check))]
          length(findings) < allowed -> ["#{path}: #{length(findings)} #{words(check).what}, the baseline says #{allowed}. Lower it: #{words(check).task} --write-baseline"]
          true -> []
        end
      end)
  end

  defp more(path, findings, allowed, words) do
    "#{path}: #{length(findings)} #{words.what}, #{allowed} allowed. #{words.how}:" <>
      Enum.map_join(findings, fn finding -> "\n      #{path}:#{finding.line} #{finding.kind} #{inspect(String.slice(finding.text, 0, 90))}" end)
  end

  # A gettext call that runs at compile time is wrong whatever the baseline says.
  defp split_compile_time(scan) do
    early = for {path, findings} <- scan, %{kind: :compile_time} = finding <- findings, do: "#{path}:#{finding.line}: #{finding.text} runs when the module compiles, before a language is known. Mark the text with gettext_noop/1 and look it up on the page"
    {early, for({path, findings} <- scan, rest = Enum.reject(findings, &(&1.kind == :compile_time)), rest != [], do: {path, rest})}
  end

  @doc "The file for these counts."
  @spec render([{String.t(), non_neg_integer()}], check()) :: String.t()
  def render(counts, check \\ :text) do
    total = counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    IO.iodata_to_binary([words(check).head, Enum.map(counts, fn {file, count} -> "#{file}\t#{count}\n" end), "total\t#{total}\n"])
  end

  @doc "Write the counts of a scan. `{:error, why}` when the total would rise, or when the file there cannot be read."
  @spec write(String.t(), [{String.t(), [Samen.Lint.Text.finding()]}], check()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def write(root, scan, check \\ :text) do
    {_early, scan} = split_compile_time(scan)
    path = Path.join(root, file_name(check))
    counts = for({file, findings} <- scan, do: {file, length(findings)}) |> Enum.sort()
    total = counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    with {:ok, before} <- read(root, check), allowed = before |> Map.values() |> Enum.sum(), true <- not File.exists?(path) or total <= allowed || {:rise, allowed} do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, render(counts, check))
      {:ok, total}
    else
      {:rise, allowed} -> {:error, "there are #{total} #{words(check).all} and the baseline has #{allowed}: it only goes down"}
      {:error, why} -> {:error, why}
    end
  end
end
