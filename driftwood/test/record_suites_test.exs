defmodule Driftwood.RecordSuitesTest do
  @moduledoc """
  Driftwood uses the framework's Work, Calendar, Docs, Tags, Locations and Analytics on the tables its own mounts made (ADR-058). The rows
  are written here as SQL, with the column names those tables always had, and read through the framework's modules.
  """
  use Driftwood.ApiCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert

  alias Samen.Schema.Status
  alias Samen.Scopes.{Analytics, Calendar, Docs, Locations, Tags, Work}
  alias Samen.Web.ObjectRef.Catalog
  alias Samen.Web.Mount

  @street "7 Canary Quay"
  @address %{line1: @street, city: "Rotterdam", country: "nl"}

  setup do
    {:ok, org: Ash.UUID.generate()}
  end

  defp actor(org, role \\ :member), do: %{id: Ash.UUID.generate(), org_id: org, role: role, kind: :tenant, plane: :tenant}

  defp stored_task(org, title) do
    [[id]] = Repo.query!("INSERT INTO dwt_task (dwt_title, dwt_org_id, dwt_inserted_at, dwt_updated_at) VALUES ($1, $2, now(), now()) RETURNING dwt_id", [title, Ecto.UUID.dump!(org)]).rows
    Ecto.UUID.load!(id)
  end

  test "the app starts on the version that has the suites, and each uses the table it had" do
    assert {:ok, %{have: 11, need: 11}} = Status.check(Repo)

    tables = %{
      Work.Project => "dwp_project", Work.Task => "dwt_task", Calendar.Event => "fce_event", Docs.Doc => "fdd_doc", Docs.Note => "fdn_note",
      Tags.Tag => "ftt_tag", Tags.Tagging => "tft_tagging", Locations.Location => "fll_location", Analytics.ProductEvent => "fae_product_event"
    }

    for {module, table} <- tables do
      assert Samen.Catalog.table_name(module) == table
      assert Repo.query!("SELECT tam_resource FROM tam_table WHERE tam_table_name = $1", [table]).rows == [[inspect(module)]]
      refute Code.ensure_loaded?(Samen.Suite.Names.names_of(module) |> List.last() |> List.wrap() |> Module.concat())
    end
  end

  test "a row of before is one of its organisation's tasks, and of no other's", %{org: org} do
    id = stored_task(org, "Call the driver")
    assert %Work.Task{title: "Call the driver", status: :pending} = Ash.get!(Work.Task, id, actor: actor(org))
    assert {:error, _} = Ash.get(Work.Task, id, actor: actor(Ash.UUID.generate()))
  end

  test "a page mounted under the name of before, and a reference kept in a row, find the framework's resource", %{org: org} do
    mount = Mount.new(:work, Driftwood.Work, Repo)
    assert Mount.resource(mount, Task) == Work.Task
    assert Catalog.resource_for(mount, "work.task") == {:ok, Work.Task}
    assert Catalog.resource_for(Mount.new(:crm, Samen.Scopes.Crm, Repo), "docs.doc") == {:ok, Docs.Doc}
    assert Samen.ObjectKey.key_for(Tags.Tag) == "tags.tag"

    # the tag of a freight record: the app's own resource, found from the framework's Tags
    id = stored_task(org, "Call the driver")
    tag = Tags.Tag |> Ash.Changeset.for_create(:create, %{name: "detention", org_id: org}, actor: actor(org)) |> Ash.create!()
    attach = &(Tags.Tagging |> Ash.Changeset.for_create(:create, %{org_id: org, tag_id: tag.id, subject_key: "work.task", subject_id: &1}, actor: actor(org)) |> Ash.create())
    assert {:ok, _} = attach.(id)
    assert {:error, _} = attach.(stored_task(Ash.UUID.generate(), "Not theirs"))
  end

  test "archiving a task takes its subtasks along: the app holds the one dispatch of the suite's signals", %{org: org} do
    parent = stored_task(org, "Load")
    child = stored_task(org, "Weigh")
    Repo.query!("UPDATE dwt_task SET dwt_parent_id = $1 WHERE dwt_id = $2", [Ecto.UUID.dump!(parent), Ecto.UUID.dump!(child)])
    Work.Task |> Ash.get!(parent, actor: actor(org, :admin)) |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor(org, :admin)) |> Ash.destroy!()
    assert [[true]] = Repo.query!("SELECT dwt_archived_at IS NOT NULL FROM dwt_task WHERE dwt_id = $1", [Ecto.UUID.dump!(child)]).rows

    # a release refuses one module in two apps, and a library's own copy would lack the app's listeners
    file = ~c"Elixir.Ash.Signals.Dispatch.Samen.Scopes.Work.Task.Archival.beam"
    assert [home] = for(dir <- :code.get_path(), File.exists?(Path.join(dir, file)), do: List.to_string(dir))
    assert home =~ "/driftwood/ebin"
    assert [%{resource: Work.Task}] = Ash.Signals.Registry.listeners(Work.Task.Archival, :archived)
  end

  describe "the address of a location" do
    setup %{org: org} do
      location = Locations.Location |> Ash.Changeset.for_create(:create, %{name: "Yard", address: @address, org_id: org}, actor: actor(org)) |> Ash.create!()
      loaded = Locations.Location |> Ash.Query.ensure_selected([:address]) |> Ash.read!(actor: actor(org)) |> Enum.find(&(&1.id == location.id))
      {:ok, location: loaded}
    end

    test "green: the organisation reads it in clear, from a token in the column", %{location: location} do
      clear = resolve_on_plane(location, Locations.Location, :tenant, repo: Repo).address
      refute match?(%Samen.Masked{}, clear)
      assert to_string(clear) =~ @street
      assert [["vt_" <> _]] = Repo.query!("SELECT fll_address FROM fll_location WHERE fll_id = $1", [Ecto.UUID.dump!(location.id)]).rows
    end

    test "red: an operator without a grant gets the mask, never the value or a token", %{location: location} do
      masked = resolve_on_plane(location, Locations.Location, :operator, repo: Repo).address
      assert_plane_masked!(masked)
      assert_masked_dom!("<td>#{masked}</td>", [@street])
      refute_vault_token(to_string(masked))
    end

    test "sabotage twin: the plane decides, and a leaked value is detected", %{location: location} do
      clear = resolve_on_plane(location, Locations.Location, :tenant, repo: Repo).address
      assert_leak_detected!("<td>#{clear}</td>", @street)
      refute to_string(resolve_on_plane(location, Locations.Location, :operator, repo: Repo).address) =~ "Canary"
    end
  end
end
