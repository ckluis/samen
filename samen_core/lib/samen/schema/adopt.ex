defmodule Samen.Schema.Adopt do
  @moduledoc false
  # The adoption rule (ADR-055). A database whose kernel tables were built by the old copied migrations must be
  # taken over, not recreated:
  #
  #   * none of a group's tables exist: run the step's DDL (`create`);
  #   * all of them exist and match the committed snapshot: change nothing (the caller stamps the version);
  #   * all exist and are one of the group's KNOWN VARIANTS (a historical shape a host really deployed): converge them in
  #     the migration's transaction, introspect again and require the snapshot exactly;
  #   * all exist and differ, or only some exist: raise `Samen.Schema.AdoptionError` listing the differences. The
  #     migration's transaction rolls back, so nothing is changed and nothing is stamped.
  #
  # A group is the set of tables one body module creates together.

  alias Samen.Schema.{AdoptionError, Ctx, Diff, Introspect, Snapshot}

  @append_only_privileges ["UPDATE", "DELETE", "TRUNCATE"]

  @typedoc """
  A known historical shape of a group: `fingerprint` takes the differences from the snapshot and says whether they are
  EXACTLY this variant's (nothing more, nothing less), `converge` returns the SQL that brings the group to the snapshot.
  A step that has compared by itself, and only reports the variant, gives no `fingerprint`.
  """
  @type variant :: %{
          required(:name) => String.t(),
          optional(:fingerprint) => ([Diff.difference()] -> boolean()),
          required(:converge) => (Ctx.t() -> [String.t()])
        }

  @type plan ::
          :create
          | {:adopt, [String.t()]}
          | {:converge, variant(), [Diff.difference()], [String.t()]}
          | {:refuse, String.t(), [Diff.difference()]}

  @doc """
  What `ensure/4` would do with `tables`, without changing anything (the dry run `mix samen.schema.status` prints).
  `{:adopt, notes}` carries the adoption report, `{:converge, variant, differences, notes}` the differences the variant
  will remove, `{:refuse, context, differences}` what stops the migration.
  """
  @spec plan(Ctx.t(), [String.t()], [variant()]) :: plan()
  def plan(%Ctx{} = ctx, tables, variants \\ []) when is_list(tables) do
    present = Enum.filter(tables, &MapSet.member?(ctx.existing, &1))

    cond do
      present == [] ->
        :create

      present == tables ->
        expected = expected(ctx, tables)
        actual = Introspect.snapshot(ctx.repo, tables, app_role: ctx.app_role)
        differences = found_differences(ctx, tables, expected, actual)

        cond do
          differences == [] -> {:adopt, report(ctx, expected, actual)}
          variant = Enum.find(variants, & &1.fingerprint.(differences)) -> {:converge, variant, differences, report(ctx, expected, actual)}
          true -> {:refuse, Enum.join(tables, ", "), differences}
        end

      true ->
        differences =
          for table <- tables,
              table not in present,
              do: %{table: table, kind: :table, name: nil, expected: :present, actual: :absent}

        {:refuse, Enum.join(tables, ", ") <> " (only some of these tables exist)", differences}
    end
  end

  @doc """
  Apply the rule to `tables` for the step `version` of the snapshot; `create` is a zero-arity function queueing the DDL.

  A group that matches none of the above but is one of the group's KNOWN VARIANTS (`variants`) is converged: the
  variant's SQL runs in the migration's own transaction, the tables are then introspected AGAIN and must equal the
  snapshot exactly, or the migration raises and rolls back (nothing is stamped on a convergence that did not arrive).
  Anything not a known variant is refused.

  Returns `{:created, []}` or `{:adopted, notes}`. The notes are the adoption report, plain sentences with no values from
  the tables: who owns each adopted table and who else holds privileges on it, the changes a converged variant made, and,
  when the app role is the owner or a superuser, that the append-only REVOKE cannot bind that role.
  """
  @spec ensure(Ctx.t(), [String.t()], (-> any()), [variant()]) :: {:created, []} | {:adopted, [String.t()]}
  def ensure(%Ctx{} = ctx, tables, create, variants \\ []) when is_list(tables) and is_function(create, 0) do
    apply_plan(ctx, tables, plan(ctx, tables, variants), create)
  end

  @doc "Carry out a `plan/3` of `tables` (what `ensure/4` does with the plan it makes)."
  @spec apply_plan(Ctx.t(), [String.t()], plan(), (-> any())) :: {:created, []} | {:adopted, [String.t()]}
  def apply_plan(%Ctx{} = ctx, tables, plan, create) do
    case plan do
      :create ->
        create.()
        {:created, []}

      {:adopt, notes} ->
        {:adopted, notes}

      {:converge, variant, differences, notes} ->
        converge!(ctx, tables, variant)
        {:adopted, ["converged the known variant #{variant.name}: " <> Enum.map_join(differences, "; ", &Diff.format/1) | notes]}

      {:refuse, context, differences} ->
        raise AdoptionError, context: context, differences: differences
    end
  end

  defp converge!(ctx, tables, variant) do
    for sql <- variant.converge.(ctx), do: Ecto.Migration.execute(sql)
    Ecto.Migration.Runner.flush()

    expected = expected(ctx, tables)
    actual = Introspect.snapshot(ctx.repo, tables, app_role: ctx.app_role)

    case found_differences(ctx, tables, expected, actual) do
      [] ->
        :ok

      remaining ->
        raise AdoptionError,
          context: Enum.join(tables, ", ") <> " (the known variant #{variant.name} was converged, and the result still differs)",
          differences: remaining
    end
  end

  defp expected(ctx, tables), do: Map.take(ctx.snapshot || Snapshot.load!(ctx.version, ctx.component), tables)

  defp found_differences(ctx, tables, expected, actual) do
    Enum.reject(Diff.compare(expected, actual), &(declared?(ctx, &1) or wider?(&1) or later_index?(&1))) ++ effective_rule(ctx, expected) ++ rewrite_rules(ctx, tables)
  end

  # what the app declared as its own on a suite's table (`Samen.Schema.SuiteMove`): something the framework does not know and
  # that no framework write can fail on. Everything else stays a difference, declared or not.
  defp declared?(ctx, %{table: table, name: name, expected: :absent} = difference),
    do: name in Map.get(ctx.extras, table, []) and harmless?(difference)

  defp declared?(_ctx, _difference), do: false

  # a later step, or the app itself, made the column `BIGINT` (`Samen.Schema.Widen`): it holds every value the shape allows
  defp wider?(%{kind: :column, expected: %{"type" => "integer"} = expected, actual: %{"type" => "bigint"} = actual}), do: Map.put(expected, "type", "bigint") == actual
  defp wider?(_difference), do: false

  # `Samen.Schema.V10` or `Samen.Schema.V16` adds the index, or somebody built it before the step ran: exactly that one, under its own name
  defp later_index?(%{kind: :index, table: table, name: name, expected: :absent, actual: definition}), do: Samen.Schema.V10.adds?(table, name, definition) or Samen.Schema.V16.adds?(table, name, definition)
  defp later_index?(_difference), do: false

  defp harmless?(%{kind: :index, actual: definition}), do: not String.starts_with?(definition, "CREATE UNIQUE")
  defp harmless?(%{kind: :column, actual: column}), do: column["null"] or column["default"] != nil
  defp harmless?(%{kind: kind}), do: kind == :trigger

  # A kernel table has no rewrite rule: a rule can turn an INSERT, UPDATE or DELETE into nothing (or into another statement)
  # with no trigger and no privilege to show for it, so any rule on one is refused.
  defp rewrite_rules(ctx, tables) do
    for table <- tables, {rule, definition} <- Introspect.rules(ctx.repo, table) do
      %{table: table, kind: :rule, name: rule, expected: :absent, actual: definition}
    end
  end

  # The rule itself, asserted directly: where the snapshot withholds UPDATE, DELETE or TRUNCATE from the app role, the
  # app role must not hold them by ANY route (its own ACL entry, PUBLIC, a role it is a member of). A superuser holds
  # everything by definition: that case is reported (`report/2`), not refused.
  defp effective_rule(%Ctx{app_role: nil}, _expected), do: []

  defp effective_rule(ctx, expected) do
    if Introspect.superuser?(ctx.repo, ctx.app_role) do
      []
    else
      for {table, shape} <- Enum.sort(expected),
          forbidden = @append_only_privileges -- shape["grants"],
          forbidden != [],
          held = Introspect.effective_privileges(ctx.repo, table, ctx.app_role, forbidden),
          held != [] do
        %{table: table, kind: :grants, name: nil, expected: shape["grants"], actual: shape["grants"] ++ held}
      end
    end
  end

  defp report(ctx, expected, actual) do
    own = for difference <- Diff.compare(expected, actual), declared?(ctx, difference), do: "#{difference.table}: the app's own #{difference.kind} #{difference.name} is left alone"
    own ++ for {table, shape} <- Enum.sort(expected), line <- table_report(ctx, table, shape), do: line
  end

  defp table_report(ctx, table, shape) do
    facts = Introspect.grant_report(ctx.repo, table, ctx.app_role)
    others = for {grantee, privileges} <- facts.grantees, grantee != facts.owner, do: "#{grantee} (#{Enum.join(privileges, ", ")})"
    append_only? = @append_only_privileges -- shape["grants"] != []

    ["#{table}: owner #{facts.owner}" <> if(others == [], do: "; no other grantee", else: "; also granted to " <> Enum.join(others, ", "))] ++
      cond do
        append_only? and facts.app_role_superuser? ->
          ["#{table}: the app role #{ctx.app_role} is a superuser, so the REVOKE of UPDATE, DELETE and TRUNCATE cannot bind it " <>
             "(only a role that is neither the owner nor a superuser is bound by the REVOKE and cannot remove the triggers); run the app as such a role"]

        append_only? and facts.app_role_owner? ->
          ["#{table}: the app role #{ctx.app_role} owns the table, so the REVOKE of UPDATE, DELETE and TRUNCATE cannot bind it " <>
             "(an owner can grant itself the privileges back; only a role that is neither the owner nor a superuser is bound by the REVOKE and cannot remove the triggers); run the app as such a role"]

        true ->
          []
      end
  end
end
