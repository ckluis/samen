defmodule Samen.Scopes.Cms.PublishedVisibility do
  @moduledoc false
  # What a published page or post says, and who it is for, is an admin's decision, like publishing it.
  #
  #     change({Samen.Scopes.Cms.PublishedVisibility, fields: [:title, :body]}, on: [:update])
  #
  # A change of one of `fields` (`:visibility` alone by default) on a record whose stored status is `:published` needs an actor of at
  # least the admin role. Anybody who may edit goes on once an admin has unpublished it: while it is a draft, whoever may edit it may
  # choose. Framework code that writes without an actor is not asked.
  use Ash.Resource.Change

  alias Ash.Changeset
  alias Samen.Scope.Role

  @impl true
  def change(changeset, opts, context) do
    changed = Enum.filter(opts[:fields] || [:visibility], &Changeset.changing_attribute?(changeset, &1))

    if changed != [] and not decides?(context.actor),
      do: Changeset.before_action(changeset, &refuse_published(&1, changed)),
      else: changeset
  end

  defp decides?(nil), do: true
  defp decides?(actor), do: Role.at_least?(Map.get(actor, :role), :admin)

  defp refuse_published(changeset, changed) do
    if Samen.Policy.StoredRow.lock(changeset, [:status]).status == :published,
      do: Enum.reduce(changed, changeset, &Changeset.add_error(&2, field: &1, message: message(&1))),
      else: changeset
  end

  defp message(:visibility), do: "of a published post is changed by an admin"
  defp message(_field), do: "of a published text is changed by an admin; or unpublish it first"
end
