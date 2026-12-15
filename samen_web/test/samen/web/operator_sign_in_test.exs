defmodule Samen.Web.OperatorSignInTest do
  @moduledoc """
  The person who runs the deployment signs in to the operator console, and nobody else reaches it. The generated app's
  wiring over a real router and endpoint (`Samen.WebTest.OperatorSignInRouter`): the sign-in routes, the home page, and
  the console behind `Samen.Web.AuthGate` and the `Samen.Web.Operator.Authz.operator_org_member_role/3` authority, with the
  gate ARMED.

  Operator authority is an owner or admin membership in EXACTLY the organisation `config otp_app, :operator_org_id` names:

    * anonymous: refused on every `/operator/*` route (the routes are read from the router, not listed by hand);
    * a tenant's owner, an admin of another organisation, a member of the operator organisation below admin, a session
      that carries only the legacy `samen_current_user` key, and anybody while no operator organisation is configured:
      refused on every route;
    * a member of the operator organisation: admitted (positive control with every denial);
    * a membership that is removed stops the next request;
    * the console's sidebar names who is signed in and can sign out; the name is read on the plane of the actor.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest, only: [render_component: 2]

  require Ash.Query

  alias Samen.Identity.AccountCommand
  alias Samen.Identity.AccountCreate
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.OperatorSignInEndpoint
  @router Samen.WebTest.OperatorSignInRouter
  @org_id "0f000000-0000-4000-8000-0000000000aa"
  @password "correct horse battery staple"
  @otp_app SecurityHost.otp_app()

  setup do
    prev_org = Application.get_env(@otp_app, :operator_org_id)
    prev_delivery = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    prev_authority = Application.get_env(@otp_app, :operator_authority)
    Application.put_env(@otp_app, :operator_org_id, @org_id)
    Application.put_env(@otp_app, :operator_authority, {Samen.Web.Operator.Authz, :operator_org_member_role, [@otp_app, Op]})
    SecurityHost.arm!()

    on_exit(fn ->
      SecurityHost.disarm!()

      case prev_authority do
        nil -> Application.delete_env(@otp_app, :operator_authority)
        v -> Application.put_env(@otp_app, :operator_authority, v)
      end

      case prev_org do
        nil -> Application.delete_env(@otp_app, :operator_org_id)
        v -> Application.put_env(@otp_app, :operator_org_id, v)
      end

      case prev_delivery do
        nil -> Application.delete_env(:samen_core, :delivery_env)
        v -> Application.put_env(:samen_core, :delivery_env, v)
      end
    end)

    :ok
  end

  defp mods do
    %{
      org: Op.Org,
      credential: Op.Credential,
      user: Op.User,
      membership: Op.Membership,
      auth_token: Op.AuthToken,
      user_identity: Op.UserIdentity,
      session: Op.Session,
      repo: Samen.WebTest.Repo
    }
  end

  defp email, do: "who-#{System.unique_integer([:positive])}@example.test"

  # Runs a command with its output collected; returns the printed password (when one was printed).
  defp command(fun, argv, opts) do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    io = %{
      stdin: fn -> nil end,
      out: fn line -> Agent.update(agent, &(&1 ++ [line])) end,
      err: fn _ -> :ok end
    }

    capture_log(fn -> send(self(), {:code, fun.(argv, mods(), io, opts)}) end)
    assert_received {:code, 0}
    out = Agent.get(agent, & &1)
    Agent.stop(agent)
    Enum.find_value(out, fn line -> String.starts_with?(line, "password: ") && String.replace_prefix(line, "password: ", "") end)
  end

  defp operator!(address \\ nil) do
    address = address || email()
    password = command(&AccountCommand.operator_create/4, [address], operator_org_id: @org_id, operator_org_name: "Test operator")
    %{email: address, password: password}
  end

  # A person who owns an organisation of their own (and is no operator).
  defp tenant_owner! do
    address = email()
    password = command(&AccountCommand.account_create/4, [address, "--org", "Tenant Co"], [])
    %{email: address, password: password}
  end

  defp credential_id(address), do: AccountCreate.credential_id(address, mods())

  defp memberships(address) do
    cid = credential_id(address)
    users = Op.User |> Ash.Query.filter(credential_id == ^cid) |> Ash.read!(authorize?: false)
    ids = Enum.map(users, & &1.id)
    Op.Membership |> Ash.Query.filter(user_id in ^ids) |> Ash.read!(authorize?: false)
  end

  defp signed_in(person) do
    conn = post(build_conn(), "/login", %{"login" => %{"email" => person.email, "password" => person.password}})
    assert redirected_to(conn) == "/home"
    recycle(conn)
  end

  # Every GET route of the console, read from the router, with a made-up value for each path parameter.
  defp console_routes, do: for(%{verb: :get, path: "/operator" <> _ = path} <- Phoenix.Router.routes(@router), uniq: true, do: path)

  # The routes whose live_session runs the operator authority hook, read from the route metadata (not from a path prefix).
  defp on_mount_routes(router) do
    for %{verb: :get, path: path, metadata: %{phoenix_live_view: {_view, _action, _opts, live_session}}} <- Phoenix.Router.routes(router),
        Enum.any?(live_session.extra[:on_mount] || [], &(&1.id == {Samen.Web.Operator.Authz, :require_operator})),
        uniq: true,
        do: path
  end

  defp console_paths do
    paths = Enum.map(console_routes(), &Regex.replace(~r/:[a-z_]+/, &1, "11111111-1111-4111-8111-111111111111"))

    assert length(paths) == length(console_routes()), "a route was lost walking the router's operator routes"
    assert paths != [], "the router mounts no console routes"
    paths
  end

  defp assert_refused_everywhere(conn) do
    for path <- console_paths() do
      refused = get(conn, path)
      assert redirected_to(refused) == "/login", "#{path} was not refused: #{refused.status}"
    end
  end

  # Admitted is an answer of the page itself: 200, or a redirect that is not the sign-in page. A 404 or 500 is a failure.
  defp assert_admitted_everywhere(conn) do
    for path <- console_paths() do
      answer = get(conn, path)

      case answer.status do
        200 -> :ok
        302 -> refute redirected_to(answer) == "/login", "#{path} refused the operator"
        other -> flunk("#{path} answered #{other}")
      end
    end
  end

  describe "the walk covers every console route" do
    test "the walked routes are exactly the routes that carry the operator authority hook, and there are some" do
      walked = console_routes()
      assert walked != []
      assert MapSet.new(walked) == MapSet.new(on_mount_routes(@router))
    end

    test "a console mounted under another path is found by the hook, not by a prefix; control: a prefix walk would miss it" do
      found = on_mount_routes(Samen.WebTest.OperatorOtherPathRouter)
      assert found != []
      assert Enum.all?(found, &String.starts_with?(&1, "/ops/"))

      prefix_walk = for %{verb: :get, path: "/operator" <> _ = path} <- Phoenix.Router.routes(Samen.WebTest.OperatorOtherPathRouter), do: path
      assert prefix_walk == []
    end

    test "a route dropped from the walk is a failure" do
      dropped = tl(console_routes())
      assert_raise ExUnit.AssertionError, fn -> assert MapSet.new(dropped) == MapSet.new(on_mount_routes(@router)) end
    end
  end

  describe "the console is for the operator organisation's owner or admin" do
    test "anonymous is sent to the sign-in page on every route; control: the operator is not" do
      operator = operator!()
      assert_refused_everywhere(build_conn())

      assert_admitted_everywhere(signed_in(operator))
      assert html_response(get(signed_in(operator), "/operator/accounts"), 200) =~ "Operator plane"
    end

    test "a tenant's owner is refused on every route; control: signed in, they do reach their own home" do
      operator!()
      owner = tenant_owner!()
      conn = signed_in(owner)

      assert_refused_everywhere(conn)
      assert html_response(get(conn, "/home"), 200) =~ "Tenant Co"
    end

    test "an admin of ANOTHER organisation (any id but the configured one) is refused" do
      operator!()
      owner = tenant_owner!()
      [membership] = memberships(owner.email)

      membership
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:role, :admin)
      |> Ash.update!()

      assert_refused_everywhere(signed_in(owner))
    end

    test "a member of the operator organisation below admin is refused" do
      operator = operator!()
      [membership] = memberships(operator.email)

      membership
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:role, :member)
      |> Ash.update!()

      assert_refused_everywhere(signed_in(operator))
    end

    test "an operator-organisation admin is admitted (the role is owner or admin)" do
      operator = operator!()
      [membership] = memberships(operator.email)

      membership
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:role, :admin)
      |> Ash.update!()

      assert_admitted_everywhere(signed_in(operator))
    end

    test "a session that carries only the legacy samen_current_user key is refused, even with an operator's credential id" do
      operator = operator!()
      credential = credential_id(operator.email)

      conn = Phoenix.ConnTest.init_test_session(build_conn(), %{"samen_current_user" => credential})
      assert_refused_everywhere(conn)

      # control: the same person through the framework session is admitted
      assert_admitted_everywhere(signed_in(operator))
    end

    test "with no operator organisation configured nobody has the authority, not even the operator" do
      operator = operator!()
      conn = signed_in(operator)
      assert_admitted_everywhere(conn)

      Application.delete_env(@otp_app, :operator_org_id)
      assert_refused_everywhere(conn)
    end

    test "removing the membership stops the next request of an open session" do
      operator = operator!()
      conn = signed_in(operator)
      assert html_response(get(conn, "/operator/accounts"), 200) =~ "Operator plane"

      for membership <- memberships(operator.email), do: Ash.destroy!(membership, authorize?: false)

      assert redirected_to(get(conn, "/operator/accounts")) == "/login"
    end
  end

  # An open page, as the channel holds it: the sign-in session and the route's mount session through the real
  # `on_mount`, the view's own `mount/3` and `handle_params/3`, on a socket with a real LiveView lifecycle (`live/2` needs
  # `lazy_html`, which samen_web does not depend on). Events and patches are dispatched the way the channel does it: the
  # lifecycle hooks first, the view's own callback only if no hook halted.
  defp open_page(person, view, path, params \\ %{}, opts \\ []) do
    login = post(build_conn(), "/login", %{"login" => %{"email" => person.email, "password" => person.password}})
    session = Plug.Conn.get_session(login)

    mount_session =
      @router
      |> Phoenix.Router.routes()
      |> Enum.find_value(fn %{path: p} = r ->
        if p == path, do: elem(r.metadata.phoenix_live_view, 3)[:extra][:session]
      end)

    mount_session =
      case Keyword.get(opts, :authority) do
        nil ->
          mount_session

        mfa ->
          mount = Samen.Web.Mount.from_session(mount_session["samen_mount"])
          Map.put(mount_session, "samen_mount", Samen.Web.Mount.to_session(%{mount | labels: Map.put(mount.labels, :operator_authority, mfa)}))
      end

    session = Map.merge(session, mount_session)
    socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, :__changed__, %{})

    socket = %{
      socket
      | parent_pid: Keyword.get(opts, :parent_pid),
        assigns: Map.put(socket.assigns, :flash, %{}),
        private: Map.put(socket.private, :lifecycle, %Phoenix.LiveView.Lifecycle{}),
        view: view,
        router: @router
    }

    {:cont, socket} = Samen.Web.Operator.Authz.on_mount(:require_operator, params, session, socket)
    {:ok, socket} = view.mount(params, session, socket)
    uri = "http://localhost" <> String.replace(path, ":id", params["id"] || ":id")
    {:cont, socket} = Phoenix.LiveView.Lifecycle.handle_params(params, uri, socket)
    {:noreply, socket} = own_params(view, params, uri, socket)
    {view, socket, path}
  end

  defp own_params(view, params, uri, socket),
    do: if(function_exported?(view, :handle_params, 3), do: view.handle_params(params, uri, socket), else: {:noreply, socket})

  # `:halted` with the redirect, or `:ran` (the view's own callback saw it).
  defp send_event({view, socket, path}, name, params) do
    case Phoenix.LiveView.Lifecycle.handle_event(name, params, socket) do
      {:halt, socket} ->
        {:halted, socket.redirected}

      {:cont, socket} ->
        {:noreply, socket} = view.handle_event(name, params, socket)
        {:ran, {view, socket, path}}
    end
  end

  defp send_patch({view, socket, path}, query, params) do
    uri = "http://localhost" <> String.replace(path, ":id", params["id"] || ":id") <> query

    case Phoenix.LiveView.Lifecycle.handle_params(params, uri, socket) do
      {:halt, socket} -> {:halted, socket.redirected}
      {:cont, socket} ->
        {:noreply, socket} = own_params(view, params, uri, socket)
        {:ran, {view, socket, path}}
    end
  end

  alias Samen.Web.Operator.{AccountsLive, WebhookDlqLive}

  defp accounts_in_book, do: Op.Org |> Ash.Query.filter(org_id == ^@org_id) |> Ash.count!(authorize?: false)

  defp new_account_page(person) do
    {:ran, page} = person |> open_page(AccountsLive, "/operator/accounts") |> send_event("new_account", %{})
    page
  end

  defp save_account(page), do: send_event(page, "save_new", %{"form" => %{"name" => "Written #{System.unique_integer([:positive])}"}})

  defp remove_membership(person), do: for(m <- memberships(person.email), do: Ash.destroy!(m, authorize?: false))

  defp demote(person) do
    for m <- memberships(person.email) do
      m |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:role, :member) |> Ash.update!()
    end
  end

  describe "an open console page loses its authority with the membership" do
    test "removing the membership: the next event is redirected to sign-in and writes nothing; control: a kept membership writes" do
      kept = operator!()
      before = accounts_in_book()
      assert {:ran, _} = kept |> new_account_page() |> save_account()
      assert accounts_in_book() == before + 1, "control: an operator who keeps the membership creates the account"

      gone = operator!()
      page = new_account_page(gone)
      before = accounts_in_book()
      remove_membership(gone)

      assert {:halted, {:redirect, %{to: "/login"}}} = save_account(page)
      assert accounts_in_book() == before
    end

    test "a demotion below admin: the next event is redirected and writes nothing" do
      person = operator!()
      page = new_account_page(person)
      before = accounts_in_book()
      demote(person)

      assert {:halted, {:redirect, %{to: "/login"}}} = save_account(page)
      assert accounts_in_book() == before
    end

    test "the webhook replay is redirected after removal; control: an operator who keeps the membership gets the page's own answer" do
      id = "11111111-1111-4111-8111-111111111111"
      kept = operator!()
      assert {:ran, _} = kept |> open_page(WebhookDlqLive, "/operator/webhooks") |> send_event("replay", %{"id" => id})

      gone = operator!()
      page = open_page(gone, WebhookDlqLive, "/operator/webhooks")
      remove_membership(gone)
      assert {:halted, {:redirect, %{to: "/login"}}} = send_event(page, "replay", %{"id" => id})
    end

    test "a patch to another page of the list after removal is redirected; control: before removal it runs the view" do
      person = operator!()
      page = open_page(person, Samen.Web.Operator.AccountDetailLive, "/operator/accounts/:id", %{"id" => @org_id})
      assert {:ran, page} = send_patch(page, "?tab=one", %{"id" => @org_id, "tab" => "one"})

      remove_membership(person)
      assert {:halted, {:redirect, %{to: "/login"}}} = send_patch(page, "?tab=two", %{"id" => @org_id, "tab" => "two"})
    end
  end

  # The host authority stub: the role comes from the app env, so a test changes it while the page is open.
  def stub_role(_principal), do: Application.get_env(:samen_web, :operator_stub_role)

  describe "an open page and what changes while it is open" do
    test "a role that changed to a lower accepted role is applied before the page's own gate: the write is refused, nothing is written" do
      Application.put_env(:samen_web, :operator_stub_role, :operator_admin)
      on_exit(fn -> Application.delete_env(:samen_web, :operator_stub_role) end)
      person = operator!()

      {:ran, page} =
        person
        |> open_page(AccountsLive, "/operator/accounts", %{}, authority: {__MODULE__, :stub_role, []})
        |> send_event("new_account", %{})

      before = accounts_in_book()
      assert {:ran, {_, socket, _} = page} = save_account(page)
      assert accounts_in_book() == before + 1, "control: the admin role writes"
      assert socket.assigns.samen_operator_role == :operator_admin

      Application.put_env(:samen_web, :operator_stub_role, :operator_readonly)
      assert {:ran, {_, socket, _}} = save_account(page)
      assert socket.assigns.samen_operator_role == :operator_readonly
      assert accounts_in_book() == before + 1
    end

    test "a server-driven update (a message to the process) is refused after removal; control: kept, the message goes through" do
      replay_params = %{"org_id" => @org_id, "id" => "11111111-1111-4111-8111-111111111111"}

      forge = fn {view, socket, path} ->
        {view, Phoenix.Component.assign(socket, state: :open, playing?: true, frames: [%{}, %{}], index: 0, frame: nil), path}
      end

      kept = operator!()
      {_, socket, _} = kept |> open_page(Samen.Web.Replay.PlayerLive, "/operator/replays/:org_id/:id", replay_params) |> forge.()
      assert {:cont, _} = Phoenix.LiveView.Lifecycle.handle_info(:tick, socket)

      gone = operator!()
      {_, socket, _} = gone |> open_page(Samen.Web.Replay.PlayerLive, "/operator/replays/:org_id/:id", replay_params) |> forge.()
      remove_membership(gone)

      assert {:halt, halted} = Phoenix.LiveView.Lifecycle.handle_info(:tick, socket)
      assert {:redirect, %{to: "/login"}} = halted.redirected
      assert halted.assigns.index == 0
      assert halted.assigns.frame == nil
    end

    test "a child view guards its own events and messages, and takes no patch hook" do
      person = operator!()
      {_, socket, _} = open_page(person, AccountsLive, "/operator/accounts", %{}, parent_pid: self())
      remove_membership(person)

      assert {:halt, halted} = Phoenix.LiveView.Lifecycle.handle_event("save_new", %{}, socket)
      assert {:redirect, %{to: "/login"}} = halted.redirected
      assert {:halt, _} = Phoenix.LiveView.Lifecycle.handle_info(:anything, socket)
      assert {:cont, _} = Phoenix.LiveView.Lifecycle.handle_params(%{}, "http://localhost/operator/accounts", socket)
    end

    test "the page keeps only the session keys the lookup reads" do
      person = operator!()
      {_, socket, _} = open_page(person, AccountsLive, "/operator/accounts")
      kept = socket.assigns.samen_operator_session |> Map.keys() |> Enum.sort()

      assert kept -- ["samen_current_user", "samen_mount", "samen_session_token"] == []
      assert "samen_session_token" in kept
    end

    test "a page with no stored session is refused at its next event" do
      assert {:halt, halted} = Samen.Web.Operator.Authz.recheck_event("save_new", %{}, %Phoenix.LiveView.Socket{})
      assert {:redirect, %{to: "/login"}} = halted.redirected
    end
  end

  describe "the authority function" do
    test "nil is no authority and the answer for every principal that holds no operator membership" do
      operator = operator!()
      owner = tenant_owner!()
      authority = &Samen.Web.Operator.Authz.operator_org_member_role(@otp_app, Op, &1)

      assert authority.(credential_id(operator.email)) == :operator_admin
      assert authority.(credential_id(owner.email)) == nil
      assert authority.(nil) == nil
      assert authority.("not-a-credential") == nil
    end
  end

  describe "the landing after sign-in" do
    test "a person whose only organisation is the operator organisation lands on the console" do
      operator = operator!()
      conn = signed_in(operator)

      assert redirected_to(get(conn, "/home")) == "/operator/accounts"
    end

    test "a person with a tenant organisation and the operator organisation keeps the tenant landing and has a link to the console" do
      owner = tenant_owner!()
      command(&AccountCommand.operator_create/4, [owner.email], operator_org_id: @org_id)
      conn = signed_in(owner)

      html = html_response(get(conn, "/home"), 200)
      assert html =~ "Tenant Co"
      assert html =~ ~s(href="/operator/accounts")
      assert html =~ "Operator console"
    end

    test "control: a tenant's owner who is no operator sees no console link and is not redirected" do
      operator!()
      html = html_response(get(signed_in(tenant_owner!()), "/home"), 200)

      refute html =~ "Operator console"
      refute html =~ "/operator/accounts"
    end
  end

  describe "the console's sidebar" do
    defp operator_with_name! do
      {:ok, org} = AccountCreate.ensure_org(mods(), @org_id, "Test operator")
      address = email()
      attrs = %{email: address, password: @password, org_name: "x", first_name: "Ada", last_name: "Lovelace"}
      {:ok, rows} = AccountCreate.create(attrs, mods(), into: %{org: org, role: :owner})
      %{email: address, password: @password, rows: rows}
    end

    test "names who is signed in and has a Sign out form posting to the router's sign-out route" do
      person = operator_with_name!()
      html = html_response(get(signed_in(person), "/operator/accounts"), 200)

      assert html =~ ~s(id="account-footer")
      assert html =~ "Ada Lovelace"
      assert html =~ "Test operator"
      assert html =~ ~s(id="sign-out-form")
      assert html =~ ~s(action="/logout")
    end

    test "every console route that has the sidebar carries the footer; the others are listed with the reason" do
      person = operator_with_name!()
      conn = signed_in(person)

      no_sidebar = %{
        "/operator/replays/11111111-1111-4111-8111-111111111111" => "the replay pages render their own layout",
        "/operator/replays/11111111-1111-4111-8111-111111111111/11111111-1111-4111-8111-111111111111" =>
          "the replay pages render their own layout"
      }

      for path <- console_paths() do
        answer = get(conn, path)

        cond do
          answer.status != 200 ->
            :ok

          Map.has_key?(no_sidebar, path) ->
            :ok

          String.contains?(answer.resp_body, ~s(id="samen-nav")) or String.contains?(answer.resp_body, ~s(class="side-min")) ->
            assert answer.resp_body =~ ~s(id="account-footer"), "#{path}: a sidebar without the account footer"
            assert answer.resp_body =~ ~s(id="sign-out-form"), "#{path}: a sidebar without the Sign out form"

          true ->
            :ok
        end
      end
    end

    test "links no page the router does not mount (the Portfolio page is mounted only on request)" do
      person = operator_with_name!()
      html = html_response(get(signed_in(person), "/operator/accounts"), 200)
      refute html =~ ~s(href="/operator/aggregate")

      # control: the same sidebar on a render that knows no router still lists it
      bare = render_component(&Samen.Web.Operator.Live.operator_sidebar/1, mount: Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo))
      assert bare =~ ~s(href="/operator/aggregate")
    end

    test "a person with a tenant organisation too gets a link back to their workspace; an operator-only person gets none" do
      owner = tenant_owner!()
      command(&AccountCommand.operator_create/4, [owner.email], operator_org_id: @org_id)
      both = html_response(get(signed_in(owner), "/operator/accounts"), 200)
      assert both =~ ~s(id="operator-your-workspace")
      assert both =~ ~s(href="/home")

      only = html_response(get(signed_in(operator!()), "/operator/accounts"), 200)
      refute only =~ ~s(id="operator-your-workspace")
    end
  end

  describe "masking (the name in the console's footer is vault-routed)" do
    setup do
      %{person: operator_with_name!()}
    end

    defp footer_for(plane, person) do
      labels = %{identity_namespace: Op, __principal__: person.rows.credential.id, __router__: @router}

      mount =
        case plane do
          :tenant ->
            Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, labels: labels)

          :operator ->
            Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo,
              labels: labels,
              plane: Samen.Web.Plane.operator("op-1", @org_id, "test-session")
            )
        end

      socket = Samen.Web.Live.load_account(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, samen_mount: mount}}, @org_id)
      {socket.assigns.samen_mount, Samen.UI.Nav.account(mount, @org_id)}
    end

    test "GREEN: the operator organisation's own plane names the person in the clear", %{person: person} do
      {mount, facts} = footer_for(:tenant, person)

      assert_plane_clear!(facts.name, "Ada Lovelace")
      assert render_component(&Samen.UI.account_footer/1, mount: mount, org_id: @org_id) =~ "Ada Lovelace"
    end

    test "RED: an operator plane without a grant sees the mask, never the name and never a vault token", %{person: person} do
      {mount, facts} = footer_for(:operator, person)

      assert_plane_masked!(facts.name, "Ada Lovelace")
      html = render_component(&Samen.UI.account_footer/1, mount: mount, org_id: @org_id)
      assert_masked_dom!(html, ["Ada", "Lovelace", "Ada Lovelace"])
    end

    test "SABOTAGE twin: only the plane differs, and a footer that leaked the name is detected", %{person: person} do
      {_, tenant} = footer_for(:tenant, person)
      {mount, operator} = footer_for(:operator, person)

      assert_two_plane!(tenant.name, operator.name, "Ada Lovelace")

      leaked = render_component(&Samen.UI.account_footer/1, mount: mount, org_id: @org_id) <> "Ada Lovelace"
      assert_leak_detected!(leaked, "Ada Lovelace")
    end
  end
end
