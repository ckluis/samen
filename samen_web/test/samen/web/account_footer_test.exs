defmodule Samen.Web.AccountFooterTest do
  @moduledoc """
  Who is signed in, and the way out, on every signed-in page (`Samen.UI.account_footer/1`, `Samen.UI.sign_out_form/1`),
  over a REAL router with the CSRF pipeline a generated app has (`Samen.WebTest.AccountFooterRouter`):

    1. every module page that renders a sidebar (found by walking the router, not listed by hand) carries a Sign out
       form that posts to `/logout` with a CSRF token, and the home page and the setup wizard (no sidebar) carry it too;
    2. a `POST /logout` without the token is refused and changes nothing; with it, it signs the person out, and the
       cookie the person had before holds no session;
    3. the name, role and organisation are the signed-in person's own: two people in two organisations never see each
       other's, and a teammate sees their own role in the organisation they joined;
    4. the person's name is a vault-routed field: clear on the tenant plane, `••••` on an operator plane, and a render
       that leaked it is detected by the same scan;
    5. a host that does not enforce sign-in (nobody signed in) has nobody to sign out: no form, and no other page's name.

  Every refusal is paired with the positive control that proves the page renders for the person it should.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.Identity.Invite
  alias Samen.Identity.Register
  alias Samen.Web.Mount
  alias Samen.WebTest.Operator, as: Op
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.AccountFooterEndpoint
  @password "correct horse battery staple"
  @router Samen.WebTest.AccountFooterRouter

  setup do
    prev = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    prev_delivery = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(SecurityHost.otp_app(), :auth_required?)
        v -> Application.put_env(SecurityHost.otp_app(), :auth_required?, v)
      end

      case prev_delivery do
        nil -> Application.delete_env(:samen_core, :delivery_env)
        v -> Application.put_env(:samen_core, :delivery_env, v)
      end
    end)

    :ok
  end

  # -- harness ---------------------------------------------------------------------

  defp register_mods,
    do: %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Samen.WebTest.Repo}

  defp invite_mods,
    do: %{invitation: Identity.Invitation, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, repo: Samen.WebTest.Repo}

  defp onboarded!(first, last) do
    n = System.unique_integer([:positive])

    attrs = %{
      org_name: "Footer Co #{n}",
      first_name: first,
      last_name: last,
      email: "footer-#{n}@example.test",
      password: @password
    }

    {:ok, result} = Register.register(attrs, register_mods())
    Samen.WebTest.SpineAccounts.confirm!(result)

    scope = %Samen.Scope{
      actor: %{id: result.user.id, org_id: result.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    {:ok, _org} = Samen.Web.Onboarding.complete!(Mount.new(:settings, Op, Samen.WebTest.Repo), scope, result.org.id)
    Map.merge(result, %{email: attrs.email, org_name: attrs.org_name, full_name: "#{first} #{last}"})
  end

  defp join!(host, role, first, last) do
    invitee = onboarded!(first, last)

    owner_scope = %Samen.Scope{
      actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    {:ok, _invitation, raw} = Invite.create(invite_mods(), owner_scope, %{email: invitee.email, role: role})
    {:ok, _joined} = Invite.accept(invite_mods(), raw)
    invitee
  end

  # `Phoenix.ConnTest` builds conns that skip CSRF protection; a request that must meet it says so.
  defp with_csrf(conn), do: Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)

  defp signed_in(account) do
    conn = post(build_conn(), "/login", %{"login" => %{"email" => account.email, "password" => @password}})
    assert redirected_to(conn) == "/home"
    recycle(conn)
  end

  defp page(conn, path, org_id), do: conn |> get("#{path}?org=#{org_id}")

  # The Sign out form of a page: its action and the hidden fields it posts.
  defp sidebar?(html), do: String.contains?(html, ~s(id="samen-nav")) or String.contains?(html, ~s(class="side-min"))

  defp sign_out_form(html) do
    case Regex.run(~r/<form[^>]*id="sign-out-form"[^>]*>(.*?)<\/form>/s, html) do
      [tag, inner] ->
        [action] = Regex.run(~r/action="([^"]*)"/, tag, capture: :all_but_first)
        token = case Regex.run(~r/name="_csrf_token" value="([^"]+)"/, inner, capture: :all_but_first), do: ([t] -> t; _ -> nil)
        method = case Regex.run(~r/method="([^"]*)"/, tag, capture: :all_but_first), do: ([m] -> m; _ -> nil)
        %{action: action, method: method, token: token, text: inner}

      _ ->
        nil
    end
  end

  # THE THREE LISTS OF THE WALK. Every GET LiveView route of the router is in exactly one of them, by name; a page that
  # moves between lists, appears or disappears fails the test.
  #
  # 1. pages with a sidebar: each must carry the Sign out form (and runs the footer's account read).
  @sidebar_pages ["/crm/companies", "/crm/contacts", "/crm/gallery", "/crm/pipeline", "/crm/calendar", "/crm/dashboard", "/crm/mailbox", "/crm/sequences", "/billing", "/billing/invoices", "/billing/dunning", "/billing/plans", "/billing/usage", "/billing/settings", "/support", "/support/kb", "/marketing/campaigns", "/marketing/segments", "/marketing/leads", "/work", "/work/projects", "/work/timeline", "/work/tree", "/notifications", "/notifications/settings", "/files", "/flags", "/search", "/automation", "/automation/new", "/automation/edit/:id", "/automation/runs", "/automation/decisions", "/settings", "/settings/profile", "/settings/api-keys", "/settings/security", "/settings/members", "/settings/privacy", "/settings/privacy/:id", "/settings/privacy/erasures", "/settings/privacy/data-map", "/settings/feedback", "/settings/invitations", "/settings/reveal-approvals", "/settings/replays", "/ai", "/ai/search", "/ai/crm", "/ai/analytics", "/ai/support", "/ai/agents", "/chat", "/menu", "/csv/import/:resource"]

  # 2. pages that answer 200 WITHOUT a sidebar, with the reason each is not expected to have a footer.
  @pre_actor "a pre-actor page: nobody is signed in on it"
  @own_form "no sidebar: the page carries its own Sign out form and reads the person itself (`assign_mount(..., account: false)`)"

  @no_sidebar_pages %{
    "/signup" => @pre_actor,
    "/reset" => @pre_actor,
    "/login" => @pre_actor,
    "/2fa" => @pre_actor,
    "/onboarding" => @own_form,
    "/home" => @own_form,
    "/settings/security/2fa" => "the two-factor enrolment page is one plain card, with no sidebar",
    "/analytics" => "the own-organisation analytics page is one plain page, with no sidebar"
  }

  # 3. routes not walked, with the reason. The operator console is not mounted in this router: it has its own walk, with the footer and
  # masking proofs, in `operator_sign_in_test.exs`.
  @record_reason "the path names a record or a resource and no one-line factory seeds one: a made-up id would render the not-found state, not the page"
  @token_reason "a one-time token page of a person who is not signed in (pre-actor, no sidebar)"

  @not_walked %{
    "/verify/:token" => @token_reason,
    "/reset/:token" => @token_reason,
    "/invite/:token" => @token_reason,
    "/email/:token" => @token_reason,
    "/verify/code" => "pre-actor: it redirects anyone who has no sign-up marker",
    "/crm/companies/:id" => @record_reason,
    "/crm/contacts/:id" => @record_reason,
    "/support/tickets/:id" => @record_reason,
    "/marketing/campaigns/:id" => @record_reason,
    "/work/tasks/:id" => @record_reason,
    "/files/:id" => @record_reason,
    "/settings/replays/:id" => @record_reason,
    "/ai/agents/:id" => @record_reason,
    "/automation/runs/:id" => @record_reason,
    "/chat/:id" => @record_reason
  }

  # A route whose path parameter is a RESOURCE NAME, not a record, is walked at a real resource (the page renders its real
  # state): the csv import page, at the test host's `Company`.
  @seeded %{"/csv/import/:resource" => "/csv/import/company"}

  defp walk_routes(router) do
    for %{verb: :get, path: path, metadata: %{phoenix_live_view: {view, _, _, _}}} <- Phoenix.Router.routes(router),
        uniq: true,
        do: {path, view}
  end

  # Capture the account reads (`[:samen, :web, :account, :load]`) of this process while `fun` runs: their number.
  defp account_loads(fun) do
    id = {:account_loads, make_ref()}
    me = self()
    :telemetry.attach(id, [:samen, :web, :account, :load], fn _e, _m, _meta, _ -> send(me, :account_load) end, nil)

    try do
      result = fun.()
      {drain_loads(0), result}
    after
      :telemetry.detach(id)
    end
  end

  defp drain_loads(n) do
    receive do
      :account_load -> drain_loads(n + 1)
    after
      0 -> n
    end
  end

  # -- 1. the form is on every signed-in page ------------------------------------------

  describe "the Sign out form" do
    test "is on every module page that has a sidebar (the router's whole walk), carries the CSRF token and posts to the router's sign-out route" do
      owner = onboarded!("Ada", "Lovelace")
      conn = signed_in(owner)

      routes = walk_routes(Samen.WebTest.AccountFooterRouter)
      {skipped, walked} = Enum.split_with(routes, fn {path, _} -> Map.has_key?(@not_walked, path) end)

      results =
        for {path, view} <- walked do
          {loads, r} = account_loads(fn -> page(conn, Map.get(@seeded, path, path), owner.org.id) end)
          {path, view, r.status, r.resp_body, loads}
        end

      bad = for {path, _v, status, _, _} <- results, status != 200, do: {path, status}
      assert bad == [], "pages that answered something else than 200 (list them in @not_walked, with a reason): #{inspect(bad)}"

      with_sidebar = for {path, _v, 200, html, _} <- results, sidebar?(html), do: path
      without = for {path, _v, 200, html, _} <- results, not sidebar?(html), do: path

      assert Enum.sort(with_sidebar) == Enum.sort(@sidebar_pages),
             "pages with a sidebar changed: new #{inspect(with_sidebar -- @sidebar_pages)}, gone #{inspect(@sidebar_pages -- with_sidebar)}"

      assert Enum.sort(without) == Enum.sort(Map.keys(@no_sidebar_pages)),
             "pages without a sidebar changed: new #{inspect(without -- Map.keys(@no_sidebar_pages))}, gone #{inspect(Map.keys(@no_sidebar_pages) -- without)}"

      assert Enum.sort(Enum.map(skipped, &elem(&1, 0))) == Enum.sort(Map.keys(@not_walked)),
             "routes not walked changed: #{inspect(Enum.map(skipped, &elem(&1, 0)))}"

      for {path, _view, 200, html, loads} <- results, path in @sidebar_pages do
        form = sign_out_form(html) || flunk("#{path} renders a sidebar and no Sign out form")
        assert form.method == "post", "#{path}: the Sign out form is a #{inspect(form.method)}"
        assert form.action == "/logout", "#{path}: the Sign out form posts to #{inspect(form.action)}"
        assert is_binary(form.token) and form.token != "", "#{path}: the Sign out form carries no CSRF token"
        assert form.text =~ "Sign out"
        assert loads >= 1, "#{path}: shows the footer but resolved no account"
      end

      # a page with no footer runs no account read
      for {path, _v, 200, _html, loads} <- results, path in Map.keys(@no_sidebar_pages) do
        assert loads == 0, "#{path} shows no account footer but ran #{loads} account read(s)"
      end

    end

    test "is on the home page and on the setup wizard, which have no sidebar" do
      owner = onboarded!("Ada", "Lovelace")
      conn = signed_in(owner)

      home = page(conn, "/home", owner.org.id)
      assert home.status == 200
      assert %{action: "/logout", method: "post", token: token} = sign_out_form(home.resp_body)
      assert is_binary(token)

      wizard = page(conn, "/onboarding", owner.org.id)
      assert wizard.status == 200
      assert %{action: "/logout", method: "post", token: token} = sign_out_form(wizard.resp_body)
      assert is_binary(token)
    end

    test "a page nobody is signed in on has no Sign out form (the control for the pages above)" do
      SecurityHost.disarm!()
      owner = onboarded!("Ada", "Lovelace")

      html = build_conn() |> page("/billing", owner.org.id) |> html_response(200)
      assert html =~ ~s(id="samen-nav")
      assert sign_out_form(html) == nil
      refute html =~ "Sign out"
    end
  end

  # -- 2. the form works ---------------------------------------------------------------

  describe "signing out" do
    test "a POST without the CSRF token is refused and the session stays; with the token the person is signed out" do
      owner = onboarded!("Ada", "Lovelace")
      before = signed_in(owner)

      html = before |> page("/billing", owner.org.id) |> html_response(200)
      %{token: token} = sign_out_form(html)

      # refused: the same POST, with the CSRF check on, and no token
      assert_error_sent 403, fn -> before |> recycle() |> with_csrf() |> post("/logout", %{}) end
      assert before |> recycle() |> page("/billing", owner.org.id) |> html_response(200) =~ "account-footer"

      # the token alone is what is missing: with it the same request signs the person out
      form_conn = before |> recycle() |> page("/billing", owner.org.id)
      assert html_response(form_conn, 200)
      out = form_conn |> recycle() |> with_csrf() |> post("/logout", %{"_csrf_token" => sign_out_form(form_conn.resp_body).token})
      assert redirected_to(out, 302)
      assert is_binary(token)

      # the cookie the person had before holds no session now
      assert before |> recycle() |> page("/billing", owner.org.id) |> redirected_to() =~ "/login"
      # and neither does the one the sign-out answered with
      assert out |> recycle() |> page("/billing", owner.org.id) |> redirected_to() =~ "/login"
    end

    test "a GET of /logout changes nothing" do
      owner = onboarded!("Ada", "Lovelace")
      conn = signed_in(owner)

      assert conn |> get("/logout") |> redirected_to()
      assert conn |> recycle() |> page("/billing", owner.org.id) |> html_response(200) =~ "account-footer"
    end
  end

  # -- 3. whose name, whose role, whose organisation -----------------------------------

  describe "the person shown" do
    test "is the signed-in person's own: two people in two organisations never see each other's" do
      ada = onboarded!("Ada", "Lovelace")
      grace = onboarded!("Grace", "Hopper")

      a = signed_in(ada) |> page("/billing", ada.org.id) |> html_response(200)
      b = signed_in(grace) |> page("/billing", grace.org.id) |> html_response(200)

      assert footer_text(a) =~ "Ada Lovelace"
      assert footer_text(a) =~ ada.org_name
      assert footer_text(a) =~ "owner"
      refute a =~ "Grace Hopper"
      refute a =~ grace.org_name

      assert footer_text(b) =~ "Grace Hopper"
      assert footer_text(b) =~ grace.org_name
      refute b =~ "Ada Lovelace"
      refute b =~ ada.org_name
    end

    test "a teammate sees their own role in the organisation they joined, never the owner's, on every family of page" do
      host = onboarded!("Ada", "Lovelace")
      mate = join!(host, :member, "Grace", "Hopper")
      conn = signed_in(mate)

      for path <- ["/billing", "/crm/companies", "/support", "/work", "/notifications", "/settings"] do
        html = conn |> page(path, host.org.id) |> html_response(200)
        text = footer_text(html)
        # an invited teammate has no name on record (they set a password, not a name): the footer says so plainly
        assert text =~ "Signed in", "#{path}: #{text}"
        assert text =~ "member", "#{path}: #{text}"
        assert text =~ host.org_name, "#{path}: #{text}"
        refute text =~ "Ada Lovelace", "#{path}: #{text}"
        refute text =~ "owner", "#{path}: #{text}"
      end
    end
  end

  # The mount a page carries after `Samen.Web.Live`'s hook resolved the account, and the facts it resolved.
  defp footer_for(plane, account) do
    labels = %{identity_namespace: Op, __principal__: account.credential.id, __router__: @router}

    mount =
      case plane do
        :tenant ->
          Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo, labels: labels)

        :operator ->
          Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo,
            labels: labels,
            plane: Samen.Web.Plane.operator("op-1", account.org.id, "test-session")
          )
      end

    socket = Samen.Web.Live.load_account(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, samen_mount: mount}}, account.org.id)
    {mount_with_account, facts} = {socket.assigns.samen_mount, Samen.UI.Nav.account(mount, account.org.id)}
    {mount_with_account, facts}
  end

  defp footer_text(html) do
    case Regex.run(~r/id="account-footer".*?<form/s, html) do
      [chunk] -> chunk |> String.replace(~r/<[^>]+>/, " ") |> String.replace(~r/\s+/, " ")
      _ -> flunk("no account footer on the page")
    end
  end

  # -- 4. the name is a vault-routed field ---------------------------------------------

  # NOTE on the operator-WITH-grant case (`Samen.MaskingCase`'s `grant:` option): the footer cannot take a grant, because its
  # name is read through `Settings.Reads.get_user_result/3`, which has no grant parameter to inject; the grant path is proven
  # by the surfaces that resolve through `Samen.Api.PiiResolution` with `grant:`.
  describe "masking (the name is vault-routed)" do
    setup do
      account = onboarded!("Ada", "Lovelace")
      %{account: account}
    end

    test "GREEN: the tenant plane names the person in the clear", %{account: account} do
      {mount, facts} = footer_for(:tenant, account)

      assert_plane_clear!(facts.name, "Ada Lovelace")
      html = render_component(&Samen.UI.account_footer/1, mount: mount, org_id: account.org.id)
      assert html =~ "Ada Lovelace"
    end

    test "RED: an operator plane without a grant sees the mask, never the name and never a vault token", %{account: account} do
      {mount, facts} = footer_for(:operator, account)

      assert_plane_masked!(facts.name, "Ada Lovelace")
      html = render_component(&Samen.UI.account_footer/1, mount: mount, org_id: account.org.id)
      assert_masked_dom!(html, ["Ada", "Lovelace", "Ada Lovelace"])
    end

    test "SABOTAGE twin: only the plane differs, and a footer that leaked the name is detected", %{account: account} do
      {_, tenant} = footer_for(:tenant, account)
      {mount, operator} = footer_for(:operator, account)

      assert_two_plane!(tenant.name, operator.name, "Ada Lovelace")

      leaked = render_component(&Samen.UI.account_footer/1, mount: mount, org_id: account.org.id) <> "Ada Lovelace"
      assert_leak_detected!(leaked, "Ada Lovelace")
    end
  end

  # -- 5. the sign-out path is the router's --------------------------------------------

  describe "the form's action" do
    test "follows the router: auth routes mounted under another path make the form post there, and that route signs out" do
      owner = onboarded!("Ada", "Lovelace")
      endpoint = Samen.WebTest.AccountFooterSubsetEndpoint

      login = Phoenix.ConnTest.dispatch(build_conn(), endpoint, :post, "/login", %{"login" => %{"email" => owner.email, "password" => @password}})
      assert redirected_to(login) == "/home"
      before = recycle(login)

      page = Phoenix.ConnTest.dispatch(before, endpoint, :get, "/billing?org=#{owner.org.id}")
      form = sign_out_form(html_response(page, 200)) || flunk("no sign-out form")
      assert form.action == "/account/sign-out"

      out =
        page
        |> recycle()
        |> with_csrf()
        |> then(&Phoenix.ConnTest.dispatch(&1, endpoint, :post, "/account/sign-out", %{"_csrf_token" => form.token}))

      assert redirected_to(out, 302)
      again = Phoenix.ConnTest.dispatch(recycle(before), endpoint, :get, "/billing?org=#{owner.org.id}")
      assert redirected_to(again) =~ "/login"
    end
  end

  # -- 6. the footer reads once per mount and per organisation change ---------------------

  describe "the footer's reads" do
    # `Phoenix.LiveViewTest` cannot drive a connected view here (no `lazy_html`), so the contract is proven on the hook
    # `Samen.Web.Live` attaches to every routed page (`load_account/2`), which is what each `handle_params` runs.
    test "happen at mount and when the organisation changes, never when a navigation changes neither" do
      ada = onboarded!("Ada", "Lovelace")
      grace = onboarded!("Grace", "Hopper")

      mount =
        Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo,
          labels: %{identity_namespace: Op, __principal__: ada.credential.id, __router__: @router}
        )

      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, samen_mount: mount}}

      {first, mounted} = counted(fn -> Samen.Web.Live.load_account(socket, ada.org.id) end)
      assert first > 0
      assert render_component(&Samen.UI.account_footer/1, mount: mounted.assigns.samen_mount, org_id: ada.org.id) =~ "Ada Lovelace"

      # an unrelated re-render or navigation: the same organisation and person again, any number of times: no query
      {none, same} = counted(fn -> mounted |> Samen.Web.Live.load_account(ada.org.id) |> Samen.Web.Live.load_account(ada.org.id) end)
      assert none == 0
      assert same.assigns.samen_mount == mounted.assigns.samen_mount

      # the control: another organisation DOES read (and Ada is no member of it)
      {again, other} = counted(fn -> Samen.Web.Live.load_account(same, grace.org.id) end)
      assert again > 0
      html = render_component(&Samen.UI.account_footer/1, mount: other.assigns.samen_mount, org_id: grace.org.id)
      assert html =~ "Signed in"
      refute html =~ "Ada Lovelace"

      # a footer asked about an organisation other than the one resolved shows nothing of the resolved one
      stale = render_component(&Samen.UI.account_footer/1, mount: mounted.assigns.samen_mount, org_id: grace.org.id)
      refute stale =~ "Ada Lovelace"
      refute stale =~ ada.org_name
    end

    test "a person whose account cannot be resolved still gets \"Signed in\" and the Sign out button" do
      mount = Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo, labels: %{__principal__: "not-a-credential", identity_namespace: Op, __router__: @router})
      socket = Samen.Web.Live.load_account(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, samen_mount: mount}}, Ecto.UUID.generate())
      html = render_component(&Samen.UI.account_footer/1, mount: socket.assigns.samen_mount, org_id: Ecto.UUID.generate())
      assert html =~ "Signed in"
      assert html =~ "sign-out-form"
    end
  end

  # -- 7. renders read nothing; the hook is safe; the generated menu --------------------

  describe "the footer's renders" do
    test "run no query: a page's dead render and its re-renders only show what the hook resolved" do
      ada = onboarded!("Ada", "Lovelace")

      mount =
        Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo,
          labels: %{identity_namespace: Op, __principal__: ada.credential.id, __router__: @router}
        )

      socket = Samen.Web.Live.load_account(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, samen_mount: mount}}, ada.org.id)
      resolved = socket.assigns.samen_mount

      {queries, htmls} =
        counted(fn ->
          for _ <- 1..3, do: render_component(&Samen.UI.account_footer/1, mount: resolved, org_id: ada.org.id)
        end)

      assert queries == 0
      assert Enum.all?(htmls, &(&1 =~ "Ada Lovelace"))
    end
  end

  describe "the account hook" do
    defp routed_socket(extra) do
      struct(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}, router: @router, private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}}, extra)
    end

    defp session_of(mount), do: %{"samen_mount" => Mount.to_session(mount)}

    defp account_hook?(socket) do
      socket.private
      |> Map.get(:lifecycle, %{})
      |> Map.get(:handle_params, [])
      |> Enum.any?(&(&1.id == :samen_account_footer))
    end

    setup do
      %{mount: Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo, labels: %{identity_namespace: Op})}
    end

    test "is attached to a routed page", %{mount: mount} do
      assert routed_socket(%{}) |> Samen.Web.Live.assign_mount(session_of(mount)) |> account_hook?()
    end

    test "is not attached to a nested child LiveView, which mounts all the same", %{mount: mount} do
      child = routed_socket(parent_pid: self()) |> Samen.Web.Live.assign_mount(session_of(mount))
      refute account_hook?(child)
      assert %Mount{} = child.assigns.samen_mount
    end

    test "is not attached to a page that opts out (it shows no account footer, or reads the account itself)", %{mount: mount} do
      refute routed_socket(%{}) |> Samen.Web.Live.assign_mount(session_of(mount), account: false) |> account_hook?()
    end

    test "is not attached with no router (no handle_params stage)", %{mount: mount} do
      refute %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}, private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}} |> Samen.Web.Live.assign_mount(session_of(mount)) |> account_hook?()
    end

    test "the router and the account cannot be set from a session", %{mount: mount} do
      forged = update_in(session_of(mount), ["samen_mount", "labels"], &Map.merge(&1 || %{}, %{"__router__" => Samen.WebTest.AccountFooterRouter, "__account__" => {"x", %{name: "Mallory"}}}))
      rebuilt = Mount.from_session(forged["samen_mount"])
      refute Map.has_key?(rebuilt.labels, :__router__)
      refute Map.has_key?(rebuilt.labels, :__account__)

      # ...and a routed page's own router is the one `assign_mount/2` stashes, whatever the session said
      socket = routed_socket(%{}) |> Samen.Web.Live.assign_mount(forged)
      assert Mount.label(socket.assigns.samen_mount, :__router__, nil) == @router
      refute Mount.label(socket.assigns.samen_mount, :__account__, nil)
    end
  end

  describe "the labels an earlier version read" do
    test "`surfaces:` and `logout_path:` in a host's labels are ignored: the router decides" do
      mount =
        Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo,
          labels: %{__principal__: "someone", __router__: @router, surfaces: [:crm], logout_path: "/elsewhere"}
        )

      assert Samen.UI.Nav.logout_path(mount) == "/logout"
      assert :billing in Samen.UI.Nav.mounted_surfaces(mount)
      assert length(Samen.UI.Nav.mounted_surfaces(mount)) == 8
    end
  end

  describe "the generated /menu page" do
    test "renders with the footer for the organisation it resolved: the person, the role and the organisation, and the Sign out form" do
      ada = onboarded!("Ada", "Lovelace")
      html = signed_in(ada) |> get("/menu") |> html_response(200)

      text = footer_text(html)
      assert text =~ "Ada Lovelace" and text =~ "owner" and text =~ ada.org_name
      assert %{action: "/logout", method: "post"} = sign_out_form(html)
      # the organisation the hook resolved with is the one the footer compares and the nav carries
      assert html =~ ~s(href="/files?org=#{ada.org.id}")
    end
  end

  # `{queries, result}`: how many SQL queries the repo ran while `fun` did (the repo's own telemetry).
  defp counted(fun) do
    id = {:footer_queries, make_ref()}
    me = self()
    prefix = Samen.WebTest.Repo.config()[:telemetry_prefix] ++ [:query]
    :telemetry.attach(id, prefix, fn _e, _m, _meta, _ -> send(me, :footer_query) end, nil)

    try do
      result = fun.()
      {drain(0), result}
    after
      :telemetry.detach(id)
    end
  end

  defp drain(n) do
    receive do
      :footer_query -> drain(n + 1)
    after
      0 -> n
    end
  end
end