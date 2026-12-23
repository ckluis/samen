# The app the container drill of the key store builds (scripts/kms_container_drill.sh): a freshly generated `--deploy` app
# and the abbrev registry it was reserved in, laid out as the Docker build context the generated Dockerfile asks for.
#
#   <context>/samen_core  <context>/samen_web  <context>/samen_postmark   the tracked and new files of this checkout
#   <context>/<app>                                                       the generated app
#
# The only authored edit of the generated app is Operator TODO 3 of its runbook (`:aud_event_app_role`, the database role,
# before the release is built). The identity is the same on every run (a fixed seed), so the image's dependency stage can be reused.
# It writes `<context>/drill.json` with the app's names. It compiles nothing in the app: the image build does.
#
# Run by scripts/kms_container_drill.sh through scripts/gen_probe_guard.sh, which hands it a private registry copy.

Mix.Task.run("compile")

alias Samen.Gen.App, as: Gen

context = System.fetch_env!("SAMEN_KMS_DRILL_CONTEXT")
repo_root = Gen.default_target()

# The committed registry is never reserved into: without the guard's private copy this stops.
unless System.get_env("SAMEN_ABBREV_REGISTRY") do
  IO.puts(
    "FAIL: run this through scripts/kms_container_drill.sh (no private abbrev registry is set)."
  )

  System.halt(1)
end

File.mkdir_p!(context)

for dir <- ~w(samen_core samen_web samen_postmark) do
  {files, 0} =
    System.cmd("git", [
      "-C",
      repo_root,
      "ls-files",
      "-z",
      "--cached",
      "--others",
      "--exclude-standard",
      "--",
      dir
    ])

  # tests are no part of an image build, and a change of one must not change the context
  for file <- String.split(files, <<0>>, trim: true),
      not String.starts_with?(file, dir <> "/test/"),
      src = Path.join(repo_root, file),
      File.regular?(src) do
    dest = Path.join(context, file)
    File.mkdir_p!(Path.dirname(dest))
    File.cp!(src, dest)
  end
end

identity =
  Samen.Gen.ProbeAbbrev.app_identity(
    Samen.Gen.ProbeAbbrev.probe_base("Kmsdrill"),
    [web: true, deploy: true, target: "."],
    Samen.AbbrevRegistry.load(),
    0
  )

spec =
  Gen.build_spec(
    module: identity.module,
    prefix: identity.prefix,
    abbrev: identity.abbrev,
    target: context,
    web: true,
    deploy: true,
    port: 4080
  )

Gen.validate!(spec)
Gen.reserve_abbrevs!(spec)
Gen.write_app!(spec)

# The app was written outside the checkout, next to its copy: its paths to the framework are those of an app generated
# beside samen_core, which is what the Dockerfile's build context asks for.
framework = spec |> Gen.samen_core_rel_path() |> Path.dirname()

for path <- Path.wildcard(Path.join(spec.app_dir, "**"), match_dot: true), File.regular?(path) do
  text = File.read!(path)
  File.write!(path, String.replace(text, framework <> "/samen_", "../samen_"))
end

# the app compiles against the registry it is reserved in
File.cp!(Samen.AbbrevRegistry.path(), Path.join(context, "samen_core/priv/abbrev_registry.json"))

File.write!(
  Path.join(spec.app_dir, "config/prod.exs"),
  "\nconfig :#{spec.otp_app}, :aud_event_app_role, \"postgres\"\n",
  [:append]
)

File.write!(
  Path.join(context, "drill.json"),
  Jason.encode!(%{app: to_string(spec.otp_app), module: spec.module, port: 4080})
)

IO.puts("KMS DRILL: generated #{spec.module} with --deploy; build context ready")
