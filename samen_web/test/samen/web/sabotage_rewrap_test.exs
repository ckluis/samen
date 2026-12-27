defmodule Samen.Web.SabotageRewrapTest do
  @moduledoc """
  `scripts/sabotage_rewrap.py` carries sabotage patches over a run of `mix samen.text.wrap`. Each test runs the real script in a repository of its own; the wrap
  is a `sed` that puts `<b>…</b>` into brackets, so no app is compiled.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../../../scripts/sabotage_rewrap.py", __DIR__)
  @page "one\ntwo\n<b>Save</b>\nfour\nfive\nsix\nseven\neight\nnine\nten\n"

  setup do
    repo = Path.join(System.tmp_dir!(), "samen_rewrap_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(repo, "scripts/sabotages"))
    on_exit(fn -> File.rm_rf!(repo) end)
    git(repo, ["init", "-q"])
    File.write!(Path.join(repo, "page.ex"), @page)
    File.write!(Path.join(repo, "wrap.sh"), "find \"$1\" -name '*.ex' | while read f; do sed 's,<b>\\(.*\\)</b>,<b>[\\1]</b>,' \"$f\" > \"$f.new\"; mv \"$f.new\" \"$f\"; done\n")
    commit(repo)
    %{repo: repo}
  end

  defp git(repo, args), do: {_, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.com"] ++ args, cd: repo, stderr_to_stdout: true)

  defp commit(repo) do
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-qm", "x"])
  end

  # A patch made from a real edit, and the page as it was.
  defp patch(repo, name, from, to) do
    page = Path.join(repo, "page.ex")
    before = File.read!(page)
    File.write!(page, String.replace(before, from, to))
    {diff, 0} = System.cmd("git", ["diff", "--no-color"], cd: repo)
    File.write!(page, before)
    File.write!(Path.join([repo, "scripts/sabotages", name]), "# SABOTAGE: #{name}\n# MUST_FAIL: a test\n" <> diff)
  end

  defp wrap(repo), do: {_, 0} = System.cmd("bash", ["wrap.sh", "."], cd: repo)
  defp rewrap(repo), do: System.cmd("python3", [@script, "--base", "HEAD", "--backend", "A", "--wrap", "bash wrap.sh"], cd: repo, stderr_to_stdout: true)
  defp read(repo, name), do: File.read!(Path.join([repo, "scripts/sabotages", name]))
  defp applies?(repo, name), do: match?({_, 0}, System.cmd("git", ["apply", "--check", "scripts/sabotages/#{name}"], cd: repo, stderr_to_stdout: true))

  test "a patch beside a wrapped line applies again, with its header and its change; one that still applies is not touched", %{repo: repo} do
    patch(repo, "1-beside.patch", "four", "4")
    patch(repo, "2-same-line.patch", "<b>Save</b>", "<b>Send</b><i/>")
    patch(repo, "3-far.patch", "ten", "10")
    commit(repo)
    far = read(repo, "3-far.patch")
    wrap(repo)
    refute applies?(repo, "1-beside.patch")

    {said, status} = rewrap(repo)
    assert {status, said =~ "2 carried over, 0 refused"} == {0, true}, said
    for name <- ["1-beside.patch", "2-same-line.patch", "3-far.patch"], do: assert(applies?(repo, name), name)

    assert read(repo, "1-beside.patch") =~ "# SABOTAGE: 1-beside.patch\n# MUST_FAIL: a test\ndiff --git a/page.ex b/page.ex\nindex "
    assert read(repo, "1-beside.patch") =~ "\n <b>[Save]</b>\n-four\n+4\n"
    assert read(repo, "2-same-line.patch") =~ "\n-<b>[Save]</b>\n+<b>[Send]</b><i/>\n"
    assert read(repo, "3-far.patch") == far
    assert File.read!(Path.join(repo, "page.ex")) == String.replace(@page, "Save", "[Save]")
    assert {"every patch applies\n", 0} = rewrap(repo)
  end

  test "a file that somebody also changed by hand, and a patch that was stale before, are refused and stay", %{repo: repo} do
    patch(repo, "1-beside.patch", "four", "4")
    patch(repo, "2-stale.patch", "nine", "9")
    commit(repo)
    stale = String.replace(read(repo, "2-stale.patch"), "eight", "never there")
    File.write!(Path.join(repo, "scripts/sabotages/2-stale.patch"), stale)
    beside = read(repo, "1-beside.patch")
    wrap(repo)
    page = Path.join(repo, "page.ex")
    File.write!(page, String.replace(File.read!(page), "two", "2"))

    assert {said, 1} = rewrap(repo)
    assert said =~ "REFUSED 1-beside.patch: page.ex is not what the wrap makes of HEAD"
    assert said =~ "REFUSED 2-stale.patch: it does not apply to HEAD either"
    assert said =~ "0 carried over, 2 refused"
    assert {read(repo, "1-beside.patch"), read(repo, "2-stale.patch")} == {beside, stale}
  end
end
