defmodule Samen.Schema.Adopt do
  @moduledoc """
  The adoption rule (ADR-055). A database whose kernel tables were built by the old copied migrations must be
  taken over, not recreated:

    * none of a group's tables exist: run the step's DDL (`create`);
    * all of them exist and match the committed snapshot: change nothing (the caller stamps the version);
    * all exist and differ, or only some exist: raise `Samen.Schema.AdoptionError` listing the differences. The
      migration's transaction rolls back, so nothing is changed and nothing is stamped.

  A group is the set of tables one body module creates together.
  """

  alias Samen.Schema.{AdoptionError, Ctx, Diff, Introspect, Snapshot}

  @append_only_privileges ["UPDATE", "DELETE", "TRUNCATE"]

  @doc """
  Apply the rule to `tables` for the step `version` of the snapshot; `create` is a zero-arity function queueing the DDL.

  Returns `{:created, []}` or `{:adopted, notes}`. The notes are the adoption report, plain sentences with no values from
  the tables: who owns each adopted table and who else holds privileges on it, and, when the app role is the owner or a
  superuser, that the append-only REVOKE cannot bind that role.
  """
  @spec ensure(Ctx.t(), [String.t()], (-> any())) :: {:created, []} | {:adopted, [String.t()]}
  def ensure(%Ctx{} = ctx, tables, create) when is_list(tables) and is_function(create, 0) do
    present = Enum.filter(tables, &MapSet.member?(ctx.existing, &1))

    cond do
      present == [] ->
        create.()
        {:created, []}

      present == tables ->
        expected = Map.take(Snapshot.load!(ctx.version), tables)
        actual = Introspect.snapshot(ctx.repo, tables, app_role: ctx.app_role)

        case Diff.compare(expected, actual) ++ effective_rule(ctx, expected) do
          [] -> {:adopted, report(ctx, expected)}
          differences -> raise AdoptionError, context: Enum.join(tables, ", "), differences: differences
        end

      true ->
        differences =
          for table <- tables,
              do: %{
                table: table,
                kind: :table,
                name: nil,
                expected: :present,
                actual: if(table in present, do: :present, else: :absent)
              }

        raise AdoptionError,
          context: Enum.join(tables, ", ") <> " (only some of these tables exist)",
          differences: Enum.filter(differences, &(&1.actual == :absent))
    end
  end

  # The rule itself, asserted directly: where the snapshot withholds UPDATE, DELETE or TRUNCATE from the app role, the
  # app role must not hold them by ANY route (its own ACL entry, PUBLIC, a role it is a member of). A superuser holds
  # everything by definition: that case is reported (`report/2`), not refused.
  defp effective_rule(%Ctx{app_role: nil}, _expected), do: []

  defp effective_rule(ctx, expected) do
    if Introspect.grant_report(ctx.repo, expected |> Map.keys() |> hd(), ctx.app_role).app_role_superuser? do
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

  defp report(ctx, expected) do
    for {table, shape} <- Enum.sort(expected), line <- table_report(ctx, table, shape), do: line
  end

  defp table_report(ctx, table, shape) do
    facts = Introspect.grant_report(ctx.repo, table, ctx.app_role)
    others = for {grantee, privileges} <- facts.grantees, grantee != facts.owner, do: "#{grantee} (#{Enum.join(privileges, ", ")})"
    append_only? = @append_only_privileges -- shape["grants"] != []

    ["#{table}: owner #{facts.owner}" <> if(others == [], do: "; no other grantee", else: "; also granted to " <> Enum.join(others, ", "))] ++
      cond do
        append_only? and facts.app_role_superuser? ->
          ["#{table}: the app role #{ctx.app_role} is a superuser, so the REVOKE of UPDATE, DELETE and TRUNCATE cannot bind it " <>
             "(the append-only trigger still refuses UPDATE, DELETE and TRUNCATE); run the app as a separate role that is not a superuser"]

        append_only? and facts.app_role_owner? ->
          ["#{table}: the app role #{ctx.app_role} owns the table, so the REVOKE of UPDATE, DELETE and TRUNCATE cannot bind it " <>
             "(an owner can grant itself the privileges back; the append-only trigger still refuses them); run the app as a separate role that does not own the table"]

        true ->
          []
      end
  end
end
