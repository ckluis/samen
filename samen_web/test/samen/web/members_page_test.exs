defmodule Samen.Web.MembersPageTest do
  @moduledoc """
  The members page of the settings (`/settings/members`): driven with real logins (`POST /login`), the real router and
  the CSRF-protected pipeline a generated app has. The page's forms are read off the served HTML and submitted the way a
  browser with no script would; the page has no other way to write, so this is also what a browser with script does.

  Every refusal is paired with the same request by somebody who may make it, and the names on the page carry the three
  masking proofs.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.Web.Auth.SessionSockets
  alias Samen.Web.Plane
  alias Samen.Web.Settings.{Members, MembersLive, Reads}
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings/members"

  setup do
    H.setup_accounts()
  end

  # -- harness -----------------------------------------------------------------------------------------------------

  defp browser(conn), do: Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)

  defp page(login, org_id, params \\ %{}) do
    login.conn |> browser() |> get("#{@path}?#{URI.encode_query(Map.merge(%{"org" => org_id}, params))}")
  end

  defp form(html, id) do
    case Regex.run(~r/<form[^>]*id="#{id}".*?<\/form>/s, html) do
      [form] -> form
      nil -> nil
    end
  end

  # Submit the form `id` of the served page, with `changes` typed into it.
  defp submit(served, id, changes \\ %{}) do
    form = form(html_response(served, 200), id) || flunk("the page has no form #{id}")
    assert form =~ ~s(method="post")
    refute form =~ "phx-"
    [_, to] = Regex.run(~r/action="([^"]*)"/, form)
    hidden = for [_, name, value] <- Regex.scan(~r/<input type="hidden" name="([^"]*)" value="([^"]*)"/, form), into: %{}, do: {name, value}
    assert Map.has_key?(hidden, "_csrf_token")
    served |> recycle() |> browser() |> post(to, Map.merge(hidden, changes))
  end

  # A request somebody builds by hand, with the CSRF check out of the way: only the authority check is left.
  defp crafted(login, path, params), do: login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post(path, params)

  defp row(account, org_id) do
    user_id = user_id(account, org_id)
    Op.Membership |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id) |> Ash.Query.ensure_selected([:id, :role, :status, :user_id]) |> Ash.read_one!(authorize?: false)
  end

  defp user_id(account, org_id) do
    Op.User
    |> Ash.Query.filter(credential_id == ^account.credential.id and org_id == ^org_id)
    |> Ash.Query.select([:id])
    |> Ash.read_one!(authorize?: false)
    |> Map.fetch!(:id)
  end

  # The same page on the operator plane, for an operator who holds an open session for the organisation.
  defp operator_socket(ctx) do
    socket = H.open_socket(H.log_in(ctx.admin), MembersLive, @path, ctx.org_id)
    open_impersonation!("op-1", ctx.org_id)
    ref = {:operator, "op-1"}
    mount = %{socket.assigns.samen_mount | plane: Plane.operator("op-1", ctx.org_id, "sess-1")}
    socket = Phoenix.Component.assign(socket, samen_mount: mount, samen_principal_ref: ref, samen_authorized_orgs: ref)
    socket = H.navigate(MembersLive, socket, %{"confirm" => row(ctx.member, ctx.org_id).id})
    assert socket.assigns.acting_scope.actor.plane == :operator
    socket
  end

  # -- the list ----------------------------------------------------------------------------------------------------

  test "an owner sees everyone with their role, and controls only on the people below them", ctx do
    html = ctx.owner |> H.log_in() |> page(ctx.org_id) |> html_response(200)

    for {account, role} <- [{ctx.owner, "owner"}, {ctx.admin, "admin"}, {ctx.member, "member"}, {ctx.viewer, "viewer"}] do
      row = row(account, ctx.org_id)
      assert html =~ account.email
      [tr] = Regex.run(~r/<tr[^>]*id="member-#{row.id}".*?<\/tr>/s, html)
      assert tr =~ role
      assert is_binary(form(tr, "member-role-form-#{row.id}")) == (role != "owner")
      assert tr =~ "member-remove-#{row.id}" == (role != "owner")
    end

    # the roles an owner may give, and no more
    options = Regex.scan(~r/<option value="(\w+)"/, form(html, "member-role-form-#{row(ctx.member, ctx.org_id).id}")) |> Enum.map(&List.last/1)
    assert Enum.sort(options) == ["admin", "member", "viewer"]
  end

  test "an admin has controls on members and viewers only and cannot give the role admin", ctx do
    html = ctx.admin |> H.log_in() |> page(ctx.org_id) |> html_response(200)
    assert form(html, "member-role-form-#{row(ctx.viewer, ctx.org_id).id}")
    refute form(html, "member-role-form-#{row(ctx.owner, ctx.org_id).id}")
    refute form(html, "member-role-form-#{row(ctx.admin, ctx.org_id).id}")
    refute form(html, "member-role-form-#{row(ctx.member, ctx.org_id).id}") =~ ~s(value="admin")
  end

  test "a member and a viewer are told the page is an admin's: no name, no address, no count", ctx do
    for account <- [ctx.member, ctx.viewer] do
      html = account |> H.log_in() |> page(ctx.org_id) |> html_response(200)
      assert html =~ "members-admin-only"
      refute html =~ "members-table"
      refute html =~ "members-invitations"
      refute html =~ ctx.owner.email
    end

    assert ctx.admin |> H.log_in() |> page(ctx.org_id) |> html_response(200) =~ ctx.owner.email
  end

  test "the list is read in pages, and a cursor that is none is the first page", ctx do
    for n <- 1..52 do
      user = Op.User |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, handle: "many#{n}", emails: [%{address: "many#{n}@example.test"}]}) |> Ash.create!(authorize?: false)
      Op.Membership |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, user_id: user.id, role: :viewer}) |> Ash.create!(authorize?: false)
    end

    ids = fn html -> Regex.scan(~r/<tr[^>]*id="member-([^"]+)"/, html) |> Enum.map(&List.last/1) end
    first = ctx.owner |> H.log_in() |> page(ctx.org_id)
    html = html_response(first, 200)
    assert length(ids.(html)) == 50
    [_, next] = Regex.run(~r/<a href="([^"]*)"[^>]*id="members-next"/, html)
    second = first |> recycle() |> get(String.replace(next, "&amp;", "&")) |> html_response(200)
    assert length(ids.(second)) == 6
    assert length(Enum.uniq(ids.(html) ++ ids.(second))) == 56
    refute second =~ "members-next"

    broken = first |> recycle() |> get("#{@path}?org=#{ctx.org_id}&after=not-a-cursor") |> html_response(200)
    assert ids.(broken) == ids.(html)
  end

  test "a failed read is an error state, never an empty list", ctx do
    login = H.log_in(ctx.owner)
    inject_read_faults([:settings_members])
    html = login |> page(ctx.org_id) |> html_response(200)
    assert html =~ "members-unavailable"
    refute html =~ "members-empty"
    clear_read_faults()
    assert login |> page(ctx.org_id) |> html_response(200) =~ ctx.member.email
  end

  test "open invitations are counted with a link to their page", ctx do
    login = H.log_in(ctx.owner)
    assert login |> page(ctx.org_id) |> html_response(200) =~ "No open invitations"

    scope = Reads.user_scope(H.open_socket(login, MembersLive, @path, ctx.org_id).assigns.samen_mount, ctx.org_id, user_id(ctx.owner, ctx.org_id), :owner)
    scope = %{scope | actor: Map.put(scope.actor, :verified?, true)}
    mods = %{invitation: Op.Invitation, credential: Op.Credential, user: Op.User, membership: Op.Membership, repo: Repo}
    {:ok, _, _} = Samen.Identity.Invite.create(mods, scope, %{email: "open-#{System.unique_integer([:positive])}@example.test", role: :member})

    html = login |> page(ctx.org_id) |> html_response(200)
    assert html =~ "1 open invitation"
    assert html =~ ~s(href="/protected-settings/invitations?org=#{ctx.org_id}")
  end

  # -- the writes --------------------------------------------------------------------------------------------------

  test "an owner changes a role: stored, worded, and that person's open pages are disconnected", ctx do
    target = H.log_in(ctx.member)
    topic = SessionSockets.live_socket_id_for_token(target.session["samen_session_token"])
    @endpoint.subscribe(topic)
    row = row(ctx.member, ctx.org_id)

    conn = ctx.owner |> H.log_in() |> page(ctx.org_id) |> submit("member-role-form-#{row.id}", %{"role" => "admin"})
    assert redirected_to(conn) == "#{@path}?org=#{ctx.org_id}&status=role_changed"
    assert row(ctx.member, ctx.org_id).role == :admin
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^topic}
    assert conn |> recycle() |> get(redirected_to(conn)) |> html_response(200) =~ "The role was changed."

    # the same session, asked again: the new role counts
    assert target |> page(ctx.org_id) |> html_response(200) =~ "members-table"
  end

  test "an owner removes a person: a confirm step with no script, then no access here and none lost elsewhere", ctx do
    other = SpineAccounts.register!()
    SpineAccounts.also_accept_into!(other, ctx.member, :admin)
    target = H.log_in(ctx.member)
    topic = SessionSockets.live_socket_id_for_token(target.session["samen_session_token"])
    @endpoint.subscribe(topic)
    row = row(ctx.member, ctx.org_id)

    served = ctx.owner |> H.log_in() |> page(ctx.org_id)
    [_, link] = Regex.run(~r/<a href="([^"]*)"[^>]*id="member-remove-#{row.id}"/, html_response(served, 200))
    assert row(ctx.member, ctx.org_id).status == "active", "the link itself changes nothing"
    confirm = served |> recycle() |> browser() |> get(String.replace(link, "&amp;", "&"))
    conn = submit(confirm, "member-remove-form")

    assert redirected_to(conn) =~ "status=removed"
    assert row(ctx.member, ctx.org_id).status == "removed"
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^topic}

    list = conn |> recycle() |> get(redirected_to(conn)) |> html_response(200)
    refute list =~ ctx.member.email
    assert list =~ ctx.viewer.email

    # their session still works, in the other organisation only
    refute page(target, ctx.org_id) |> Map.fetch!(:resp_body) =~ ctx.owner.email
    assert target |> page(other.org.id) |> html_response(200) =~ other.email
  end

  test "a page opened before the change says so and changes nothing", ctx do
    served = ctx.owner |> H.log_in() |> page(ctx.org_id)
    SpineAccounts.set_role!(ctx.member, ctx.org_id, :viewer)
    row = row(ctx.member, ctx.org_id)

    conn = submit(served, "member-role-form-#{row.id}", %{"role" => "admin"})
    assert redirected_to(conn) =~ "status=changed"
    assert row(ctx.member, ctx.org_id).role == :viewer
    assert redirected_to(submit(conn |> recycle() |> browser() |> get("#{@path}?org=#{ctx.org_id}"), "member-role-form-#{row.id}", %{"role" => "admin"})) =~ "role_changed"
  end

  test "a post with no token of the page is refused; the same post with it is made", ctx do
    row = row(ctx.member, ctx.org_id)
    login = H.log_in(ctx.owner)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      login.conn |> browser() |> post("#{@path}/#{row.id}/remove", %{"org" => ctx.org_id, "from" => "member"})
    end

    assert row(ctx.member, ctx.org_id).status == "active"
    assert login |> page(ctx.org_id, %{"confirm" => row.id}) |> submit("member-remove-form") |> redirected_to() =~ "removed"
  end

  test "a member, a viewer, a stranger and nobody are refused on both posts; an owner is not", ctx do
    row = row(ctx.viewer, ctx.org_id)
    stranger = SpineAccounts.register!()

    for account <- [ctx.member, ctx.viewer, stranger] do
      login = H.log_in(account)

      for {what, extra} <- [{"role", %{"role" => "member"}}, {"remove", %{}}] do
        conn = crafted(login, "#{@path}/#{row.id}/#{what}", Map.merge(%{"org" => ctx.org_id, "from" => "viewer"}, extra))
        # a stranger's organisation is their own: the id names nobody there
        if account == stranger, do: assert(redirected_to(conn) =~ "status=not_found"), else: assert(response(conn, 403) =~ "admin role")
      end
    end

    nobody = crafted(%{conn: build_conn()}, "#{@path}/#{row.id}/remove", %{"org" => ctx.org_id, "from" => "viewer"})
    assert redirected_to(nobody) == "/login"
    posing = crafted(%{conn: build_conn()}, "#{@path}/#{row.id}/remove", %{"org" => ctx.org_id, "from" => "viewer", "user" => user_id(ctx.owner, ctx.org_id)})
    assert redirected_to(posing) == "/login"
    assert %{role: :viewer, status: "active"} = row(ctx.viewer, ctx.org_id)

    assert redirected_to(crafted(H.log_in(ctx.owner), "#{@path}/#{row.id}/remove", %{"org" => ctx.org_id, "from" => "viewer"})) =~ "removed"
  end

  test "an admin who posts for a peer, an owner or the role admin is told no", ctx do
    login = H.log_in(ctx.admin)
    peer = SpineAccounts.accept_into!(ctx.owner, :admin)

    for {account, from} <- [{peer, "admin"}, {ctx.owner, "owner"}, {ctx.admin, "admin"}] do
      conn = crafted(login, "#{@path}/#{row(account, ctx.org_id).id}/remove", %{"org" => ctx.org_id, "from" => from})
      assert redirected_to(conn) =~ "status=not_allowed"
      assert row(account, ctx.org_id).status == "active"
    end

    up = %{"org" => ctx.org_id, "from" => "member"}
    path = "#{@path}/#{row(ctx.member, ctx.org_id).id}/role"
    assert redirected_to(crafted(login, path, Map.put(up, "role", "admin"))) =~ "status=not_allowed"
    assert redirected_to(crafted(login, path, Map.put(up, "role", "root"))) =~ "status=invalid_role"
    assert redirected_to(crafted(login, path, Map.put(up, "role", "viewer"))) =~ "status=role_changed"
  end

  # -- the operator plane --------------------------------------------------------------------------------------------

  test "on the operator plane the list is read-only and a post is refused; the tenant's own admin is not", ctx do
    row = row(ctx.member, ctx.org_id)
    html = render_html(MembersLive, operator_socket(ctx).assigns)
    assert html =~ "member-row"
    assert html =~ "members-operator-note"
    # the sidebar's own forms aside, the page has none
    refute html =~ "member-role-form"
    refute html =~ "/members/"
    refute html =~ "member-remove"

    conn = crafted(H.log_in(ctx.owner), "/operator-settings/members/#{row.id}/remove", %{"org" => ctx.org_id, "from" => "member"})
    assert response(conn, 403) =~ "tenant-plane"

    mount = %{operator_socket(ctx).assigns.samen_mount | plane: Plane.operator("op-1", ctx.org_id, "s")}
    party = %{ref: {:credential, ctx.owner.credential.id}, session_ids: []}
    params = %{"id" => row.id, "from" => "member"}
    assert {:error, :operator_plane} = Members.decide(mount, ctx.org_id, party, :remove, params)
    assert row(ctx.member, ctx.org_id).status == "active"
    assert {:ok, :removed} = Members.decide(%{mount | plane: Plane.tenant()}, ctx.org_id, party, :remove, params)
  end

  test "names and addresses: clear for the organisation, masked for an operator, and the scan sees a leak", ctx do
    clear = ctx.owner |> H.log_in() |> page(ctx.org_id, %{"confirm" => row(ctx.member, ctx.org_id).id}) |> html_response(200)
    assert clear =~ "Ada Lovelace"
    assert clear =~ ctx.member.email
    refute clear =~ "vt_"

    masked = render_html(MembersLive, operator_socket(ctx).assigns)
    assert masked =~ "member-row"
    assert_masked_dom!(masked, ["Ada Lovelace", "Lovelace", ctx.member.email, ctx.owner.email])
    assert_leak_detected!(clear, ctx.member.email)
    assert_leak_detected!(clear, "Lovelace")
  end
end
