defmodule Samen.Gen.AgentInstallTest do
  @moduledoc """
  `mix samen.gen.agent` sets up the AI plane with an app's first agent and leaves it alone afterwards. The apps are the
  generator's own golden files, so the edits are made to the config a generated app really has.
  """
  use ExUnit.Case, async: true

  alias Samen.AI.Install
  alias Samen.Gen.AgentInstall

  @golden Path.expand("fixtures/templates_golden", __DIR__)
  @driftwood Path.expand("../../driftwood", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "samen_gen_agent_#{System.unique_integer([:positive])}_#{System.system_time(:nanosecond)}")
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp app!(dir, shape) do
    root = Path.join(@golden, shape)

    for pattern <- ["mix.exs", "config/*", "priv/repo/migrations/*", "lib/acme/operator.ex"],
        file <- Path.wildcard(Path.join(root, pattern <> ".golden")) do
      dest = Path.join(dir, file |> Path.relative_to(root) |> String.trim_trailing(".golden"))
      File.mkdir_p!(Path.dirname(dest))
      File.cp!(file, dest)
    end

    dir
  end

  defp config(dir), do: File.read!(Path.join(dir, "config/config.exs"))
  defp edit!(dir, from, to), do: File.write!(Path.join(dir, "config/config.exs"), replace!(config(dir), from, to))

  defp replace!(source, from, to) do
    assert source =~ from, "the fixture no longer holds #{inspect(from)}"
    String.replace(source, from, to)
  end

  # What the config MEANS, not how it is spelled.
  defp settings(dir), do: Config.Reader.read!(Path.join(dir, "config/config.exs"), env: :test)

  defp tree(dir), do: for(file <- Path.wildcard(Path.join(dir, "**/*")), File.regular?(file), into: %{}, do: {file, File.read!(file)})

  defp generate(dir, name \\ "Triage"), do: Mix.Tasks.Samen.Gen.Agent.run(["--scope", "Support", "--name", name, "--app-dir", dir])

  defp quietly(fun), do: ExUnit.CaptureIO.capture_io(fun)

  describe "the first agent of an app" do
    for shape <- ["headless", "web_api"] do
      test "registers the domain, the repos, the approval kind and the migration (#{shape})", %{dir: dir} do
        app!(dir, unquote(shape))
        before = settings(dir)
        refute Samen.AI.Domain in before[:acme][:ash_domains]
        out = quietly(fn -> generate(dir) end)

        now = settings(dir)
        assert now[:acme][:ash_domains] == before[:acme][:ash_domains] ++ [Samen.AI.Domain]
        assert now[:samen_core][:host_domains] == before[:samen_core][:host_domains] ++ [Samen.AI.Domain]
        for {_resource, key} <- Install.repo_keys(), do: assert(now[:samen_core][key] == Acme.Repo, "#{key} is not set")

        kinds = now[:samen_core][Samen.Approvals.Registry][:kinds]
        assert kinds == Map.put(before[:samen_core][Samen.Approvals.Registry][:kinds], "ai_agent_write", {:tenant, Samen.AI.Agent.WriteProposal})

        assert [migration] = Path.wildcard(Path.join(dir, "priv/repo/migrations/*_samen_ai.exs"))
        assert migration == Path.wildcard(Path.join(dir, "priv/repo/migrations/*.exs")) |> Enum.max()
        assert File.read!(migration) =~ "defmodule Acme.Repo.Migrations.SamenAi do"
        assert File.read!(migration) =~ "Samen.AI.Migration.up(__MODULE__)"

        assert File.exists?(Path.join(dir, "lib/acme/support/triage_agent.ex"))
        assert out =~ "mix deps.compile samen_core --force"
        assert out =~ "mix ecto.migrate"

        # Nothing else in the config moved.
        drop = fn all ->
          all
          |> update_in([:acme], &Keyword.delete(&1, :ash_domains))
          |> update_in([:samen_core], fn kw ->
            Keyword.drop(kw, [:host_domains, Samen.Approvals.Registry, Samen.Identity.ActiveMember] ++ Enum.map(Install.repo_keys(), &elem(&1, 1)))
          end)
        end

        assert drop.(now) == drop.(before)
      end
    end

    test "names the approver membership only where the app has one", %{dir: dir} do
      app!(Path.join(dir, "web"), "web_api")
      app!(Path.join(dir, "headless"), "headless")

      refute quietly(fn -> generate(Path.join(dir, "web")) end) =~ "Samen.Identity.ActiveMember"
      assert quietly(fn -> generate(Path.join(dir, "headless")) end) =~ "no `Samen.Identity.ActiveMember, membership:` was set"

      assert settings(Path.join(dir, "web"))[:samen_core][Samen.Identity.ActiveMember] == [membership: Samen.Scopes.Identity.Membership]
      assert settings(Path.join(dir, "headless"))[:samen_core][Samen.Identity.ActiveMember] == nil
    end

    test "is not fooled by a comment that names the domain", %{dir: dir} do
      app!(dir, "headless")
      edit!(dir, "import Config\n", "import Config\n# Samen.AI.Domain and \"ai_agent_write\" are not set up yet.\n")
      quietly(fn -> generate(dir) end)
      assert Samen.AI.Domain in settings(dir)[:samen_core][:host_domains]
      assert Map.has_key?(settings(dir)[:samen_core][Samen.Approvals.Registry][:kinds], "ai_agent_write")
    end

    test "keeps a repo the app already chose", %{dir: dir} do
      app!(dir, "headless")
      edit!(dir, "import Config\n", "import Config\nconfig :samen_core, :samen_ai_prompt_repo, Acme.OtherRepo\n")
      quietly(fn -> generate(dir) end)
      assert settings(dir)[:samen_core][:samen_ai_prompt_repo] == Acme.OtherRepo
      assert settings(dir)[:samen_core][:samen_ai_agent_run_repo] == Acme.Repo
    end
  end

  test "a second agent changes neither the config nor the migrations", %{dir: dir} do
    app!(dir, "web_api")
    quietly(fn -> generate(dir) end)
    before = tree(dir)
    out = quietly(fn -> generate(dir, "Billing") end)

    assert out =~ "already set up"
    assert Map.take(tree(dir), Map.keys(before)) == before
    added = Map.keys(tree(dir)) -- Map.keys(before)
    assert Enum.sort(Enum.map(added, &Path.basename/1)) == ["billing_agent.ex", "billing_agent_test.exs"]
  end

  describe "a config it cannot edit is refused by the line to add, and nothing is written" do
    for {name, from, to, line} <- [
          {"the app's domain list is computed", "ash_domains: [", "ash_domains: Enum.uniq([", "Samen.AI.Domain,"},
          {"the approval kinds come from a function", "kinds: %{", "kinds: Map.new(%{", "\"ai_agent_write\" => "}
        ] do
      test name, %{dir: dir} do
        app!(dir, "headless")
        source = config(dir) |> replace!(unquote(from), unquote(to))
        # close the call the edit opened
        source =
          if unquote(from) =~ "ash",
            do: String.replace(source, ~r/(Enum\.uniq\(\[[^\]]*\])/, "\\1)", global: false),
            else: String.replace(source, ~r/(Map\.new\(%\{[^\}]*\{[^\}]*\}[^\}]*\})/, "\\1)", global: false)

        assert {:ok, _} = Code.string_to_quoted(source)
        File.write!(Path.join(dir, "config/config.exs"), source)
        before = tree(dir)

        error = assert_raise Mix.Error, fn -> generate(dir) end
        assert error.message =~ unquote(line)
        assert error.message =~ "Nothing was written"
        assert tree(dir) == before
      end
    end
  end

  describe "an app whose own migrations create AI tables" do
    test "driftwood has everything: the plan is empty" do
      spec = Samen.Gen.Agent.build_spec(app_dir: @driftwood, scope: "Support", name: "Other")
      assert AgentInstall.plan!(spec) == %{writes: [], notes: []}
    end

    test "with some of the tables: no delegate is written, and the rest are named", %{dir: dir} do
      app!(dir, "headless")

      File.write!(
        Path.join(dir, "priv/repo/migrations/20261114090000_samen_ai_model_call.exs"),
        "defmodule X do\n  def up, do: Samen.AI.ModelCall.Migration.up(__MODULE__)\nend\n"
      )

      out = quietly(fn -> generate(dir) end)
      assert Path.wildcard(Path.join(dir, "priv/repo/migrations/*_samen_ai.exs")) == []
      assert out =~ "20261114090000_samen_ai_model_call.exs already creates some"
      assert out =~ "ai_agent_kill"
      refute out =~ ~r/Add migrations for [^(]*ai_model_call/
    end
  end
end
