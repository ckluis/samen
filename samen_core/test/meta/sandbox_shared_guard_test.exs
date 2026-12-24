defmodule Samen.TestSandboxGuardTest do
  @moduledoc """
  ADR-053 P5 guard: no test file (and no emitted test template) may switch the SQL sandbox to shared or `:auto` mode
  by hand.

  The raw pair `Sandbox.checkout(repo)` + `Sandbox.mode(repo, {:shared, self()})` makes the TEST PROCESS the owner
  of the shared connection; the owner is gone before `on_exit` callbacks and any late async work run, which failed
  with `** (EXIT) shutdown: "owner … exited"` in ~110 modules' worth of CI flake surface. `Samen.TestSandbox.shared!/1`
  is the one sanctioned way (a dedicated owner that outlives the test process).

  A raw `Sandbox.mode(repo, :auto)` is refused for the opposite reason: `:auto` has no owner whose exit ends it, so a
  module that never switches back leaves every later sync module on an unsandboxed pool (issue #103 — the next
  `TestSandboxTest` failed, about 1 run in 40, depending on module order). `Samen.TestSandbox.auto!/1` registers the
  switch back.

  Scanned: every `.ex`/`.exs` under `<app>/test/` of every project, `spikes/*/test`, `scripts/landing`, and the
  `.eex` templates `mix samen.gen.app` emits (a generated app must be born without the leak).
  Allowlist: `@demonstrates` — the files that must contain the raw pair ON PURPOSE. An entry whose file no longer
  contains it fails as OBSOLETE (the list only shrinks), and the scan must find the migrated call sites (a scan that
  finds nothing proves nothing).
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)

  # the raw pair, single- or multi-line: Sandbox.mode(<repo expr>, {:shared, …}) — or the raw switch to :auto
  @raw ~r/Sandbox\.mode\(\s*[^,()]+,\s*(?:\{:shared\s*,|:auto\b)/

  @demonstrates ["samen_core/test/test_sandbox_test.exs"]
  # this file spells the raw pair in its own positive control
  @self "samen_core/test/meta/sandbox_shared_guard_test.exs"

  @helper_call ~r/Samen\.TestSandbox\.shared!\(/

  # (gate P5) the spellings @raw cannot see, and ONLY those (each pattern stays refutable on its own): a receiver that is
  # not `…Sandbox.` (an alias `as: SB`, an imported bare `mode(Repo, {:shared, …})`), a repo given by a call
  # (`Sandbox.mode(repo(), …)`), a pipe (`Repo |> Sandbox.mode({:shared, …})`). Not right after a backtick: moduledoc
  # prose quoting the call is not the call.
  @raw_any ~r/(?<!`)(?<!Sandbox\.)\bmode\(\s*[^,]+?,\s*(?:\{:shared\s*,|:auto\b)|Sandbox\.mode\(\s*[^,]*\([^,]*,\s*(?:\{:shared\s*,|:auto\b)|\|>\s*(?:[A-Za-z_][\w.]*\.)?mode\(\s*(?:\{:shared\s*,|:auto\b)/

  @doc false
  def raw_pair?(source) when is_binary(source) do
    source
    |> String.split("\n")
    |> Enum.reject(&(&1 |> String.trim_leading() |> String.starts_with?("#")))
    |> Enum.join("\n")
    |> then(&(Regex.match?(@raw, &1) or Regex.match?(@raw_any, &1)))
  end

  # The modules of `source` that run beside others (`async: true`) and yet switch the pool: `shared!/1` and `auto!/1` change it for
  # the whole node, and the switch back takes the connection of every test that runs at that moment.
  @doc false
  def async_switchers(source) when is_binary(source) do
    code = source |> String.split("\n") |> Enum.reject(&(&1 |> String.trim_leading() |> String.starts_with?("#"))) |> Enum.join("\n")

    for module <- code |> String.split(~r/^defmodule /m) |> tl(),
        module =~ ~r/^\s*use [\w.]+,[^\n]*\basync: true/m,
        module =~ ~r/^[^"`\n]*\bTestSandbox\.(shared|auto)!\(/m,
        do: module |> String.split() |> hd()
  end

  # Every walk and read goes through Samen.SourceScan (:prim_file), not Path.wildcard / File.read!: those are one call each
  # into the node's single `:file_server_2` (~1,400 files here), which queues behind every other test's file I/O -- this
  # scan took 156 ms alone and 2,191 ms behind 40 processes doing file I/O (and outran ExUnit's 60 s on a loaded machine).
  @apps ~w(samen_core samen_web demo driftwood pawchart samen_stripe samen_postmark samen_ses samen_resend samen_anthropic samen_kms_aws)

  # the regular files directly in `dir` with one of `exts` (what `dir/*.{ext}` matched: dot-entries skipped)
  defp flat(dir, exts) do
    case :prim_file.list_dir(dir) do
      {:ok, names} ->
        for name <- Enum.map(names, &to_string/1),
            not String.starts_with?(name, "."),
            Path.extname(name) in exts,
            match?({:ok, info} when elem(info, 2) == :regular, :prim_file.read_file_info(Path.join(dir, name))),
            do: Path.join(dir, name)

      {:error, _} ->
        []
    end
  end

  # {files, errors}: errors are the directories the walk could not list and the entries it could not stat (a dangling
  # symlink, a permission failure). `files/2` skips those silently, so a gate must use `files_checked/2` and assert none.
  defp scan do
    results =
      for app <- @apps, do: Samen.SourceScan.files_checked(Path.join([@root, app, "test"]), ~w(.ex .exs))

    spike_results =
      for dir <- Samen.SourceScan.dirs(@root, "spikes/*/test"), do: Samen.SourceScan.files_checked(dir, ~w(.ex .exs))

    walked = results ++ spike_results

    files =
      (Enum.flat_map(walked, &elem(&1, 0)) ++
         flat(Path.join(@root, "scripts/landing"), [".exs"]) ++ flat(Path.join(@root, "samen_core/priv/templates"), [".eex"]))
      |> Enum.map(&Path.relative_to(&1, @root))
      |> Enum.uniq()
      |> Enum.sort()

    {files, Enum.flat_map(walked, &elem(&1, 1))}
  end

  defp scanned_files, do: elem(scan(), 0)

  defp read!(rel), do: Samen.SourceScan.read!(Path.join(@root, rel))

  test "no test file or emitted template switches the sandbox to shared or :auto mode by hand" do
    offenders =
      for rel <- scanned_files(),
          rel not in @demonstrates,
          rel != @self,
          raw_pair?(read!(rel)),
          do: rel

    assert offenders == [],
           "raw `Sandbox.mode(repo, {:shared, …})` or `Sandbox.mode(repo, :auto)` in:\n  " <>
             Enum.join(offenders, "\n  ") <>
             "\nuse `Samen.TestSandbox.shared!(repo)` (a dedicated owner that outlives the test process) or " <>
             "`Samen.TestSandbox.auto!(repo)` (switches back to :manual when the test exits)"
  end

  test "no module that runs beside others switches the sandbox of the whole node" do
    offenders = for rel <- scanned_files(), rel != @self, module <- async_switchers(read!(rel)), do: "#{module} (#{rel})"

    assert offenders == [],
           "`async: true` with `Samen.TestSandbox.shared!/1` or `auto!/1` in:\n  " <>
             Enum.join(offenders, "\n  ") <>
             "\nthe switch takes the connection of the tests running beside it: make the module `async: false`, or use " <>
             "`Ecto.Adapters.SQL.Sandbox.checkout(repo)` when only the test process reads"
  end

  test "positive control: a module that runs beside others and switches the sandbox is named, one that does either alone is not" do
    module = fn name, async, line -> "defmodule #{name} do\n  use ExUnit.Case, async: #{async}\n  setup do\n    #{line}\n  end\nend\n" end

    assert async_switchers(module.("A", true, "Samen.TestSandbox.shared!(Repo)")) == ["A"]
    assert async_switchers(module.("A", true, "TestSandbox.auto!(Repo)")) == ["A"]
    assert async_switchers(module.("A", false, "Samen.TestSandbox.shared!(Repo)")) == []
    assert async_switchers(module.("A", true, "Ecto.Adapters.SQL.Sandbox.checkout(Repo)")) == []
    assert async_switchers(module.("A", true, "# Samen.TestSandbox.shared!(Repo)")) == []
    # two modules in one file are judged apart
    assert async_switchers(module.("A", true, ":ok") <> module.("B", false, "Samen.TestSandbox.shared!(Repo)")) == []
  end

  test "positive control: the detector flags the raw pair in every spelling and passes the helper" do
    assert raw_pair?("    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, {:shared, self()})\n")
    assert raw_pair?("Sandbox.mode(@repo, {:shared, self()})")
    assert raw_pair?("Sandbox.mode(\n  Samen.WebTest.Repo,\n  {:shared, pid}\n)")
    assert raw_pair?("Ecto.Adapters.SQL.Sandbox.mode(Demo.Repo,{:shared, self()})")
    assert raw_pair?("SQLSandbox.mode(TestRepo, {:shared, self()})")
    assert raw_pair?("SB.mode(TestRepo, {:shared, self()})")
    assert raw_pair?("    mode(Demo.Repo, {:shared, self()})\n")
    assert raw_pair?("Ecto.Adapters.SQL.Sandbox.mode(repo(), {:shared, self()})")
    assert raw_pair?("TestRepo |> Ecto.Adapters.SQL.Sandbox.mode({:shared, self()})")
    refute raw_pair?("    Samen.TestSandbox.shared!(TestRepo)\n")
    refute raw_pair?("  so `mode(@repo, {:shared, self()})` bought nothing\n")
    refute raw_pair?("    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)\n")

    refute raw_pair?(
             "# Ecto.Adapters.SQL.Sandbox.mode(TestRepo, {:shared, self()}) in a comment\n"
           )
  end

  test "positive control: the detector flags a raw switch to :auto in every spelling and passes the helper" do
    assert raw_pair?("    Ecto.Adapters.SQL.Sandbox.mode(repo, :auto)\n")
    assert raw_pair?("Sandbox.mode(@repo, :auto)")
    assert raw_pair?("Sandbox.mode(\n  Samen.WebTest.Repo,\n  :auto\n)")
    assert raw_pair?("SB.mode(TestRepo, :auto)")
    assert raw_pair?("    mode(Demo.Repo, :auto)\n")
    assert raw_pair?("Ecto.Adapters.SQL.Sandbox.mode(repo(), :auto)")
    assert raw_pair?("TestRepo |> Ecto.Adapters.SQL.Sandbox.mode(:auto)")
    refute raw_pair?("    Samen.TestSandbox.auto!(TestRepo)\n")
    refute raw_pair?("  a raw `mode(repo, :auto)` lasts until something sets :manual\n")
    refute raw_pair?("    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)\n")
    refute raw_pair?("Sandbox.mode(TestRepo, :automatic_thing)")
    refute raw_pair?("# Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :auto) in a comment\n")
  end

  test "the scan saw the whole tree: no unlistable directory and no dangling or unreadable entry was skipped" do
    assert {_files, []} = scan()
  end

  test "positive control: a walk over a dangling symlink REPORTS it (files/2 would skip it silently)" do
    dir = Path.join(System.tmp_dir!(), "samen_guard_walk_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "a_test.exs"), "")
    :ok = File.ln_s(Path.join(dir, "nowhere.exs"), Path.join(dir, "dangling_test.exs"))

    assert {[_a], [{bad, :enoent}]} = Samen.SourceScan.files_checked(dir, ~w(.exs))
    assert Path.basename(bad) == "dangling_test.exs"
    assert [_a] = Samen.SourceScan.files(dir, ~w(.exs))
  end

  test "the scan is not vacuous: it sees the migrated suites and the demonstration file" do
    files = scanned_files()
    migrated = Enum.count(files, &Regex.match?(@helper_call, read!(&1)))

    assert migrated >= 100,
           "only #{migrated} files call Samen.TestSandbox.shared!/1 — the scan globs drifted"

    assert Enum.any?(files, &String.starts_with?(&1, "samen_web/test/"))
    assert Enum.any?(files, &String.starts_with?(&1, "demo/test/"))
    assert "samen_core/priv/templates/data_case.eex" in files
  end

  test "an allowlist entry that no longer holds the raw pair is OBSOLETE (the list only shrinks)" do
    for rel <- @demonstrates do
      source = read!(rel)

      assert raw_pair?(source),
             "#{rel} no longer contains the raw pair it exists to demonstrate: drop it from @demonstrates"
    end
  end
end
