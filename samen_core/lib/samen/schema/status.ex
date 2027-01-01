defmodule Samen.Schema.Status do
  @moduledoc """
  What the framework schema (ADR-055) would do to a database, and whether the database is at the version this release
  needs, with the names this app was compiled for.

  `check/2` answers the second question: `{:ok, %{component, have, need}}`, `{:error, {:not_installed, _}}` (no version
  table or row), `{:error, {:behind, _}}` (stamped lower than this release needs) or `{:error, {:unreadable, module}}`
  (the read failed: never "ok"), and, at the needed version, `{:error, {:names, _}}` when a suite of this app was built or
  configured with other names than the database recorded (`Samen.Suite.Names`), or `{:error, {:operator_fields, _}}` when a
  declared operator field is missing from the build or the database (`Samen.OperatorFields`). `describe/1` turns a refusal into the message every surface shows: the component, the
  version the database has and the version the code needs, the command and the upgrade-guide step. It backs
  `boot_check!/2` (the generated app and every host call it when they start: an app whose database lacks the kernel
  schema refuses to boot, in every environment), `/readyz`, and `mix samen.doctor --db`.

  `dry_run/2` is the report behind `mix samen.schema.status`: for each table group of the steps the database has not
  applied, whether the delegate migration would

    * **create** it (the tables are absent),
    * **adopt** it (they match the framework definition),
    * **converge** it (a known historical shape: the report lists the changes the converge makes),
    * **contract** it (the step removes columns that only an earlier release reads: the report lists them), or
    * **refuse** it (they differ and are not a known shape, or hold work an earlier release has to finish: the report lists it),

  plus the grant report (who owns each adopted table, who else holds privileges on it, and whether the app role is the
  owner or a superuser, which the append-only REVOKE cannot bind). It changes nothing: it reads the catalog only.
  """

  require Logger

  alias Samen.OperatorFields
  alias Samen.Schema.{Adopt, Component, Ctx, Diff, Introspect, Version}
  alias Samen.Suite.Names

  # what a start is refused with
  @refusals [Samen.Suites.Refused, Samen.Schema.NotReady, Samen.Kms.Binding.Refused, Samen.Kms.StartRefused]

  @guide "docs/upgrade/from-v0.1.0.md step C11"
  @suites_guide "docs/upgrade/from-v0.1.0.md step D33, step D34, step D82, step D90, step D91, step D92, step D98 and step D99, and docs/upgrade/from-v0.9.0.md step D59, step D100, step D101, step D102 and step D104, and docs/upgrade/from-v1.0.0.md step D110"

  @type refusal ::
          {:not_installed | :behind, %{component: String.t(), have: non_neg_integer(), need: pos_integer()}}
          | {:names | :operator_fields, %{component: String.t(), problems: [String.t()]}}
          | {:unreadable, module()}

  @doc "The command and guide step that fix a database without the kernel schema."
  @spec fix_hint() :: String.t()
  def fix_hint, do: "run `mix samen.schema.status`, then `mix ecto.migrate` with the kernel delegate migration (#{@guide})"

  # what a database at version 1 or later lacks is the move of a suite the app lists, or a kernel table that came later
  defp fix_hint(0), do: fix_hint()
  defp fix_hint(_have), do: "run `mix samen.schema.status`, then `mix ecto.migrate` with the delegate migration of the version this release needs (#{@suites_guide})"

  @doc """
  Whether `repo` is at the version this release needs (`opts[:component]`: the component module, default `Samen.Schema`).
  """
  @spec check(module(), keyword()) :: {:ok, %{component: String.t(), have: non_neg_integer(), need: pos_integer()}} | {:error, refusal()}
  def check(repo, opts \\ []) do
    component = Keyword.get(opts, :component, Samen.Schema)
    id = component.id()
    need = component.current_version()

    case read(repo, id, &Version.installed/2) do
      {:ok, have} when have >= need -> check_declared(repo, id, %{component: id, have: have, need: need})
      {:ok, 0} -> {:error, {:not_installed, %{component: id, have: 0, need: need}}}
      {:ok, have} -> {:error, {:behind, %{component: id, have: have, need: need}}}
      {:error, module} -> {:error, {:unreadable, module}}
    end
  end

  defp check_declared(repo, id, versions) do
    with {:ok, :ok} <- read(repo, id, &Names.check/2), {:ok, :ok} <- read(repo, id, &OperatorFields.check/2) do
      {:ok, versions}
    else
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, module} -> {:error, {:unreadable, module}}
    end
  end

  # value-free: the module of the failure, never its message (a driver error can quote a value)
  defp read(repo, id, reader) do
    {:ok, reader.(repo, id)}
  rescue
    e ->
      Samen.Observability.Failure.report(:schema_status_read, nil, e)
      {:error, e.__struct__}
  catch
    :exit, reason ->
      Samen.Observability.Failure.report(:schema_status_read, nil, reason)
      {:error, :exit}
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  @doc "The message for a refusal of `check/2`: component, versions, command and guide step."
  @spec describe(refusal()) :: String.t()
  def describe({:not_installed, %{component: component, have: have, need: need}}) do
    "The #{component} kernel schema is not installed in this database (have #{have}, need #{need}). " <> upcase_first(fix_hint()) <> "."
  end

  def describe({:behind, %{component: component, have: have, need: need}}) do
    "The #{component} kernel schema is behind this release (have #{have}, need #{need}). " <> upcase_first(fix_hint(have)) <> "."
  end

  def describe({:names, %{component: component, problems: problems}}) do
    "The names of the framework's suites do not agree with the #{component} schema of this database (#{Names.guide()}). " <> Enum.join(problems, " ")
  end

  def describe({:operator_fields, %{problems: problems}}) do
    "The operator fields this app declares are not all there (#{OperatorFields.guide()}). " <> Enum.join(problems, " ")
  end

  def describe({:unreadable, _module}) do
    "The #{Samen.Schema.id()} kernel schema version could not be read from the database, so it cannot be said to be installed. " <>
      upcase_first(fix_hint()) <> " once the database answers."
  end

  @doc """
  Called when an app starts, after its repo is up: raises `Samen.Schema.NotReady` (the message is `describe/1`) unless the
  database is at the needed version. There is no environment and no setting in which it is skipped: the tasks that fix or
  report the state (`mix samen.schema.status`, `mix samen.doctor`, `mix ecto.migrate`, the generated `Release.migrate`)
  never start the application, so none of them reaches it.
  """
  @spec boot_check!(module(), keyword()) :: :ok
  def boot_check!(repo, opts \\ []) do
    case check(repo, opts) do
      {:ok, _} -> :ok
      {:error, reason} -> raise Samen.Schema.NotReady, message: describe(reason)
    end
  end

  @doc """
  The child that runs the checks of a start before anything behind it starts: `{Samen.Schema.Status, Repo}` in the children of the
  application, right after the repo and before Oban, the endpoint and whatever else reads or serves. A refused start then answers
  no request and runs no job. `checked/3`, the pipe at the end of `start/2`, raises the refusal with its message.

  The child leaves no process. `{Samen.Schema.Status, {Repo, opts}}` passes the options of `checked/4`.
  """
  @spec child_spec(module() | {module(), keyword()}) :: Supervisor.child_spec()
  def child_spec({repo, opts}), do: %{id: __MODULE__, start: {__MODULE__, :start_checks, [repo, opts]}, restart: :temporary}
  def child_spec(repo), do: child_spec({repo, []})

  @doc false
  @spec start_checks(module(), keyword()) :: :ignore
  def start_checks(repo, opts) do
    :ok = checks!(repo, opts)
    :persistent_term.put(passed(repo), true)
    :ignore
  end

  defp passed(repo), do: {__MODULE__, :passed, repo}

  @doc """
  The pipe an application's `start/2` ends with: `Supervisor.start_link(children, opts) |> Samen.Schema.Status.checked(Repo,
  repo_started?)`. With the repo running (`repo_started?`), the database must be at the needed version (`boot_check!/2`):
  when it is not, the supervisor just started is stopped and the app does not boot, the error naming the fix.

  With `{Samen.Schema.Status, Repo}` among the children (`child_spec/1`) the checks have run before the others started, and are not
  run again here.
  """
  @spec checked(term(), module(), boolean(), keyword()) :: term()
  def checked(started, repo, repo_started? \\ true, opts \\ [])

  def checked({:ok, supervisor} = started, repo, true, opts) do
    # what the child found holds for this start only
    unless :persistent_term.erase(passed(repo)), do: checks!(repo, opts)
    log_append_only_limitation(repo)
    log_recorded_lost_keys(repo)
    log_suites_off(repo)
    started
  rescue
    e in @refusals ->
      Supervisor.stop(supervisor)
      reraise e, __STACKTRACE__
  end

  # the child refused: the supervisor has ended, and the caller gets the refusal itself
  def checked({:error, {:shutdown, {:failed_to_start_child, __MODULE__, {:EXIT, {%refusal{} = e, stacktrace}}}}}, _repo, true, _opts)
      when refusal in @refusals,
      do: reraise(e, stacktrace)

  def checked(started, repo, _repo_started?, _opts) do
    # another child failed: what the checks found was for that start
    :persistent_term.erase(passed(repo))
    started
  end

  defp checks!(repo, opts) do
    Samen.Suites.boot_check!()
    boot_check!(repo)
    # the second lock, where the app has it switched on, holds for its tables and its database user (ADR-066)
    Samen.RowSecurity.Check.boot_check!(repo, Keyword.take(opts, [:env_reader]))
    # a production node whose key directory is the store of another database does not start (`Samen.Kms.Binding`)
    Samen.Kms.Binding.boot_check!(repo, Keyword.take(opts, [:env_reader]))
    # a key store kept in the database says here whether its keys can be opened (`Samen.Kms.start_check!/1`)
    Samen.Kms.start_check!(Keyword.take(opts, [:env_reader]))
  end

  # once per boot: what of the app does not work with the suites that are off (`Samen.Suites`). Names only.
  defp log_suites_off(repo) do
    for {resource, relationship, id} <- Samen.Suites.linked(),
        do: Logger.warning("[Samen.Suites] #{inspect(resource)}.#{relationship} leads to the suite #{inspect(id)}, which is off: it cannot be loaded.")

    for %{id: id, present: true, on: false} <- Samen.Suites.status(), Samen.Suites.operator_side?(id), Samen.Suites.operator_org_id(repo) == nil,
        do: Logger.warning("[Samen.Suites] #{inspect(id)} is off and `config #{inspect(repo.config()[:otp_app])}, :operator_org_id` is not set: the operator's own rows of it are refused too.")

    :ok
  end

  # once per boot, at warning level, in the log only: the limitation names the database role, which no HTTP body carries
  defp log_append_only_limitation(repo) do
    if limitation = append_only_limitation(repo), do: Logger.warning("[Samen.Schema] " <> limitation)
    :ok
  end

  # once per boot, in the log: how many subjects have keys an operator recorded lost (a count, never an id). The read runs
  # in a supervised child with a deadline and a statement timeout (`Samen.Kms.RecordedLost`), never in the boot's process.
  defp log_recorded_lost_keys(repo) do
    Samen.Kms.RecordedLost.log_async(repo)
  end

  @doc """
  When the role this connection runs as cannot be bound by the append-only REVOKE of `aud_chain`, a plain sentence saying
  so; else `nil`. The role is a superuser, or it owns the table (an owner can grant itself the privileges back, and an owner
  or superuser can remove the triggers). It is logged once at boot (`checked/3`) and printed by `mix samen.doctor --db` and
  `mix samen.schema.status`; no HTTP body carries it.
  """
  @spec append_only_limitation(module()) :: String.t() | nil
  def append_only_limitation(repo) do
    %{rows: [[role]]} = repo.query!("SELECT current_user")

    case Introspect.grant_report(repo, "aud_chain", role) do
      %{app_role_superuser?: true} ->
        "the app role #{role} is a superuser: the append-only REVOKE on aud_chain cannot bind it; only a role that is neither the owner nor a superuser is bound by the REVOKE and cannot remove the triggers, so run the app as one"

      %{app_role_owner?: true} ->
        "the app role #{role} owns aud_chain: the append-only REVOKE cannot bind an owner; only a role that is neither the owner nor a superuser is bound by the REVOKE and cannot remove the triggers, so run the app as one"

      _ ->
        nil
    end
  rescue
    e ->
      # not knowing is not "no limitation": it is on record, and the caller shows nothing rather than a guess
      Samen.Observability.Failure.report(:append_only_limitation, nil, e)
      nil
  end

  @type group_report :: %{group: atom(), tables: [String.t()], action: :create | :adopt | :converge | :contract | :refuse, line: String.t(), details: [String.t()]}

  @type dry_run :: %{
          component: String.t(),
          installed: non_neg_integer(),
          current: pos_integer(),
          groups: [group_report()],
          notes: [String.t()],
          suites: [Names.state()],
          operator_fields: %{resources: non_neg_integer(), problems: [String.t()]},
          refuses?: boolean()
        }

  @doc """
  The dry run against `repo` (`:component` as in `check/2`). `:app_role` is the app's Postgres role (`Samen.OperatorPlane.Migration.app_role!/2`); without
  it the grant comparison is skipped and the report says so.
  """
  @spec dry_run(module(), keyword()) :: dry_run()
  def dry_run(repo, opts \\ []) do
    schema = Keyword.get(opts, :component, Samen.Schema)
    component = schema.id()
    installed = Version.installed(repo, component)
    app_role = Keyword.get(opts, :app_role)

    pending =
      for {step, version} <- Enum.with_index(schema.steps(), 1), group <- pending_groups(step, version > installed, repo, component) do
        {step, version, group}
      end

    results =
      for {step, version, {group, tables}} <- pending do
        ctx = %Ctx{repo: repo, caller: __MODULE__, component: component, version: version, app_role: app_role, existing: Introspect.table_names(repo)}
        group_report(group, tables, plan(step, ctx, group, tables))
      end

    groups = Enum.map(results, &elem(&1, 0))
    notes = Enum.flat_map(results, &elem(&1, 1))

    notes =
      if app_role == nil,
        do: ["the app's Postgres role is unknown (pass otp_app and repo): the grant rule was not checked"] ++ notes,
        else: notes

    %{
      component: component,
      installed: installed,
      current: schema.current_version(),
      groups: groups,
      notes: notes,
      suites: Names.states(repo, component),
      operator_fields: %{resources: declaring(OperatorFields.config()), problems: OperatorFields.problems(repo)},
      refuses?: Enum.any?(groups, &(&1.action == :refuse))
    }
  end

  defp declaring(config), do: if(is_map(config), do: map_size(config), else: 1)

  # a step of the whole schema reports its groups until it ran, a step that moves suites those the database has not recorded
  defp pending_groups(step, ahead?, repo, component) do
    if ahead? and Component.optional?(step, :groups, 0), do: step.groups(), else: Component.pending_groups(step, repo, component)
  end

  defp plan(step, ctx, group, tables) do
    if Component.optional?(step, :plan, 2), do: step.plan(ctx, group), else: Adopt.plan(ctx, tables, variants(step, group))
  end

  defp variants(step, group), do: if(function_exported?(step, :variants, 1), do: step.variants(group), else: [])

  defp group_report(group, tables, :create) do
    {%{group: group, tables: tables, action: :create, line: "#{label(group, tables)}: absent -> will create", details: []}, []}
  end

  defp group_report(group, tables, {:adopt, notes}) do
    {%{group: group, tables: tables, action: :adopt, line: "#{label(group, tables)}: matches the framework definition -> will adopt", details: []}, notes}
  end

  defp group_report(group, tables, {:converge, variant, differences, notes}) do
    {%{
       group: group,
       tables: tables,
       action: :converge,
       line: "#{label(group, tables)}: known variant #{variant.name} -> will converge (nothing is lost; the changes follow)",
       details: Enum.map(differences, &Diff.format/1)
     }, notes}
  end

  defp group_report(group, tables, {:refuse, _context, differences}) do
    {%{
       group: group,
       tables: tables,
       action: :refuse,
       line: "#{label(group, tables)}: differs from the framework definition and is not a known variant -> will refuse",
       details: Enum.map(differences, &Diff.format/1)
     }, []}
  end

  defp group_report(group, tables, {:contract, changes}) do
    {%{group: group, tables: tables, action: :contract, line: "#{label(group, tables)}: will remove what only an earlier release reads", details: changes}, []}
  end

  defp group_report(group, tables, {:open_work, work}) do
    line = "#{label(group, tables)}: holds work that only release 0.9.0 can finish (docs/upgrade/from-v0.9.0.md step D59) -> will refuse"
    {%{group: group, tables: tables, action: :refuse, line: line, details: work}, []}
  end

  defp label(group, tables), do: "#{group} (#{Enum.join(tables, ", ")})"

  @doc "The report as printable lines (what `mix samen.schema.status` prints)."
  @spec format(dry_run()) :: [String.t()]
  def format(report) do
    version =
      cond do
        report.installed >= report.current and report.groups != [] -> "samen schema: installed at version #{report.installed}; a suite this app lists is not moved yet: a new delegate migration of version #{report.current} moves it"
        report.installed >= report.current -> "samen schema: installed at version #{report.installed}; this release needs #{report.current}: nothing to apply"
        true -> "samen schema: installed at version #{report.installed}; this release needs #{report.current}: the delegate migration would apply version(s) #{report.installed + 1}..#{report.current}"
      end

    groups = Enum.flat_map(report.groups, fn g -> ["  " <> g.line | Enum.map(g.details, &("      - " <> &1))] end)
    notes = if report.notes == [], do: [], else: ["grants:" | Enum.map(report.notes, &("  " <> &1))]
    verdict = if report.refuses?, do: ["RESULT: the migration would REFUSE (nothing would be changed or stamped)"], else: ["RESULT: the migration would succeed"]

    [version] ++ groups ++ Enum.flat_map(report.suites, &suite_lines/1) ++ field_lines(report.operator_fields) ++ notes ++ verdict
  end

  defp field_lines(%{resources: 0}), do: []
  defp field_lines(%{resources: count, problems: []}), do: ["  operator fields: #{count} resource(s), every column present"]

  defp field_lines(%{problems: problems}),
    do: ["  operator fields: not all there; the app does not start until they are" | Enum.map(problems, &("      - " <> &1))]

  defp suite_lines(%{suite: suite, adopted_from: from, problems: problems}) do
    origin = if from, do: "adopted from #{inspect(from)}", else: "the framework's own names"
    state = if problems == [], do: "recorded in this database", else: "not in agreement; the app does not start until it is"
    ["  names of #{inspect(suite)}: #{origin}, #{state}" | Enum.map(problems, &("      - " <> &1))]
  end
end
