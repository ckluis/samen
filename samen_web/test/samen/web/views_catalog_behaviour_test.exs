defmodule Samen.Web.ViewsCatalogBehaviourTest do
  @moduledoc """
  Catalog text for the Views scope, pinned to behaviour. No demo, driftwood or pawchart resource mounts
  the Views scope, so the live catalog sentences are read from the samen_web test host's `SavedView`
  (`Samen.Catalog.Meaning`, the reader the catalog dump uses) and run beside the real actions: the policy
  stack on the resource and the `Samen.Web.SavedViews` helpers. Every RED step pairs with a CONTROL.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Catalog.Meaning
  alias Samen.Web.ListState
  alias Samen.Web.SavedViews
  alias Samen.Web.SavedViews.Whitelist
  alias Samen.WebTest.Crm.Person
  alias Samen.WebTest.Views.SavedView

  defp described(field), do: Meaning.fields(SavedView)[field].description
  defp resource_text, do: Meaning.table(SavedView).description

  defp uid, do: Ash.UUID.generate()

  defp whitelist do
    Whitelist.new(Person,
      sortable: [:display_name, :full_name],
      filter_fields: [:display_name, :emails],
      groupable: [:job_title],
      columns: [:display_name, :full_name]
    )
  end

  defp actor(org, user, role), do: %{id: user, org_id: org, role: role, kind: :tenant, plane: :tenant, verified?: true}

  defp create(attrs, actor) do
    SavedView |> Ash.Changeset.for_create(:create, attrs, actor: actor) |> Ash.create(actor: actor)
  end

  test "SavedView policy: a view is private to its owner inside the organization, and writes need the member role" do
    assert resource_text() =~ "Reads and writes are limited to the actor's organization and to rows the actor owns, and writes need the member role"
    assert described("owner_id") =~ "Reads and writes see only rows whose owner_id is the acting user's id, so another user's view is invisible"
    assert described("owner_id") =~ "a create carrying someone else's id is refused"

    org = uid()
    user1 = uid()
    user2 = uid()
    attrs = fn owner -> %{org_id: org, owner_id: owner, name: "mine", surface: "crm.person"} end

    # RED: a viewer cannot write; CONTROL: a member can
    assert {:error, %Ash.Error.Forbidden{}} = create(attrs.(user1), actor(org, user1, :viewer))
    assert {:ok, view} = create(attrs.(user1), actor(org, user1, :member))

    # RED: a create carrying another user's id is refused; CONTROL: the owner's own id above succeeded
    assert {:error, %Ash.Error.Forbidden{}} = create(attrs.(user2), actor(org, user1, :member))

    # RED: another user in the same organization, and the same user id in another organization, see nothing
    assert [] = Ash.read!(SavedView, actor: actor(org, user2, :admin))
    assert [] = Ash.read!(SavedView, actor: actor(uid(), user1, :admin))

    # CONTROL: the owner reads it, even as a viewer (reads need no role), and can rename it
    assert [%{id: id}] = Ash.read!(SavedView, actor: actor(org, user1, :viewer))
    assert id == view.id
    assert {:ok, %{name: "renamed"}} = SavedViews.rename(SavedView, org, user1, view.id, "renamed")
    assert {:error, :not_found} = SavedViews.rename(SavedView, org, user2, view.id, "stolen")
  end

  test "SavedView name and surface: save refuses a blank name, and views are listed per surface" do
    assert described("name") =~ "Samen.Web.SavedViews.save refuses a name that is blank"
    assert described("surface") =~ "Samen.Web.SavedViews.list returns the views of one surface"

    org = uid()
    user = uid()
    save = fn attrs -> SavedViews.save(SavedView, org, user, attrs, whitelist()) end

    assert {:error, {:blank, :name}} = save.(%{name: "   ", surface: "crm.person"})
    assert {:ok, _} = save.(%{name: "My open deals", surface: "crm.person"})
    assert {:ok, _} = save.(%{name: "My open deals", surface: "support.ticket"})

    assert [%{surface: "crm.person"}] = SavedViews.list(SavedView, org, user, "crm.person")
    assert [%{surface: "support.ticket"}] = SavedViews.list(SavedView, org, user, "support.ticket")
  end

  test "SavedView params and view_type: a vault-routed sort, group or field filter is refused; a restore takes the kind from the column" do
    params = described("params")
    assert params =~ "Samen.Web.SavedViews.save refuses anything that sorts, groups or filters by a vault-routed field"
    assert params =~ "a restore checks every field again"
    assert described("view_type") =~ "takes the kind from this column and ignores any kind stored inside params"

    org = uid()
    user = uid()
    save = fn attrs -> SavedViews.save(SavedView, org, user, Map.merge(%{name: "v-#{System.unique_integer([:positive])}", surface: "crm.person"}, attrs), whitelist()) end

    # RED: vault-routed sort and structured filter are refused and nothing is stored
    assert {:error, {:vaulted_field, :full_name}} = save.(%{list_state: %ListState{sort: {:full_name, :asc}}})
    assert {:error, {:vaulted_field, :emails}} = save.(%{view_params: %{filters: %{emails: "a@example.test"}}})
    assert [] = SavedViews.list(SavedView, org, user, "crm.person")

    # CONTROL: the same calls on plain fields are accepted
    assert {:ok, _} = save.(%{list_state: %ListState{sort: {:display_name, :asc}}})
    assert {:ok, view} = save.(%{view_type: :board, view_params: %{group_by: :job_title}})

    # restore: the kind comes from the column even when the stored params claim another one
    {:ok, row} = SavedViews.get(SavedView, org, user, view.id)
    tampered = %{row | params: Map.put(row.params, "view_type", "gantt")}
    assert {:board, _state, _params} = SavedViews.apply(tampered, whitelist())
  end
end
