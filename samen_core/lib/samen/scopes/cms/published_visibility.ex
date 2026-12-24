defmodule Samen.Scopes.Cms.PublishedVisibility do
  @moduledoc """
  Who a published post is for is an admin's decision, like publishing it: the public help pages show a post that is published and public.

  A change of `visibility` on a post whose stored status is `:published` needs an actor of at least the admin role. While the post is
  a draft, whoever may edit it may choose. Framework code that writes without an actor is not asked.
  """
  use Ash.Resource.Change

  alias Ash.Changeset
  alias Samen.Scope.Role

  @impl true
  def change(changeset, _opts, context) do
    if Changeset.changing_attribute?(changeset, :visibility) and not decides?(context.actor),
      do: Changeset.before_action(changeset, &refuse_published/1),
      else: changeset
  end

  defp decides?(nil), do: true
  defp decides?(actor), do: Role.at_least?(Map.get(actor, :role), :admin)

  defp refuse_published(changeset) do
    if Samen.Policy.StoredRow.lock(changeset, [:status]).status == :published,
      do: Changeset.add_error(changeset, field: :visibility, message: "of a published post is changed by an admin"),
      else: changeset
  end
end
