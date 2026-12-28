defmodule Mix.Tasks.Samen.Verify.Dates do
  @shortdoc "Fail build on a new date or time that a page or a mail writes without Samen.Format."

  @moduledoc """
  `mix samen.verify.dates` — a date or a time a person reads is written by `Samen.Format`, in the reader's language and time zone (`Samen.TimeZones`).
  The check reads the pages and mail builders under `lib` (what it finds and what passes: `Samen.Lint.Dates`) and compares the number of dates written
  by hand, per file, with `priv/dates_baseline.tsv` (`Samen.Lint.Text.Baseline`). A file that is not listed there has none.

      mix samen.verify.dates                    # the check; exits 1 on any finding
      mix samen.verify.dates --list             # every one, with its line
      mix samen.verify.dates --write-baseline   # an app that begins with the check, or after dates went through Samen.Format

  `--write-baseline` never raises the total. It needs no database and compiles nothing of the app.
  """
  use Mix.Task

  alias Samen.Lint.Dates
  alias Samen.Lint.Text.Baseline

  @task_name "samen.verify.dates"

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!(@task_name, argv, write_baseline: :boolean, list: :boolean)
    Mix.Task.run("loadpaths")

    root = File.cwd!()
    scan = Dates.scan(root)

    cond do
      opts[:list] -> list(scan)
      opts[:write_baseline] -> write(root, scan)
      true -> check(root, scan)
    end
  end

  defp check(root, scan) do
    violations =
      case Baseline.read(root, :dates) do
        {:ok, baseline} -> Baseline.check(scan, baseline, :dates)
        {:error, why} -> [why]
      end

    IO.puts("#{@task_name}: read #{length(Dates.files(root))} file(s), #{total(scan)} date(s) written by hand in #{length(scan)} of them")
    Samen.Verifier.halt_if_violations(@task_name, violations)
  end

  defp write(root, scan) do
    case Baseline.write(root, scan, :dates) do
      {:ok, total} -> IO.puts("#{@task_name}: wrote #{Baseline.file_name(:dates)}, #{total} date(s) in #{length(scan)} file(s)")
      {:error, why} -> Mix.raise("#{@task_name}: #{why}")
    end
  end

  defp list(scan) do
    for {path, findings} <- scan, finding <- findings, do: IO.puts("#{path}:#{finding.line}\t#{finding.kind}\t#{finding.text}")
    IO.puts("#{@task_name}: #{total(scan)} date(s) written by hand in #{length(scan)} file(s)")
  end

  defp total(scan), do: scan |> Enum.map(fn {_, findings} -> length(findings) end) |> Enum.sum()
end
