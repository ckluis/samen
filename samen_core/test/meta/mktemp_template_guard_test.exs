defmodule Samen.Meta.MktempTemplateGuardTest do
  @moduledoc """
  A `mktemp` template must END in its X's. On macOS `mktemp /tmp/name_XXXXXX.json` does not randomize (the X's are only
  replaced at the end), so the file name is fixed and two gates running at once collide on it (`mkstemp failed ... File
  exists`, seen in `driftwood/ci.sh`). This reads every tracked `*.sh` / `*.eex` file and `scripts/*` and fails on a
  `mktemp` command whose template has anything after its run of X's.
  """
  use ExUnit.Case, async: true

  @repo_root Path.expand("../../..", __DIR__)
  @self "samen_core/test/meta/mktemp_template_guard_test.exs"

  # `mktemp` ... a run of 3+ X's directly followed by a character that is not another X, a quote, a paren or a space
  @bad ~r/\bmktemp\b[^\n]*?X{3,}[^X"')\s]/

  @doc false
  def offending_lines(text) do
    text |> String.split("\n") |> Enum.with_index(1) |> Enum.filter(fn {l, _} -> l =~ @bad end)
  end

  defp tracked do
    {out, 0} = System.cmd("git", ["-C", @repo_root, "ls-files", "-z", "--", "*.sh", "*.eex", "scripts/*"])
    out |> String.split("\0", trim: true) |> Enum.reject(&(&1 == @self or String.starts_with?(&1, "scripts/sabotages/")))
  end

  test "no tracked shell script or template has a mktemp template with characters after its X's" do
    files = tracked()
    assert length(files) > 50, "the scan saw only #{length(files)} files"
    assert Enum.any?(files, &(&1 == "driftwood/ci.sh")), "the scan does not reach driftwood/ci.sh"

    offenders =
      for f <- files,
          File.regular?(Path.join(@repo_root, f)),
          {line, n} <- offending_lines(File.read!(Path.join(@repo_root, f))),
          do: "#{f}:#{n}: #{String.trim(line)}"

    assert offenders == [], "end the template with its X's:\n" <> Enum.join(offenders, "\n")
  end

  test "the detector is refutable: a template with a suffix after the X's is caught, the good forms are not" do
    assert [{_, 1}] = offending_lines(~S|F="$(mktemp /tmp/x_schema_dict_XXXXXX.json)"|)
    assert [{_, 1}] = offending_lines(~S|F="$(mktemp "${TMPDIR:-/tmp}/x.XXXXXX.json")"|)
    assert offending_lines(~S|F="$(mktemp "${TMPDIR:-/tmp}/x_schema_dict.XXXXXX")"|) == []
    assert offending_lines(~S|D="$(mktemp -d "$T/p.XXXXXX")"|) == []
    assert offending_lines(~S|S="$(mktemp -t backup.XXXXXX).dump"|) == []
  end
end
