defmodule Mix.Tasks.Samen.Verify.Text do
  @shortdoc "Fail build on a new text for people, in a page or a mail, that does not pass through Gettext."

  @moduledoc """
  `mix samen.verify.text` — a text a person reads is written `{gettext("Save")}`, so that the app can say it in another language
  (`Samen.Languages`). The check reads the source under `lib` (what it finds and what passes: `Samen.Lint.Text`) and compares the number of texts
  outside Gettext, per file, with `priv/text_baseline.tsv` (`Samen.Lint.Text.Baseline`). A file that is not listed there has none.

      mix samen.verify.text                    # the check; exits 1 on any finding
      mix samen.verify.text --list             # every text outside Gettext, with its line
      mix samen.verify.text --every            # also the strings under no telling key or name; each that a program reads needs a reason
      mix samen.verify.text --write-baseline   # an app that begins with the check, or after texts went through Gettext

  `--write-baseline` never raises the total. It needs no database and compiles nothing of the app.
  """
  use Mix.Task

  alias Samen.Lint.Text
  alias Samen.Lint.Text.Baseline

  @task_name "samen.verify.text"

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!(@task_name, argv, write_baseline: :boolean, list: :boolean, every: :boolean)
    # The dependencies, for LiveView's parser, without compiling the app.
    Mix.Task.run("loadpaths")

    root = File.cwd!()
    scan = Text.scan(root, Samen.Languages.names(), every: opts[:every] == true)

    cond do
      opts[:list] -> list(scan)
      opts[:write_baseline] -> write(root, scan)
      true -> check(root, scan)
    end
  end

  defp check(root, scan) do
    violations =
      case Baseline.read(root) do
        {:ok, baseline} -> Baseline.check(scan, baseline)
        {:error, why} -> [why]
      end

    IO.puts("#{@task_name}: read #{length(Text.files(root))} file(s), #{total(scan)} text(s) outside Gettext in #{length(scan)} of them")
    Samen.Verifier.halt_if_violations(@task_name, violations)
  end

  defp write(root, scan) do
    case Baseline.write(root, scan) do
      {:ok, total} -> IO.puts("#{@task_name}: wrote #{Baseline.file_name()}, #{total} text(s) in #{length(scan)} file(s)")
      {:error, why} -> Mix.raise("#{@task_name}: #{why}")
    end
  end

  defp list(scan) do
    for {path, findings} <- scan, finding <- findings, do: IO.puts("#{path}:#{finding.line}\t#{finding.kind}\t#{finding.text}")
    IO.puts("#{@task_name}: #{total(scan)} text(s) outside Gettext in #{length(scan)} file(s)")
  end

  defp total(scan), do: scan |> Enum.map(fn {_, findings} -> length(findings) end) |> Enum.sum()
end
