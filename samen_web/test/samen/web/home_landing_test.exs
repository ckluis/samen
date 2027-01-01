defmodule Samen.Web.HomeLandingTest do
  @moduledoc """
  What a person meets right after signing in, over a real router and endpoint (`Samen.WebTest.HomeRouter`):

    1. sign-in with no return path (or a hostile one) lands on `/home`; a same-site return path keeps priority;
    2. `/home` is behind the tenant gate: signed out it is a redirect to `/login` with no organisation data;
    3. `/home` names the signed-in person's own organisation, the person and the role; a second person in
       another organisation sees theirs, and `?org=` never names an organisation the person does not belong to;
    4. an admin-rank member of an organisation that has not finished onboarding is sent to `/onboarding`;
    5. `/onboarding` without `?org=` is the owner's own wizard and its saves land on that organisation only;
    6. a host that is not enforcing sign-in gives a signed-in person their own organisation without `?org=`,
       and an explicit `?org=` still wins there.

  Every refusal is paired with the positive control that proves the page does render for the person it should.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest


  alias Samen.Identity.Invite
  alias Samen.Identity.Register
  alias Samen.WebTest.Operator, as: Op
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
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
    do: %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Samen.WebTest.Repo}

  defp invite_mods,
    do: %{invitation: Identity.Invitation, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, repo: Samen.WebTest.Repo}

  defp register!(first \\ "Ada", last \\ "Lovelace") do
    n = System.unique_integer([:positive])

    attrs = %{
      org_name: "Landing Co #{n}",
      first_name: first,
      last_name: last,
      email: "landing-#{n}@example.test",
      password: @password
    }

    {:ok, result} = Register.register(attrs, register_mods())
    Samen.WebTest.SpineAccounts.confirm!(result)
    Map.merge(result, %{email: attrs.email, org_name: attrs.org_name, full_name: "#{first} #{last}"})
  end

  defp finish_onboarding!(account) do
    scope = %Samen.Scope{
      actor: %{id: account.user.id, org_id: account.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    mount = Samen.Web.Mount.new(:settings, Op, Samen.WebTest.Repo)
    {:ok, _org} = Samen.Web.Onboarding.complete!(mount, scope, account.org.id)
    account
  end

  # A fresh account that has finished its own onboarding, so `/home` is not redirected to the wizard.
  defp onboarded!(first \\ "Ada", last \\ "Lovelace"), do: first |> register!(last) |> finish_onboarding!()

  defp join!(host, role) do
    invitee = onboarded!("Grace", "Hopper")

    owner_scope = %Samen.Scope{
      actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    {:ok, _invitation, raw_token} = Invite.create(invite_mods(), owner_scope, %{email: invitee.email, role: role})
    {:ok, _joined} = Invite.accept(invite_mods(), raw_token)
    invitee
  end

  defp stamp_membership!(account, org_id, seconds_ago),
    do: Samen.WebTest.SpineAccounts.stamp_membership!(account, org_id, seconds_ago)

  defp sign_in(account, extra \\ %{}) do
    conn = post(build_conn(), "/login", Map.merge(%{"login" => %{"email" => account.email, "password" => @password}}, extra))
    {conn, recycle(conn)}
  end

  defp signed_in(account), do: account |> sign_in() |> elem(1)

  defp org_name_in_db(org_id), do: Ash.get!(Identity.Org, org_id, authorize?: false).name

  # -- 0. the mount the macro builds ----------------------------------------------------

  defmodule CustomPathRouter do
    use Phoenix.Router
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    scope "/" do
      samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, path: "/mine", labels: %{onboarding_path: "/setup"})
    end

    scope "/other" do
      samen_home_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, path: "/home", onboarding_path: "/first-run")
    end
  end

  defp mount_of(router, path) do
    route = router |> Phoenix.Router.routes() |> Enum.find(&(&1.path == path))
    {_view, _action, _opts, live_session} = route.metadata.phoenix_live_view
    Samen.Web.Mount.from_session(get_in(live_session, [:extra, :session, "samen_mount"]))
  end

  describe "samen_home_routes/2 labels" do
    test "a host's own :onboarding_path label wins over the option's default, and survives the session round trip" do
      assert Samen.Web.Mount.label(mount_of(CustomPathRouter, "/mine"), :onboarding_path, nil) == "/setup"
    end

    test "the :onboarding_path option is the label when the host sets none" do
      assert Samen.Web.Mount.label(mount_of(CustomPathRouter, "/other/home"), :onboarding_path, nil) == "/first-run"
    end
  end

  # -- 1. where sign-in lands ----------------------------------------------------------

  describe "sign-in" do
    test "with no return path lands on /home" do
      {conn, _} = sign_in(onboarded!())
      assert redirected_to(conn) == "/home"
    end

    test "with a same-site return path keeps that path (the control for the hostile ones below)" do
      {conn, _} = sign_in(onboarded!(), %{"return_to" => "/billing"})
      assert redirected_to(conn) == "/billing"
    end

    test "a double slash return path lands on /home, not on the supplied value" do
      {conn, _} = sign_in(onboarded!(), %{"return_to" => "//evil.example"})
      assert redirected_to(conn) == "/home"
    end

    test "a absolute url return path lands on /home, not on the supplied value" do
      {conn, _} = sign_in(onboarded!(), %{"return_to" => "https://evil.example"})
      assert redirected_to(conn) == "/home"
    end

    test "a backslash return path lands on /home, not on the supplied value" do
      {conn, _} = sign_in(onboarded!(), %{"return_to" => "/\\evil.example"})
      assert redirected_to(conn) == "/home"
    end

    test "a tab return path lands on /home, not on the supplied value" do
      {conn, _} = sign_in(onboarded!(), %{"return_to" => "/\t/evil.example"})
      assert redirected_to(conn) == "/home"
    end

    test "a bare host return path lands on /home, not on the supplied value" do
      {conn, _} = sign_in(onboarded!(), %{"return_to" => "evil.example"})
      assert redirected_to(conn) == "/home"
    end
  end

  describe "the session at sign-in" do
    test "is a new one: a session token the client brought is gone, a fresh one is in its place" do
      account = onboarded!()
      token_key = Samen.Web.Auth.session_token_key()

      brought = build_conn() |> Plug.Test.init_test_session(%{token_key => "a-token-the-client-brought"})
      conn = post(brought, "/login", %{"login" => %{"email" => account.email, "password" => @password}})

      assert redirected_to(conn) == "/home"
      minted = Plug.Conn.get_session(conn, token_key)
      assert is_binary(minted)
      refute minted == "a-token-the-client-brought"

      # the token the client brought opens nothing; the one the sign-in minted opens /home
      assert brought |> get("/home") |> redirected_to() == "/login?return_to=%2Fhome"
      assert conn |> recycle() |> get("/home") |> html_response(200) =~ account.org_name
    end

    test "two sign-ins of the same person mint two different sessions" do
      account = onboarded!()
      token_key = Samen.Web.Auth.session_token_key()

      {first, _} = sign_in(account)
      {second, _} = sign_in(account)

      refute Plug.Conn.get_session(first, token_key) == Plug.Conn.get_session(second, token_key)
    end
  end

  describe "/ (the root page)" do
    test "signed out it is the app's name with Sign in and Create account, and no organisation data" do
      account = onboarded!()
      html = build_conn() |> get("/") |> html_response(200)

      assert html =~ "Landing App"
      assert html =~ ~s|href="/login"|
      assert html =~ ~s|href="/signup"|
      refute html =~ account.org_name
    end

    test "signed in it is a redirect to /home" do
      account = onboarded!()
      assert account |> signed_in() |> get("/") |> redirected_to() == "/home"
    end
  end

  # -- 2. the gate ---------------------------------------------------------------------

  describe "signed out" do
    test "/home is a redirect to /login and carries no organisation data" do
      account = onboarded!()
      conn = get(build_conn(), "/home")

      assert redirected_to(conn) == "/login?return_to=%2Fhome"
      refute conn.resp_body =~ account.org_name
      refute conn.resp_body =~ account.org.id

      # the control: the same request, signed in, is the page
      assert conn |> recycle() |> then(fn _ -> signed_in(account) end) |> get("/home") |> html_response(200) =~ account.org_name
    end

    test "/home?org=<an organisation id> is also a redirect to /login with no data" do
      account = onboarded!()
      conn = get(build_conn(), "/home?org=#{account.org.id}")

      # the address it came with goes along, and nothing else of the organisation
      assert redirected_to(conn) == "/login?" <> URI.encode_query(return_to: "/home?org=#{account.org.id}")
      refute conn.resp_body =~ account.org_name
    end
  end

  # -- 3. the page ---------------------------------------------------------------------

  describe "/home" do
    test "shows the signed-in person's organisation, name and role; a second person in another organisation sees theirs" do
      ada = onboarded!("Ada", "Lovelace")
      grace = onboarded!("Grace", "Hopper")

      ada_html = ada |> signed_in() |> get("/home") |> html_response(200)
      assert ada_html =~ ada.org_name
      assert ada_html =~ "Ada Lovelace"
      assert ada_html =~ "owner"
      refute ada_html =~ grace.org_name
      refute ada_html =~ "Grace Hopper"

      grace_html = grace |> signed_in() |> get("/home") |> html_response(200)
      assert grace_html =~ grace.org_name
      assert grace_html =~ "Grace Hopper"
      refute grace_html =~ ada.org_name
    end

    test "a member sees the role member, in the owner's organisation" do
      owner = onboarded!()
      member = join!(owner, :member)

      # the invited person holds their own organisation too: ?org= selects among the ones they belong to
      html = member |> signed_in() |> get("/home?org=#{owner.org.id}") |> html_response(200)
      assert html =~ owner.org_name
      # the person is named only if the organisation holds a name for them; the owner's name is never borrowed
      refute html =~ "Ada Lovelace"
      assert html =~ ~r/id="home-role"[^>]*>member</
      refute html =~ ~r/id="home-role"[^>]*>owner</
    end

    test "?org=<another organisation's id> stays on the person's own organisation" do
      mine = onboarded!("Ada", "Lovelace")
      other = onboarded!("Grace", "Hopper")

      conn = mine |> signed_in() |> get("/home?org=#{other.org.id}")

      case conn.status do
        200 ->
          assert conn.resp_body =~ mine.org_name
          refute conn.resp_body =~ other.org_name
          refute conn.resp_body =~ other.org.id

        status ->
          assert status in [302, 403, 404]
          refute conn.resp_body =~ other.org_name
      end

      # the control: ?org= naming the person's own organisation is served
      assert mine |> signed_in() |> get("/home?org=#{mine.org.id}") |> html_response(200) =~ mine.org_name
    end
  end

  # -- 3b. the person's organisations cannot be read, or there are none ------------------

  describe "/home when the person's organisations are not known" do
    test "a failed read of the person's organisations is the error state, never 'no workspace'" do
      account = onboarded!()
      client = signed_in(account)

      inject_read_faults([:current_org_spine_authorized_orgs])
      html = client |> get("/home") |> html_response(200)

      assert html =~ "home-error"
      refute html =~ "No workspace is linked"
      refute html =~ account.org_name
    end

    test "a person whose read succeeded and answered no organisation is told no workspace is linked" do
      account = onboarded!()
      client = signed_in(account)
      Samen.WebTest.SpineAccounts.suspend!(account, account.org.id)

      html = client |> get("/home") |> html_response(200)

      assert html =~ "No workspace is linked to this account yet"
      refute html =~ "home-error"
    end
  end

  # -- 4. the wizard first -------------------------------------------------------------

  describe "an organisation that has not finished onboarding" do
    test "sends its owner to /onboarding" do
      owner = register!()
      conn = owner |> signed_in() |> get("/home")
      assert redirected_to(conn) == "/onboarding?org=#{owner.org.id}"
    end

    test "names the organisation that needs setup, whichever of the person's two organisations is first" do
      person = register!()
      host = onboarded!("Grace", "Hopper")

      scope = %Samen.Scope{actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
      {:ok, _i, raw} = Invite.create(invite_mods(), scope, %{email: person.email, role: :admin})
      {:ok, _} = Invite.accept(invite_mods(), raw)

      own = person.org.id
      other = host.org.id

      for {own_age, other_age} <- [{7200, 3600}, {3600, 7200}] do
        stamp_membership!(person, own, own_age)
        stamp_membership!(person, other, other_age)
        client = signed_in(person)

        # the unfinished organisation is named, whichever order the memberships are in
        assert client |> get("/home?org=#{own}") |> redirected_to() == "/onboarding?org=#{own}"
        # the finished one is served as the page
        assert client |> get("/home?org=#{other}") |> html_response(200) =~ host.org_name

        # with no ?org= the person's first organisation (the older membership) is the one /home shows or sends to setup
        bare = get(client, "/home")

        if own_age > other_age,
          do: assert(redirected_to(bare) == "/onboarding?org=#{own}"),
          else: assert(html_response(bare, 200) =~ host.org_name)
      end
    end

    test "serves /home to the same owner once onboarding is finished (the control)" do
      owner = register!()
      finish_onboarding!(owner)
      assert owner |> signed_in() |> get("/home") |> html_response(200) =~ owner.org_name
    end

    test "serves /home to a member of it: only an admin is sent to the wizard" do
      owner = register!()
      member = join!(owner, :member)
      assert member |> signed_in() |> get("/home?org=#{owner.org.id}") |> html_response(200) =~ owner.org_name
    end
  end

  # -- 5. /onboarding without ?org= ----------------------------------------------------

  describe "/onboarding without ?org=" do
    test "is the signed-in owner's own wizard" do
      mine = register!()
      other = register!("Grace", "Hopper")

      html = mine |> signed_in() |> get("/onboarding") |> html_response(200)
      assert html =~ "Set up your workspace"
      assert html =~ mine.org_name
      assert html =~ mine.org.id
      refute html =~ other.org_name
      refute html =~ "No tenant accounts yet"
    end

    test "a wizard save lands on the owner's organisation and on no other" do
      mine = register!()
      other = register!("Grace", "Hopper")
      other_name = other.org_name
      client = signed_in(mine)

      conn = post(client, "/onboarding/name_org", %{"org" => %{"name" => "Renamed Co"}})

      assert redirected_to(conn) =~ "step=plan"
      assert org_name_in_db(mine.org.id) == "Renamed Co"
      assert org_name_in_db(other.org.id) == other_name
    end

    test "a wizard save that names another organisation in the form stays on the person's own organisation" do
      mine = register!()
      other = register!("Grace", "Hopper")
      other_name = other.org_name

      conn = mine |> signed_in() |> post("/onboarding/name_org", %{"org" => %{"name" => "Hijack Co"}, "org_id" => other.org.id})

      assert redirected_to(conn) =~ "step=plan"
      assert org_name_in_db(other.org.id) == other_name
      assert org_name_in_db(mine.org.id) == "Hijack Co"
    end
  end

  # -- 6. a host that is not enforcing sign-in ------------------------------------------

  describe "a host that does not enforce sign-in" do
    setup do
      SecurityHost.disarm!()
      :ok
    end

    test "a signed-in person gets their own organisation without ?org=" do
      mine = onboarded!("Ada", "Lovelace")
      _other = onboarded!("Grace", "Hopper")

      html = mine |> signed_in() |> get("/home") |> html_response(200)
      assert html =~ mine.org_name
      assert html =~ "Ada Lovelace"
    end

    test "a person signing in on a browser that held another person's organisation choice starts in their own" do
      a = onboarded!("Ada", "Lovelace")
      b = onboarded!("Grace", "Hopper")

      # the browser still carries A's choice of organisation when B signs in
      held = build_conn() |> Plug.Test.init_test_session(%{Samen.Web.CurrentOrg.session_key() => a.org.id})
      signed = post(held, "/login", %{"login" => %{"email" => b.email, "password" => @password}})
      html = signed |> recycle() |> get("/home") |> html_response(200)

      assert html =~ b.org_name
      refute html =~ a.org_name
    end

    test "with nobody signed in it is a development view of the organisation, not a signed-in page" do
      org = onboarded!()
      html = build_conn() |> get("/home?org=#{org.org.id}") |> html_response(200)

      assert html =~ org.org_name
      assert html =~ "A development view of"
      refute html =~ "You&#39;re signed in"
      refute html =~ "Signed in as"
    end

    test "a ?user= naming a person does not make it a signed-in page either: the line says Person" do
      org = onboarded!()
      html = build_conn() |> get("/home?org=#{org.org.id}&user=#{org.user.id}") |> html_response(200)

      assert html =~ "A development view of"
      refute html =~ "Signed in as"
      refute html =~ "You&#39;re signed in"
      assert html =~ "Person"
    end

    test "an explicit ?org= still wins there" do
      mine = onboarded!("Ada", "Lovelace")
      other = onboarded!("Grace", "Hopper")

      html = mine |> signed_in() |> get("/home?org=#{other.org.id}") |> html_response(200)
      assert html =~ other.org_name
      refute html =~ mine.org_name
    end

    test "/onboarding without ?org= is the signed-in owner's own wizard" do
      mine = register!()
      _other = register!("Grace", "Hopper")

      html = mine |> signed_in() |> get("/onboarding") |> html_response(200)
      assert html =~ mine.org_name
    end
  end
end
