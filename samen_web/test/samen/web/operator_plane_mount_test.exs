defmodule Samen.Web.OperatorPlaneMountTest do
  @moduledoc """
  A framework module mounted on the operator plane asks for its own authority, on an armed host, whatever the router around
  it lists: the operator role of the signed-in principal, and an open impersonation session for the organisation shown.

  `Samen.WebTest.OperatorMountRouter` mounts the modules with the route macros alone. Every refusal is paired with the
  operator who is admitted on the same path, and what that operator sees of a vault-routed field is masked.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Phoenix.ConnTest
  import Samen.VaultTokenAssert

  alias Phoenix.LiveView.Lifecycle
  alias Samen.Web.{Auth, CurrentOrg, Mount, Plane, TenantActor, TenantAuthz}
  alias Samen.Web.CRM.ContactsLive
  alias Samen.Web.Notifications.InboxLive
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.OperatorMountEndpoint
  @first "Persephone"
  @last "Clearname"

  setup do
    prev = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    SecurityHost.arm!()

    on_exit(fn ->
      Application.delete_env(:samen_web, :operator_mount_test_roles)
      if is_nil(prev), do: SecurityHost.disarm!(), else: Application.put_env(SecurityHost.otp_app(), :auth_required?, prev)
    end)

    operator = Ash.UUID.generate()
    visitor = Ash.UUID.generate()
    Application.put_env(:samen_web, :operator_mount_test_roles, %{operator => :operator_admin})

    org = Ash.UUID.generate()
    person!(org, "BOOKED CONTACT")
    %{operator: operator, visitor: visitor, org: org}
  end

  defp person!(org_id, display_name) do
    Samen.Scopes.Crm.Person
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org_id, display_name: display_name, job_title: display_name, full_name: %Samen.Type.FullName{first: @first, last: @last}},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp as(user_id), do: build_conn() |> Plug.Test.init_test_session(%{Auth.session_user_key() => user_id})

  defp desk_mount do
    Mount.new(:crm, Samen.Scopes.Crm, Samen.WebTest.Repo,
      plane: Plane.operator("desk", nil),
      labels: %{otp_app: SecurityHost.otp_app(), operator_authority: {Samen.WebTest.OperatorMountRouter, :operator_role, []}}
    )
  end

  # A page as the route hands it to the channel, on a socket with a real lifecycle, so its hooks attach.
  defp open_page(view, mount, operator, org) do
    session = %{"samen_mount" => Mount.to_session(mount), Auth.session_user_key() => operator}
    params = %{"org" => org}

    socket = %Phoenix.LiveView.Socket{
      view: view,
      router: Samen.WebTest.OperatorMountRouter,
      private: %{lifecycle: %Lifecycle{}, live_temp: %{}},
      assigns: %{__changed__: %{}, flash: %{}}
    }

    uri = "http://localhost/desk/crm/contacts?org=#{org}"
    {:cont, socket} = TenantAuthz.on_mount(:require_tenant, params, session, socket)
    {:ok, socket} = view.mount(params, session, socket)
    {:cont, socket} = Lifecycle.handle_params(params, uri, socket)
    {:noreply, socket} = view.handle_params(params, uri, socket)
    socket
  end

  test "a page asks for the operator role itself", ctx do
    open_impersonation!(ctx.operator, ctx.org)
    # The visitor's own session row changes nothing: the role is asked first.
    open_impersonation!(ctx.visitor, ctx.org)
    path = "/desk/crm/contacts?org=#{ctx.org}"

    assert redirected_to(get(build_conn(), path)) == "/login?" <> URI.encode_query(return_to: path)
    # somebody who is signed in and has no role is not sent here again
    assert redirected_to(get(as(ctx.visitor), path)) == "/login"

    html = html_response(get(as(ctx.operator), path), 200)
    assert html =~ "BOOKED CONTACT"
    refute html =~ @last
    assert html =~ "••••"
    refute_vault_token(html)
  end

  test "a link with an unknown fleet handle is answered by a page that says so, in a pipeline that fetches no flash", ctx do
    for family <- ~w(deliverability automation activity) do
      path = "/operator/#{family}/resolve?fleet_handle=#{String.duplicate("a", 32)}"
      # CONTROL: the role is asked first
      assert redirected_to(get(as(ctx.visitor), path)) == "/login"
      html = html_response(get(as(ctx.operator), path), 200)
      assert html =~ "Unknown fleet handle" and html =~ ~s(href="/operator/accounts")
    end
  end

  test "a mount that names no operator authority admits nobody", ctx do
    open_impersonation!(ctx.operator, ctx.org)
    assert redirected_to(get(as(ctx.operator), "/unwired/crm/contacts?org=#{ctx.org}")) == "/login"
    assert html_response(get(as(ctx.operator), "/desk/crm/contacts?org=#{ctx.org}"), 200) =~ "BOOKED CONTACT"
  end

  test "a page shows an organisation only inside an open session for it", ctx do
    other = Ash.UUID.generate()
    person!(other, "OTHER CONTACT")
    session = open_impersonation!(ctx.operator, ctx.org)

    assert html_response(get(as(ctx.operator), "/desk/crm/contacts?org=#{ctx.org}"), 200) =~ "BOOKED CONTACT"
    refute html_response(get(as(ctx.operator), "/desk/crm/contacts?org=#{other}"), 200) =~ "OTHER CONTACT"

    {:ok, _} = Samen.Impersonation.close(session.id)
    refute html_response(get(as(ctx.operator), "/desk/crm/contacts?org=#{ctx.org}"), 200) =~ "BOOKED CONTACT"
  end

  test "an open page stops at its next event once the session is closed", ctx do
    session = open_impersonation!(ctx.operator, ctx.org)
    socket = open_page(ContactsLive, desk_mount(), ctx.operator, ctx.org)
    assert socket.assigns.acting_scope.actor.impersonation.session_id == session.id

    # The control: an event on the open page keeps the operator it was opened for.
    {_, socket} = Lifecycle.handle_event("cancel_new", %{}, socket)
    assert socket.assigns.actor_state == :ok

    {:ok, _} = Samen.Impersonation.close(session.id)
    assert {:halt, socket} = Lifecycle.handle_event("cancel_new", %{}, socket)
    assert socket.assigns.actor_state == :denied
    assert socket.assigns.acting_scope == nil
  end

  test "a page that takes its organisation from the session of the request asks for the same", ctx do
    mount = desk_mount()
    session = %{Auth.session_user_key() => ctx.operator}
    params = %{"org" => ctx.org}

    assert CurrentOrg.resolve(mount, params, session) == nil
    open_impersonation!(ctx.operator, ctx.org)
    assert CurrentOrg.resolve(mount, params, session) == ctx.org
    open_impersonation!(ctx.visitor, ctx.org)
    assert CurrentOrg.resolve(mount, params, %{Auth.session_user_key() => ctx.visitor}) == nil
  end

  test "an export asks for the role and the session", ctx do
    path = "/desk/csv/export/Person?org=#{ctx.org}"
    open_impersonation!(ctx.visitor, ctx.org)

    assert get(as(ctx.operator), path).status == 403
    assert get(as(ctx.visitor), path).status == 403

    open_impersonation!(ctx.operator, ctx.org)
    csv = response(get(as(ctx.operator), path), 200)
    assert csv =~ "BOOKED CONTACT"
    refute csv =~ @last
    refute_vault_token(csv)
  end

  test "a mount that names its organisation shows no other", ctx do
    target = Ash.UUID.generate()
    mount = %{desk_mount() | plane: Plane.operator("desk", target)}
    session = %{Auth.session_user_key() => ctx.operator}
    open_impersonation!(ctx.operator, ctx.org)

    assert CurrentOrg.resolve(mount, %{"org" => ctx.org}, session) == nil
    assert CurrentOrg.resolve(desk_mount(), %{"org" => ctx.org}, session) == ctx.org
    open_impersonation!(ctx.operator, target)
    assert CurrentOrg.resolve(mount, %{"org" => ctx.org}, session) == target
  end

  test "an open inbox is read-only and ends with the session", ctx do
    session = open_impersonation!(ctx.operator, ctx.org)
    mount = %{desk_mount() | scope_kind: :notifications, namespace: Samen.WebTest.Primitives}
    socket = open_page(InboxLive, mount, ctx.operator, ctx.org)
    assert socket.assigns.org_id == ctx.org

    assert {:halt, refused} = Lifecycle.handle_event("mark_all_read", %{}, socket)
    assert refused.assigns.flash["error"] =~ "as an operator"
    assert {:cont, socket} = Lifecycle.handle_event("retry_load", %{}, socket)
    assert {:cont, socket} = Lifecycle.handle_info({:notification_created, %{}}, socket)

    {:ok, _} = Samen.Impersonation.close(session.id)
    assert {:halt, left} = Lifecycle.handle_event("retry_load", %{}, socket)
    assert {:redirect, %{to: "/login"}} = left.redirected
    assert {:halt, left} = Lifecycle.handle_info({:notification_created, %{}}, socket)
    assert {:redirect, %{to: "/login"}} = left.redirected
  end

  test "the reads run as the operator, inside the session", ctx do
    session = open_impersonation!(ctx.operator, ctx.org)
    mount = desk_mount()
    ref = TenantActor.conn_ref(mount, %{}, %{Auth.session_user_key() => ctx.operator})

    assert {:ok, %Samen.Scope{actor: actor} = scope} = TenantActor.scope(mount, ctx.org, ref)
    assert actor.id == ctx.operator
    assert actor.plane == :operator
    assert actor.kind == :operator
    assert actor.impersonation.session_id == session.id
    assert scope.context.samen_impersonation.session_id == session.id

    assert TenantActor.conn_ref(mount, %{}, %{Auth.session_user_key() => ctx.visitor}) == :none
    assert TenantActor.scope(mount, ctx.org, :none) == :denied
    assert TenantActor.scope(mount, Ash.UUID.generate(), ref) == :denied
  end

  test "the desk chat still names the organisation it can open a session for", ctx do
    html = html_response(get(as(ctx.operator), "/desk/chat?org=#{ctx.org}"), 200)
    assert html =~ "open_session"
    assert redirected_to(get(as(ctx.visitor), "/desk/chat?org=#{ctx.org}")) == "/login"
  end
end
