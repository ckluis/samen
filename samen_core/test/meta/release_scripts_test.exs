defmodule Samen.Meta.ReleaseScriptsTest do
  @moduledoc """
  `scripts/vendor_report` (upgrade step D86) and `scripts/release_check` (ADR-062 section 5), each on a small git repository of the test's
  own. Neither writes anything, which the tests compare.
  """
  use ExUnit.Case, async: true

  @scripts Path.expand("../../../scripts", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "samen_release_scripts_#{System.unique_integer([:positive])}_#{System.pid()}")
    repo = Path.join(dir, "samen")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf!(dir) end)
    git(repo, ~w(init -q -b main))
    %{dir: dir, repo: repo}
  end

  @git ~w(-c user.name=t -c user.email=t@example.test -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null)
  defp git(repo, args) do
    {out, 0} = System.cmd("git", @git ++ args, cd: repo, stderr_to_stdout: true)
    String.trim(out)
  end

  defp write(root, files) do
    for {rel, text} <- files do
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end
  end

  defp commit(repo, files, message \\ "c") do
    write(repo, files)
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-q", "--allow-empty", "-m", message])
    git(repo, ["rev-parse", "HEAD"])
  end

  describe "vendor_report" do
    setup %{repo: repo} do
      commit(repo, %{".gitignore" => "*.beam\n", "samen_core/mix.exs" => "one", "samen_core/lib/a.ex" => "a1", "samen_core/lib/b.ex" => "b1", "samen_web/lib/w.ex" => "w1", "docs/x.md" => "x"})
      taken = commit(repo, %{"samen_core/lib/a.ex" => "a2", "samen_core/lib/c.ex" => "c1", "samen_core/lib/d.ex" => "d1", "samen_core/lib/e.ex" => "e1"}, "The commit the copy was made from")
      git(repo, ~w(rm -q samen_web/lib/w.ex))
      commit(repo, %{"samen_core/lib/b.ex" => "b2", "samen_web/lib/v.ex" => "v1"}, "Newer")
      copy = Path.join(Path.dirname(repo), "app/vendor/samen")
      own = %{"samen_core/mix.exs" => "one", "samen_core/lib/a.ex" => "a2", "samen_core/lib/b.ex" => "b1", "samen_core/lib/c.ex" => "c1", "samen_core/lib/d.ex" => "d1", "samen_core/lib/e.ex" => "e1", "samen_web/lib/w.ex" => "w1"}
      write(copy, own)
      %{copy: copy, taken: taken}
    end

    defp vendor(repo, args), do: System.cmd("bash", [Path.join(@scripts, "vendor_report") | args], env: [{"SAMEN_VENDOR_REPORT_REPO", repo}], stderr_to_stdout: true)
    defp part(out, title), do: (case Regex.run(~r/^#{title} \(\d+\): .*\n((?:  .*\n)*)/m, out) do [_, lines] -> String.split(lines, "\n", trim: true) |> Enum.map(&String.trim/1); nil -> [] end)

    test "VENDOR a copy that is Samen's own text has nothing to decide, and the commit it was made from is found", %{repo: repo, copy: copy, taken: taken} do
      # build output, and what the app keeps beside the copy, are not the app's changes to Samen
      write(copy, %{"samen_core/_build/dev/x" => "x", "samen_core/deps/ash/mix.exs" => "x", "samen_core/priv/x.beam" => "x", "notes/mine.md" => "x"})
      assert {out, 0} = vendor(repo, [copy])
      assert out =~ "closest to #{String.slice(taken, 0, 12)}"
      assert out =~ "Compared: samen_core, samen_web. 7 files, 7 of them as they are there."
      assert out =~ "Not compared, because Samen has no such directory: notes."
      assert out =~ "nothing of the app's own: the copy can become the tag"
    end

    test "VENDOR an added, a changed and a removed file are each listed; a file from another version of Samen is not the app's", %{repo: repo, copy: copy} do
      write(copy, %{"samen_core/lib/mine.ex" => "m", "samen_core/lib/a.ex" => "a2 and mine", "samen_core/lib/b.ex" => "b2", "samen_core/priv/abbrev_registry.json" => "{}"})
      File.rm!(Path.join(copy, "samen_core/lib/c.ex"))
      before = snapshot(copy)
      assert {out, 1} = vendor(repo, [copy <> "/"])
      assert part(out, "ADDED") == ["samen_core/lib/mine.ex", "samen_core/priv/abbrev_registry.json"]
      assert part(out, "CHANGED") == ["samen_core/lib/a.ex"]
      assert part(out, "REMOVED") == ["samen_core/lib/c.ex"]
      assert part(out, "OTHER VERSION") == ["samen_core/lib/b.ex"]
      assert out =~ "4 file(s) to decide"
      assert snapshot(copy) == before
    end

    test "VENDOR the added files are counted by directory: one only the app has, and one beside files of Samen", %{repo: repo, copy: copy} do
      write(copy, %{"samen_core/lib/yard/dock.ex" => "1", "samen_core/lib/yard/gate/in.ex" => "2", "samen_core/lib/yard/gate/out.ex" => "3", "samen_core/lib/mine.ex" => "4", "samen_core/test/yard/dock_test.exs" => "5"})
      assert {out, 1} = vendor(repo, [copy])
      assert length(part(out, "ADDED")) == 5
      assert part(out, "WHERE") == ["3 in samen_core/lib/yard/", "1 in samen_core/lib/, beside files of Samen", "1 in samen_core/test/"]
    end

    test "VENDOR --to names what the copy and the release both changed, and only that", %{repo: repo, copy: copy, taken: taken} do
      # the release changed b, c and d, dropped e and samen_web/lib/w.ex, and added n
      git(repo, ~w(rm -q samen_core/lib/e.ex))
      commit(repo, %{"samen_core/lib/c.ex" => "c2", "samen_core/lib/d.ex" => "d2", "samen_core/lib/n.ex" => "n1"}, "The release")
      git(repo, ~w(tag v0.9.0))
      # the copy changed a (the release did not), b, e and n, took c out, and has the release's own text of d
      write(copy, %{"samen_core/lib/a.ex" => "mine", "samen_core/lib/b.ex" => "mine", "samen_core/lib/d.ex" => "d2", "samen_core/lib/e.ex" => "mine", "samen_core/lib/n.ex" => "mine"})
      File.rm!(Path.join(copy, "samen_core/lib/c.ex"))
      assert {out, 1} = vendor(repo, [copy, "--base", taken, "--to", "v0.9.0"])
      assert part(out, "BOTH SIDES") == ["samen_core/lib/b.ex", "samen_core/lib/c.ex   (not in the copy)", "samen_core/lib/e.ex   (not in v0.9.0)", "samen_core/lib/n.ex"]
      assert {without, 1} = vendor(repo, [copy, "--base", taken])
      refute without =~ "BOTH SIDES"
      assert part(without, "CHANGED") == part(out, "CHANGED")
      assert {out, 2} = vendor(repo, [copy, "--to", "v9.9.9"])
      assert out =~ "has no v9.9.9: git fetch --tags"
    end

    test "VENDOR --base states the commit; a wrong path, a wrong commit and a checkout without its history are no answer", %{dir: dir, repo: repo, copy: copy} do
      assert {out, 1} = vendor(repo, [copy, "--base", "HEAD"])
      assert part(out, "REMOVED") == ["samen_web/lib/v.ex"]
      assert Enum.sort(part(out, "OTHER VERSION")) == ["samen_core/lib/b.ex", "samen_web/lib/w.ex"]
      assert {out, 2} = vendor(repo, [Path.join(copy, "samen_core")])
      assert out =~ "name the directory that holds samen_core"
      assert {_, 2} = vendor(repo, [copy, "--base", "no-such-tag"])
      git(dir, ["clone", "-q", "--depth", "1", "file://" <> repo, "shallow"])
      assert {out, 2} = vendor(Path.join(dir, "shallow"), [copy])
      assert out =~ "has not its whole history"
    end
  end

  defp snapshot(root), do: for(f <- Path.wildcard(root <> "/**", match_dot: true), File.regular?(f), into: %{}, do: {f, File.read!(f)})

  describe "release_check" do
    @deps ~s({:ash, "~> 3.42 and >= 3.42.1"}, {:ash_postgres, "~> 2.15"}, {:ecto_sql, "~> 3.15"}, {:oban, "~> 2.23"})
    @lock for({d, v} <- [ash: "3.42.1", ash_postgres: "2.15.2", ecto: "3.14.3", ecto_sql: "3.15.0", oban: "2.23.0", spark: "2.7.6"], into: "", do: ~s(  "#{d}": {:hex, :#{d}, "#{v}", "x", [:mix], [], "hexpm", "y"},\n))
    @notes "Schema version 2. Tested with Ash 3.42.1, AshPostgres 2.15.2, Spark 2.7.6, Ecto 3.14.3 and Oban 2.23.0.\n"
    @page "Until 1.0 is released, nothing on this page is promised yet.\n"

    # a repository in which 1.0.0-rc.1 is ready: v0.1.0 before it, and this commit on main with a green full run
    setup %{repo: repo} do
      files = %{
        ".gitignore" => "/_ci/\n",
        "samen_core/mix.exs" => ~s(  @version "0.1.0"\n  version: @version\n) <> @deps,
        "samen_web/mix.exs" => ~s(  version: "0.1.0",\n) <> @deps,
        "samen_core/mix.lock" => "%{\n" <> @lock <> "}\n",
        "samen_core/priv/samen/schema/v01.json" => "{}",
        "samen_core/lib/samen/schema/v01.ex" => "",
        "samen_core/priv/samen/reserved_abbrevs.json" => ~s({"abbrevs": {"bin": "Invoice"}, "kernel": {"era": "Erasure"}}),
        "samen_core/priv/samen/public_surface.txt" => "# open\n",
        "samen_web/priv/samen/public_surface.txt" => "# open\n",
        "docs/compatibility.md" => @page
      }

      commit(repo, files)
      git(repo, ~w(tag -a v0.1.0 -m x))

      write(repo, %{
        "samen_core/mix.exs" => ~s(  @version "1.0.0-rc.1"\n  version: @version\n) <> @deps,
        "samen_web/mix.exs" => ~s(  version: "1.0.0-rc.1",\n) <> @deps,
        # a step without a snapshot is one too
        "samen_core/lib/samen/schema/v02.ex" => "",
        "samen_core/priv/samen/reserved_abbrevs.json" => ~s({"abbrevs": {"bin": "Invoice", "qaa": "New"}, "kernel": {"era": "Erasure"}}),
        "CHANGELOG.md" => "# Changelog\n\n## [Unreleased]\n\n## [1.0.0-rc.1] — 2026-12-25\n\n" <> @notes <> "\n## [0.1.0] — 2026-07-20\n",
        "docs/upgrade/from-v0.1.0.md" => "guide",
        "docs/upgrade/prompts/from-v0.1.0.md" => "prompt",
        "docs/upgrade/README.md" => "[g](from-v0.1.0.md) [p](prompts/from-v0.1.0.md)"
      })

      ready(repo)
      :ok
    end

    # what is written becomes the commit of main, with a green full run of its own
    defp ready(repo, last \\ %{}) do
      head = commit(repo, %{})
      git(repo, ~w(update-ref refs/remotes/origin/main HEAD))
      run = Map.merge(%{mode: "full", verdict: "PASS", head: head, final_line: "CI(full): PASS 9/9 in 9s — PR-READY", only: [], also: [], not_run: [], deferred: %{}, interrupted: false}, last)
      write(repo, %{"_ci/last.json" => Jason.encode!(run)})
    end

    defp check(repo, version, env \\ []), do: System.cmd("bash", [Path.join(@scripts, "release_check"), version], env: [{"SAMEN_RELEASE_CHECK_REPO", repo} | env], stderr_to_stdout: true)

    # the checks that miss something, and all the reasons
    defp missing(repo, version \\ "1.0.0-rc.1", env \\ []) do
      {out, code} = check(repo, version, env)
      names = Regex.scan(~r/^(\S.*?) +MISSING$/m, out, capture: :all_but_first) |> List.flatten()
      assert code == if(names == [], do: 0, else: 1), out
      {names, out}
    end

    test "RELEASE a commit that has everything is ready, and the check changes nothing, makes no tag", %{repo: repo} do
      before = {snapshot(repo), git(repo, ~w(for-each-ref))}
      assert {out, 0} = check(repo, "1.0.0-rc.1")
      assert out =~ "RELEASE CHECK (1.0.0-rc.1): READY - a person tags"
      assert {snapshot(repo), git(repo, ~w(for-each-ref))} == before
      assert {_, 2} = check(repo, "v1.0.0-rc.1")
      assert {_, 2} = check(repo, "1.0")
    end

    test "RELEASE a tag that is there, or a higher one, is refused", %{repo: repo} do
      git(repo, ~w(tag v1.0.0-rc.1))
      assert {["tag"], _} = missing(repo)
      git(repo, ~w(tag -d v1.0.0-rc.1))
      git(repo, ~w(tag v1.0.0-rc.10))
      assert {["tag"], out} = missing(repo)
      assert out =~ "v1.0.0-rc.10 is there already and is higher"
      git(repo, ~w(tag -d v1.0.0-rc.10))
      # a name that is no version of Samen does not count
      git(repo, ~w(tag vendor-9))
      assert {[], _} = missing(repo)
    end

    test "RELEASE a change that is not committed and a commit that is not on main are refused", %{repo: repo} do
      write(repo, %{"docs/new.md" => "x"})
      assert {["commit"], out} = missing(repo)
      assert out =~ "not committed"
      head = commit(repo, %{})
      last = Path.join(repo, "_ci/last.json")
      File.write!(last, last |> File.read!() |> Jason.decode!() |> Map.put("head", head) |> Jason.encode!())
      assert {["commit"], out} = missing(repo)
      assert out =~ "HEAD is not on origin/main"
    end

    test "RELEASE only a whole and green full run of this very commit counts; the nightly's is asked when there is none here", %{dir: dir, repo: repo} do
      for last <- [%{mode: "pr"}, %{verdict: "FAIL"}, %{head: String.duplicate("0", 40)}, %{only: ["docs_check"]}, %{not_run: ["x"]}, %{deferred: %{"x" => %{count: 1}}}, %{final_line: "CI(full --slice 1/9): PASS"}] do
        ready(repo, last)
        assert {["full run"], out} = missing(repo)
        assert out =~ "origin is not on GitHub"
      end

      git(repo, ~w(remote add origin https://github.com/o/r.git))
      head = git(repo, ~w(rev-parse HEAD))
      bin = Path.join(dir, "bin")

      gh = fn answer, code ->
        write(bin, %{"gh" => "#!/bin/sh\necho \"$*\" > #{bin}/asked\ncat <<'X'\n#{answer}\nX\nexit #{code}\n"})
        File.chmod!(Path.join(bin, "gh"), 0o755)
        [{"PATH", bin <> ":" <> System.get_env("PATH")}]
      end

      run = fn sha, conclusion -> Jason.encode!(%{workflow_runs: [%{head_sha: sha, conclusion: conclusion}]}) end
      assert {[], _} = missing(repo, "1.0.0-rc.1", gh.(run.(head, "success"), 0))
      assert File.read!(Path.join(bin, "asked")) =~ "repos/o/r/actions/workflows/nightly.yml/runs?head_sha=#{head}"
      for {answer, code} <- [{run.(head, "failure"), 0}, {run.(String.duplicate("0", 40), "success"), 0}, {"{}", 0}, {"no json", 0}, {run.(head, "success"), 1}], do: assert({["full run"], _} = missing(repo, "1.0.0-rc.1", gh.(answer, code)))
    end

    test "RELEASE every package has the number, and none takes Ash, AshPostgres, Spark, Ecto or Oban in one exact version", %{repo: repo} do
      write(repo, %{"samen_web/mix.exs" => ~s(  version: "0.1.0",\n) <> @deps})
      ready(repo)
      assert {["version"], out} = missing(repo)
      assert out =~ "samen_web/mix.exs has the version 0.1.0"
      write(repo, %{"samen_web/mix.exs" => ~s(  version: "1.0.0-rc.1",\n  {:oban, "== 2.23.0"}, {:stream_data, "== 1.3.0"})})
      ready(repo)
      assert {["version"], out} = missing(repo)
      assert out =~ "samen_web/mix.exs takes oban in one exact version"
      refute out =~ "stream_data"
    end

    test "RELEASE the changelog has the dated section, with the schema version and the tested versions, and nothing under Unreleased", %{repo: repo} do
      log = fn unreleased, head, notes -> "# Changelog\n\n## [Unreleased]\n#{unreleased}\n## [#{head}\n\n#{notes}" end

      for {text, reason} <- [
            {log.("\n- x\n", "1.0.0-rc.1] — 2026-12-25", @notes), "entries under Unreleased"},
            {log.("", "1.0.0-rc.2] — 2026-12-25", @notes), "no section [1.0.0-rc.1]"},
            {log.("", "1.0.0-rc.1]", @notes), "has no date"},
            {log.("", "1.0.0-rc.1] — 2026-12-25", String.replace(@notes, "version 2", "version 1")), "schema version 2"},
            {log.("", "1.0.0-rc.1] — 2026-12-25", String.replace(@notes, "Ash 3.42.1", "Ash 3.42.10")), ~s("Ash 3.42.1")},
            {log.("", "1.0.0-rc.1] — 2026-12-25", String.replace(@notes, "Oban", "oban")), ~s("Oban 2.23.0")}
          ] do
        write(repo, %{"CHANGELOG.md" => text})
        ready(repo)
        assert {["changelog"], out} = missing(repo)
        assert out =~ reason
        assert length(Regex.scan(~r/^ {13}/m, out)) == 1, out
      end
    end

    test "RELEASE the guide from the release before is there with its prompt, and listed", %{repo: repo} do
      write(repo, %{"docs/upgrade/README.md" => "[g](from-v0.1.0.md)"})
      ready(repo)
      assert {["guide"], out} = missing(repo)
      assert out =~ "does not list prompts/from-v0.1.0.md"
      # with a release in between it is that release's guide
      git(repo, ~w(tag v0.9.0))
      assert {["guide"], out} = missing(repo)
      assert out =~ "docs/upgrade/from-v0.9.0.md is missing"
      # a checkout without its tags cannot say
      git(repo, ~w(tag -d v0.9.0 v0.1.0))
      assert {["guide", "names"], out} = missing(repo)
      assert out =~ "git fetch --tags"
    end

    test "RELEASE a schema step and a name of the release before stay as they were", %{repo: repo} do
      write(repo, %{"samen_core/priv/samen/schema/v01.json" => "{ }"})
      ready(repo)
      assert {["names"], out} = missing(repo)
      assert out =~ "v01.json is not as v0.1.0 released it"

      for names <- [~s({"abbrevs": {}, "kernel": {"era": "Erasure"}}), ~s({"abbrevs": {"bin": "Invoice"}, "kernel": {"era": "Other"}})] do
        write(repo, %{"samen_core/priv/samen/schema/v01.json" => "{}", "samen_core/priv/samen/reserved_abbrevs.json" => names})
        ready(repo)
        assert {["names"], out} = missing(repo)
        assert out =~ "is gone or has another owner"
      end
    end

    test "RELEASE 1.0.0 takes the sentence off the page and freezes every list; before it neither may be so", %{repo: repo} do
      to = fn version, page, core, web ->
        write(repo, %{
          "samen_core/mix.exs" => ~s(  @version "#{version}"\n) <> @deps,
          "samen_web/mix.exs" => ~s(  version: "#{version}",\n) <> @deps,
          "CHANGELOG.md" => "## [Unreleased]\n\n## [#{version}] — 2026-12-25\n\n" <> @notes,
          "docs/compatibility.md" => page,
          "samen_core/priv/samen/public_surface.txt" => core <> "\nmodule X\n",
          "samen_web/priv/samen/public_surface.txt" => web <> "\n"
        })

        ready(repo)
        missing(repo, version)
      end

      assert {[], _} = to.("1.0.0", "What 1.x promises\n", "# frozen 1.0.0", "# frozen 1.0.0")
      assert {["promise"], out} = to.("1.0.0", @page, "# frozen 1.0.0", "# frozen 1.0.0")
      assert out =~ "still says that nothing is promised yet"
      assert {["promise"], out} = to.("1.0.0", "x", "# frozen 1.0.0", "# open")
      assert out =~ "the list of samen_web is not frozen by 1.0.0"
      assert {["promise"], _} = to.("1.1.0", "x", "# frozen 1.0.0", "# frozen 1.1.0")
      assert {["promise"], out} = to.("1.0.0-rc.1", "x", "# open", "# open")
      assert out =~ "does not say any more"
      assert {["promise"], out} = to.("1.0.0-rc.1", @page, "# open", "# frozen 1.0.0")
      assert out =~ "the list of samen_web is frozen"
      assert {[], _} = to.("1.1.0-rc.1", "x", "# frozen 1.0.0", "# frozen 1.0.0")
    end
  end
end
