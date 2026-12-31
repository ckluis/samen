defmodule Samen.Schema.Component do
  @moduledoc false
  # A framework-owned, versioned schema component (ADR-055): an ordered list of frozen `Samen.Schema.Step`s plus the
  # `up/2`, `down/2`, `current_version/0` and `installed/1` that apply them.
  #
  #     defmodule Samen.Schema do
  #       use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01]
  #     end
  #
  # An app's delegate migration is two lines and pins the version it was written for:
  #
  #     defmodule MyApp.Repo.Migrations.SamenKernel do
  #       use Ecto.Migration
  #       def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :my_app, repo: MyApp.Repo)
  #       def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :my_app, repo: MyApp.Repo)
  #     end
  #
  # ## What `up/2` does
  #
  # It runs the steps after the installed version, up to `version:` (default `current_version/0`, what this app needs), then stamps the
  # version in `samen_schema_version`. The stamp is queued in the same migration, so it commits or rolls back WITH the DDL
  # it records. A repeat call at an installed version does nothing, except for a suite the app lists since (`Samen.Schema.V02`). `up/2` returns `{:ok, %{version: n, notes: [..]}}`: the adoption
  # report (who owns each adopted table, who else holds privileges, and, when the app role is the owner or a superuser,
  # that the append-only REVOKE cannot bind it), which is also logged. The delegate must run in a DDL transaction (no
  # `@disable_ddl_transaction true`); `up/2` refuses otherwise.
  #
  # ## Options
  #
  #   * `:version` - the target version
  #   * `:otp_app` - derives the app's Postgres role (`Samen.OperatorPlane.Migration.app_role!/2`: the
  #     `:aud_event_app_role` knob, else the username configured for `:repo`)
  #   * `:repo` - the app's repo, for that role lookup only (queries always use the repo the migration runs against;
  #     default: that repo too)
  #   * `:allow_data_loss` - REMOVED. Consent to destroy rows is never in the migration file: it is the environment
  #     variable `SAMEN_SCHEMA_ALLOW_DATA_LOSS=1` of the process that runs the rollback (`Samen.Schema.Rollback`). Passing
  #     the option raises.
  #
  # ## Down policy
  #
  # Expand steps are reversible. A step whose `meta/0` says `reversible: false` is never rolled back: `down/2` raises
  # `Samen.Schema.Irreversible` naming it. A step's `down/1` drops only the table groups the component CREATED (the
  # version table records created vs adopted per group, `Samen.Schema.Version.groups/2`); an adopted table belongs to the
  # host and is never dropped. A created table that holds rows is dropped only with run-time consent, and a non-empty
  # audit chain never (`Samen.Schema.Rollback`).

  require Logger

  alias Samen.Schema.{Ctx, Introspect, Version}

  defmacro __using__(opts) do
    id = Keyword.fetch!(opts, :id)
    steps = Keyword.fetch!(opts, :steps)

    quote do
      @doc "The component id (the `sch_component` value)."
      def id, do: unquote(id)

      @doc "The ordered step modules; step `n` is the one that takes the schema to version `n`."
      def steps, do: unquote(steps)

      @doc "The version this app needs: that of the newest step it needs (`c:Samen.Schema.Step.needed?/0`)."
      def current_version, do: Samen.Schema.Component.needed_version(unquote(steps))

      @doc "The newest version this release knows."
      def latest_version, do: length(unquote(steps))

      @doc "Apply the steps up to `version:` from a delegate migration's `up/0` (see `Samen.Schema.Component`)."
      def up(caller, opts \\ []), do: Samen.Schema.Component.up(__MODULE__, caller, opts)

      @doc "Roll the steps back to `version:` from a delegate migration's `down/0` (see `Samen.Schema.Component`)."
      def down(caller, opts \\ []), do: Samen.Schema.Component.down(__MODULE__, caller, opts)

      @doc "Every table the component's steps own."
      def tables, do: unquote(steps) |> Enum.flat_map(& &1.tables()) |> Enum.uniq()

      @doc "The version `repo` is stamped at (0 when none)."
      def installed(repo), do: Samen.Schema.Version.installed(repo, unquote(id))
    end
  end

  @doc "The version of the newest of `steps` that this app needs."
  @spec needed_version([module()]) :: non_neg_integer()
  def needed_version(steps) do
    steps |> Enum.with_index(1) |> Enum.reverse() |> Enum.find_value(0, fn {step, version} -> if needed?(step), do: version end)
  end

  defp needed?(step), do: not optional?(step, :needed?, 0) or step.needed?()

  @doc "The groups `step` still has to move in a database that is already at its version (a suite the app lists since)."
  @spec pending_groups(module(), module(), String.t()) :: [{atom(), [String.t()]}]
  def pending_groups(step, repo, component), do: if(optional?(step, :pending_groups, 2), do: step.pending_groups(repo, component), else: [])

  @doc false
  def optional?(step, function, arity), do: Code.ensure_loaded?(step) and function_exported?(step, function, arity)

  @doc false
  def up(component, caller, opts) do
    Samen.Migration.__guard_ddl_transaction__!(caller, :schema)
    repo = repo!(opts)
    target = target!(component, opts, component.current_version())

    Ecto.Migration.Runner.flush()
    installed = Version.installed(repo, component.id())

    steps = Enum.with_index(component.steps(), 1)

    notes =
      for {step, version} <- steps,
          version <= target,
          due?(step, version > installed, repo, component.id()),
          note <- run_up(step, ctx(component, caller, repo, version, opts)) do
        note
      end

    if target > installed, do: stamp(component, target)
    # a table a step just made has the second lock too, in an app that has it on (ADR-066)
    if Samen.RowSecurity.enabled?(), do: lock_rows(repo)
    Enum.each(notes, &Logger.info("Samen.Schema: " <> &1))
    {:ok, %{version: target, notes: notes}}
  end

  # what is left to move is read after the steps before this one ran: one of them may just have moved a suite the app lists since
  defp due?(step, ahead?, repo, component) do
    Ecto.Migration.Runner.flush()
    ahead? or pending_groups(step, repo, component) != []
  end

  defp lock_rows(repo) do
    Ecto.Migration.Runner.flush()
    Samen.RowSecurity.Migration.up(repo)
  end

  defp run_up(step, ctx) do
    case step.up(ctx) do
      {:ok, notes} -> notes
      :ok -> []
    end
  end

  @doc false
  def down(component, caller, opts) do
    Samen.Migration.__guard_ddl_transaction__!(caller, :schema)
    refuse_file_consent!(opts)
    repo = repo!(opts)
    Ecto.Migration.Runner.flush()
    installed = Version.installed(repo, component.id())
    target = target!(component, opts, max(installed - 1, 0))

    steps = component.steps() |> Enum.with_index(1) |> Enum.reverse()

    for {step, version} <- steps, version <= installed, version > target do
      meta = step.meta()

      unless meta.reversible do
        raise Samen.Schema.Irreversible, step: step, version: version, phase: meta.phase
      end

      Ecto.Migration.Runner.flush()
      step.down(ctx(component, caller, repo, version, opts))
    end

    if target > 0 and target < installed, do: stamp(component, target)
    :ok
  end

  defp refuse_file_consent!(opts) do
    if Keyword.has_key?(opts, :allow_data_loss) do
      raise ArgumentError,
            "Samen.Schema: `allow_data_loss:` is no longer an option. Consent to destroy rows is never written in a " <>
              "migration file; set #{Samen.Schema.Rollback.consent_variable()}=1 in the environment of the process that runs " <>
              "the rollback, and remove the option from the delegate"
    end
  end

  defp stamp(component, version) do
    Ecto.Migration.execute(Version.stamp_sql(component.id(), version, release()))
  end

  defp ctx(component, caller, repo, version, opts) do
    %Ctx{
      repo: repo,
      caller: caller,
      component: component.id(),
      version: version,
      app_role: app_role(opts, repo),
      existing: Introspect.table_names(repo),
      groups: Version.groups(repo, component.id())
    }
  end

  defp app_role(opts, repo) do
    case Keyword.fetch(opts, :otp_app) do
      {:ok, otp_app} -> Samen.OperatorPlane.Migration.app_role!(otp_app, Keyword.get(opts, :repo, repo))
      :error -> nil
    end
  end

  # Always the repo the migration is RUNNING against (`mix samen.verify.migrations` and `mix ecto.migrate -r` run a
  # delegate against a scratch or another repo); the `:repo` option only names the app's repo for the role lookup.
  defp repo!(_opts), do: Ecto.Migration.repo()

  defp target!(component, opts, default) do
    target = Keyword.get(opts, :version, default)

    unless is_integer(target) and target >= 0 and target <= component.latest_version() do
      raise ArgumentError,
            "Samen.Schema #{component.id()}: version #{inspect(target)} is not between 0 and #{component.latest_version()}"
    end

    target
  end

  defp release, do: to_string(Application.spec(:samen_core, :vsn))
end
