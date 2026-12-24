defmodule Samen.Web.AutomationStartOnTest do
  @moduledoc """
  "Start a workflow" on the page of a record (`Samen.Web.Automation.StartOn`, ADR-061 §6): the company page, the contact page and
  the record screen, each opened by a real login with the page's real lifecycle.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Web.CRM.{CompanyLive, ContactLive}
  alias Samen.Web.Records.IndexLive
  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.WebTest.Automation.{Run, Workflow}
  alias Samen.WebTest.Crm.{Company, Person}
  alias Samen.WebTest.Records.Item
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  setup do
    R.wire!()
    ctx = H.setup_accounts()
    company = Company |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, name: "Probe Co"}, authorize?: false) |> Ash.create!()
    item = Item |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, name: "probe-item"}, authorize?: false) |> Ash.create!()

    pages = [
      {CompanyLive, "/crm/companies/:id", Company, company, %{"id" => company.id}},
      {ContactLive, "/crm/contacts/:id", Person, R.person!(ctx.org_id), nil},
      {IndexLive, "/records", Item, item, %{"focus" => item.id}}
    ]

    Map.merge(ctx, %{pages: Enum.map(pages, fn {view, path, resource, record, params} -> {view, path, resource, record, params || %{"id" => record.id}} end)})
  end

  defp by_hand!(ctx, resource, attrs \\ %{}) do
    steps = [%{"key" => "pause", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 60}, "outcomes" => [R.out("done", "end")]}]
    R.workflow!(ctx.org_id, SpineAccounts.user_id(ctx.owner, ctx.org_id), steps, Map.merge(%{name: "Call them back", resource_key: inspect(resource)}, attrs))
  end

  defp login(ctx, role), do: H.log_in(Map.fetch!(ctx, role))
  defp open(ctx, login, {view, path, _resource, _record, params}), do: H.open_socket(login, view, path, ctx.org_id, params)
  defp html({view, _, _, _, _}, socket), do: render_html(view, socket.assigns)
  defp start({view, _, _, _, _}, socket, wf), do: H.live_event(view, "start_workflow", %{"workflow" => wf.id}, socket)

  defp runs(wf) do
    R.drain()
    Run |> Ash.Query.filter(workflow_id == ^wf.id) |> Ash.Query.ensure_selected([:subject_ref, :started_by, :state]) |> Ash.read!(authorize?: false)
  end

  test "an admin starts the workflow on the record that is shown, on each page", ctx do
    login = login(ctx, :admin)

    for {_view, _path, resource, record, _params} = page <- ctx.pages do
      wf = by_hand!(ctx, resource)
      socket = open(ctx, login, page)
      assert html(page, socket) =~ ~s(id="start-on-form")
      assert html(page, socket) =~ ~s(<label for="start-on-workflow")

      # A record named by the event is not listened to.
      socket = H.live_event(elem(page, 0), "start_workflow", %{"workflow" => wf.id, "record_id" => Ash.UUID.generate(), "id" => Ash.UUID.generate()}, socket)
      assert html(page, socket) =~ "The workflow was started: Call them back."
      assert html(page, socket) =~ ~r/id="start-on-said"[^>]*role="status"/
      assert html(page, socket) =~ "/automation/runs?org=#{ctx.org_id}&amp;workflow=#{wf.id}"
      assert [%{state: :waiting} = run] = runs(wf)
      assert String.ends_with?(run.subject_ref, ":#{record.id}")
      assert run.started_by == SpineAccounts.user_id(ctx.admin, ctx.org_id)
    end
  end

  test "a member and a viewer see no form, and a forged event starts nothing", ctx do
    admin = login(ctx, :admin)

    for role <- [:member, :viewer], login = login(ctx, role), {_view, _path, resource, _record, _params} = page <- ctx.pages do
      wf = by_hand!(ctx, resource)
      socket = open(ctx, login, page)
      refute html(page, socket) =~ "start-on"
      refused = start(page, socket, wf)
      assert {:error, "Only an admin" <> _} = refused.assigns.start_on.said
      assert runs(wf) == []
      assert {:ok, _} = start(page, open(ctx, admin, page), wf).assigns.start_on.said
      assert [_run] = runs(wf)
    end
  end

  test "an admin who was made a member while the page was open starts nothing, and an admin again does", ctx do
    [page | _] = ctx.pages
    wf = by_hand!(ctx, Company)
    socket = open(ctx, login(ctx, :admin), page)
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
    assert {:error, "Only an admin" <> _} = start(page, socket, wf).assigns.start_on.said
    assert runs(wf) == []
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
    assert {:ok, _} = start(page, socket, wf).assigns.start_on.said
    assert [_run] = runs(wf)
  end

  test "offers the active workflows that are started by hand and are about this type of record, and no other", ctx do
    [page | _] = ctx.pages
    login = login(ctx, :admin)
    offered = fn -> Enum.map(open(ctx, login, page).assigns.start_on.workflows, & &1.id) end
    assert offered.() == []
    refute html(page, open(ctx, login, page)) =~ "start-on"

    right = by_hand!(ctx, Company)
    other_org = H.setup_accounts()

    others = [
      by_hand!(ctx, Person),
      by_hand!(ctx, Company, %{status: :paused}),
      by_hand!(ctx, Company, %{status: :draft}),
      by_hand!(ctx, Company, %{trigger_kind: :resource_event, event: :created}),
      by_hand!(other_org, Company)
    ]

    stopped = by_hand!(ctx, Company)
    stopped |> Ash.Changeset.for_update(:operator_kill, %{reason: :operator}, authorize?: false) |> Ash.update!()
    assert offered.() == [right.id]

    socket = open(ctx, login, page)

    for wf <- [stopped | others] do
      assert {:error, "Choose a workflow" <> _} = start(page, socket, wf).assigns.start_on.said
      assert runs(wf) == []
    end

    # One that was paused while the page was open.
    Workflow |> Ash.get!(right.id, authorize?: false) |> Ash.Changeset.for_update(:update, %{status: :paused}, authorize?: false) |> Ash.update!()
    assert {:error, "Choose a workflow" <> _} = start(page, socket, right).assigns.start_on.said
    assert runs(right) == []
  end

  test "a record that was deleted while the page was open starts nothing", ctx do
    [{_view, _path, _resource, company, _params} = page | _] = ctx.pages
    wf = by_hand!(ctx, Company)
    socket = open(ctx, login(ctx, :admin), page)
    Ash.destroy!(company, authorize?: false)
    gone = start(page, socket, wf)
    assert {:error, "This record is not there any more." <> _} = gone.assigns.start_on.said
    assert html(page, gone) =~ ~r/id="start-on-said"[^>]*role="alert"/
    assert runs(wf) == []
  end

  test "the record screen links each row to its record, and an archived one offers no workflow", ctx do
    {_view, _path, _resource, item, _params} = page = List.last(ctx.pages)
    by_hand!(ctx, Item)
    login = login(ctx, :admin)
    assert html(page, open(ctx, login, put_elem(page, 4, %{}))) =~ ~s(href="/records?org=#{ctx.org_id}&amp;focus=#{item.id}")
    refute html(page, open(ctx, login, put_elem(page, 4, %{}))) =~ "start-on"
    assert html(page, open(ctx, login, page)) =~ ~s(id="start-on-form")
    H.live_event(IndexLive, "archive_record", %{"id" => item.id}, open(ctx, login, page))
    refute html(page, open(ctx, login, page)) =~ "start-on"
  end

  test "the operator plane and an app without workflows offer nothing", ctx do
    [{_view, _path, _resource, company, _params} | _] = ctx.pages
    by_hand!(ctx, Company)
    refute render_live(CompanyLive, build_mount(:crm, plane: :operator, target_org_id: ctx.org_id), [ctx.org_id, company.id]) =~ "start-on"
    assert html(hd(ctx.pages), open(ctx, login(ctx, :admin), hd(ctx.pages))) =~ "start-on"
    Application.delete_env(:samen_core, Samen.Automation)
    refute html(hd(ctx.pages), open(ctx, login(ctx, :admin), hd(ctx.pages))) =~ "start-on"
  end
end
