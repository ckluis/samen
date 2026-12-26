defmodule Samen.AbbrevOwnFileTest do
  @moduledoc """
  The abbrev registry of one app (ADR-062): `config :samen_core, :abbrev_registry` names it, the allocator writes it, the build reads
  it, and `mix samen.abbrev.extract` makes it. Every write goes to a scratch directory; the shared file is only read, and the last
  test of each command compares its bytes.

  `async: false`: the config key is of the whole VM.
  """
  use ExUnit.Case, async: false

  alias Samen.Abbrev.{Allocator, Extract}
  alias Samen.AbbrevRegistry, as: Registry
  alias SamenCore.Support.EmbeddingsDomain

  @root Path.expand("../..", __DIR__)
  @shared Path.join(@root, "samen_core/priv/abbrev_registry.json")

  setup do
    dir = Path.join(System.tmp_dir!(), "own_registry_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    before = File.read!(@shared)

    on_exit(fn ->
      File.rm_rf!(dir)
      assert File.read!(@shared) == before
    end)

    %{dir: dir}
  end

  defp configure(key, value) do
    prior = Application.fetch_env(:samen_core, key)
    if value == nil, do: Application.delete_env(:samen_core, key), else: Application.put_env(:samen_core, key, value)
    on_exit(fn -> with({:ok, was} <- prior, do: Application.put_env(:samen_core, key, was), else: (_ -> Application.delete_env(:samen_core, key))) end)
  end

  # the registry of `app` with `rows`; this build reads it from here on
  defp own!(dir, app, rows) do
    path = Path.join(dir, "#{app}/priv/abbrev_registry.json")
    :ok = Allocator.write_own!(path, app, rows)
    configure(:abbrev_registry, path)
    path
  end

  defp app!(dir, app, module) do
    app_dir = Path.join(dir, app)
    File.mkdir_p!(app_dir)
    File.write!(Path.join(app_dir, "mix.exs"), "def project, do: [app: :#{app}]\ndef application, do: [mod: {#{module}.Application, []}]\n")
    app_dir
  end

  # the compile error of a resource named `module` on `abbrev`, or the files it is compiled again for
  defp compile(module, abbrev) do
    Code.compile_string("""
    defmodule #{inspect(module)} do
      use Samen.Resource, otp_app: :samen_core, domain: nil, data_layer: AshPostgres.DataLayer, abbrev: "#{abbrev}"

      postgres do
        table("#{abbrev}_scratch")
        repo(SamenCore.TestRepo)
      end

      @watched @external_resource
      def watched, do: @watched
    end
    """)

    {:compiled, module.watched()}
  rescue
    e in CompileError -> e.description
  after
    :code.purge(module)
    :code.delete(module)
  end

  describe "the app's own file" do
    test "two apps own the same abbrev, and one of a third app in the shared file", %{dir: dir} do
      assert Registry.load(@shared)["com"] == "SamenCore.Support.Crm.Contact"

      for {app, module} <- [{"acme", Acme.Sales.Order}, {"bolt", Bolt.Stock.Part}] do
        path = own!(dir, app, %{})
        assert compile(module, "com") =~ "is not in the abbrev registry (#{path})"

        assert :ok = Allocator.reserve!(app, "com", inspect(module))
        assert Registry.load() == %{"com" => inspect(module)}
        assert {:compiled, resources} = compile(module, "com")
        assert path in resources
      end
    end

    test "a resource without a row in it does not compile, and the message has the command", %{dir: dir} do
      own!(dir, "acme", %{"aso" => "Acme.Sales.Order"})
      assert {:compiled, _} = compile(Acme.Sales.Order, "aso")

      reason = compile(Acme.Sales.Line, "asl")
      assert reason =~ "Run: mix samen.abbrev.reserve --abbrev asl --owner Acme.Sales.Line "
      assert compile(Acme.Sales.Line, "aso") =~ "is registered to Acme.Sales.Order"
      # the shared file has this one, for this very module: it is not asked
      assert Registry.load(@shared)["emb"] == inspect(EmbeddingsDomain.Article)
      assert {:error, _} = Registry.authorize("emb", EmbeddingsDomain.Article)
    end

    test "without the line the shared file is read, and no resource asks for it", %{dir: _dir} do
      assert Registry.app_path() == nil
      assert Registry.path() == Registry.shared_path()
      assert Registry.authorize("emb", EmbeddingsDomain.Article) == :ok
      assert {:error, reason} = Registry.authorize("aso", Acme.Sales.Order)
      assert reason =~ "mix samen.abbrev.reserve --host samen_core --abbrev aso"
    end

    test "the framework's modules keep their names whatever the file says", %{dir: dir} do
      own!(dir, "acme", %{"aso" => "Acme.Sales.Order"})
      assert Registry.authorize("ido", Samen.Scopes.Identity.Org) == :ok
      assert Registry.authorize("sam", Samen.AI.ModelCall) == :ok
      assert {:error, _} = Registry.authorize("sam", Samen.AI.Prompt)
    end

    test "a module of the app on a prefix of the kernel is refused, also with a row", %{dir: dir} do
      own!(dir, "acme", %{"aud" => "Acme.Shop.Audition", "aso" => "Acme.Sales.Order"})
      assert Registry.authorize("aso", Acme.Sales.Order) == :ok
      assert {:error, reason} = Registry.authorize("aud", Acme.Shop.Audition)
      assert reason =~ "Samen.AuditEvent"
      assert reason =~ "Acme.Shop.Audition"
    end

    test "a path that is none, a file that is missing, and the shared file are refused", %{dir: dir} do
      configure(:abbrev_registry, "priv/abbrev_registry.json")
      assert_raise ArgumentError, ~r/is an absolute path/, fn -> Registry.path() end
      configure(:abbrev_registry, :mine)
      assert_raise ArgumentError, ~r/is a path, got :mine/, fn -> Registry.path() end

      configure(:abbrev_registry, Path.join(dir, "gone.json"))
      assert_raise RuntimeError, ~r/missing or unreadable/, fn -> Registry.load() end

      configure(:abbrev_registry, @shared)
      assert_raise RuntimeError, ~r/is not the file of one app/, fn -> Registry.load() end

      mixed = Path.join(dir, "mixed.json")
      File.write!(mixed, ~s({"app": "acme", "abbrevs": {}, "hosts": {}}))
      assert_raise RuntimeError, ~r/is not the file of one app/, fn -> Registry.load(mixed) end
    end

    test "a path that depends on the directory of the build is refused with the line to write; CONTROL: the whole path is taken", %{dir: dir} do
      path = own!(dir, "acme", %{"aso" => "Acme.Sales.Order"})
      assert Registry.path() == path

      for relative <- [Path.relative_to_cwd(path), "../priv/abbrev_registry.json", "./abbrev_registry.json", "~/abbrev_registry.json"], Path.type(relative) == :relative do
        configure(:abbrev_registry, relative)
        error = assert_raise ArgumentError, fn -> Registry.path() end
        assert error.message =~ inspect(relative) and error.message =~ ~s|config :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)|
      end
    end

    test "no environment variable moves the registry", %{dir: dir} do
      own!(dir, "stray", %{"zqx" => "Stray.Owner"})
      stray = Registry.path()
      path = own!(dir, "acme", %{"aso" => "Acme.Sales.Order"})

      for var <- ["SAMEN_ABBREV_REGISTRY", "SAMEN_ABBREV_REGISTRY_GUARD"] do
        prior = System.get_env(var)
        on_exit(fn -> if prior, do: System.put_env(var, prior), else: System.delete_env(var) end)
      end

      System.put_env("SAMEN_ABBREV_REGISTRY", stray)
      System.put_env("SAMEN_ABBREV_REGISTRY_GUARD", "gen_probe_guard")
      assert Registry.path() == path
      assert Registry.shared_path() |> String.ends_with?("/samen_core/priv/abbrev_registry.json")
      assert Registry.path_for(Path.join(dir, "stray")) == stray
      :ok = Allocator.reserve!("acme", "asq", "Acme.Sales.Quote")
      assert Registry.load(path)["asq"] == "Acme.Sales.Quote"
      assert Registry.load(stray) == %{"zqx" => "Stray.Owner"}
    end

    test "an app without one is told so, and from version 1.0 on refused; the framework's packages are not", %{dir: dir} do
      assert {:notice, text} = Registry.without_own_file(:acme, "0.9.0")
      assert text =~ "step D85"
      assert {:refuse, text} = Registry.without_own_file(:acme, "1.0.0-rc.1")
      assert text =~ "step D85"
      assert Registry.without_own_file(:samen_web, "1.0.0") == nil
      assert Registry.without_own_file(nil, "1.0.0") == nil

      own!(dir, "acme", %{})
      assert Registry.without_own_file(:acme, "1.0.0") == nil
    end
  end

  describe "the allocator, in the app's file" do
    test "it proposes by the app's rows alone, and never a name of the framework", %{dir: dir} do
      own!(dir, "acme", %{"aso" => "Acme.Sales.Other"})
      assert Registry.load(@shared)["cnt"] == "Demo.Crm.Contact"
      assert {:ok, "cnt"} = Allocator.propose("acme", "Cargo.North.Truck")
      assert {:ok, taken} = Allocator.propose("acme", "Acme.Sales.Order")
      assert taken != "aso"

      # the seed of this one is `ido`, a suite's
      assert {:ok, other} = Allocator.propose("acme", "Ink.Dye.Order")
      assert other != "ido"
    end

    test "a name of the framework is refused, and nothing is written", %{dir: dir} do
      path = own!(dir, "acme", %{})
      before = File.read!(path)

      for {abbrev, reason} <- [{"aud", "Samen.AuditEvent"}, {"ido", "Samen.Scopes.Identity.Org"}, {"qzz", "starts with q"}] do
        assert_raise ArgumentError, ~r/#{reason}/, fn -> Allocator.reserve!("acme", abbrev, "Acme.Sales.Order") end
      end

      assert_raise ArgumentError, ~r/the file of acme, not of bolt/, fn -> Allocator.reserve!("bolt", "bso", "Bolt.Sales.Order") end
      assert File.read!(path) == before

      assert :ok = Allocator.reserve!("acme", "aso", "Acme.Sales.Order")
      assert_raise ArgumentError, ~r/already owned by Acme.Sales.Order in acme/, fn -> Allocator.reserve!("acme", "aso", "Acme.Sales.Line") end
    end

    test "another name for a framework's resource is not one of those the framework keeps", %{dir: dir} do
      own!(dir, "acme", %{})
      assert {:ok, abbrev} = Allocator.propose("acme", "Samen.Scopes.Identity.Org")
      refute abbrev =~ ~r/^q/
      assert_raise ArgumentError, ~r/starts with q/, fn -> Allocator.reserve!("acme", "qio", "Samen.Scopes.Identity.Org") end
      # in the framework's own file it is the other way round
      assert {:ok, "q" <> _} = Allocator.propose("samen_core", "Samen.Scopes.Later.Thing", %{global: %{}, hosts: %{}})
    end

    test "a file below deps/ is never written, also through the link _build has to it", %{dir: dir} do
      priv = Path.join(dir, "app/deps/samen_core/samen_core/priv")
      File.mkdir_p!(priv)
      File.write!(Path.join(priv, "abbrev_registry.json"), ~s({"abbrevs": {}}))
      lib = Path.join(dir, "app/_build/dev/lib/samen_core")
      File.mkdir_p!(lib)
      File.ln_s!("../../../../deps/samen_core/samen_core/priv", Path.join(lib, "priv"))

      for path <- [Path.join(priv, "abbrev_registry.json"), Path.join(lib, "priv/abbrev_registry.json")] do
        assert_raise ArgumentError, ~r/below deps\//, fn -> Allocator.reserve!("app", "aso", "App.Sales.Order", path) end
        assert File.read!(path) == ~s({"abbrevs": {}})
      end

      # `deps` in the name of a directory above is no copy of the framework
      other = Path.join(dir, "deps/app/priv/abbrev_registry.json")
      :ok = Allocator.write_own!(other, "app", %{})
      assert :ok = Allocator.reserve!("app", "aso", "App.Sales.Order", other)
    end

    test "a command that runs elsewhere finds the app's file", %{dir: dir} do
      app_dir = app!(dir, "acme", "Acme")
      assert Registry.path_for(app_dir) == Registry.shared_path()

      path = Path.join(app_dir, "priv/abbrev_registry.json")
      :ok = Allocator.write_own!(path, "acme", %{"aso" => "Acme.Sales.Order"})
      assert Registry.path_for(app_dir) == path

      Mix.Task.rerun("samen.abbrev.reserve", ["--app-dir", app_dir, "--abbrev", "asl", "--owner", "Acme.Sales.Line"])
      assert Registry.load(path) == %{"aso" => "Acme.Sales.Order", "asl" => "Acme.Sales.Line"}

      # a table of the workflows that gets another name has it there as well
      plan = %{app: %{app_dir: app_dir, otp_app: :acme, scope_module: "Acme.Automation"}, abbrevs: [run: "aar"]}
      assert :ok = Samen.Gen.Workflows.reserve_abbrevs!(plan)
      assert Registry.load(path)["aar"] == "Samen.Scopes.Automation.Run"

      # and so does a resource of `mix samen.gen.resource`
      spec = struct(Samen.Gen.Post.ResourceSpec, app_dir: app_dir, otp_app: :acme, abbrev: "awi", resource_module: "Acme.Sales.Widget")
      assert :ok = Samen.Gen.Post.reserve_abbrevs!(spec)
      assert Registry.load(path)["awi"] == "Acme.Sales.Widget"
    end
  end

  describe "a suite beside a table the app has" do
    setup %{dir: dir} do
      path = own!(dir, "acme", %{"ido" => "Acme.Shop.Idol", "aso" => "Acme.Sales.Order"})
      %{path: path}
    end

    test "a listed suite does not take the app's abbrev; it gets another name in the config", %{path: path} do
      # the app does not list the suite: its table is never made
      configure(:host_domains, [Acme.Shop])
      assert Registry.authorize("ido", Samen.Scopes.Identity.Org) == :ok

      configure(:host_domains, [Acme.Shop, Samen.Scopes.Identity])
      assert {:error, reason} = Registry.authorize("ido", Samen.Scopes.Identity.Org)
      assert reason =~ "Acme.Shop.Idol of this app has it"
      assert reason =~ ~s|config :samen_core, Samen.Scopes.Identity, prefixes: [org: "<the abbrev>"]|
      assert Registry.authorize("usr", Samen.Scopes.Identity.User) == :ok
      assert Registry.authorize("ido", Acme.Shop.Idol) == :ok

      configure(Samen.Scopes.Identity, prefixes: [org: "aio"])
      assert {:error, _} = Registry.authorize("aio", Samen.Scopes.Identity.Org)
      :ok = Allocator.reserve!("acme", "aio", "Samen.Scopes.Identity.Org", path)
      assert Registry.authorize("aio", Samen.Scopes.Identity.Org) == :ok
    end

    test "a suite that was listed after the framework was compiled is refused by the check at the start" do
      suite = SamenCore.Support.SuiteFixture
      problems = fn -> Samen.Suite.Names.states(SamenCore.TestRepo, "core") |> Enum.flat_map(& &1.problems) |> Enum.filter(&(&1 =~ "of this app has it")) end
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(SamenCore.TestRepo)

      configure(:host_domains, [Samen.Scopes.Identity])
      assert [reason] = problems.()
      assert reason =~ ~s("ido" is reserved for Samen.Scopes.Identity.Org)

      configure(:host_domains, [suite])
      assert problems.() == []
    end

    test "an adopted suite uses the row of the app's own file", %{path: path} do
      configure(:host_domains, [Samen.Scopes.Identity])
      configure(Samen.Scopes.Identity, adopted_from: Acme.Operator, prefixes: [org: "aco"])
      assert {:error, reason} = Registry.authorize("aco", Samen.Scopes.Identity.Org)
      assert reason =~ "is registered to nobody"

      :ok = Allocator.reserve!("acme", "aco", "Acme.Operator.Org", path)
      assert Registry.authorize("aco", Samen.Scopes.Identity.Org) == :ok
    end
  end

  describe "mix samen.abbrev.extract" do
    setup %{dir: dir} do
      from = Path.join(dir, "old.json")

      File.write!(from, Jason.encode!(%{
        "abbrevs" => %{"aso" => "Acme.Sales.Order", "bso" => "Bolt.Sales.Order", "axo" => "AcmeTwo.Sales.Order", "ast" => "Samen.AI.Assistant"},
        "hosts" => %{"acme" => %{"asl" => "Acme.Sales.Line", "ido" => "Acme.Operator.Org", "aso" => "Acme.Sales.Order"}, "bolt" => %{"bsl" => "Bolt.Sales.Line"}}
      }))

      app_dir = app!(dir, "acme", "Acme")
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(shell) end)
      %{from: from, app_dir: app_dir, to: Path.join(app_dir, "priv/abbrev_registry.json")}
    end

    defp extract(from, app_dir, owners), do: Mix.Task.rerun("samen.abbrev.extract", ["--from", from, "--app-dir", app_dir] ++ Enum.flat_map(owners, &["--owner", &1]))

    test "it writes every row of the owner and no other, and reads only", %{from: from, app_dir: app_dir, to: to} do
      before = File.read!(from)
      extract(from, app_dir, ["Acme"])
      rows = %{"aso" => "Acme.Sales.Order", "asl" => "Acme.Sales.Line", "ido" => "Acme.Operator.Org"}
      assert %{"app" => "acme", "abbrevs" => ^rows} = Jason.decode!(File.read!(to))
      assert Registry.load_namespaced(to) == %{app: "acme", global: rows, hosts: %{}}

      assert_received {:mix_shell, :info, ["samen.abbrev.extract: 3 rows of Acme from " <> _]}
      assert_received {:mix_shell, :info, ["Write in config/config.exs: config :samen_core, :abbrev_registry, " <> _]}

      # again: the same bytes; with a second owner: its rows as well, and a row that was reserved since stays
      written = File.read!(to)
      extract(from, app_dir, ["Acme"])
      assert File.read!(to) == written
      :ok = Allocator.reserve!("acme", "asx", "Acme.Sales.Extra", to)
      extract(from, app_dir, ["Acme", "Samen.AI.Assistant"])
      assert Registry.load(to) == Map.merge(rows, %{"asx" => "Acme.Sales.Extra", "ast" => "Samen.AI.Assistant"})
      assert File.read!(from) == before
    end

    test "an owner without a row, an abbrev of two owners and a file of another app are refused", %{from: from, app_dir: app_dir, to: to} do
      assert_raise Mix.Error, ~r/has no row of Nobody.*Nothing was written/s, fn -> extract(from, app_dir, ["Acme", "Nobody"]) end
      refute File.exists?(to)

      registry = Jason.decode!(File.read!(from))
      File.write!(from, Jason.encode!(put_in(registry, ["hosts", "acme", "aso"], "Acme.Shop.Other")))
      assert_raise Mix.Error, ~r/gives "aso" to Acme.Sales.Order and to Acme.Shop.Other/, fn -> extract(from, app_dir, ["Acme"]) end
      refute File.exists?(to)
      File.write!(from, Jason.encode!(registry))

      :ok = Allocator.write_own!(to, "acme", %{"aso" => "Acme.Shop.Other"})
      before = File.read!(to)
      assert_raise Mix.Error, ~r/gives "aso" to Acme.Shop.Other, and the registry to Acme.Sales.Order/, fn -> extract(from, app_dir, ["Acme"]) end
      assert File.read!(to) == before

      :ok = Allocator.write_own!(to, "bolt", %{})
      assert_raise Mix.Error, ~r/is the registry of bolt, not of acme/, fn -> extract(from, app_dir, ["Acme"]) end
      File.write!(to, File.read!(from))
      assert_raise Mix.Error, ~r/that several apps share/, fn -> extract(from, app_dir, ["Acme"]) end
    end

    test "a prefix of the kernel is refused with both owners, before anything is written", %{from: from, app_dir: app_dir, to: to} do
      registry = Jason.decode!(File.read!(from))
      File.write!(from, Jason.encode!(put_in(registry, ["hosts", "acme", "aud"], "Acme.Shop.Audition")))
      error = assert_raise Mix.Error, fn -> extract(from, app_dir, ["Acme"]) end
      assert error.message =~ "Samen.AuditEvent"
      assert error.message =~ "Acme.Shop.Audition"
      refute File.exists?(to)
    end

    test "the row of a table that gets another abbrev is left out, and no other can be", %{from: from, app_dir: app_dir, to: to} do
      registry = Jason.decode!(File.read!(from))
      File.write!(from, Jason.encode!(put_in(registry, ["hosts", "acme", "aud"], "Acme.Shop.Audition")))
      leave_out = fn abbrev -> Mix.Task.rerun("samen.abbrev.extract", ["--from", from, "--app-dir", app_dir, "--owner", "Acme", "--leave-out", abbrev]) end

      # a row whose table may keep its abbrev, and one that is not there
      for abbrev <- ["zzz", hd(Map.keys(Extract.rows!(from, ["Acme"], ["aud"])))] do
        assert_raise Mix.Error, ~r/--leave-out #{abbrev}: that is no row of the app with a prefix/, fn -> leave_out.(abbrev) end
        refute File.exists?(to)
      end

      leave_out.("aud")
      rows = Registry.load(to)
      assert map_size(rows) > 0 and not is_map_key(rows, "aud")
      assert rows == Map.delete(Extract.rows!(from, ["Acme"]), "aud")
    end

    test "a compiled resource without a row is refused", %{from: from, to: to} do
      compiled = Extract.compiled(Mix.Project.compile_path())
      assert compiled[EmbeddingsDomain.Article] == "emb"
      refute Enum.any?(compiled, fn {module, _} -> inspect(module) =~ ~r/^Samen\.Scopes\./ end)

      rows = Extract.rows!(from, ["Acme"])
      assert_raise ArgumentError, ~r/Acme.Sales.Third uses "ast", and no row says so/, fn -> Extract.write!(to, "acme", rows, %{Acme.Sales.Third => "ast"}) end
      refute File.exists?(to)
      assert Extract.write!(to, "acme", rows, %{Acme.Sales.Order => "aso"}) == rows
    end
  end

  describe "the apps of this repository" do
    for {app, module} <- [{"demo", "Demo"}, {"driftwood", "Driftwood"}, {"pawchart", "PawChart"}] do
      test "#{app} has a file of its own, and each row equals the shared one" do
        path = Path.join(@root, "#{unquote(app)}/priv/abbrev_registry.json")
        assert %{app: unquote(app), global: rows} = Registry.load_namespaced(path)
        shared = Registry.load(@shared)

        for {abbrev, owner} <- rows, Map.has_key?(shared, abbrev), do: assert(shared[abbrev] == owner, abbrev)
        # demo's tests compile three resources in the name of samen_core's test support
        {support, own} = Map.split_with(rows, fn {_, owner} -> String.starts_with?(owner, "SamenCore.") end)
        assert Map.keys(support) == if(unquote(app) == "demo", do: ["piu", "piv", "vdu"], else: [])
        assert Map.take(own, Map.keys(shared)) == Extract.rows!(@shared, [unquote(module)])

        assert File.read!(Path.join(@root, "#{unquote(app)}/config/config.exs")) =~
                 ~s|\nconfig :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)\n|
      end
    end
  end
end
