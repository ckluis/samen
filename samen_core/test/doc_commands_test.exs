defmodule Samen.Gen.DocCommandsTest do
  @moduledoc """
  WS-D D9 — the DOC-COMMAND EXTRACTOR gate (AC-G10-1 / AC-G10-2).

  Binds the root `README.md` and `docs/guides/getting-started.md` to reality: every
  fenced command in them must be in the CI probes' executed set (the flagship probe +
  the post-app generator probe, both permanent steps of the root `ci.sh`), be cheaply
  executed here directly, or carry an explicit `# operator-TODO` marker.

  Fail-closed in BOTH directions:
    * an aspirational command added to either doc → this suite fails (the red path);
    * a probe edited to stop executing what a doc claims → this suite fails (drift).

  Anti-vacuity: the extraction itself is asserted non-trivial (exact minimum command
  counts + the load-bearing command shapes present), so a silently-broken extractor
  cannot green-wash the docs. The red paths below prove the extractor's failure modes
  actually fire.

  Cheap direct execution ("or runs them directly where cheap"): the tutorial's example
  generator inputs are run through the REAL fail-closed validation
  (`Samen.Gen.App.validate_against!/2` against the committed registry, read-only) and
  every `mix samen.*` task named in a doc command must resolve to a real task module —
  so the example values are runnable, not placeholders.
  """
  use ExUnit.Case, async: true

  alias Samen.AbbrevRegistry
  alias Samen.Gen.App, as: Gen
  alias Samen.Gen.DocCommands

  @core_root Path.expand("..", __DIR__)
  @repo_root Path.expand("../..", __DIR__)

  @doc_paths [
    {"README.md", Path.join(@repo_root, "README.md")},
    {"docs/guides/getting-started.md", Path.join(@repo_root, "docs/guides/getting-started.md")},
    {"docs/guides/cookbook.md", Path.join(@repo_root, "docs/guides/cookbook.md")},
    {"docs/guides/gate-failures.md", Path.join(@repo_root, "docs/guides/gate-failures.md")},
    # DOCS bundle unit additions — brought under the extractor so they can't go silently
    # uncovered. Both are index/explainer docs (no `bash`/`sh`/`shell`/`console` fences at
    # the time of writing), so `extract/2` returns [] for them and `verify/2` is trivially
    # green; adding them here means a FUTURE fenced command in either doc is checked, not
    # silently skipped.
    {"docs/README.md", Path.join(@repo_root, "docs/README.md")},
    {"docs/concepts/two-plane-masking.md",
     Path.join(@repo_root, "docs/concepts/two-plane-masking.md")}
  ]

  # The sources that EXECUTE the documented commands (see DocCommands.rules/0).
  @source_paths %{
    flagship_probe: Path.join(@core_root, "priv/gen_app_flagship_probe.exs"),
    post_probe: Path.join(@core_root, "priv/gen_post_probe.exs"),
    gen_app_task: Path.join(@core_root, "lib/mix/tasks/samen.gen.app.ex"),
    gen_engine: Path.join(@core_root, "lib/samen/gen/app.ex"),
    templates: Path.join(@core_root, "lib/samen/gen/templates.ex"),
    no_plaintext_pii_task:
      Path.join(@core_root, "lib/mix/tasks/samen.verify.no_plaintext_pii.ex")
  }

  defp docs, do: for({name, path} <- @doc_paths, do: {name, File.read!(path)})

  defp sources do
    base = Map.new(@source_paths, fn {key, path} -> {key, File.read!(path)} end)

    # The big `Samen.Gen.Templates` emitter bodies are externalized to `priv/templates/*.eex`
    # (raw-text templates read into the module at compile time). They are still part of what
    # the generator emits + CI executes, so the `:templates` corpus = the module source PLUS
    # its externalized bodies. Evidence strings living in a `.eex` body count as covered.
    eex_bodies =
      Path.join(@core_root, "priv/templates/*.eex")
      |> Path.wildcard()
      |> Enum.map_join("\n", &File.read!/1)

    Map.update!(base, :templates, &(&1 <> "\n" <> eex_bodies))
  end

  defp extracted do
    Enum.flat_map(docs(), fn {name, md} -> DocCommands.extract(name, md) end)
  end

  # ------------------------------------------------------------------ the green gate

  test "AC-G10-1/2: every fenced command in README + getting-started is in the probes' executed set" do
    case DocCommands.verify(docs(), sources()) do
      :ok ->
        :ok

      {:error, failures} ->
        flunk(
          "doc-command extractor found #{length(failures)} aspirational/drifted " <>
            "command(s):\n  " <> Enum.join(failures, "\n  ")
        )
    end
  end

  test "anti-vacuity: the extractor actually extracted the load-bearing command set" do
    commands = extracted()
    by_doc = Enum.group_by(commands, & &1.doc)

    # Exact floors — if the fence format or the extractor regresses and extraction
    # silently returns little/nothing, verify/2 would pass vacuously. This stops that.
    assert length(Map.fetch!(by_doc, "README.md")) >= 8
    assert length(Map.fetch!(by_doc, "docs/guides/getting-started.md")) >= 15
    # D9b: the cookbook's recipes + the gate-failure index's fix commands.
    assert length(Map.fetch!(by_doc, "docs/guides/cookbook.md")) >= 7
    assert length(Map.fetch!(by_doc, "docs/guides/gate-failures.md")) >= 2

    has? = fn pred -> Enum.any?(commands, fn c -> pred.(c.argv) end) end

    assert has?.(&match?(["mix", "samen.gen.app" | _], &1)), "gen.app command not extracted"
    assert has?.(&match?(["mix", "samen.gen.scope" | _], &1)), "gen.scope command not extracted"
    assert has?.(&match?(["mix", "samen.gen.resource" | _], &1)), "gen.resource not extracted"
    assert has?.(&(&1 == ["bash", "ci.sh"])), "bash ci.sh not extracted"
    assert has?.(&(&1 == ["mix", "harbor.seed"])), "mix harbor.seed not extracted"
    assert has?.(&(&1 == ["mix", "phx.server"])), "mix phx.server not extracted"

    # the generated app's one setup command, and a migration line
    assert has?.(&(&1 == ["mix", "setup"])), "mix setup not extracted"
    assert has?.(&(&1 == ["mix", "ecto.migrate"]))

    # `&&` chains split + env prefixes captured (checked on a literal fence, as no doc carries one now).
    chain = DocCommands.extract("chain.md", "```bash\nMIX_ENV=dev mix ecto.create && MIX_ENV=dev mix ecto.migrate\n```\n")
    assert %{env: ["MIX_ENV=dev"]} = Enum.find(chain, &(&1.argv == ["mix", "ecto.create"]))
    assert Enum.any?(chain, &(&1.argv == ["mix", "ecto.migrate"]))
  end

  # ------------------------------------------------------------------ red paths

  test "RED PATH: an aspirational command added to the tutorial FAILS the extractor" do
    doc = """
    # tutorial

    ```bash
    mix samen.deploy.magic --to prod
    ```
    """

    assert {:error, [failure]} = DocCommands.verify([{"tutorial.md", doc}], sources())
    assert failure =~ "mix samen.deploy.magic --to prod"
    assert failure =~ "aspirational"
    assert failure =~ "tutorial.md:4"
  end

  test "RED PATH: an aspirational FLAG on a real command fails (no rule matches it)" do
    doc = """
    ```bash
    mix samen.gen.app --module Harbor --prefix hb --abbrev hrb --deploy fly
    ```
    """

    assert {:error, [failure]} = DocCommands.verify([{"t.md", doc}], sources())
    assert failure =~ "--deploy"
    assert failure =~ "aspirational"
  end

  test "RED PATH: a probe that stops executing a documented command fails the docs (drift)" do
    doc = """
    ```bash
    MIX_ENV=test bash ci.sh
    ```
    """

    drifted =
      Map.update!(sources(), :flagship_probe, fn src ->
        String.replace(src, ~s|System.cmd("bash", ["ci.sh"]|, ~s|System.cmd("bash", ["no.sh"]|)
      end)

    assert {:error, failures} = DocCommands.verify([{"t.md", doc}], drifted)
    assert Enum.any?(failures, &(&1 =~ "GONE from :flagship_probe"))

    # Positive control: the same doc against the REAL sources is green.
    assert :ok = DocCommands.verify([{"t.md", doc}], sources())
  end

  test "RED PATH: `mix setup` is covered only while the probe EXECUTES the literal command, not by a mention of it" do
    doc = "```bash\nmix setup\n```\n"
    run = ~s|System.cmd("mix", ["setup"]|

    # positive control: the real probe executes it
    assert :ok = DocCommands.verify([{"t.md", doc}], sources())
    assert sources().flagship_probe =~ run

    # the execution removed: the rule fails
    removed = Map.update!(sources(), :flagship_probe, &String.replace(&1, run, ~s|System.cmd("mix", ["help"]|))
    assert {:error, failures} = DocCommands.verify([{"t.md", doc}], removed)
    assert Enum.any?(failures, &(&1 =~ "GONE from :flagship_probe"))

    # the execution only mentioned in a comment: the rule fails too
    commented = Map.update!(sources(), :flagship_probe, &String.replace(&1, run, "# " <> run))
    assert {:error, failures} = DocCommands.verify([{"t.md", doc}], commented)
    assert Enum.any?(failures, &(&1 =~ "GONE from :flagship_probe"))
  end

  test "RED PATH: gen.resource with --live REQUIRES a non-empty --description (the task refuses the old shape)" do
    fenced = fn cmd -> "```bash\n#{cmd}\n```\n" end
    good = ~S|mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg --description "A widget a team keeps." --live|

    # positive control: the current shape is covered (so the refusals below are not a broken rule matching nothing)
    assert :ok = DocCommands.verify([{"t.md", fenced.(good)}], sources())

    for bad <- [
          "mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg --live",
          ~S|mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg --description "" --live|,
          ~S|mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg --description "   " --live|,
          ~S|mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg --description "" |,
          "mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg"
        ] do
      assert {:error, [failure]} = DocCommands.verify([{"t.md", fenced.(bad)}], sources()), "must be refused: #{bad}"
      assert failure =~ "aspirational"
    end
  end

  test "RED PATH: a command the shell-style split cannot read is a failure naming doc:line, not a crash" do
    for {cmd, _why} <- [
          {~S|mix samen.gen.resource --scope Crm --description "unbalanced|, "unbalanced quote"},
          {"mix samen.gen.resource --scope Crm --description it's here", "apostrophe in unquoted text"}
        ] do
      doc = "# t\n\n```bash\n#{cmd}\n```\n"
      assert {:error, [failure]} = DocCommands.verify([{"guide.md", doc}], sources())
      assert failure =~ "guide.md:4"
      assert failure =~ "cannot be split into shell words"
    end

    # an explicitly-human command may be unsplittable
    assert :ok = DocCommands.verify([{"t.md", "```bash operator-todo\necho it's a human step\n```\n"}], sources())
  end

  test "the comment strip is quote-aware: a `#` inside a quoted --description is data, a trailing comment is not" do
    doc = ~S"""
    ```bash
    mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg --description "x #y is kept" # a trailing comment
    mix samen.gen.scope --scope Crm # operator-TODO marked inline
    mix samen.gen.scope --scope 'Crm #not a comment'
    ```
    """

    assert [resource, scope, quoted] = DocCommands.extract("t.md", doc)
    assert resource.argv |> Enum.at(8) == "--description"
    assert Enum.at(resource.argv, 9) == "x #y is kept"
    assert resource.split_error == nil
    assert resource.raw =~ "x #y is kept" and not (resource.raw =~ "trailing comment")
    assert scope.operator_todo?
    assert quoted.argv == ["mix", "samen.gen.scope", "--scope", "Crm #not a comment"]
  end

  test "operator-TODO marker: an explicitly-human command is allowed; unmarked it fails" do
    marked = """
    ```bash
    fly deploy # operator-TODO: needs the operator's real Fly account (ADR-024)
    ```
    """

    unmarked = """
    ```bash
    fly deploy
    ```
    """

    block_marked = """
    ```bash operator-todo
    fly deploy
    ```
    """

    assert :ok = DocCommands.verify([{"t.md", marked}], sources())
    assert :ok = DocCommands.verify([{"t.md", block_marked}], sources())
    assert {:error, [failure]} = DocCommands.verify([{"t.md", unmarked}], sources())
    assert failure =~ "fly deploy"
  end

  # ------------------------------------------------------------------ cheap direct runs

  test "the tutorial's gen.app example values pass the REAL fail-closed validation" do
    # Run the front half of the documented command for real: build the spec from the
    # tutorial's exact flag values and validate it against the COMMITTED registry
    # (read-only — Gen.validate_against!/2 is the pure core of Gen.validate!/1).
    flags = doc_flag_values("docs/guides/getting-started.md", "samen.gen.app")

    spec =
      Gen.build_spec(
        module: Map.fetch!(flags, "--module"),
        prefix: Map.fetch!(flags, "--prefix"),
        abbrev: Map.fetch!(flags, "--abbrev"),
        target: System.tmp_dir!()
      )

    assert :ok = Gen.validate_against!(spec, AbbrevRegistry.load())
  end

  test "the tutorial's gen.resource example abbrev is well-formed and honestly reservable" do
    flags = doc_flag_values("docs/guides/getting-started.md", "samen.gen.resource")
    abbrev = Map.fetch!(flags, "--abbrev")

    assert Regex.match?(AbbrevRegistry.pattern(), abbrev)

    # Unowned (or already owned by the tutorial's own module — idempotent example):
    # anything else means the tutorial tells the reader to run a command that fails.
    case Map.get(AbbrevRegistry.load(), abbrev) do
      nil -> :ok
      "Harbor." <> _ -> :ok
      other -> flunk("tutorial example abbrev #{inspect(abbrev)} is owned by #{other}")
    end
  end

  test "every documented `mix samen.*` command resolves to a real, loadable Mix task" do
    tasks =
      extracted()
      |> Enum.map(& &1.argv)
      |> Enum.filter(&match?(["mix", "samen." <> _ | _], &1))
      |> Enum.map(&Enum.at(&1, 1))
      |> Enum.uniq()

    assert tasks != [], "no samen.* tasks extracted from the docs"

    for task <- tasks do
      assert Mix.Task.get(task), "doc names `mix #{task}`, but no such Mix task exists"
    end
  end

  # Pull the --flag values off the FIRST doc command for the given samen task.
  defp doc_flag_values(doc_name, task) do
    cmd =
      Enum.find(extracted(), fn c ->
        c.doc == doc_name and match?(["mix", ^task | _], c.argv)
      end)

    assert cmd, "#{doc_name} has no `mix #{task}` command"

    cmd.argv
    |> Enum.drop(2)
    |> Enum.chunk_every(2)
    |> Map.new(fn [flag, value] -> {flag, value} end)
  end
end
