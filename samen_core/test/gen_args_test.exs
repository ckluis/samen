defmodule Samen.GenArgsTest do
  @moduledoc """
  DX-7 / AX-8 — the generators and the abbrev allocator refuse unknown or malformed flags BEFORE any side effect.
  A guessed `--dry-run` or a typo (`--modlues`) used to be silently dropped, so the task did a REAL run and
  permanently reserved abbrevs. Each case runs against an app with a registry of its own in a scratch directory
  and proves that the registry is byte-identical and nothing was written.

  `async: false`: the config key that names the registry is of the whole VM.
  """
  use ExUnit.Case, async: false

  alias Samen.Gen.Args

  setup do
    prior = Application.fetch_env(:samen_core, :abbrev_registry)
    dir = Path.join(System.tmp_dir!(), "gen_args_#{System.unique_integer([:positive])}")
    app = Path.join(dir, "zapp")
    registry = Path.join(app, "priv/abbrev_registry.json")
    :ok = Samen.Abbrev.Allocator.write_own!(registry, "zapp", %{"zap" => "Zapp.Thing"})
    File.write!(Path.join(app, "mix.exs"), "defmodule Zapp.MixProject do\n  def project, do: [app: :zapp]\nend\n")
    Application.put_env(:samen_core, :abbrev_registry, registry)
    shared = sha(Samen.AbbrevRegistry.shared_path())

    on_exit(fn ->
      with {:ok, was} <- prior, do: Application.put_env(:samen_core, :abbrev_registry, was), else: (_ -> Application.delete_env(:samen_core, :abbrev_registry))
      File.rm_rf(dir)
      assert sha(Samen.AbbrevRegistry.shared_path()) == shared
    end)

    {:ok, dir: dir, app: app, registry: registry, sha: sha(registry)}
  end

  defp sha(path), do: :crypto.hash(:sha256, File.read!(path))

  defp refused!(mod, argv, fragments) do
    err = assert_raise Mix.Error, fn -> mod.run(argv) end
    for f <- fragments, do: assert(err.message =~ f, "#{inspect(f)} not in: #{err.message}")
    err
  end

  test "parse!/3 returns the options for valid argv" do
    assert [module: "X", compile: false] =
             Args.parse!("t", ["--module", "X", "--no-compile"], module: :string, compile: :boolean)
  end

  test "parse!/3 names the unknown flag and lists the valid ones" do
    err = assert_raise Mix.Error, fn -> Args.parse!("t", ["--modlues", "files"], modules: :string, compile: :boolean) end
    assert err.message =~ "unknown flag --modlues"
    assert err.message =~ "--modules"
    assert err.message =~ "--compile/--no-compile"
  end

  test "parse!/3 refuses a flag missing its value, a bad integer, and positional arguments" do
    sw = [port: :integer, module: :string]
    assert_raise Mix.Error, ~r/--module needs a value/, fn -> Args.parse!("t", ["--module"], sw) end
    assert_raise Mix.Error, ~r/--port has an invalid value "abc"/, fn -> Args.parse!("t", ["--port", "abc"], sw) end
    assert_raise Mix.Error, ~r/unexpected positional argument "oops"/, fn -> Args.parse!("t", ["oops"], sw) end
  end

  test "gen.app: a typo'd flag is refused; nothing is generated and the registry is untouched", ctx do
    target = Path.join(ctx.dir, "out")

    refused!(
      Mix.Tasks.Samen.Gen.App,
      ~w(--module Harbor --prefix hb --abbrev hrb --modlues files --target #{target} --no-compile),
      ["unknown flag --modlues", "--modules", "Nothing was written"]
    )

    refute File.exists?(target)
    assert sha(ctx.registry) == ctx.sha
  end

  test "gen.app: a guessed --dry-run is refused rather than doing a real run", ctx do
    target = Path.join(ctx.dir, "out")

    refused!(
      Mix.Tasks.Samen.Gen.App,
      ~w(--module Harbor --prefix hb --abbrev hrb --dry-run --target #{target}),
      ["unknown flag --dry-run"]
    )

    refute File.exists?(target)
    assert sha(ctx.registry) == ctx.sha
  end

  test "gen.resource / gen.scope / gen.agent refuse unknown flags before writing", ctx do
    app = Path.join(ctx.dir, "app")
    File.mkdir_p!(app)

    refused!(
      Mix.Tasks.Samen.Gen.Resource,
      ~w(--scope Crm --resource Deal --abbrev dzz --app-dir #{app} --fields name:string),
      ["unknown flag --fields"]
    )

    refused!(Mix.Tasks.Samen.Gen.Scope, ~w(--scope Crm --app-dir #{app} --dry-run), ["unknown flag --dry-run"])
    refused!(Mix.Tasks.Samen.Gen.Agent, ~w(--scope Crm --name T --app-dir #{app} --tool x), ["unknown flag --tool"])

    assert File.ls!(app) == []
    assert sha(ctx.registry) == ctx.sha
  end

  test "abbrev.reserve: a guessed --dry-run does NOT reserve; the registry is byte-identical", ctx do
    refused!(
      Mix.Tasks.Samen.Abbrev.Reserve,
      ~w(--host zhost --abbrev zqz --owner Zhost.Thing --dry-run --registry #{ctx.registry}),
      ["unknown flag --dry-run", "--allow-cross-host-reuse"]
    )

    assert sha(ctx.registry) == ctx.sha
    refute File.read!(ctx.registry) =~ "zqz"
  end

  # ADR-043 §8a (A3) ordering: the missing-description refusal comes BEFORE the permanent abbrev reservation (a refused
  # run must not burn an abbrev). Run WITHOUT `--no-reserve-abbrevs`, against the app's own registry above.
  describe "gen.resource: the description refusal precedes the abbrev reservation" do
    test "POSITIVE CONTROL: a reservation through the default path DOES change the app's registry", ctx do
      spec = Samen.Gen.Post.build_resource_spec(app_dir: ctx.app, scope: "Crm", resource: "Widget", abbrev: "zqw")
      Samen.Gen.Post.reserve_abbrevs!(spec)
      refute sha(ctx.registry) == ctx.sha
      assert File.read!(ctx.registry) =~ "zqw"
    end

    test "a missing --description is refused with the registry byte-identical (no --no-reserve-abbrevs)", ctx do
      refused!(Mix.Tasks.Samen.Gen.Resource, ~w(--scope Crm --resource Widget --abbrev zqw --app-dir #{ctx.app}), ["--description"])

      assert sha(ctx.registry) == ctx.sha
      refute File.read!(ctx.registry) =~ "zqw"
      assert Enum.sort(File.ls!(ctx.app)) == ["mix.exs", "priv"]
    end

    test "an empty or rule-breaking --description is refused with the registry byte-identical too", ctx do
      for description <- ["", "Widget"] do
        refused!(
          Mix.Tasks.Samen.Gen.Resource,
          ~w(--scope Crm --resource Widget --abbrev zqw --app-dir #{ctx.app}) ++ ["--description", description],
          ["--description"]
        )

        assert sha(ctx.registry) == ctx.sha
        assert Enum.sort(File.ls!(ctx.app)) == ["mix.exs", "priv"]
      end
    end

    test "a non-printable --description (NUL) is refused by the named rule, before reservation or any write", ctx do
      err =
        refused!(
          Mix.Tasks.Samen.Gen.Resource,
          ~w(--scope Crm --resource Widget --abbrev zqw --app-dir #{ctx.app}) ++ ["--description", "A team keeps\0 this label"],
          ["non-printable"]
        )

      refute err.message =~ "ArgumentError"
      assert sha(ctx.registry) == ctx.sha
      assert Enum.sort(File.ls!(ctx.app)) == ["mix.exs", "priv"]
    end

    test "invalid UTF-8 in --description is a named refusal, not a bare ArgumentError stack trace", ctx do
      refused!(
        Mix.Tasks.Samen.Gen.Resource,
        ~w(--scope Crm --resource Widget --abbrev zqw --app-dir #{ctx.app}) ++ ["--description", "A team keeps \xff this label"],
        ["non-printable character or invalid UTF-8"]
      )

      assert sha(ctx.registry) == ctx.sha
    end
  end
end
