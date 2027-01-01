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

  # `{:ok, [{name, user_id}]}` of the active members, by name, none when the app names no membership resource; `{:error, _}` when the read failed.
  def options(mount, scope) do
    Guard.run(:work_people, scope, fn ->
      resources()
      |> read(mount, scope)
      |> Enum.map(&{to_string(label(&1)), &1.id})
      |> Enum.sort_by(fn {name, _id} -> String.downcase(name) end)
    end)
  end

  # What the page shows for the person `id`: `{:ok, name}`, `••••` on the plane of support and `nil` when nobody can be named, or `{:error, _}`
  # when the read failed.
  def shown(_mount, _scope, nil), do: {:ok, nil}

  def shown(mount, scope, id) do
    Guard.run(:work_person, scope, fn ->
      case resources() do
        {_membership, user} -> mount |> users(scope, user, [id]) |> Enum.map(&label/1) |> List.first()
        nil -> nil
      end
    end)
  end

  defp resources do
    seam = ActiveMember.seam()
    user = if is_atom(seam) and not is_nil(seam) and Ash.Resource.Info.resource?(seam), do: Ash.Resource.Info.relationship(seam, :user)
    if user, do: {seam, user.destination}
  end

  defp read(nil, _mount, _scope), do: []

  defp read({membership, user}, mount, scope) do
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
