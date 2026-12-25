defmodule Samen.Policy.OperatorFieldRefused do
  @moduledoc false
  # The condition of the policy on operator-written fields (`Samen.Transformers.OperatorFieldsRules`): true ONLY for a create or
  # update that sets such a field without the operator's authority.
  #
  # The authority is `context: %{samen_operator_write: true}`, which a console sets after it checked the operator's write role, the
  # same marker as `Samen.Policy.OperatorConsoleWrite`. The plane of the actor is not enough: it does not say which role the
  # operator has. A write with `authorize?: false` is the app's own code and is never asked.
  #
  # A create that leaves the field empty does not set it. An update that empties it does.
  use Ash.Policy.SimpleCheck

  alias Samen.OperatorFields

  @impl true
  def describe(_opts), do: "a field that only the operator writes is set without the operator's authority"

  @impl true
  def match?(_actor, %{changeset: %Ash.Changeset{context: %{samen_operator_write: true}}}, _opts), do: {:ok, false}

  def match?(_actor, %{changeset: %Ash.Changeset{} = changeset}, _opts),
    do: {:ok, changeset.resource |> OperatorFields.operator_written() |> Enum.any?(&sets?(changeset, &1))}

  def match?(_actor, _context, _opts), do: {:ok, false}

  defp sets?(changeset, name) do
    case OperatorFields.written(changeset, name) do
      {:ok, nil} -> changeset.action_type != :create
      {:ok, _value} -> true
      :error -> false
    end
  end
end
