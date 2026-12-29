defmodule Mix.Tasks.Samen.Upgrade do
  @shortdoc "Take an app to another release of Samen: the tag, the steps of the guide for this app, the missing migrations."

  @moduledoc """
  `mix samen.upgrade` takes an app from one release of Samen to the next (ADR-062). It shows; only `--apply` writes. It connects to no
  database and asks no git remote, and it commits nothing.

  **Before the new release is there**, in the app:

      mix samen.upgrade --to v1.0.0            # what would change
      mix samen.upgrade --to v1.0.0 --apply    # write the tag into mix.exs

  It says how the app takes Samen, which release comes first when there is one between (an app older than 0.9.0 goes to 0.9.0 before
  1.0.0), and the next command.

  **With the new release**, after `mix deps.get`, in the app:

      mix samen.upgrade --from v0.9.0          # the steps for this app
      mix samen.upgrade --from v0.9.0 --apply  # write the missing migrations

  It lists the steps of the upgrade guide (`docs/upgrade/`) that are about this app, each with the line of the app it is there for; those that are the
  app's choice; and those of which a person does a part, or all, on the running deployment. It names the app's abbrevs that the framework
  has as well, and the migrations that call the framework's tables and are missing.

  A step is listed because the app has what the step is about, also when the step is done.

  A migration counts as missing when no migration of the app goes up to the version its config needs. An app that moves one more suite into the
  framework at a version it already has needs another one, which its step describes; `mix samen.schema.status` on a database finds that.

  **An app that does not compile on the new release yet**: run it in `samen_core` of a checkout of the new release. An app of v0.1.0 does not have
  this command and takes 0.9.0 first, so it runs `--from v0.1.0` in a checkout of `v0.9.0`.

      mix samen.upgrade --from v0.9.0 --app ../../my_app

  This reads the app's files only. Which migrations are missing depends on the app's config, so that part needs the command in the app.

  Options:

    * `--to`: the release to take.
    * `--from`: the release the app was on.
    * `--app`: the app's directory, with `--from`. Defaults to the current one.
    * `--apply`: write. It refuses while the app has changes that are not committed, while a table of the app has a prefix of the
      framework's own tables, and when another release comes first.
  """

  use Mix.Task

  alias Samen.Upgrade

  @task_name "samen.upgrade"

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!(@task_name, argv, to: :string, from: :string, app: :string, apply: :boolean)

    try do
      case {opts[:to], opts[:from]} do
        {to, nil} when is_binary(to) -> if(opts[:app], do: raise(ArgumentError, "--app goes with --from"), else: take(here(), Upgrade.version!(to), opts[:apply]))
        {nil, from} when is_binary(from) -> steps(Upgrade.version!(from), here(), opts[:app], opts[:apply])
        _ -> raise ArgumentError, "give --to with the release to take, or --from with the release the app was on"
      end
    rescue
      e in [ArgumentError, RuntimeError, File.Error] -> Mix.raise("mix #{@task_name}: #{Exception.message(e)}. Nothing was written.")
    end

    :ok
  end

  @doc false
  def take(from, to, apply?) do
    app_dir = File.cwd!()
    plan = Upgrade.plan(%{app_dir: app_dir, from: from, to: to})
    say("Samen #{from} to #{to}")

    case plan do
      %{stop: %Version{} = stop} ->
        say("""
        v#{stop} comes first: it has the commands that convert what your database holds, and the release after it has not.
          1. mix samen.upgrade --to v#{stop} --apply
          2. do the steps it lists, deploy, and do those for a person on the deployment
          3. mix samen.upgrade --to v#{to}\
        """)

      %{how: :path} ->
        say("mix.exs names Samen by path. Bring that checkout to v#{to} yourself, or name the tag in mix.exs (step D86 of the guide).\nThen: #{plan.next}")

      %{how: {:tag, tag}} ->
        say("mix.exs: tag #{tag} becomes v#{to}\nThen: #{plan.next}")
    end

    if apply? do
      Upgrade.take!(plan, app_dir)
      say("Written: mix.exs")
    end
  end

  @doc false
  def steps(from, to, app, apply?) do
    app_dir = Path.expand(app || File.cwd!())
    here? = app_dir == File.cwd!()
    if apply? && not here?, do: raise(ArgumentError, "--apply works in the app itself: which migrations are missing depends on its config")

    guides = Upgrade.list(%{app_dir: app_dir, from: from, to: to, docs: docs()})
    if guides == [], do: say("From #{from} to #{to} there is no upgrade guide: CHANGELOG.md says what changed.")
    for {guide, steps} <- guides, do: guide(guide, steps)
    names(Upgrade.names(app_dir))
    if here?, do: migrations(Upgrade.missing(app_dir), app_dir, apply?), else: say("Migrations: run the command in the app for the missing ones.")
  end

  defp guide(guide, steps) do
    say("Samen #{guide.from} to #{guide.to}, by #{Path.relative_to_cwd(guide.file)}")
    part("Steps for this app", for({step, :yes, why} <- steps, do: line(step, why)))
    part("Your choice", for({step, :choice, why} <- steps, do: line(step, why)))

    part(
      "A person, on the running deployment",
      for({%{person: text} = step, verdict, _} when text != nil <- steps, verdict != :no, do: "#{step.id}#{if verdict == :choice, do: " (if you choose the step)"}  #{text}")
    )

    part("Not for this app", for({step, :no, why} <- steps, do: line(step, why)))
  end

  defp line(step, why) do
    who = %{app: "", both: "  [a person has a part]", person: "  [a person]"}[step.who]
    "#{step.id}  #{step.title}#{who}#{if why, do: "\n        #{why}"}"
  end

  defp names(nil), do: say("The app has no abbrev registry of its own: step D85.")
  defp names(found), do: part("Prefixes the framework has too", for({_kind, text} <- found, do: text))

  defp migrations([], _app_dir, _apply?), do: say("Migrations: the framework's tables have all theirs.")

  defp migrations(missing, app_dir, apply?) do
    part("Migrations missing", for(%{path: path, component: component, have: have, needed: needed} <- missing, do: "#{path}  (#{inspect(component)}, version #{have} to #{needed})"))

    if apply? do
      Upgrade.write!(missing, app_dir)
      say("Written: #{Enum.map_join(missing, ", ", & &1.path)}. Read the steps above before you run them.")
    end
  end

  defp part(_title, []), do: :ok
  defp part(title, lines), do: say("\n#{title} (#{length(lines)})\n" <> Enum.map_join(lines, "\n", &"  #{&1}") <> "\n")

  defp say(text), do: Mix.shell().info(text)

  defp here, do: :samen_core |> Application.spec(:vsn) |> to_string() |> Upgrade.version!()

  # beside samen_core: in a checkout, and in deps/ of an app that takes Samen by its git tag
  defp docs, do: Path.expand("../../../../docs/upgrade", __DIR__)
end
