# An app outside this tree that takes Samen by its git tag (ADR-062 section 5, upgrade steps D86 and D87).
#
#   1. RELEASE: the packages of this tree, with the version 1.0.0-rc.1, committed and tagged in a git repository of the probe's own. No
#      tag is made in the repository this runs in.
#   2. GENERATE an app with `tag:` and `repo:` in a directory outside this tree: deps from git, `compile --warnings-as-errors`, the dumps.
#      Samen compiles as a dependency, with the config of the app, from version 1.0 on, where an app needs an abbrev registry of its own.
#   3. `mix.lock` has the commit of the tag for each package, and `deps/` is all of Samen the app has.
#   4. RED: the same app without the row of its resource does not compile. The app's own registry is the one that is read.
#   5. IMAGE: the COPY and RUN lines of the generated Dockerfile, up to the runtime image, on an empty directory with the app as the only
#      source. The release then starts far enough to answer with its version. Docker itself is not run here.
#
# Run:  cd samen_core && mix run priv/gen_app_tag_probe.exs

alias Samen.Gen.App, as: Gen

version = "1.0.0-rc.1"
tag = "v" <> version
packages = ~w(samen_core samen_web samen_postmark samen_stripe)
tree = Gen.default_target()

identity =
  Samen.Gen.ProbeAbbrev.app_identity(
    Samen.Gen.ProbeAbbrev.probe_base("Gentag"),
    [web: true, api: true, target: "."],
    %{},
    System.unique_integer([:positive])
  )

{out, 0} = System.cmd("mktemp", ["-d", Path.join(System.tmp_dir!(), "samen_gen_tag.XXXXXX")])
{out, 0} = System.cmd("pwd", ["-P"], cd: String.trim(out))
work = String.trim(out)

halt = fn code, msg ->
  IO.puts(msg)
  File.rm_rf!(work)
  System.halt(code)
end

System.trap_signal(:sigterm, :tag_probe_sigterm, fn -> halt.(143, "\nFATAL: SIGTERM received, the scratch directory is removed.") end)

sh = fn cmd, args, opts ->
  case System.cmd(cmd, args, [stderr_to_stdout: true] ++ opts) do
    {out, 0} -> out
    {out, code} -> halt.(1, "FAIL: #{cmd} #{Enum.join(args, " ")} (exit #{code})\n#{out}")
  end
end

if String.starts_with?(work, tree <> "/"), do: halt.(1, "FAIL: #{work} is inside this tree")

# ---- 1. the release
release = Path.join(work, "samen")
files = sh.("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--" | packages], cd: tree) |> String.split("\0", trim: true)

for rel <- files, File.regular?(Path.join(tree, rel)) do
  File.mkdir_p!(Path.dirname(Path.join(release, rel)))
  File.cp!(Path.join(tree, rel), Path.join(release, rel))
end

for package <- packages do
  mix_exs = Path.join([release, package, "mix.exs"])
  text = File.read!(mix_exs)
  new = Regex.replace(~r/(@version |\bversion: )"[^"]+"/, text, "\\1\"#{version}\"", global: false)
  if new == text, do: halt.(1, "FAIL: no version found in #{package}/mix.exs")
  File.write!(mix_exs, new)
end

git = fn args -> sh.("git", ~w(-c user.name=probe -c user.email=probe@example.test -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null) ++ args, cd: release) end
git.(["init", "-q"])
git.(["add", "-A", "-f"])
git.(["commit", "-q", "-m", "A release of the probe"])
git.(["tag", "-a", tag, "-m", tag])
commit = git.(["rev-parse", "HEAD"]) |> String.trim()
IO.puts("TAG: #{length(files)} files of #{Enum.join(packages, ", ")} are #{tag} in a repository of the probe's own")

# ---- 2. the app
spec =
  Gen.build_spec(
    module: identity.module,
    prefix: identity.prefix,
    abbrev: identity.abbrev,
    target: Path.join(work, "apps"),
    deploy: true,
    billing: "stripe",
    tag: tag,
    repo: "file://" <> release
  )

