defmodule Samen.Policy.AccountOfOperator do
  @moduledoc """
  Check for what the operator console does to an account (`Identity.Org :suspend`, `:resume` and `:name_plan`): the organization is one
  of the console's accounts. It is filed under the actor's own organization, or under none (somebody signed it up), and it is not the actor's own.

  Fail closed: no actor, an actor without an organization, or a request that changes no stored row is refused.
  """
  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "the organization is an account of the actor's organization, and not that organization itself"

  @impl true
  def match?(%{org_id: operator}, %{changeset: %Ash.Changeset{data: %{id: id, org_id: filed}}}, _opts) when is_binary(operator) and is_binary(id),
    do: {:ok, id != operator and filed in [nil, operator]}

  def match?(_actor, _context, _opts), do: {:ok, false}
end
