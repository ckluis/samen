defmodule Samen.Policy.OutsideOperatorPlane do
  @moduledoc false
  # True for every actor that is not one of the operator plane's own: the condition of the forbid-only policy
  # `Samen.Transformers.SuiteReadRights` puts first on a resource marked `operator_plane: true`.
  #
  # The operator plane acts as an operator (`Samen.OperatorPlane.Actor`), as the fleet's administrator
  # (`Samen.Fleet.AdminActor`), as a product that reports its heartbeat (`Samen.Fleet.HeartbeatActor`) or as the reader of totals
  # (`Samen.Aggregate.Actor`). A person of an organization is none of them, whatever the role; an impersonating operator acts as a
  # member of the organization and is none of them either.
  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "an actor that is not one of the operator plane"

  @impl true
  def match?(actor, _context, _opts), do: {:ok, not operator_plane?(actor)}

  defp operator_plane?(%Samen.OperatorPlane.Actor{}), do: true

  defp operator_plane?(actor),
    do: Samen.Fleet.AdminActor.admin_actor?(actor) or Samen.Fleet.HeartbeatActor.heartbeat_actor?(actor) or Samen.Aggregate.Actor.aggregate?(actor)
end
