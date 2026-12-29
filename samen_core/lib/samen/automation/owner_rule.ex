defmodule Samen.Automation.OwnerRule do
  @moduledoc false
  # Nobody saves a workflow that acts with more rights than they hold (ADR-039 §4.5).
  #
  # A run acts as the workflow's owner, with the role the owner holds then. So the person who names an owner, or changes
  # what an owned workflow does, needs a role at least as high as that owner's:
  #
  #   * naming yourself is always allowed;
  #   * another person must be an active member of the organisation, with a role no higher than yours;
  #   * changing the steps, the conditions or the trigger is judged against the owner the workflow has. An owner who is no
  #     longer a member grants nothing (their runs are skipped), so such a workflow can be repaired by any admin;
  #   * a name or a pause is not judged: stopping a workflow is open to every person who may write it.
  #
  # A membership that cannot be looked up is refused, never assumed. A write without an actor (`authorize?: false`, the
  # system's own) is not judged.
  use Ash.Resource.Validation

  alias Samen.Identity.ActiveMember
  alias Samen.Scope.Role

  @what_it_does [:steps, :conditions, :resource_key, :event, :trigger_kind, :schedule_cron, :schedule_time_zone, :next_fire_at]

  @impl true
  def validate(changeset, _opts, %{actor: %{} = actor}) do
    owner_id = Ash.Changeset.get_attribute(changeset, :owner_id)
    names_owner? = Ash.Changeset.changing_attribute?(changeset, :owner_id)

    cond do
      is_nil(owner_id) or owner_id == Map.get(actor, :id) -> :ok
      names_owner? -> judge(owner_id, actor, :naming)
      Enum.any?(@what_it_does, &Ash.Changeset.changing_attribute?(changeset, &1)) -> judge(owner_id, actor, :changing)
      true -> :ok
    end
  end

  def validate(_changeset, _opts, _no_actor), do: :ok

  defp judge(owner_id, actor, act) do
    case ActiveMember.resolve(to_string(owner_id), to_string(Map.get(actor, :org_id))) do
      {:ok, %Samen.Scope{actor: %{role: role}}} ->
        if Role.rank(role) <= Role.rank(Map.get(actor, :role)),
          do: :ok,
          else: refuse("the workflow's owner has a higher role than yours, and the workflow acts with their rights")

      {:error, :not_authorized} when act == :changing ->
        :ok

      {:error, :not_authorized} ->
        refuse("the workflow's owner must be an active member of this organisation")

      {:error, _unresolvable} ->
        refuse("the owner's membership could not be checked; nothing was saved")
    end
  end

  defp refuse(message), do: {:error, field: :owner_id, message: message}
end
