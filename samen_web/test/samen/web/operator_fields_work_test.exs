defmodule Samen.Web.OperatorFieldsWorkTest do
  @moduledoc """
  The operator's fields on the pages of Work: the "More fields" section of a task, the forms for a new task and a new project, as
  signed-in people of the organisation use them, and the three masking proofs of the vaulted field on the page.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert
  import Samen.WebTest.RoleHarness, only: [setup_accounts: 0, log_in: 1, live_socket: 4, live_socket: 5, event: 4]

  alias Samen.Scopes.Work.{Project, Task}
  alias Samen.Web.Work.{ProjectsLive, Reads, TaskLive, TasksLive}

  @secret "Canary Caller 7731"

  setup do
    people = setup_accounts()
    attrs = %{title: "Order tiles", org_id: people.org_id, x_contact: @secret, x_budget: "EUR 5000", x_stage: :first_visit}
    Map.put(people, :task, Task |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(authorize?: false))
  end

  defp open(ctx, role), do: ctx |> Map.fetch!(role) |> log_in() |> live_socket(TaskLive, "/work/tasks/:id", ctx.org_id, %{"id" => ctx.task.id})
  defp html(socket, view \\ TaskLive), do: render_html(view, socket.assigns)
  defp cell(html, name), do: Regex.run(~r/<dd class="field-#{name}"[^>]*>(.*?)<\/dd>/s, html) |> List.last() |> String.trim()
  defp form(html, id), do: Regex.run(~r/<form[^>]*id="#{id}".*?<\/form>/s, html) |> hd()
  defp all(resource, key, value), do: resource |> Ash.read!(authorize?: false) |> Enum.filter(&(Map.get(&1, key) == value))

  # the page as an operator who opened the organisation sees it
  defp operator_html(ctx) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(samen_mount: build_mount(:work, plane: :operator, target_org_id: ctx.org_id), samen_acting_as: true, org_id: ctx.org_id, return_to: nil)
    |> TaskLive.load(ctx.org_id, ctx.task.id)
    |> html()
  end

  describe "the page of a task" do
    test "green: the organisation reads every field, the vaulted one in clear", ctx do
      html = ctx |> open(:viewer) |> html()
      assert html =~ "More fields"
      assert cell(html, "x_budget") == "EUR 5000"
      assert cell(html, "x_stage") == "First visit"
      assert_plane_clear!(cell(html, "x_contact"), @secret)
      refute_vault_token(html)
    end

    test "red: the operator sees the mask for the vaulted one, never the value or a token", ctx do
      html = operator_html(ctx)
      assert cell(html, "x_budget") == "EUR 5000"
      assert cell(html, "x_contact") == mask()
      assert_masked_dom!(html, [@secret])
      refute_vault_token(html)
    end

    test "sabotage twin: the plane decides, and a leaked value is detected", ctx do
      assert_leak_detected!(ctx |> open(:member) |> html(), @secret)
      refute operator_html(ctx) =~ @secret
    end

    test "changing the status leaves the operator's fields as they are", ctx do
      html = event(TaskLive, "update_status", %{"status" => "completed"}, open(ctx, :member)) |> html()
      assert cell(html, "x_contact") == @secret
      assert [%{status: :completed, x_stage: :first_visit}] = all(Task, :title, "Order tiles")
    end
  end

  test "a list of tasks does not read the vaulted field", ctx do
    mount = build_mount(:work, [])
    page = Reads.tasks_page(mount, Samen.Web.Mount.scope(mount, ctx.org_id), %Samen.Web.ListState{})
    assert [task] = page.items
    assert task.title == "Order tiles"
    refute inspect(Map.get(task, :x_contact)) =~ "Canary"
  end

  test "the new-task form has the inputs a person may fill in, and saves them", ctx do
    socket = ctx.member |> log_in() |> live_socket(TasksLive, "/work", ctx.org_id)
    socket = event(TasksLive, "new_task", %{}, socket)
    form = form(html(socket, TasksLive), "new-task-form")
    assert form =~ ~s(name="form[x_contact]")
    assert form =~ ~s(name="form[x_stage]")
    refute form =~ "x_budget"
    assert socket.assigns.new_form.source.source.context.samen_person_write

    event(TasksLive, "save_new", %{"form" => %{"title" => "Measure", "x_stage" => "follow_up", "x_contact" => " "}}, socket)
    assert [%{x_stage: :follow_up, x_contact: nil}] = all(Task, :title, "Measure")

    # the operator's field, put into the request by hand, is refused with the whole save
    event(TasksLive, "save_new", %{"form" => %{"title" => "Forged", "x_budget" => "EUR 900000"}}, socket)
    assert all(Task, :title, "Forged") == []
  end

  test "the new-project form has the inputs, and saves them", ctx do
    socket = ctx.member |> log_in() |> live_socket(ProjectsLive, "/work/projects", ctx.org_id)
    socket = event(ProjectsLive, "new_project", %{}, socket)
    assert form(html(socket, ProjectsLive), "new-project-form") =~ ~s(name="form[x_client_code]")
    assert socket.assigns.new_form.source.source.context.samen_person_write

    event(ProjectsLive, "save_new", %{"form" => %{"name" => "Roof", "x_client_code" => "K-17"}}, socket)
    assert [%{x_client_code: "K-17"}] = all(Project, :name, "Roof")
  end
end
