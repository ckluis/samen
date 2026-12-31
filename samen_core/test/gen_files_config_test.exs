defmodule Samen.GenFilesConfigTest do
  @moduledoc """
  What `mix samen.gen.app --modules files` writes so that its Files page can take a file: `Samen.Files` in `config/config.exs`, and in
  production the directory of `SAMEN_FILES_DIR`. Proven by EVALUATING the rendered config the way a build and a release do, and asking
  `Samen.Files.ready/1` with what came out. An app without the page gets none of it.
  """
  use ExUnit.Case, async: false

  alias Samen.Files
  alias Samen.Files.Storage.Local
  alias Samen.Gen.App, as: Gen

  @env %{
    "SECRET_KEY_BASE" => String.duplicate("k", 64),
    "DATABASE_URL" => "postgres://u:p@db.example/acme?sslmode=require",
    "PHX_HOST" => "acme.example",
    "MAIL_PROVIDER" => "none"
  }
  @cleared ~w(SAMEN_FILES_DIR POSTMARK_SERVER_TOKEN MAIL_FROM DATABASE_DIRECT_URL DATABASE_SSL_VERIFY DATABASE_SSL_CACERTFILE)

  setup do
    prev = Map.new(Map.keys(@env) ++ @cleared, &{&1, System.get_env(&1)})
    Enum.each(@cleared, &System.delete_env/1)
    System.put_env(@env)

    dir = Path.join(System.tmp_dir!(), "gen_files_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      File.rm_rf!(dir)
      Enum.each(prev, fn {k, v} -> if v, do: System.put_env(k, v), else: System.delete_env(k) end)
    end)

    %{dir: dir}
  end

  defp rendered(opts) do
    spec = Gen.build_spec(Keyword.merge([module: "Acme", prefix: "ac", abbrev: "acm", target: Gen.default_target()], opts))
    b = Gen.bindings(spec)
    for {path, template} <- Samen.Gen.Templates.files(spec.web?, spec.api?, spec.deploy?, spec.key_store), into: %{}, do: {Gen.render(path, b), Gen.render(template, b)}
  end

  # The app's own `Samen.Files` settings in `env`, as config.exs and then runtime.exs leave them.
  defp files_settings(files, env, dir) do
    config = Path.join(dir, "config.exs")
    # the per-environment files hold no `Samen.Files` setting, so the import is left out
    File.write!(config, String.replace(files["config/config.exs"], ~r/^import_config.*$/m, ""))
    runtime = Path.join(dir, "runtime.exs")
    File.write!(runtime, files["config/runtime.exs"])

    config
    |> Config.Reader.read!(env: env)
    |> Config.Reader.merge(Config.Reader.read!(runtime, env: env))
    |> get_in([:samen_core, Samen.Files])
  end

  defp in_production(settings), do: Keyword.update(settings, :storage_config, %{env_reader: fn -> :prod end}, &Map.put(&1, :env_reader, fn -> :prod end))

  for shape <- [[deploy: false], [deploy: true], [deploy: true, key_store: "database"]] do
    test "GENFILESDIR an app with the Files page takes files in development, and in production once SAMEN_FILES_DIR names a directory: #{inspect(shape)}", %{dir: dir} do
      files = rendered([modules: "files"] ++ unquote(shape))

      dev = files_settings(files, :dev, dir)
      assert dev[:file_module] == Samen.Scopes.Primitives.File
      assert dev[:repo] == Acme.Repo
      assert Files.ready(dev) == :ok

      # production without the directory: the app starts, and refuses the file instead of keeping it in a temp folder
      assert files |> files_settings(:prod, dir) |> in_production() |> Files.ready() == {:error, :not_configured}

      root = Path.join(dir, "files")
      System.put_env("SAMEN_FILES_DIR", root)
      prod = files |> files_settings(:prod, dir) |> in_production()
      assert prod[:storage_config].root == root
      assert prod[:file_module] == Samen.Scopes.Primitives.File
      assert Files.ready(prod) == {:error, :not_configured}, "the volume is not mounted"

      File.mkdir_p!(root)
      assert Files.ready(prod) == :ok
      assert {:ok, _} = Local.put("a.txt", "x", prod[:storage_config])
      assert File.read!(Path.join(root, "a.txt")) == "x"
    end
  end

  test "a relative SAMEN_FILES_DIR refuses the start, naming the variable; blanks count as unset", %{dir: dir} do
    files = rendered(modules: "files")
    System.put_env("SAMEN_FILES_DIR", "uploads")
    assert_raise RuntimeError, ~r/SAMEN_FILES_DIR must be an absolute path/, fn -> files_settings(files, :prod, dir) end

    System.put_env("SAMEN_FILES_DIR", "  ")
    refute files_settings(files, :prod, dir)[:storage_config]
  end

  test "the runbook, fly.toml and the README of such an app say where files are kept; an app without the page says nothing of it" do
    for store <- ["file", "database"] do
      with_files = rendered(modules: "files", deploy: true, key_store: store)
      without = rendered(deploy: true, key_store: store)

      for path <- ["config/config.exs", "config/runtime.exs", "fly.toml", "docs/runbooks/deploy.md", "README.md"] do
        assert with_files[path] =~ ~r/SAMEN_FILES_DIR/, "#{store}: #{path}"
        refute without[path] =~ ~r/SAMEN_FILES_DIR|Samen\.Files,/, "#{store}: #{path}"
        refute with_files[path] =~ "@@", "#{store}: #{path}"
      end
    end
  end
end
