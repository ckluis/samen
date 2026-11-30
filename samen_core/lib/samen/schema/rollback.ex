defmodule Samen.Schema.Rollback do
  @moduledoc """
  What a step's `down/1` may destroy (ADR-055 §5). `Samen.Schema.Version` records, per table group, whether the component
  CREATED it or ADOPTED it from the host's own migrations.

    * a group recorded `adopted`, or not recorded at all, is never dropped (a missing record is read as the safe answer);
    * a created group is dropped when its tables are empty;
    * a created group with rows is dropped only when `SAMEN_SCHEMA_ALLOW_DATA_LOSS=1` is set in the environment of the
      process running the rollback. Never a migration option: a file in the repository is not a decision made at the
      moment of the rollback;
    * a non-empty `aud_chain` is never dropped, consent or not: its history is the evidence, so restore a backup instead.

  Refusals raise `Samen.Schema.RollbackRefused` before anything is queued, so nothing is changed.
  """

  alias Samen.Schema.{Ctx, RollbackRefused}

  @consent "SAMEN_SCHEMA_ALLOW_DATA_LOSS"
  @chain "aud_chain"

  @doc "The environment variable that consents to a rollback destroying rows."
  @spec consent_variable() :: String.t()
  def consent_variable, do: @consent

  @doc "`groups` (`[{name_atom, [table]}]`) narrowed to the ones this component created, after the data checks; raises when refused."
  @spec created!(Ctx.t(), keyword([String.t()])) :: keyword([String.t()])
  def created!(%Ctx{} = ctx, groups) do
    created = for {group, tables} <- groups, Map.get(ctx.groups, Atom.to_string(group)) == "created", do: {group, tables}
    held = for {_group, tables} <- created, table <- tables, rows?(ctx, table), do: table

    cond do
      @chain in held ->
        raise RollbackRefused,
          message:
            "Samen.Schema: refusing to drop aud_chain, which holds audit history. The chain is never dropped by a rollback, " <>
              "with or without consent; restore the database from a backup instead (point-in-time recovery). Nothing was changed."

      held != [] and System.get_env(@consent) != "1" ->
        raise RollbackRefused,
          message:
            "Samen.Schema: rolling back would drop tables that hold rows: #{Enum.join(held, ", ")}. Nothing was changed. " <>
              "If that is intended, run the rollback again with #{@consent}=1 in its environment " <>
              "(consent is never read from the migration file)."

      true ->
        created
    end
  end

  defp rows?(ctx, table) do
    MapSet.member?(ctx.existing, table) and
      match?(%{rows: [[true]]}, ctx.repo.query!("SELECT EXISTS (SELECT 1 FROM #{table})"))
  end
end
