defmodule Samen.Web.Work.People do
  @moduledoc false
  # The people a task can be given to, and the name of the one who has it. Who belongs to the organization comes from the
  # membership resource the app names (`Samen.Identity.ActiveMember`); an app that names none has a task form without the field.
  #
  # Names and addresses are protected values: every read here runs as the acting person and is resolved on their plane
  # (`Samen.Api.PiiResolution`): clear for the people of the organization, masked for support.
  require Ash.Query

  alias Samen.Identity.ActiveMember
  alias Samen.Web.Operator.Live, as: Render
  alias Samen.Web.Reads.Guard

  @most 200

  # `[{name, user_id}]` of the active members, by name; `[]` when the app names no membership resource or the read failed.
  def options(mount, scope) do
    with {membership, user} <- resources(),
         {:ok, people} <- Guard.run(:work_people, scope, fn -> read(mount, scope, membership, user) end) do
      people |> Enum.map(&{to_string(label(&1)), &1.id}) |> Enum.sort_by(fn {name, _id} -> String.downcase(name) end)
    else
      _ -> []
    end
  end

  # What the page shows for the person `id`: a name, `••••` on the plane of support, or `nil` when nobody can be named.
  def shown(_mount, _scope, nil), do: nil

  def shown(mount, scope, id) do
    with {_membership, user} <- resources(),
         {:ok, [person | _]} <- Guard.run(:work_person, scope, fn -> users(mount, scope, user, [id]) end) do
      label(person)
    else
      _ -> nil
    end
  end

  defp resources do
    with seam when is_atom(seam) and not is_nil(seam) <- ActiveMember.seam(),
         true <- Ash.Resource.Info.resource?(seam),
         %{destination: user} <- Ash.Resource.Info.relationship(seam, :user) do
      {seam, user}
    else
      _ -> nil
    end
  end

  defp read(mount, scope, membership, user) do
    ids =
      membership
      |> Ash.Query.filter(status == "active")
      |> Ash.Query.ensure_selected([:user_id])
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.limit(@most)
      |> Ash.read!(scope: scope)
      |> Enum.map(& &1.user_id)

    users(mount, scope, user, ids)
  end

  defp users(mount, scope, user, ids) do
    user
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.ensure_selected([:id, :org_id, :handle, :full_name, :emails])
    |> Ash.Query.limit(@most)
    |> Ash.read!(scope: scope)
    |> Samen.Api.PiiResolution.resolve(user, scope.actor, repo: mount.repo)
  end

  # Somebody who was invited and has not filled in their profile has no name yet: then their address says who it is.
  defp label(%{full_name: nil, handle: handle}) when is_binary(handle) and handle != "", do: handle
  defp label(%{full_name: nil, emails: emails}), do: Render.render_email(emails)
  defp label(%{full_name: name}), do: Render.render_name(name)
end
