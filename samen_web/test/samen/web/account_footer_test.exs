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
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.AccountFooterEndpoint
  @password "correct horse battery staple"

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
    do: %{org: Op.Org, credential: Op.Credential, user: Op.User, membership: Op.Membership, auth_token: Op.AuthToken, repo: Samen.WebTest.Repo}

  defp invite_mods,
    do: %{invitation: Op.Invitation, credential: Op.Credential, user: Op.User, membership: Op.Membership, repo: Samen.WebTest.Repo}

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

  # Every parameterless GET route that is a LiveView of the router.
  defp live_paths(router) do
    for %{verb: :get, path: path, metadata: %{phoenix_live_view: _}} <- Phoenix.Router.routes(router),
        not String.contains?(path, ":") and not String.contains?(path, "*"),
        uniq: true,
        do: path
  end

  # -- 1. the form is on every signed-in page ------------------------------------------

  describe "the Sign out form" do
    test "is on every module page that has a sidebar, carries the CSRF token and posts to /logout" do
      owner = onboarded!("Ada", "Lovelace")
      conn = signed_in(owner)

      paths = live_paths(Samen.WebTest.AccountFooterRouter)
      assert length(paths) >= 25, "the router walk found only #{length(paths)} pages"

      sidebar_pages =
        for path <- paths,
            r = page(conn, path, owner.org.id),
            r.status == 200,
            String.contains?(r.resp_body, ~s(id="samen-nav")),
            do: {path, r.resp_body}

      # the walk is not vacuous: the module sidebars and the settings and search ones are in it
      assert length(sidebar_pages) >= 15, "only #{length(sidebar_pages)} sidebar pages: #{inspect(Enum.map(sidebar_pages, &elem(&1, 0)))}"

      for {path, html} <- sidebar_pages do
        form = sign_out_form(html) || flunk("#{path} renders a sidebar and no Sign out form")
        assert form.method == "post", "#{path}: the Sign out form is a #{inspect(form.method)}"
        assert form.action == "/logout", "#{path}: the Sign out form posts to #{inspect(form.action)}"
        assert is_binary(form.token) and form.token != "", "#{path}: the Sign out form carries no CSRF token"
        assert form.text =~ "Sign out"
      end

      # the pages are really the module pages (a sample of each family), not an accident of the filter
      names = Enum.map(sidebar_pages, &elem(&1, 0))
      for needle <- ["/billing", "/crm/companies", "/support", "/marketing/campaigns", "/work", "/notifications", "/files", "/flags", "/automation", "/settings", "/search"] do
        assert needle in names, "#{needle} is not among the sidebar pages that were checked: #{inspect(names)}"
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

  defp footer_for(plane, account) do
    labels = %{identity_namespace: Op, __principal__: account.credential.id}

    mount =
      case plane do
        :tenant -> Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo, labels: labels)
        :operator ->
          Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo,
            labels: labels,
            plane: Samen.Web.Plane.operator("op-1", account.org.id, "test-session")
          )
      end

    {mount, Samen.UI.Nav.account(mount, account.org.id)}
  end

  defp footer_text(html) do
    case Regex.run(~r/id="account-footer".*?<form/s, html) do
      [chunk] -> chunk |> String.replace(~r/<[^>]+>/, " ") |> String.replace(~r/\s+/, " ")
      _ -> flunk("no account footer on the page")
    end
  end

  # -- 4. the name is a vault-routed field ---------------------------------------------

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
end