try do
  # `mix samen.gen.app --tag` asks this with the version of its own checkout, which is no release here
  with {:error, reason} <- Gen.check_tag(spec, version), do: halt.(1, "FAIL: " <> reason)
  :ok = Gen.reserve_abbrevs!(spec)
  :ok = Gen.write_app!(spec)
  :ok = Gen.compile_and_dump!(spec)
  app = spec.app_dir
  IO.puts("TAG: the app compiles outside this tree, with Samen from the tag")

  # ---- 3. what it depends on
  lock = File.read!(Path.join(app, "mix.lock"))

  for package <- packages do
    unless lock =~ ~r/"#{package}": \{:git, "#{Regex.escape("file://" <> release)}", "#{commit}", \[tag: "#{Regex.escape(tag)}", subdir: "#{package}"\]\}/,
      do: halt.(1, "FAIL: mix.lock does not have the commit of #{tag} for #{package}:\n" <> lock)
  end

  if File.read!(Path.join(app, "mix.exs")) =~ "path:", do: halt.(1, "FAIL: the app names a dependency by path")

  outside = for {name, info} <- Jason.decode!(sh.("mix", ["run", "--no-start", "--no-compile", "-e", ~s|IO.puts("PATHS" <> Jason.encode!(Map.new(Mix.Project.deps_paths(), fn {n, p} -> {n, p} end)))|], cd: app, env: [{"MIX_ENV", "test"}]) |> String.split("PATHS") |> List.last()), not String.starts_with?(info, app <> "/deps/"), do: name
  if outside != [], do: halt.(1, "FAIL: the app has dependencies outside its own deps/: #{inspect(outside)}")
  IO.puts("TAG: mix.lock has the commit of the tag for each package, and every dependency is below deps/")

  # ---- 4. RED: the app's own registry is the one that is read
  registry = Path.join(app, "priv/abbrev_registry.json")
  pristine = File.read!(registry)
  Samen.Abbrev.Allocator.write_own!(registry, to_string(spec.otp_app), %{})
  {out, code} = System.cmd("mix", ["compile", "--force"], cd: app, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
  File.write!(registry, pristine)

  # the app has two resources, compiled side by side: either may be the first one refused
  unless code != 0 and Enum.any?([spec.abbrev, spec.agg_abbrev], &(out =~ ~s(abbrev "#{&1}"))) and out =~ "not in the abbrev registry",
    do: halt.(1, "FAIL: the app compiles without the row of its resource (exit #{code})\n" <> out)

  IO.puts("TAG: without the row of its resource the app does not compile [red path]")

  # ---- 5. the lines of the Dockerfile, without Docker
  build = Path.join(work, "build")
  File.mkdir_p!(build)
  lines = File.read!(Path.join(app, "Dockerfile")) |> String.replace("\\\n", " ") |> String.split("\n") |> Enum.take_while(&(&1 != "FROM ${RUNNER_IMAGE}"))
  ignored = File.read!(Path.join(app, ".dockerignore")) |> String.split("\n", trim: true) |> Enum.reject(&String.starts_with?(&1, "#")) |> Enum.map(&String.trim(&1, "/"))
  env = for "ENV MIX_ENV=" <> value <- lines, do: {"MIX_ENV", String.trim(value, "\"")}
  if env != [{"MIX_ENV", "prod"}], do: halt.(1, "FAIL: the Dockerfile does not build for production")

  copy = fn src, dst ->
    # `COPY . .` leaves out what .dockerignore names; its directories stand at the top of the app
    names = if src == ".", do: File.ls!(app) -- ignored, else: Path.wildcard(Path.join(app, src), match_dot: true) |> Enum.map(&Path.relative_to(&1, app))
    if names == [] and not String.ends_with?(src, "*"), do: halt.(1, "FAIL: the Dockerfile copies #{src}, which the app does not have")

    for name <- names do
      to = Path.join([build, dst, if(src == ".", do: name, else: Path.basename(name))])
      File.mkdir_p!(Path.dirname(to))
      File.cp_r!(Path.join(app, name), to)
    end
  end

  ran =
    for line <- lines, reduce: [] do
      ran ->
        case String.split(line) do
          ["COPY" | paths] ->
            for src <- Enum.drop(paths, -1), do: copy.(src, List.last(paths))
            ran

          ["RUN", "mix", task | rest] when task not in ["local.hex", "local.rebar"] ->
            # the compiled packages of Hex may come from the cache of the probes; Samen and the app never do
            helper = System.get_env("SAMEN_GEN_DEPS_CACHE_HELPER")
            if helper && task == "deps.compile", do: IO.write(sh.("python3", [helper, "seed", build, "--env", "prod"], []))
            sh.("mix", [task | rest], cd: build, env: env)
            if helper && task == "deps.compile", do: IO.write(sh.("python3", [helper, "store", build, "--env", "prod"], []))
            ran ++ [task]

          _ ->
            ran
        end
    end

  if ran != ~w(deps.get deps.compile compile release), do: halt.(1, "FAIL: the Dockerfile runs #{inspect(ran)}")

  secrets = [
    {"DATABASE_URL", "postgres://u:p@localhost/none"},
    {"SECRET_KEY_BASE", String.duplicate("z", 64)},
    {"PHX_HOST", "example.test"},
    {"MAIL_PROVIDER", "none"},
    {"SAMEN_KMS_KEY_DIR", Path.join(work, "keys")}
  ]

  code = ~s|Application.load(:samen_core); IO.puts("RELEASE \#{Application.spec(:samen_core, :vsn)} \#{File.exists?(Application.app_dir(:samen_core, "priv/samen/reserved_abbrevs.json"))}")|
  answer = sh.(Path.join(build, "_build/prod/rel/#{spec.otp_app}/bin/#{spec.otp_app}"), ["eval", code], env: secrets)
  unless answer =~ "RELEASE #{version} true", do: halt.(1, "FAIL: the release does not answer with the version of the tag:\n" <> answer)

  IO.puts("TAG: the Dockerfile's own lines build a release from the app alone, and it runs Samen #{version}")
  IO.puts("\nPASS: an app outside this tree takes Samen by its git tag.")
rescue
  e -> halt.(1, "FAIL: " <> Exception.format(:error, e, __STACKTRACE__))
end

File.rm_rf!(work)
