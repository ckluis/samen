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

  @doc "Apply the rule to `tables` for the step `version` of the snapshot; `create` is a zero-arity function queueing the DDL."
  @spec ensure(Ctx.t(), [String.t()], (-> any())) :: :created | :adopted
  def ensure(%Ctx{} = ctx, tables, create) when is_list(tables) and is_function(create, 0) do
    present = Enum.filter(tables, &MapSet.member?(ctx.existing, &1))

    cond do
      present == [] ->
        create.()
        :created

      present == tables ->
        expected = Map.take(Snapshot.load!(ctx.version), tables)
        actual = Introspect.snapshot(ctx.repo, tables, app_role: ctx.app_role)

        case Diff.compare(expected, actual) do
          [] -> :adopted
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
end
