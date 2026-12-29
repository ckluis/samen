defmodule Samen.UpgradeTest do
  # `mix samen.upgrade` (ADR-062 section 5): what it finds out about an app from its files, and that it writes only with --apply.
  use ExUnit.Case, async: false

  alias Samen.AbbrevRegistry
  alias Samen.Suite.Reserved
  alias Samen.Upgrade
  alias Samen.Upgrade.Guide

  @moduletag :tmp_dir
  @docs Path.expand("../../docs/upgrade", __DIR__)

  @mix_exs """
  defmodule Shop.MixProject do
    use Mix.Project
    def project, do: [app: :shop, version: "0.1.0", deps: deps()]
    def application, do: [mod: {Shop.Application, []}]

    defp deps do
      [
        # {:samen_core, tag: "v0.0.1"} was the first one
        {:samen_core, git: "https://example.test/samen.git", tag: "v0.1.0", subdir: "samen_core", override: true},
        {:samen_web,
         git: "https://example.test/samen.git", tag: "v0.1.0", subdir: "samen_web"},
        {:other, git: "https://example.test/other.git", tag: "v0.1.0"}
      ]
    end
  end
  """

  # the release this tree is, which the command says the app runs, and one after it
  @here Mix.Project.config()[:version]
  @next (with %Version{major: major, minor: minor} <- Version.parse!(@here), do: "v#{major}.#{minor + 1}.0")

  setup %{tmp_dir: dir} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)

    put(dir, "mix.exs", @mix_exs)
    put(dir, "config/config.exs", "import Config\nconfig :samen_core, :kms_adapter, Samen.Kms.FileBacked\n")
    put(dir, "lib/shop/campaigns.ex", "defmodule Shop.Campaigns do\n  use Samen.Scopes.Marketing, otp_app: :shop\nend\n")
    git(dir, ["init", "-q"])
    commit(dir)
    :ok
  end

  defp put(dir, path, text) do
    file = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, text)
  end

  defp git(dir, args), do: {_, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false" | args], cd: dir, stderr_to_stdout: true)

  defp commit(dir) do
    git(dir, ["add", "-A"])
    git(dir, ["commit", "-q", "-m", "app"])
  end

  defp run(dir, args) do
    File.cd!(dir, fn -> Mix.Tasks.Samen.Upgrade.run(args) end)
    said()
  end

  # what a checkout of 0.9.0 says about an app of v0.1.0
  defp steps_to_nine(dir) do
    Mix.Tasks.Samen.Upgrade.steps(v("0.1.0"), v("0.9.0"), dir, nil)
    said()
  end

  defp said do
    receive do
      {:mix_shell, :info, [text]} -> text <> "\n" <> said()
    after
      0 -> ""
    end
  end

  defp files(dir), do: for(path <- Path.wildcard(Path.join(dir, "**/*")), File.regular?(path), into: %{}, do: {path, File.read!(path)})
  defp v(text), do: Version.parse!(text)
  defp steps(dir), do: %{app_dir: dir, from: v("0.1.0"), to: v("0.9.0"), docs: @docs} |> Upgrade.list() |> hd() |> elem(1) |> Map.new(fn {step, verdict, why} -> {step.id, {verdict, why}} end)

  defp needed, do: Samen.Schema.current_version()

  defp schema(version) do
    "defmodule Shop.Repo.Migrations.Kernel do\n  use Ecto.Migration\n  def up, do: Samen.Schema.up(__MODULE__, version: #{version}, otp_app: :shop, repo: Shop.Repo)\nend\n"
  end

  describe "--to" do
    test "without --apply it says the change and writes nothing", %{tmp_dir: dir} do
      before = files(dir)
      text = run(dir, ["--to", @next])
      assert text =~ "tag v0.1.0 becomes #{@next}"
      assert text =~ "mix samen.upgrade --from v#{@here}"
      refute text =~ "Written"
      assert files(dir) == before
    end

    test "with --apply the tag of every package of Samen changes, and nothing else", %{tmp_dir: dir} do
      assert run(dir, ["--to", @next, "--apply"]) =~ "Written: mix.exs"
      text = File.read!(Path.join(dir, "mix.exs"))
      assert text =~ ~s|tag: "#{@next}", subdir: "samen_core"|
      assert text =~ ~s|tag: "#{@next}", subdir: "samen_web"|
      assert String.replace(text, @next, "v0.1.0") == @mix_exs
      assert text =~ ~s|{:samen_core, tag: "v0.0.1"} was the first one|
      assert text =~ ~s|other.git", tag: "v0.1.0"|
    end

    test "changes that are not committed stop --apply, and the plan is still shown", %{tmp_dir: dir} do
      put(dir, "lib/new.ex", "")
      assert run(dir, ["--to", @next]) =~ "becomes #{@next}"
      assert_raise Mix.Error, ~r/not committed.*Nothing was written/s, fn -> run(dir, ["--to", @next, "--apply"]) end
      assert File.read!(Path.join(dir, "mix.exs")) == @mix_exs
    end

    test "a directory git does not know stops --apply", %{tmp_dir: dir} do
      File.rm_rf!(Path.join(dir, ".git"))
      put(dir, ".git", "gitdir: /nowhere")
      assert_raise Mix.Error, ~r/git cannot say/, fn -> run(dir, ["--to", @next, "--apply"]) end
      assert File.read!(Path.join(dir, "mix.exs")) == @mix_exs
    end

    test "an app older than 0.9.0 takes 0.9.0 before 1.0.0", %{tmp_dir: dir} do
      take = fn apply? -> File.cd!(dir, fn -> Mix.Tasks.Samen.Upgrade.take(v("0.1.0"), v("1.0.0"), apply?) end) end
      take.(false)
      text = said()
      assert text =~ "v0.9.0 comes first"
      refute text =~ "becomes v1.0.0"
      assert_raise ArgumentError, ~r/take v0.9.0 first/, fn -> take.(true) end
      assert File.read!(Path.join(dir, "mix.exs")) == @mix_exs
    end

    test "which release comes first" do
      stop = fn from, to -> Upgrade.stop(v(from), v(to)) end
      assert stop.("0.1.0", "1.0.0") == v("0.9.0")
      assert stop.("0.1.0", "1.0.0-rc.1") == v("0.9.0")
      assert stop.("0.1.0", "0.9.0") == nil
      assert stop.("0.1.0", "0.9.0-rc.1") == nil
      # a release candidate of 0.9.0 has what 0.9.0 has
      assert stop.("0.9.0-rc.1", "1.0.0") == nil
      assert stop.("0.9.0", "1.0.0") == nil
      assert stop.("1.0.0", "2.0.0") == nil
    end

    test "a release that is not newer, a text that is no version, and arguments that do not go together are refused", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/is not newer/, fn -> run(dir, ["--to", "v#{@here}"]) end
      assert_raise Mix.Error, ~r/no version of Samen/, fn -> run(dir, ["--to", "main"]) end
      assert_raise Mix.Error, ~r/give --to/, fn -> run(dir, []) end
      assert_raise Mix.Error, ~r/give --to/, fn -> run(dir, ["--to", @next, "--from", "v0.1.0"]) end
      assert_raise Mix.Error, ~r/--app goes with --from/, fn -> run(dir, ["--to", @next, "--app", dir]) end
      assert_raise Mix.Error, ~r/unknown flag --aply/, fn -> run(dir, ["--to", @next, "--aply"]) end
    end

    test "an app that names Samen by path has no tag to change", %{tmp_dir: dir} do
      put(dir, "mix.exs", ~s|[app: :shop, deps: [{:samen_core, path: "../samen/samen_core"}, {:samen_web, path: "../samen/samen_web"}]]|)
      commit(dir)
      assert run(dir, ["--to", @next]) =~ "names Samen by path"
      assert_raise Mix.Error, ~r/no tag to change/, fn -> run(dir, ["--to", @next, "--apply"]) end
    end

    test "how mix.exs takes Samen is read, or refused" do
      assert Upgrade.source!(~s|{:samen_core, path: "x"}, {:samen_web, path: "y"}|) == :path
      assert Upgrade.source!(~s|{:samen_core, git: "x", tag: "v1.0.0"}|) == {:tag, "v1.0.0"}
      assert_raise ArgumentError, ~r/different ways \(v1.0.0, a path\)/, fn -> Upgrade.source!(~s|{:samen_core, git: "x", tag: "v1.0.0"}, {:samen_web, path: "y"}|) end
      assert_raise ArgumentError, ~r/different ways/, fn -> Upgrade.source!(~s|{:samen_core, tag: "v1.0.0"}, {:samen_web, tag: "v1.0.1"}|) end
      assert_raise ArgumentError, ~r/neither by path/, fn -> Upgrade.source!(~s|{:samen_core, git: "x", branch: "main"}|) end
      assert_raise ArgumentError, ~r/names no package/, fn -> Upgrade.source!(~s|# {:samen_core, path: "x"}|) end
    end
  end

  describe "the steps of the guide" do
    test "every step of every guide says for which app it is, and its conditions can be read" do
      assert [%Guide{} = first | _] = guides = Guide.all!(@docs)
      assert {first.from, first.to} == {v("0.1.0"), v("0.9.0")}
      for guide <- guides, do: assert(length(guide.steps) == guide.file |> File.read!() |> then(&Regex.scan(~r/^### [A-Z]\d+\. /m, &1)) |> length())
    end

    test "a step is listed for the app that has what it is about, with the line, and not for one without", %{tmp_dir: dir} do
      assert %{"D46" => {:yes, "lib/shop/campaigns.ex:2"}, "A1" => {:yes, nil}, "D61" => {:no, "no `Samen" <> _}} = steps(dir)
      put(dir, "lib/shop/campaigns.ex", "defmodule Shop.Campaigns do\nend\n")
      assert %{"D46" => {:no, _}} = steps(dir)
      # the framework's own domain in the config counts as well
      put(dir, "config/config.exs", "import Config\nconfig :samen_core, :host_domains, [Samen.Outreach]\n")
      assert %{"D61" => {:yes, "config/config.exs:2"}} = steps(dir)
    end

    test "a step for an app that lacks something goes when the app has it, with the line", %{tmp_dir: dir} do
      assert {:yes, nil} = steps(dir)["D85"]
      put(dir, "config/config.exs", "import Config\nconfig :samen_core, :abbrev_registry, \"x\"\n")
      assert {:no, "config/config.exs:2"} = steps(dir)["D85"]
    end

    test "sign-in: the step is for an app without it, and stays while the person has not given the accounts", %{tmp_dir: dir} do
      assert {:yes, _} = steps(dir)["B27"]
      put(dir, "lib/shop_web/router.ex", "defmodule ShopWeb.Router do\n  samen_auth_routes(namespace: Shop.Operator)\nend\n")
      assert {:no, "lib/shop_web/router.ex:2"} = steps(dir)["B27"]
      # what the step adds beside the routes: the person's part is still to do
      put(dir, "lib/shop/release.ex", "defmodule Shop.Release do\n  def account_connect(argv), do: argv\nend\n")
      assert {:yes, _} = steps(dir)["B27"]
    end

    test "MCP: the step is for an app that serves it, in each form, and not for every app with an API", %{tmp_dir: dir} do
      put(dir, "lib/shop_web/api/router.ex", "defmodule ShopWeb.Api.Router do\n  use AshJsonApi.Router, domains: []\nend\n")
      assert {:no, _} = steps(dir)["D24"]

      for mount <- ["forward(\"/mcp\", Samen.Web.AI.McpPlug)", "samen_mcp_route(router: R)", "forward(\"/mcp\", to: Samen.AI.Mcp.Endpoint)"] do
        put(dir, "lib/shop_web/router.ex", "defmodule ShopWeb.Router do\n  #{mount}\nend\n")
        assert {:yes, "lib/shop_web/router.ex:2"} = steps(dir)["D24"]
      end
    end

    test "the steps of a person are apart, with their sentence, and a step that is the app's choice says so", %{tmp_dir: dir} do
      text = steps_to_nine(dir)
      [app, rest] = String.split(text, "A person, on the running deployment")
      [person, other] = String.split(rest, "Not for this app")
      assert app =~ "D46  A campaign is sent in the background  [a person has a part]\n        lib/shop/campaigns.ex:2"
      assert app =~ ~r/Your choice.*D33  /s
      assert person =~ ~r/^  D46  The agent writes the migration/m
      assert person =~ ~r/^  D33 \(if you choose the step\)  /m
      assert person =~ ~r/^  F1  /m
      refute person =~ ~r/^  A1  /m
      refute person =~ ~r/^  D61/m
      assert other =~ ~r/^  D61  /m
    end

    test "moving suites into the framework is the app's choice, and stays listed when the app has moved them", %{tmp_dir: dir} do
      assert %{"D91" => {:choice, "lib/shop/campaigns.ex:2"}, "D90" => {:no, _}} = steps(dir)
      put(dir, "lib/shop/campaigns.ex", "")
      put(dir, "config/config.exs", "import Config\nconfig :samen_core, :host_domains, [Samen.Scopes.Marketing]\n")
      assert %{"D91" => {:choice, "config/config.exs:2"}, "D46" => {:yes, "config/config.exs:2"}} = steps(dir)
    end

    test "who does a step, and the conditions, are read from the guide" do
      guide = fn applies ->
        "# G\n\n<!-- upgrade: 0.9.0 to 1.0.0 -->\n\n### A1. One\n\n**Operator step.** Look.\n\n<!-- applies: #{applies} -->\n\n```\n### Z9. No step\n```\n\n## Next\n\n### A2. Two\n\n**Operator part.** Both.\n\n<!-- applies: every -->\n\n### A3. Three\n\n<!-- applies: every -->\n"
      end

      assert %Guide{steps: [one, two, three]} = Guide.parse!(guide.("choice and `a and b` in lib config and no `c` in mix.exs"), "g")
      assert {one.who, one.person} == {:person, "Look."}
      assert one.applies == [:choice, {:some, "a and b", ["lib", "config"]}, {:none, "c", ["mix.exs"]}]
      assert {two.who, two.person, three.who, three.person} == {:both, "Both.", :app, nil}

      assert %Guide{steps: [either | _]} = Guide.parse!(guide.("`a` in lib and no `b or c` in lib or `d` in config"), "g")
      assert either.applies == [{:some, "a", ["lib"]}, {:any, [{:none, "b or c", ["lib"]}, {:some, "d", ["config"]}]}]

      assert_raise ArgumentError, ~r/g A1: `applies:` cannot be read at "sometimes"/, fn -> Guide.parse!(guide.("sometimes"), "g") end
      assert_raise ArgumentError, ~r/g A3 does not say for which app/, fn -> Guide.parse!(String.replace_suffix(guide.("every"), "<!-- applies: every -->\n", ""), "g") end
      assert_raise ArgumentError, ~r/g A3 says twice/, fn -> Guide.parse!(guide.("every") <> "<!-- applies: every -->\n", "g") end
      assert_raise ArgumentError, ~r/between which releases/, fn -> Guide.parse!("### A1. One\n\n<!-- applies: every -->\n", "g") end
      assert_raise ArgumentError, ~r/has no step/, fn -> Guide.parse!("<!-- upgrade: 0.9.0 to 1.0.0 -->\n", "g") end
    end

    test "the guides between two releases, in their order", %{tmp_dir: dir} do
      docs = Path.join(dir, "guides")
      for {from, to} <- [{"0.9.0", "1.0.0"}, {"0.1.0", "0.9.0"}, {"1.0.0", "2.0.0"}], do: put(docs, "from-v#{from}.md", "<!-- upgrade: #{from} to #{to} -->\n\n### A1. One\n\n<!-- applies: every -->\n")
      between = fn from, to -> for {guide, _} <- Upgrade.list(%{app_dir: dir, from: v(from), to: v(to), docs: docs}), do: to_string(guide.from) end

      assert between.("0.1.0", "0.9.0") == ["0.1.0"]
      assert between.("0.1.0", "0.9.0-rc.1") == ["0.1.0"]
      assert between.("0.9.0", "1.0.0") == ["0.9.0"]
      assert between.("0.9.0-rc.1", "1.0.0") == ["0.9.0"]
      assert between.("0.9.0", "2.0.0") == ["0.9.0", "1.0.0"]
      assert between.("0.9.0", "0.9.1") == []
      assert between.("2.0.0", "2.3.0") == []
      # a tree with no release of its own yet has the number of the one before
      assert between.("0.1.0", "0.1.0") == ["0.1.0"]
      assert_raise ArgumentError, ~r/take v0.9.0 first/, fn -> between.("0.1.0", "1.0.0") end
      assert_raise ArgumentError, ~r/no guide from 2.0.0 to 3.0.0/, fn -> between.("2.0.0", "3.0.0") end
      assert_raise ArgumentError, ~r/has no upgrade guide/, fn -> Upgrade.list(%{app_dir: dir, from: v("0.1.0"), to: v("0.9.0"), docs: Path.join(dir, "none")}) end
    end
  end

  describe "--from in the app" do
    test "without --apply it names the missing migration and writes nothing", %{tmp_dir: dir} do
      before = files(dir)
      text = run(dir, ["--from", "v0.9.0"])
      assert text =~ "Migrations missing (1)"
      assert text =~ "Samen.Schema, version 0 to #{needed()}"
      assert files(dir) == before
    end

    test "with --apply it writes the migration to the version this app needs, after the newest one", %{tmp_dir: dir} do
      put(dir, "priv/repo/migrations/20300101000000_kernel.exs", schema(needed() - 1))
      commit(dir)
      assert run(dir, ["--from", "v0.9.0", "--apply"]) =~ "Written: priv/repo/migrations/20300101000001_samen_schema_v#{needed()}.exs"
      text = File.read!(Path.join(dir, "priv/repo/migrations/20300101000001_samen_schema_v#{needed()}.exs"))
      assert text =~ "defmodule Shop.Repo.Migrations.SamenSchemaV#{needed()} do"
      assert text =~ "def up, do: Samen.Schema.up(__MODULE__, version: #{needed()}, otp_app: :shop, repo: Shop.Repo)"
      assert text =~ "def down, do: Samen.Schema.down(__MODULE__, version: #{needed() - 1}, otp_app: :shop, repo: Shop.Repo)"
      assert [{module, _}] = Code.compile_string(text)
      :code.purge(module)
      :code.delete(module)

      commit(dir)
      assert run(dir, ["--from", "v0.9.0", "--apply"]) =~ "the framework's tables have all theirs"
    end

    test "a migration over a step without a way back has none, and says so", %{tmp_dir: dir} do
      before = Application.fetch_env!(:samen_core, :host_domains)
      on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
      Application.put_env(:samen_core, :host_domains, [Samen.Scopes.Automation])
      last = Enum.find_index(Samen.Schema.steps(), &(&1 == Samen.Schema.V11)) + 1

      # with that step in it, whatever else it does
      for have <- [last - 1, 6] do
        put(dir, "priv/repo/migrations/20300101000000_kernel.exs", schema(have))
        assert [%{have: ^have, text: text}] = Upgrade.missing(dir)
        assert text =~ "use Samen.Migration, phase: :contract"
        assert text =~ "It has no way back but a restore."
        assert text =~ "def up, do: Samen.Schema.up(__MODULE__, version: #{needed()}, otp_app: :shop, repo: Shop.Repo)"
        refute text =~ "def down"
        assert [{module, _}] = Code.compile_string(text)
        :code.purge(module)
        :code.delete(module)
      end
    end

    test "the key store's own tables count for an app that uses it", %{tmp_dir: dir} do
      put(dir, "priv/repo/migrations/20300101000000_kernel.exs", schema(needed()))
      before = Application.get_env(:samen_core, :kms_adapter)
      on_exit(fn -> if before, do: Application.put_env(:samen_core, :kms_adapter, before), else: Application.delete_env(:samen_core, :kms_adapter) end)
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
      assert Upgrade.missing(dir) == []

      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.DatabaseBacked)
      put(dir, "priv/repo/migrations/20300101000001_keys.exs", "Samen.Kms.StoreSchema.up(__MODULE__, version: 1)")
      assert [%{path: "priv/repo/migrations/20300101000002_samen_kms_store_v2.exs", have: 1, text: text}] = Upgrade.missing(dir)
      assert text =~ "def up, do: Samen.Kms.StoreSchema.up(__MODULE__, version: 2)\n"
      assert text =~ "def down, do: Samen.Kms.StoreSchema.down(__MODULE__, version: 1)\n"
      # a call without a version goes to the newest one
      put(dir, "priv/repo/migrations/20300101000001_keys.exs", "Samen.Kms.StoreSchema.up(__MODULE__)")
      assert Upgrade.missing(dir) == []
    end

    test "changes that are not committed stop --apply", %{tmp_dir: dir} do
      put(dir, "lib/new.ex", "")
      assert_raise Mix.Error, ~r/not committed/, fn -> run(dir, ["--from", "v0.9.0", "--apply"]) end
      refute File.exists?(Path.join(dir, "priv/repo/migrations"))
    end

    test "a prefix of the framework's own tables stops --apply, names both owners, and one of a suite is a note", %{tmp_dir: dir} do
      {kernel, kernel_owner} = Reserved.kernel() |> Enum.min()
      {suite, suite_owner} = Reserved.load() |> Enum.min()
      put(dir, "priv/abbrev_registry.json", Jason.encode!(%{"app" => "shop", "abbrevs" => %{suite => "Shop.Mine", "zzq" => "Shop.Other"}}))
      assert AbbrevRegistry.path_for(dir) =~ dir
      assert [{:note, note}] = Upgrade.names(dir)
      assert note =~ suite and note =~ "Shop.Mine" and note =~ suite_owner

      put(dir, "priv/abbrev_registry.json", Jason.encode!(%{"app" => "shop", "abbrevs" => %{kernel => "Shop.Mine"}}))
      commit(dir)
      assert run(dir, ["--from", "v0.9.0"]) =~ kernel_owner
      error = assert_raise Mix.Error, fn -> run(dir, ["--from", "v0.9.0", "--apply"]) end
      assert error.message =~ "Shop.Mine" and error.message =~ kernel_owner
      refute File.exists?(Path.join(dir, "priv/repo/migrations"))
    end

    test "an app of v0.1.0 is sent to 0.9.0 first", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/no way from 0.1.0: take v0.9.0 first/, fn -> run(dir, ["--from", "v0.1.0"]) end
    end

    test "for another directory it reads the files only", %{tmp_dir: dir} do
      text = steps_to_nine(dir)
      assert text =~ "lib/shop/campaigns.ex:2"
      assert text =~ "run the command in the app for the missing ones"
      assert text =~ "no abbrev registry of its own: step D85"
      assert_raise Mix.Error, ~r/works in the app itself/, fn -> Mix.Tasks.Samen.Upgrade.run(["--from", "v0.9.0", "--app", dir, "--apply"]) end
    end
  end
end
