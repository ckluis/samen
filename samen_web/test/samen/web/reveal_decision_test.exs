defmodule Samen.Web.RevealDecisionTest do
  @moduledoc """
  ADR-056 D4: a pending reveal request is approved or denied only by an owner or admin of the request's own organisation
  who is a different PERSON than the one who asked. The page event and the plain POST run one decision
  (`Samen.Web.Settings.RevealDecision.decide/5`).

  Driven with REAL spine logins (`POST /login`), the real router and CSRF pipeline, and the real approvals engine
  (`Samen.WebTest.Approvals.wire!/0`). Every refusal is paired with the positive control: the same request is decided by
  somebody who may.
  """
  use Samen.WebTest.DataCase, async: false

  import Ecto.Query
  import Phoenix.ConnTest
  import Samen.VaultTokenAssert

  alias Samen.Reveal.{Grants, RevealGrant, RevealRequest}
  alias Samen.Web.Operator.Authz
  alias Samen.Web.Settings.{Reads, RevealApprovalsLive, RevealDecision, SecurityLive}
  alias Samen.WebTest.{Repo, SecurityHost, SpineAccounts}
  alias Samen.WebTest.RoleHarness, as: H

  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings/reveal-approvals"
  @operator_path "/operator-settings/reveal-approvals"

  setup do
    Samen.WebTest.Approvals.wire!()
    H.setup_accounts()
  end

  # -- harness -----------------------------------------------------------------------------------------------------

  defp request!(org_id, requestor_id) do
    {:ok, req} =
      Grants.request(%{
        subject_id: Ash.UUID.generate(),
        requestor_id: requestor_id,
        reason: "ticket 4242",
        resource: "Samen.WebTest.Records.Item",
        action: "reveal_wrr",
        org_id: org_id
      })

    req
  end

  defp grants(req), do: Repo.all(from(g in RevealGrant, where: g.request_id == ^req.id))
  defp status(req), do: Repo.get!(RevealRequest, req.id).status

  defp chain(org_id) do
    {:ok, events} = Samen.AuditChain.reveal_events_result(org_id)
    events
  end

  defp chained?(org_id, req, event),
    do: Enum.any?(chain(org_id), &(&1.subject_id == req.subject_id and &1.detail =~ "event=#{event}"))

  # A browser: CSRF protection on (`Phoenix.ConnTest` skips it by default).
  defp browser(login), do: Plug.Conn.put_private(login.conn, :plug_skip_csrf_protection, false)
  defp crafted(login), do: Plug.Conn.put_private(login.conn, :plug_skip_csrf_protection, true)

  # The row's own form, read off the served page and submitted like a browser with no script would.
  defp submit(login, org_id, req, action) do
    served = login |> browser() |> get("#{@path}?org=#{org_id}")
    html = html_response(served, 200)
    form = form!(html, "#{action}-form-#{req.id}")
    [_, to] = Regex.run(~r/action="([^"]*)"/, form)
    assert form =~ ~s(method="post")

    fields = for [_, name, value] <- Regex.scan(~r/<input type="hidden" name="([^"]*)" value="([^"]*)"/, form), into: %{}, do: {name, value}
    assert Map.has_key?(fields, "_csrf_token")

    served |> recycle() |> Plug.Conn.put_private(:plug_skip_csrf_protection, false) |> post(to, fields)
  end

  defp form!(html, id) do
    case Regex.run(~r/<form[^>]*id="#{id}".*?<\/form>/s, html) do
      [form] -> form
      nil -> flunk("the page has no form #{id}")
    end
  end

  defp decide_path(req, action), do: "#{@path}/#{req.id}/#{action}"

  defp event(socket, req, action), do: H.live_event(RevealApprovalsLive, action, %{"request" => to_string(req.id)}, socket)

  defp settings_mount(login, org_id), do: H.open_socket(login, RevealApprovalsLive, @path, org_id).assigns.samen_mount

  # -- a different person --------------------------------------------------------------------------------------------

  test "an operator who is also an admin of the org cannot approve their own request (event and POST); no grant row", ctx do
    login = H.log_in(ctx.admin)
    socket = H.open_socket(login, RevealApprovalsLive, @path, ctx.org_id)

    # the id the operator console acts with for this very session: what a request filed there carries
    operator_id = Authz.principal_id(socket.assigns.samen_mount, login.session)
    assert operator_id == ctx.admin.credential.id
    refute operator_id == SpineAccounts.user_id(ctx.admin, ctx.org_id), "the person has another id inside the org"

    own = request!(ctx.org_id, operator_id)
    socket = H.navigate(RevealApprovalsLive, socket)
    assert socket.assigns.can_approve?, "the person is an admin here (the role is not what refuses)"

    after_event = event(socket, own, "approve")
    assert grants(own) == [], "no grant from the page event"
    assert after_event.assigns.decision_notice =~ "different person"

    conn = submit(login, ctx.org_id, own, "approve")
    assert redirected_to(conn) =~ "status=same_person"
    assert grants(own) == [], "no grant from the POST"
    assert status(own) == "pending"

    # denying it is a decision too
    assert event(socket, own, "deny").assigns.decision_notice =~ "different person"
    assert status(own) == "pending"

    # positive control: another admin decides the same request
    assert redirected_to(submit(H.log_in(ctx.owner), ctx.org_id, own, "approve")) =~ "status=approved"
    assert [grant] = grants(own)
    assert grant.granted_by == ctx.owner.credential.id
  end

  test "the recorded party is the signed-in person on both decisions, so the engine and the DB constraint compare persons", ctx do
    login = H.log_in(ctx.admin)
    approved = request!(ctx.org_id, "op-approved")
    denied = request!(ctx.org_id, "op-denied")
    socket = H.open_socket(login, RevealApprovalsLive, @path, ctx.org_id)

    socket = event(socket, approved, "approve")
    assert socket.assigns.decision_notice =~ "approved"
    _ = event(socket, denied, "deny")

    assert [%{granted_by: granted_by}] = grants(approved)
    assert granted_by == ctx.admin.credential.id

    decided =
      Samen.WebTest.Approvals.Approval
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.requested_by, {&1.state, &1.decided_by}})

    assert decided["op-approved"] == {:approved, ctx.admin.credential.id}
    assert decided["op-denied"] == {:rejected, ctx.admin.credential.id}
  end

  test "a request filed under another id of the same person is that person's own", ctx do
    login = H.log_in(ctx.admin)
    party = Reads.party(settings_mount(login, ctx.org_id), %{}, login.session)
    mount = settings_mount(login, ctx.org_id)

    # the person's user id in this org, and the one in their own org (what a host with its own sign-in puts on record)
    for alias_id <- [SpineAccounts.user_id(ctx.admin, ctx.org_id), ctx.admin.user.id] do
      req = request!(ctx.org_id, alias_id)
      assert {:error, :same_person} = RevealDecision.decide(mount, ctx.org_id, party, req.id, :approve)
      assert grants(req) == []
    end

    # positive control: somebody else's user id
    other = request!(ctx.org_id, ctx.member.user.id)
    assert {:ok, %RevealGrant{}} = RevealDecision.decide(mount, ctx.org_id, party, other.id, :approve)
  end

  test "a session that carries two sign-ins is one person: a request filed under either is refused", ctx do
    login = H.log_in(ctx.admin)
    mount = settings_mount(login, ctx.org_id)

    # the host's own sign-in key beside the framework session; it names no user row of this app
    session = Map.put(login.session, "samen_current_user", "host-person-7")
    party = Reads.party(mount, %{}, session)
    req = request!(ctx.org_id, "host-person-7")

    assert {:error, :same_person} = RevealDecision.decide(mount, ctx.org_id, party, req.id, :approve)
    assert grants(req) == []

    # positive control: the session without that key is not that person
    plain = Reads.party(mount, %{}, login.session)
    assert {:ok, %RevealGrant{}} = RevealDecision.decide(mount, ctx.org_id, plain, req.id, :approve)
  end

  test "a host's own sign-in (`samen_current_user`) decides as that person, whichever of their ids the request carries", ctx do
    mount = settings_mount(H.log_in(ctx.owner), ctx.org_id)
    user_id = SpineAccounts.user_id(ctx.admin, ctx.org_id)
    SecurityHost.grant!(user_id, [ctx.org_id])
    on_exit(&SecurityHost.revoke_all!/0)
    party = Reads.party(mount, %{}, %{"samen_current_user" => user_id})
    assert party.ref == {:user, user_id}

    for own_id <- [user_id, ctx.admin.credential.id, ctx.admin.user.id] do
      req = request!(ctx.org_id, own_id)
      assert {:error, :same_person} = RevealDecision.decide(mount, ctx.org_id, party, req.id, :approve)
      assert grants(req) == []
    end

    # positive control: another person's credential
    other = request!(ctx.org_id, ctx.owner.credential.id)
    assert {:ok, %RevealGrant{granted_by: ^user_id}} = RevealDecision.decide(mount, ctx.org_id, party, other.id, :approve)
  end

  test "a development identity (`?user=`) decides nothing on an armed host", ctx do
    mount = settings_mount(H.log_in(ctx.owner), ctx.org_id)
    dev = %{ref: {:dev, SpineAccounts.user_id(ctx.admin, ctx.org_id)}, session_ids: []}
    req = request!(ctx.org_id, "op-dev")
    assert {:error, :admin_required} = RevealDecision.decide(mount, ctx.org_id, dev, req.id, :approve)
    assert grants(req) == []

    # positive control: the disarmed development posture, where that identity is the sanctioned one
    SecurityHost.disarm!()
    assert {:ok, %RevealGrant{}} = RevealDecision.decide(mount, ctx.org_id, dev, req.id, :approve)
  end

  # -- the POST ----------------------------------------------------------------------------------------------------

  test "a different admin approves by POST; one grant, the granted event is on the tenant chain", ctx do
    req = request!(ctx.org_id, "op-post")
    conn = submit(H.log_in(ctx.admin), ctx.org_id, req, "approve")

    assert redirected_to(conn) =~ "#{@path}?"
    assert redirected_to(conn) =~ "status=approved"
    refute_vault_token(response(conn, 302))
    assert [%{requestor_id: "op-post"}] = grants(req)
    assert chained?(ctx.org_id, req, "granted")

    # the page the browser lands on words the outcome and no longer lists the request
    landed = conn |> recycle() |> get(redirected_to(conn)) |> html_response(200)
    assert landed =~ "Reveal approved"
    refute landed =~ "approve-form-#{req.id}"
    refute_vault_token(landed)
  end

  test "deny by POST: no grant, the denied event is on the tenant chain", ctx do
    req = request!(ctx.org_id, "op-deny")
    conn = submit(H.log_in(ctx.admin), ctx.org_id, req, "deny")

    assert redirected_to(conn) =~ "status=denied"
    assert grants(req) == []
    assert status(req) == "denied"
    assert chained?(ctx.org_id, req, "denied")

    # the request is closed: a second POST changes nothing and says so
    again = post(crafted(H.log_in(ctx.owner)), decide_path(req, "approve"), %{"org" => ctx.org_id})
    assert redirected_to(again) =~ "status=already_decided"
    assert grants(req) == []
  end

  test "a request that already holds a grant is given no second one and reads as already decided", ctx do
    req = request!(ctx.org_id, "op-granted")
    login = H.log_in(ctx.admin)
    now = DateTime.utc_now()

    # the grant exists while the request still says pending: the engine refuses under the request's lock
    Repo.insert!(%RevealGrant{
      id: Ecto.UUID.generate(),
      request_id: req.id,
      subject_id: req.subject_id,
      requestor_id: "op-granted",
      granted_by: "somebody-else",
      reason: "ticket 4242",
      expires_at: DateTime.add(now, 600),
      inserted_at: now,
      updated_at: now
    })

    assert redirected_to(submit(login, ctx.org_id, req, "approve")) =~ "status=already_decided"
    assert [%{granted_by: "somebody-else"}] = grants(req)

    # positive control: a request with no grant
    fresh = request!(ctx.org_id, "op-fresh")
    assert redirected_to(submit(login, ctx.org_id, fresh, "approve")) =~ "status=approved"
  end

  test "a member's POST is refused", ctx do
    req = request!(ctx.org_id, "op-role")

    for account <- [ctx.member, ctx.viewer] do
      login = H.log_in(account)
      refute login |> browser() |> get("#{@path}?org=#{ctx.org_id}") |> html_response(200) =~ "approve-form-#{req.id}"

      for action <- ["approve", "deny"],
          do: assert(login |> crafted() |> post(decide_path(req, action), %{"org" => ctx.org_id}) |> response(403))
    end

    assert grants(req) == [] and status(req) == "pending"
    # positive control: an admin's crafted POST is served
    assert redirected_to(post(crafted(H.log_in(ctx.admin)), decide_path(req, "approve"), %{"org" => ctx.org_id})) =~ "status=approved"
  end

  test "an admin demoted after the page was served decides nothing by POST", ctx do
    req = request!(ctx.org_id, "op-demoted")
    login = H.log_in(ctx.admin)
    assert login |> browser() |> get("#{@path}?org=#{ctx.org_id}") |> html_response(200) =~ "approve-form-#{req.id}"

    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :member)
    assert login |> crafted() |> post(decide_path(req, "approve"), %{"org" => ctx.org_id}) |> response(403)
    assert grants(req) == []

    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)
    assert redirected_to(post(crafted(login), decide_path(req, "approve"), %{"org" => ctx.org_id})) =~ "status=approved"
  end

  test "a POST for another org's request is refused; it stays pending", ctx do
    stranger = SpineAccounts.register!()
    foreign = request!(stranger.org.id, "op-foreign")
    mine = request!(ctx.org_id, "op-mine")
    login = H.log_in(ctx.admin)

    for action <- ["approve", "deny"] do
      assert redirected_to(post(crafted(login), decide_path(foreign, action), %{"org" => ctx.org_id})) =~ "status=not_in_queue"
      # naming the other org selects nothing: the person holds no membership there
      conn = post(crafted(login), decide_path(foreign, action), %{"org" => stranger.org.id})
      refute conn.status == 302 and redirected_to(conn) =~ ~r/status=(approved|denied)/
    end

    assert {:error, :not_in_queue} =
             RevealDecision.decide(settings_mount(login, ctx.org_id), ctx.org_id, Reads.party(settings_mount(login, ctx.org_id), %{}, login.session), foreign.id, :approve)

    assert grants(foreign) == [] and status(foreign) == "pending"

    # an id that names nothing, and one that is no id
    for id <- [Ash.UUID.generate(), "not-an-id"],
        do: assert(redirected_to(post(crafted(login), "#{@path}/#{id}/approve", %{"org" => ctx.org_id})) =~ "status=not_in_queue")

    # positive control: the org's own request, and the other org's own admin
    assert redirected_to(post(crafted(login), decide_path(mine, "approve"), %{"org" => ctx.org_id})) =~ "status=approved"
    assert redirected_to(submit(H.log_in(stranger), stranger.org.id, foreign, "approve")) =~ "status=approved"

    # once both are decided, only the org's own request reads as decided: another org's, and an unknown id, still say nothing
    assert redirected_to(post(crafted(login), decide_path(mine, "deny"), %{"org" => ctx.org_id})) =~ "status=already_decided"

    for id <- [foreign.id, Ash.UUID.generate()],
        do: assert(redirected_to(post(crafted(login), "#{@path}/#{id}/approve", %{"org" => ctx.org_id})) =~ "status=not_in_queue")
  end

  test "an operator-plane POST is refused", ctx do
    req = request!(ctx.org_id, "op-plane")
    login = H.log_in(ctx.admin)
    mount = settings_mount(login, ctx.org_id)
    party = Reads.party(mount, %{}, login.session)
    operator_mount = %{mount | plane: Samen.Web.Plane.operator("op-plane-2", ctx.org_id)}

    assert login |> crafted() |> post("#{@operator_path}/#{req.id}/approve", %{"org" => ctx.org_id}) |> response(403)

    for action <- [:approve, :deny],
        do: assert({:error, :operator_plane} = RevealDecision.decide(operator_mount, ctx.org_id, party, req.id, action))

    assert grants(req) == [] and status(req) == "pending"
    # positive control: the same person, the same request, the tenant plane
    assert {:ok, %RevealGrant{}} = RevealDecision.decide(mount, ctx.org_id, party, req.id, :approve)
  end

  test "an approve POST without the CSRF token is refused and decides nothing", ctx do
    req = request!(ctx.org_id, "op-csrf")
    login = H.log_in(ctx.admin)

    for action <- ["approve", "deny"] do
      assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
        login |> browser() |> post(decide_path(req, action), %{"org" => ctx.org_id})
      end
    end

    assert grants(req) == [] and status(req) == "pending"
    assert redirected_to(submit(login, ctx.org_id, req, "approve")) =~ "status=approved"
  end

  test "nobody signed in: the POST goes to the sign-in page and decides nothing", ctx do
    req = request!(ctx.org_id, "op-anon")
    anon = Plug.Conn.put_private(build_conn(), :plug_skip_csrf_protection, true)
    assert redirected_to(post(anon, decide_path(req, "approve"), %{"org" => ctx.org_id})) == "/login"
    assert grants(req) == []
    assert redirected_to(submit(H.log_in(ctx.admin), ctx.org_id, req, "approve")) =~ "status=approved"
  end

  test "a failed queue read or identity lookup decides nothing and says so", ctx do
    req = request!(ctx.org_id, "op-outage")
    login = H.log_in(ctx.admin)
    mount = settings_mount(login, ctx.org_id)
    party = Reads.party(mount, %{}, login.session)
    broken = %{mount | labels: Map.put(mount.labels, :identity_namespace, Samen.WebTest.NoSuchIdentity)}

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :unavailable} = RevealDecision.decide(broken, ctx.org_id, party, req.id, :approve)
      inject_read_faults([:settings_reveal_pending])
      assert {:error, :unavailable} = RevealDecision.decide(mount, ctx.org_id, party, req.id, :approve)
      assert login |> crafted() |> post(decide_path(req, "approve"), %{"org" => ctx.org_id}) |> response(503)
      inject_read_faults([:settings_reveal_person])
      assert {:error, :unavailable} = RevealDecision.decide(mount, ctx.org_id, party, req.id, :approve)
      inject_read_faults([])
    end)

    assert grants(req) == []
    assert {:ok, %RevealGrant{}} = RevealDecision.decide(mount, ctx.org_id, party, req.id, :approve)
  end

  test "the Security page shows the decision, and the queue never shows a value or a vault token", ctx do
    req = request!(ctx.org_id, "op-ledger")
    login = H.log_in(ctx.admin)
    queue = login |> browser() |> get("#{@path}?org=#{ctx.org_id}") |> html_response(200)
    assert queue =~ to_string(req.subject_id) and queue =~ "op-ledger"
    refute_vault_token(queue)

    submit(login, ctx.org_id, req, "approve")
    socket = H.open_socket(login, SecurityLive, "/protected-settings/security", ctx.org_id)
    ledger = render_html(SecurityLive, socket.assigns)
    assert ledger =~ "Reveal granted" and ledger =~ req.subject_id
  end
end
