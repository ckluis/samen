defmodule Samen.Upgrade do
  @moduledoc false
  # What `mix samen.upgrade` finds out and writes (ADR-062 section 5). It reads files of the app and the guides, and runs one command:
  # `git status`. It opens no database and asks no git remote. `plan/1` and `list/1` write nothing; `take!/1` and `write!/2` do.

  alias Samen.Abbrev.Framework
  alias Samen.AbbrevRegistry
  alias Samen.Suite.Reserved
  alias Samen.Upgrade.Guide

  # The releases an app must not jump over. 0.9.0 has the old engines beside the new ones and the commands that convert what is stored;
  # 1.0.0 has neither.
  @stops [Version.parse!("0.9.0")]

  # {component, the name a migration for it gets}
  @components [{Samen.Schema, "samen_schema"}, {Samen.Kms.StoreSchema, "samen_kms_store"}]

  # ---------------------------------------------------------------------------
  # From one release to the next

  @doc "The version in `text`, which may start with a v."
  @spec version!(String.t()) :: Version.t()
  def version!(text) do
    case Version.parse(String.replace_prefix(text, "v", "")) do
      {:ok, version} -> version
      :error -> raise ArgumentError, "#{inspect(text)} is no version of Samen, such as v0.9.0"
    end
  end

  @doc "The release between `from` and `to` that the app has to take first, or `nil`."
  @spec stop(Version.t(), Version.t()) :: Version.t() | nil
  def stop(from, to), do: Enum.find(@stops, &(Version.compare(release(from), &1) == :lt and Version.compare(release(to), &1) == :gt))

  # a pre-release counts as its release: the guide does not tell them apart
  defp release(version), do: %{version | pre: [], build: nil}

  @doc """
  What changing the app in `app_dir` from the release `from` to `to` takes. `how` is `{:tag, tag}` or `:path`, `mix_exs` the text to write
  (`nil` when there is none to write), and `stop` the release to take first.
  """
  @spec plan(map()) :: map()
  def plan(%{app_dir: app_dir, from: from, to: to}) do
    if Version.compare(to, from) != :gt, do: raise(ArgumentError, "the app runs Samen #{from}, and v#{to} is not newer")

    text = File.read!(Path.join(app_dir, "mix.exs"))
    how = source!(text)
    stop = stop(from, to)
    %{how: how, stop: stop, mix_exs: if(match?({:tag, _}, how) and stop == nil, do: retag(text, "v#{to}")), next: "mix deps.get && mix samen.upgrade --from v#{from}"}
  end

  @doc "Write the tag of `plan` into the app's `mix.exs`. Refuses what `plan/1` has no text for, and an app with changes that are not committed."
  @spec take!(map(), Path.t()) :: :ok
  def take!(plan, app_dir) do
    if plan.stop, do: raise(ArgumentError, "take v#{plan.stop} first, deploy it and do its steps on the deployment")
    if plan.how == :path, do: raise(ArgumentError, "mix.exs names Samen by path, so there is no tag to change. Move the checkout yourself, or do step D86 of the guide")
    committed!(app_dir)
    File.write!(Path.join(app_dir, "mix.exs"), plan.mix_exs)
  end

  @dependency ~r/\{:samen_\w+,.*?\}/s

  @doc "How the text of a `mix.exs` takes Samen: `{:tag, \"vX.Y.Z\"}`, one for all packages, or `:path`."
  @spec source!(String.t()) :: {:tag, String.t()} | :path
  def source!(text) do
    case ~r/^\s*#.*$/m |> Regex.replace(text, "") |> then(&Regex.scan(@dependency, &1)) |> List.flatten() |> Enum.map(&source/1) |> Enum.uniq() do
      [] -> raise ArgumentError, "mix.exs names no package of Samen in a form this command reads: {:samen_core, …}"
      [nil] -> raise ArgumentError, "mix.exs takes Samen neither by path: nor by a tag: written as text. Change it by hand"
      [one] -> one
      many -> raise ArgumentError, "mix.exs takes the packages of Samen in different ways (#{Enum.map_join(many, ", ", &say/1)}). All of them come from one release"
    end
  end

  defp source(dependency) do
    case Regex.run(~r/\btag:\s*"([^"]+)"/, dependency) do
      [_, tag] -> {:tag, tag}
      nil -> if dependency =~ ~r/\bpath:/, do: :path
    end
  end

  defp say({:tag, tag}), do: tag
  defp say(:path), do: "a path"
  defp say(nil), do: "something else"

  defp retag(text, tag) do
    # a line that is a comment stays
    ~r/^[ \t]*#[^\n]*|\{:samen_\w+,.*?\}/ms
    |> Regex.replace(text, fn found -> if found =~ ~r/\A\s*#/, do: found, else: Regex.replace(~r/(\btag:\s*)"[^"]+"/, found, ~s(\\1"#{tag}")) end)
  end

  @doc "Raises unless git says that the app has no change that is not committed: what this command writes can then be seen and taken back."
  @spec committed!(Path.t()) :: :ok
  def committed!(app_dir) do
    case System.cmd("git", ["status", "--porcelain", "--", "."], cd: app_dir, stderr_to_stdout: true) do
      {"", 0} -> :ok
      {_, 0} -> raise ArgumentError, "the app has changes that are not committed. Commit them first"
      {said, _} -> raise ArgumentError, "git cannot say whether the app has changes that are not committed: #{String.trim(said)}"
    end
  end

  # ---------------------------------------------------------------------------
  # In the new release

  @doc """
  The steps of the guides for the app in `app_dir` that was on `from` and is on `to` now: `[{guide, [{step, verdict, reason}]}]`, in the order of the
  guides. A tree without a release of its own yet (`to` is not newer) has the guide that starts at `from`.
  """
  @spec list(map()) :: [{Guide.t(), [{Guide.step(), :yes | :choice | :no, String.t() | nil}]}]
  def list(%{app_dir: app_dir, from: from, to: to, docs: docs}) do
    if stop = stop(from, to), do: raise(ArgumentError, "Samen #{to} has no way from #{from}: take v#{stop} first, deploy it and do its steps on the deployment")

    {was, now} = {release(from), release(to)}
    newer? = Version.compare(now, was) == :gt
    guides = Guide.all!(docs)

    chosen =
      if newer?,
        do: Enum.filter(guides, &(Version.compare(&1.to, was) == :gt and Version.compare(&1.to, now) != :gt)),
        else: Enum.filter(guides, &(Version.compare(&1.from, was) == :eq))

    if newer? and chosen == [] and guide_owed?(was, now), do: raise(ArgumentError, "#{docs} has no guide from #{was} to #{now}")
    for guide <- chosen, do: {guide, for(step <- guide.steps, {verdict, why} = Guide.applies(step, app_dir), do: {step, verdict, why})}
  end

  # a release that changes no more than the last number, or from 1.0.0 on the second, asks nothing of an app
  defp guide_owed?(%{major: 0, minor: minor}, %{major: 0, minor: minor}), do: false
  defp guide_owed?(%{major: major}, %{major: major}) when major > 0, do: false
  defp guide_owed?(_was, _now), do: true

  @doc """
  The app's abbrevs that the framework has too: `{:stop, text}` for one of the framework's own tables, which have no other name, and `{:note, text}`
  for one of a suite. `nil` when the app has no registry of its own.
  """
  @spec names(Path.t()) :: [{:stop | :note, String.t()}] | nil
  def names(app_dir) do
    path = AbbrevRegistry.path_for(app_dir)

    if path != AbbrevRegistry.shared_path() do
      for {abbrev, owner} <- path |> AbbrevRegistry.load() |> Enum.sort(), not Framework.module?(owner), found = clash(abbrev, owner), do: found
    end
  end

  defp clash(abbrev, owner) do
    kernel = Reserved.kernel()[abbrev]
    suite = Reserved.load()[abbrev]

    cond do
      kernel -> {:stop, "#{abbrev} is the prefix of #{owner} and of the framework's own table of #{kernel}: that table of yours needs another one (step D85)"}
      suite -> {:note, "#{abbrev} is the prefix of #{owner}, and stays so. Before you list the framework's #{suite}, give it another in `config :samen_core, <suite>, prefixes: […]`"}
      true -> nil
    end
  end

  @doc """
  The migrations that call the framework's schema and are missing in the app that this command runs in, as `%{path, text, version, have}`. Which
  version an app needs is in its config, so this is for the app of the running build only.
  """
  @spec missing(Path.t()) :: [map()]
  def missing(app_dir) do
    {module, app} = Samen.Gen.Post.read_app_identity!(app_dir)
    texts = app_dir |> Path.join("priv/repo/migrations/*.exs") |> Path.wildcard() |> Enum.map(&File.read!/1)

    @components
    |> Enum.map(fn {component, name} -> %{component: component, name: name, needed: needed(component), have: have(texts, component)} end)
    |> Enum.filter(&(&1.needed > &1.have))
    |> Enum.with_index()
    |> Enum.map(fn {found, n} ->
      name = "#{found.name}_v#{found.needed}"
      file = "#{String.to_integer(Samen.Gen.Post.next_migration_ts(app_dir)) + n}_#{name}.exs"
      Map.merge(found, %{path: Path.join("priv/repo/migrations", file), text: migration(found, module, app, name)})
    end)
  end

  defp needed(Samen.Schema), do: Samen.Schema.current_version()
  defp needed(Samen.Kms.StoreSchema), do: if(Application.get_env(:samen_core, :kms_adapter) == Samen.Kms.DatabaseBacked, do: Samen.Kms.StoreSchema.current_version(), else: 0)

  # the highest version a migration of the app goes up to; without `version:` it goes to the newest
  defp have(texts, component) do
    call = Regex.compile!("#{Regex.escape(inspect(component))}\\.up\\(([^)]*)\\)")

    for(text <- texts, [_, args] <- Regex.scan(call, text), do: args)
    |> Enum.map(fn args -> with [_, n] <- Regex.run(~r/version:\s*(\d+)/, args), do: String.to_integer(n), else: (_ -> component.latest_version()) end)
    |> Enum.max(fn -> 0 end)
  end

  defp migration(%{component: component, needed: needed, have: have}, module, app, name) do
    more = if component == Samen.Schema, do: ", otp_app: :#{app}, repo: #{module}.Repo", else: ""
    about = "Version #{needed} of the tables the framework owns (`#{inspect(component)}`). Written by `mix samen.upgrade`."
    up = "def up, do: #{inspect(component)}.up(__MODULE__, version: #{needed}#{more})"

    if way_back?(component, have, needed) do
      """
      defmodule #{module}.Repo.Migrations.#{Macro.camelize(name)} do
        @moduledoc "#{about}"
        use Ecto.Migration

        #{up}
        def down, do: #{inspect(component)}.down(__MODULE__, version: #{have}#{more})
      end
      """
    else
      """
      defmodule #{module}.Repo.Migrations.#{Macro.camelize(name)} do
        @moduledoc "#{about} It has no way back but a restore."
        use Samen.Migration, phase: :contract

        #{up}
      end
      """
    end
  end

  # whether every step the migration does can be undone
  defp way_back?(component, have, needed), do: component.steps() |> Enum.slice(have, needed - have) |> Enum.all?(& &1.meta().reversible)

  @doc "Write the migrations of `missing/1`. Refuses while a name stands in the way, and in an app with changes that are not committed."
  @spec write!([map()], Path.t()) :: :ok
  def write!(missing, app_dir) do
    case for({:stop, text} <- names(app_dir) || [], do: text) do
      [] -> :ok
      stops -> raise ArgumentError, Enum.join(stops, "\n")
    end

    committed!(app_dir)
    for %{path: path, text: text} <- missing, do: File.write!(Path.join(app_dir, path), text, [:exclusive])
    :ok
  end
end
