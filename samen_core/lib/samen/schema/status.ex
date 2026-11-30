defmodule Samen.Schema.Status do
  @moduledoc """
  What the framework schema (ADR-055) would do to a database, and whether the database is at the version this release
  needs.

  `dry_run/2` is the report behind `mix samen.schema.status`: for each table group of the steps the database has not
  applied, whether the delegate migration would

    * **create** it (the tables are absent),
    * **adopt** it (they match the framework definition),
    * **converge** it (a known historical shape: the report lists the changes the converge makes), or
    * **refuse** it (they differ and are not a known shape: the report lists the differences),

  plus the grant report (who owns each adopted table, who else holds privileges on it, and whether the app role is the
  owner or a superuser, which the append-only REVOKE cannot bind). It changes nothing: it reads the catalog only.
  """

  alias Samen.Schema.{Adopt, Ctx, Diff, Introspect, Version}

  @type group_report :: %{group: atom(), tables: [String.t()], action: :create | :adopt | :converge | :refuse, line: String.t(), details: [String.t()]}

  @type dry_run :: %{
          component: String.t(),
          installed: non_neg_integer(),
          current: pos_integer(),
          groups: [group_report()],
          notes: [String.t()],
          refuses?: boolean()
        }

  @doc """
  The dry run against `repo`. `:app_role` is the app's Postgres role (`Samen.OperatorPlane.Migration.app_role!/2`); without
  it the grant comparison is skipped and the report says so.
  """
  @spec dry_run(module(), keyword()) :: dry_run()
  def dry_run(repo, opts \\ []) do
    component = Samen.Schema.id()
    installed = Version.installed(repo, component)
    app_role = Keyword.get(opts, :app_role)

    pending =
      for {step, version} <- Enum.with_index(Samen.Schema.steps(), 1), version > installed, function_exported?(step, :groups, 0) do
        {step, version}
      end

    results =
      for {step, version} <- pending, {group, tables} <- step.groups() do
        ctx = %Ctx{repo: repo, caller: __MODULE__, component: component, version: version, app_role: app_role, existing: Introspect.table_names(repo)}
        group_report(group, tables, Adopt.plan(ctx, tables, variants(step, group)))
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
      current: Samen.Schema.current_version(),
      groups: groups,
      notes: notes,
      refuses?: Enum.any?(groups, &(&1.action == :refuse))
    }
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

  defp label(group, tables), do: "#{group} (#{Enum.join(tables, ", ")})"

  @doc "The report as printable lines (what `mix samen.schema.status` prints)."
  @spec format(dry_run()) :: [String.t()]
  def format(report) do
    version =
      cond do
        report.installed >= report.current -> "samen schema: installed at version #{report.installed}; this release needs #{report.current}: nothing to apply"
        true -> "samen schema: installed at version #{report.installed}; this release needs #{report.current}: the delegate migration would apply version(s) #{report.installed + 1}..#{report.current}"
      end

    groups = Enum.flat_map(report.groups, fn g -> ["  " <> g.line | Enum.map(g.details, &("      - " <> &1))] end)
    notes = if report.notes == [], do: [], else: ["grants:" | Enum.map(report.notes, &("  " <> &1))]
    verdict = if report.refuses?, do: ["RESULT: the migration would REFUSE (nothing would be changed or stamped)"], else: ["RESULT: the migration would succeed"]

    [version] ++ groups ++ notes ++ verdict
  end
end
