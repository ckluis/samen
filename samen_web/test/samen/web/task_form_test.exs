defmodule Samen.Web.TaskFormTest do
  @moduledoc """
  The form of a task, as signed-in people of an organization use it: a due time in their own time zone, a person, a description; on the
  page of a task its edit window and the one for a new subtask. And the way from the tree and the timeline to a task.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert
  import Samen.WebTest.RoleHarness, only: [setup_accounts: 0, log_in: 1, live_socket: 5, event: 4]

  alias Samen.Scopes.Work.Task
  alias Samen.Web.Work.{People, TaskLive, TasksLive, TaskTreeLive, TimelineLive}
  alias Samen.WebTest.SpineAccounts

  setup do
    people = setup_accounts()
    task = Task |> Ash.Changeset.for_create(:create, %{title: "Order tiles", org_id: people.org_id}) |> Ash.create!(authorize?: false)
    Map.put(people, :task, task)
  end

  defp open(ctx, role, view, path, extra \\ %{}), do: ctx |> Map.fetch!(role) |> log_in() |> live_socket(view, path, ctx.org_id, extra)
  defp page(ctx, role), do: open(ctx, role, TaskLive, "/work/tasks/:id", %{"id" => ctx.task.id})
  defp inbox(ctx, role), do: open(ctx, role, TasksLive, "/work")
  defp html(socket, view \\ TaskLive), do: render_html(view, socket.assigns)
  defp stored(ctx, title), do: Task |> Ash.Query.ensure_selected([:org_id, :title, :body, :due_at, :owner_id, :parent_id]) |> Ash.read!(authorize?: false) |> Enum.find(&(&1.org_id == ctx.org_id and &1.title == title))
  defp id_of(ctx, role), do: SpineAccounts.user_id(Map.fetch!(ctx, role), ctx.org_id)

  defp in_zone(zone) do
    before = Samen.TimeZones.current()
    Samen.TimeZones.put(zone)
    on_exit(fn -> Samen.TimeZones.put(before) end)
  end

  defp operator(ctx, view) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(samen_mount: build_mount(:work, plane: :operator, target_org_id: ctx.org_id), samen_acting_as: true, org_id: ctx.org_id, return_to: nil)
    |> view.load(ctx.org_id, ctx.task.id)
  end

  describe "a new task" do
    test "is given a description, a person and a due time typed in the reader's own zone", ctx do
      page = inbox(ctx, :member)
      # opening a page sets the zone of its organization
      in_zone("America/New_York")
      socket = event(TasksLive, "new_task", %{}, page)
      html = html(socket, TasksLive)
      assert html =~ ~s(name="form[body]") and html =~ ~s(type="datetime-local") and html =~ ~s(name="form[owner_id]")
      assert html =~ ~s(value="#{id_of(ctx, :viewer)}")

      params = %{"title" => "Call the tiler", "body" => "About the grout", "due_at" => "2027-02-01T09:30", "owner_id" => id_of(ctx, :viewer), "_local" => ["due_at"]}
      event(TasksLive, "save_new", %{"form" => params}, socket)

      task = stored(ctx, "Call the tiler")
      assert task.body == "About the grout"
      assert task.owner_id == id_of(ctx, :viewer)
      assert DateTime.compare(task.due_at, ~U[2027-02-01 14:30:00Z]) == :eq
    end

    test "needs neither a due time nor a person", ctx do
      socket = TasksLive |> event("new_task", %{}, inbox(ctx, :member))
      event(TasksLive, "save_new", %{"form" => %{"title" => "Plain", "due_at" => "", "owner_id" => "", "_local" => ["due_at"]}}, socket)
      assert %{due_at: nil, owner_id: nil} = stored(ctx, "Plain")
    end

    test "cannot be given to somebody of another organization, and their name is not offered", ctx do
      stranger = SpineAccounts.register!()
      socket = TasksLive |> event("new_task", %{}, inbox(ctx, :member))
      refute html(socket, TasksLive) =~ stranger.user.id
      socket = event(TasksLive, "save_new", %{"form" => %{"title" => "For a stranger", "owner_id" => stranger.user.id}}, socket)
      refute stored(ctx, "For a stranger")
      assert socket.assigns.show_new
    end
  end

  defp options(scope) do
    {:ok, people} = People.options(build_mount(:work), scope)
    people
  end

  describe "the people of the list" do
    test "a list that could not be read is said to be so, and the person of the task stays", ctx do
      ctx.task |> Ash.Changeset.for_update(:update, %{owner_id: id_of(ctx, :owner)}, authorize?: false) |> Ash.update!()
      socket = TaskLive |> event("edit_task", %{}, page(ctx, :member)) |> Phoenix.Component.assign(people: {:error, :unavailable}, person: {:error, :unavailable})
      html = html(socket)
      assert html =~ ~s(id="task-people-failed") and html =~ "The name could not be read right now."
      refute html =~ ~s(name="form[owner_id]")
      event(TaskLive, "save_form", %{"form" => %{"title" => "Renamed"}}, socket)
      assert stored(ctx, "Renamed").owner_id == id_of(ctx, :owner)
    end

    test "are the active members alone, by name", ctx do
      SpineAccounts.suspend!(ctx.viewer, ctx.org_id)
      scope = page(ctx, :member).assigns.acting_scope
      ids = for {_name, id} <- options(scope), do: id
      assert Enum.sort(ids) == Enum.sort(for role <- [:owner, :admin, :member], do: id_of(ctx, role))

      # who was invited and has no name yet is shown by their address
      assert Enum.sort(for {name, _id} <- options(scope), do: name) == Enum.sort(["Ada Lovelace", ctx.admin.email, ctx.member.email])
    end

    test "there is no list, and no field, in an app that names no memberships", ctx do
      seam = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
      socket = page(ctx, :member)
      Application.delete_env(:samen_core, Samen.Identity.ActiveMember)
      on_exit(fn -> Application.put_env(:samen_core, Samen.Identity.ActiveMember, seam) end)
      assert options(socket.assigns.acting_scope) == []
      html = TaskLive |> event("edit_task", %{}, socket) |> html()
      assert html =~ ~s(name="form[title]")
      refute html =~ ~s(name="form[owner_id]")
    end
  end

  describe "the page of a task" do
    test "edits the task, and shows its person and its description", ctx do
      socket = TaskLive |> event("edit_task", %{}, page(ctx, :member))
      assert html(socket) =~ "Edit task" and html(socket) =~ ~s(value="Order tiles")
      socket = event(TaskLive, "save_form", %{"form" => %{"title" => "Order more tiles", "body" => "Two boxes", "owner_id" => id_of(ctx, :admin)}}, socket)
      assert socket.assigns.form == nil
      html = html(socket)
      assert html =~ "Order more tiles" and html =~ "Two boxes" and html =~ ctx.admin.email
      assert stored(ctx, "Order more tiles").owner_id == id_of(ctx, :admin)
    end

    test "a person who is no longer in the list keeps the task when something else is changed", ctx do
      left = id_of(ctx, :admin)
      ctx.task |> Ash.Changeset.for_update(:update, %{owner_id: left}, authorize?: false) |> Ash.update!()
      SpineAccounts.suspend!(ctx.admin, ctx.org_id)
      html = TaskLive |> event("edit_task", %{}, page(ctx, :member)) |> html()
      assert html =~ "Somebody who is not in this list"
      assert html =~ ~r/<option[^>]*(selected[^>]*value="#{left}"|value="#{left}"[^>]*selected|selected value="#{left}")/
    end

    test "makes a subtask under this task, whatever the form says", ctx do
      other = Task |> Ash.Changeset.for_create(:create, %{title: "Other", org_id: ctx.org_id}) |> Ash.create!(authorize?: false)
      socket = TaskLive |> event("new_subtask", %{}, page(ctx, :member))
      assert html(socket) =~ "New subtask"
      socket = event(TaskLive, "save_form", %{"form" => %{"title" => "Measure", "parent_id" => other.id}}, socket)
      assert stored(ctx, "Measure").parent_id == ctx.task.id
      assert [%{title: "Measure"}] = socket.assigns.subtasks
    end

    test "an edit cannot move the task under another one", ctx do
      other = Task |> Ash.Changeset.for_create(:create, %{title: "Other", org_id: ctx.org_id}) |> Ash.create!(authorize?: false)
      socket = TaskLive |> event("edit_task", %{}, page(ctx, :member))
      event(TaskLive, "save_form", %{"form" => %{"title" => "Kept", "parent_id" => other.id}}, socket)
      assert stored(ctx, "Kept").parent_id == nil
    end

    test "a viewer has neither button, and the events do nothing for them", ctx do
      assert html(page(ctx, :member)) =~ ~s(id="edit-task")
      socket = page(ctx, :viewer)
      refute html(socket) =~ ~s(id="edit-task")
      refute html(socket) =~ ~s(id="new-subtask")
      for name <- ["edit_task", "new_subtask"], do: assert(event(TaskLive, name, %{}, socket).assigns.form == nil)
      event(TaskLive, "save_form", %{"form" => %{"title" => "By a viewer"}}, socket)
      refute stored(ctx, "By a viewer")
    end
  end

  describe "the person's name on the page" do
    setup ctx do
      ctx.task |> Ash.Changeset.for_update(:update, %{owner_id: id_of(ctx, :owner)}, authorize?: false) |> Ash.update!()
      :ok
    end

    defp person(html), do: Regex.run(~r/id="task-person">.*?<\/span>(.*?)<\/div>/s, html) |> List.last() |> String.trim()

    test "green: in clear for the organization", ctx do
      html = html(page(ctx, :viewer))
      assert_plane_clear!(person(html), "Ada Lovelace")
      refute_vault_token(html)
    end

    test "red: masked for support, never the name or a token", ctx do
      html = ctx |> operator(TaskLive) |> html()
      assert person(html) == mask()
      assert_masked_dom!(html, ["Ada", "Lovelace"])
      refute_vault_token(html)
    end

    test "sabotage twin: the plane decides, and a leaked name is detected", ctx do
      assert_leak_detected!(html(page(ctx, :member)), "Lovelace")
      refute ctx |> operator(TaskLive) |> html() =~ "Lovelace"
    end
  end

  test "the tree and the timeline lead to the task", ctx do
    href = "/work/tasks/#{ctx.task.id}?org=#{ctx.org_id}"
    assert ctx |> open(:viewer, TaskTreeLive, "/work/tree") |> html(TaskTreeLive) =~ ~r/<a href="#{Regex.escape(href)}"[^>]*id="tree-task-#{ctx.task.id}"/
    assert ctx |> open(:viewer, TimelineLive, "/work/timeline") |> html(TimelineLive) =~ ~r/<a href="#{Regex.escape(href)}"[^>]*id="task-bar-#{ctx.task.id}"/
  end
end
