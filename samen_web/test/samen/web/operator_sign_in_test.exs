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
  alias Samen.Scopes.Identity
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
      org: Identity.Org,
      credential: Identity.Credential,
      user: Identity.User,
      membership: Identity.Membership,
      auth_token: Identity.AuthToken,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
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
    users = Identity.User |> Ash.Query.filter(credential_id == ^cid) |> Ash.read!(authorize?: false)
    ids = Enum.map(users, & &1.id)
    Identity.Membership |> Ash.Query.filter(user_id in ^ids) |> Ash.read!(authorize?: false)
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

  defp assert_refused_everywhere(conn, carried? \\ false) do
    for path <- console_paths() do
      refused = get(conn, path)
      # nobody is signed in: the page that was asked for goes along; somebody without the role gets the sign-in page alone
      login = if carried?, do: "/login?" <> URI.encode_query(return_to: path), else: "/login"
      assert redirected_to(refused) == login, "#{path} was not refused: #{refused.status}"
    end
  end

  # Admitted is an answer of the page itself: 200, or a redirect that is not the sign-in page. A 404 or 500 is a failure.
  defp assert_admitted_everywhere(conn) do
    for path <- console_paths() do
      answer = get(conn, path)

      case answer.status do
        200 -> :ok
        302 -> refute String.starts_with?(redirected_to(answer), "/login"), "#{path} refused the operator"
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
      assert_refused_everywhere(build_conn(), true)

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

    test "a customer's contact in the operator organisation is refused, whatever role the row has; control: the same person as a team member is admitted" do
      operator = operator!()
      [membership] = memberships(operator.email)
      user = Ash.get!(Identity.User, membership.user_id, authorize?: false)

      user
      |> Ash.Changeset.for_update(:update, %{handle: "acct:#{Ash.UUID.generate()}"}, authorize?: false)
      |> Ash.update!()

      conn = signed_in(operator)
      assert_refused_everywhere(conn)

      Identity.User
      |> Ash.get!(user.id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{handle: user.handle || "team"}, authorize?: false)
      |> Ash.update!()

      assert_admitted_everywhere(conn)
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
      assert_refused_everywhere(conn, true)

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
        if p == path and Map.has_key?(r.metadata, :phoenix_live_view), do: elem(r.metadata.phoenix_live_view, 3)[:extra][:session]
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

  defp accounts_in_book, do: Identity.Org |> Ash.Query.filter(org_id == ^@org_id) |> Ash.count!(authorize?: false)

  defp new_account_page(person), do: open_page(person, AccountsLive, "/operator/accounts")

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

      page = open_page(person, AccountsLive, "/operator/accounts", %{}, authority: {__MODULE__, :stub_role, []})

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

  describe "the activity a sign-in and a switch count for" do
    setup do
      previous = Application.get_env(:samen_core, Samen.Analytics)
      Application.put_env(:samen_core, Samen.Analytics, product_event_resource: Samen.Scopes.Analytics.ProductEvent)

      on_exit(fn ->
        if previous, do: Application.put_env(:samen_core, Samen.Analytics, previous), else: Application.delete_env(:samen_core, Samen.Analytics)
      end)
    end

    defp activity(org_id) do
      Samen.Scopes.Analytics.ProductEvent
      |> Ash.Query.filter(org_id == ^org_id)
      |> Ash.Query.ensure_selected([:event_name])
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.event_name)
    end

    defp org_of(person), do: person.email |> memberships() |> Ash.load!([:org_id], authorize?: false) |> hd() |> Map.fetch!(:org_id)

    test "a sign-in counts for the person's own organisation" do
      owner = tenant_owner!()
      assert activity(org_of(owner)) == []
      signed_in(owner)
      assert activity(org_of(owner)) == [:"session.signed_in"]
    end

    test "a switch counts only for an organisation the person belongs to; control: their own counts" do
      owner = tenant_owner!()
      other = tenant_owner!()
      conn = signed_in(owner)

      assert conn |> post("/switch/org/#{org_of(other)}", %{"return_to" => "/home"}) |> redirected_to() == "/home"
      assert activity(org_of(other)) == []

      post(conn, "/switch/org/#{org_of(owner)}", %{"return_to" => "/home"})
      assert length(activity(org_of(owner))) == 2
    end

    test "nobody signed in counts for nobody" do
      owner = tenant_owner!()
      post(build_conn(), "/switch/org/#{org_of(owner)}", %{"return_to" => "/home"})
      assert activity(org_of(owner)) == []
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

    test "an account links only to a page the router serves" do
      person = operator_with_name!()
      [%{org_id: tenant_id}] = tenant_owner!().email |> memberships() |> Ash.load!([:org_id], authorize?: false)
      html = html_response(get(signed_in(person), "/operator/accounts"), 200)

      assert html =~ "/operator/accounts/#{tenant_id}"
      refute html =~ "/session/org/"
      refute html =~ "/operator/impersonate"

      # control: the same page on a render that knows no router offers both
      bare = render_live(Samen.Web.Operator.AccountsLive, build_operator_mount(@org_id), [])
      assert bare =~ "/session/org/#{tenant_id}?return_to="
      assert bare =~ "/operator/impersonate?org=#{tenant_id}"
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

  # ---------------------------------------------------------------------------------------------------------
  # "New account" with no script: the form on the page, `POST /operator/accounts`, and the owner's invitation
  # ---------------------------------------------------------------------------------------------------------
  describe "New account without JavaScript" do
    setup do
      on_exit(fn -> Application.delete_env(:samen_core, :mail_declared_none) end)
      :ok
    end

    defp token_in(html) do
      [_, token] = Regex.run(~r/id="new-account-nojs-form"[^>]*>\s*<input type="hidden" name="_csrf_token" value="([^"]+)"/, html)
      token
    end

    defp page_token(conn), do: conn |> get("/operator/accounts") |> html_response(200) |> token_in()

    defp invite_mods, do: Map.put(mods(), :invitation, Identity.Invitation)

    defp account_named(name), do: Identity.Org |> Ash.Query.filter(name == ^name) |> Ash.read!(authorize?: false)

    defp audit_rows(like) do
      %{rows: rows} = Samen.WebTest.Repo.query!("SELECT aud_actor_id, aud_subject_id, aud_detail FROM aud_event WHERE aud_detail LIKE $1", [like])
      rows
    end

    defp post_account(conn, form), do: post(conn, "/operator/accounts", %{"form" => form})

    test "the page carries a real form: a POST action, the CSRF token, the name, and an owner email field" do
      conn = signed_in(operator!())
      html = html_response(get(conn, "/operator/accounts"), 200)

      assert html =~ ~s(id="new-account-nojs-form" method="post" action="/operator/accounts")
      assert html =~ ~s(name="form[name]")
      assert html =~ ~s(name="form[owner_email]")
      assert byte_size(page_token(conn)) > 20
    end

    test "GREEN: an operator's POST files the account under the operator organisation, audits it with the operator as actor, and lists it" do
      operator = operator!()
      conn = signed_in(operator)
      name = "Posted Co #{System.unique_integer([:positive])}"

      answer = post_account(conn, %{"name" => name})
      assert redirected_to(answer) == "/operator/accounts"
      assert [%{org_id: @org_id} = org] = account_named(name)
      assert html_response(get(recycle(answer), "/operator/accounts"), 200) =~ name

      assert [[actor, subject, "identity.auth.account_opened" <> _]] = audit_rows("identity.auth.account_opened%") |> Enum.filter(fn [_, s, _] -> s == org.id end)
      assert actor == credential_id(operator.email)
      assert subject == org.id
    end

    test "RED: anonymous, a tenant owner and a member of the operator organisation below the console roles are sent to sign in and write nothing; CONTROL: the operator writes" do
      operator = operator!()
      owner = tenant_owner!()
      below = operator!()
      [membership] = memberships(below.email)
      membership |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:role, :member) |> Ash.update!()

      for {who, conn} <- [anonymous: build_conn(), tenant_owner: signed_in(owner), member_below_console: signed_in(below)] do
        name = "Refused #{who}"
        assert redirected_to(post_account(conn, %{"name" => name})) == "/login", "#{who} was not refused"
        assert account_named(name) == [], "#{who} wrote an account"
      end

      name = "Control Co"
      assert redirected_to(post_account(signed_in(operator), %{"name" => name})) == "/operator/accounts"
      assert [_] = account_named(name)
    end

    test "RED: a read-only operator writes nothing and is told so; CONTROL: the admin and support roles write" do
      operator = operator!()
      mount = Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, domain: Op, plane: Samen.Web.Plane.tenant(), labels: %{operator_org_id: @org_id, otp_app: @otp_app})

      for role <- [:operator_readonly, nil] do
        assert {:error, :forbidden} = Samen.Web.Operator.Accounts.open(mount, role, credential_id(operator.email), %{"name" => "RO #{role}"})
        assert account_named("RO #{role}") == []
      end

      for role <- [:operator_admin, :operator_support] do
        expected = "W #{role}"
        assert {:ok, %{name: ^expected}, :none} = Samen.Web.Operator.Accounts.open(mount, role, credential_id(operator.email), %{"name" => expected})
      end
    end

    test "CSRF: a POST without the page's token is refused and writes nothing; with the token it writes" do
      operator = operator!()
      page = signed_in(operator) |> Plug.Conn.put_private(:plug_skip_csrf_protection, false) |> get("/operator/accounts")
      token = page |> html_response(200) |> token_in()
      conn = recycle(page) |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)

      assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn -> post(conn, "/operator/accounts", %{"form" => %{"name" => "No Token Co"}}) end
      assert account_named("No Token Co") == []

      answer = post(conn, "/operator/accounts", %{"_csrf_token" => token, "form" => %{"name" => "Token Co"}})
      assert redirected_to(answer) == "/operator/accounts"
      assert [_] = account_named("Token Co")
    end

    test "GREEN: an owner address makes a pending OWNER invitation in the new account, sent by the operator, audited by reference, and the owner accepts it" do
      operator = operator!()
      conn = signed_in(operator)
      owner_email = email()
      name = "Owned Co #{System.unique_integer([:positive])}"

      answer = post_account(conn, %{"name" => name, "owner_email" => owner_email})
      assert redirected_to(answer) == "/operator/accounts"
      assert [%{id: org_id}] = account_named(name)

      assert [invitation] = Identity.Invitation |> Ash.Query.filter(org_id == ^org_id) |> Ash.read!(authorize?: false)
      assert invitation.role == :owner
      assert invitation.status == "pending"

      rows = audit_rows("identity.auth.invite_sent%") |> Enum.filter(fn [_, s, _] -> s == invitation.id end)
      assert [[actor, _, detail]] = rows
      assert actor == credential_id(operator.email)
      assert detail =~ "operator account=#{org_id} role=owner"
      refute detail =~ owner_email

      # the mailed link is the only carrier of the token: the response, the redirect page and the list show none
      page = html_response(get(recycle(answer), "/operator/accounts"), 200)
      refute page =~ "/invite/"
      refute page =~ owner_email
    end

    test "the owner accepts the operator's invitation and holds the OWNER role of that account; ManageRole alone cannot grant it" do
      operator = operator!()
      mount = Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, domain: Op, plane: Samen.Web.Plane.tenant(), labels: %{operator_org_id: @org_id, otp_app: @otp_app})
      {:ok, org, :none} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, credential_id(operator.email), %{"name" => "Accept Co"})

      scope = %Samen.Scope{actor: %{id: credential_id(operator.email), org_id: @org_id, role: :member, kind: :tenant, plane: :tenant, verified?: true}}
      address = email()
      assert {:ok, invitation, raw} = Samen.Identity.Invite.create_for_account(invite_mods(), scope, org.id, address)
      assert invitation.role == :owner

      assert {:ok, _} = Samen.Identity.Invite.accept(invite_mods(), raw, password: "a long enough passphrase 123")
      cid = credential_id(address)
      users = Identity.User |> Ash.Query.filter(credential_id == ^cid and org_id == ^org.id) |> Ash.read!(authorize?: false)
      assert [%{role: :owner}] = Identity.Membership |> Ash.Query.filter(user_id in ^Enum.map(users, & &1.id)) |> Ash.read!(authorize?: false)

      # the merged create (the inviter's rank ceiling) refuses the owner role to anyone, an admin of the account included
      admin = %Samen.Scope{actor: %{id: Ecto.UUID.generate(), org_id: org.id, role: :admin, kind: :tenant, plane: :tenant, verified?: true}}
      assert {:error, _} = Samen.Identity.Invite.create(invite_mods(), admin, %{email: email(), role: :owner})
    end

    test "RED: the owner invitation is refused for an account that has a member, for one filed under no organisation, and from a tenant actor; CONTROL: a fresh account passes" do
      operator = operator!()
      mount = Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, domain: Op, plane: Samen.Web.Plane.tenant(), labels: %{operator_org_id: @org_id, otp_app: @otp_app})
      operator_scope = %Samen.Scope{actor: %{id: credential_id(operator.email), org_id: @org_id, role: :member, kind: :tenant, plane: :tenant, verified?: true}}
      invite = fn scope, org_id -> Samen.Identity.Invite.create_for_account(invite_mods(), scope, org_id, email()) end
      count = fn org_id -> Identity.Invitation |> Ash.Query.filter(org_id == ^org_id) |> Ash.count!(authorize?: false) end

      {:ok, fresh, :none} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, credential_id(operator.email), %{"name" => "Fresh Co"})
      {:ok, taken, :none} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, credential_id(operator.email), %{"name" => "Taken Co"})
      owner = tenant_owner!()
      [member] = memberships(owner.email)
      member |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:org_id, taken.id) |> Ash.update!()
      signed_up = Identity.Org |> Ash.Changeset.for_create(:create, %{name: "Signed Up Elsewhere"}, authorize?: false) |> Ash.create!()

      assert {:error, _} = invite.(operator_scope, taken.id)
      assert count.(taken.id) == 0
      assert {:error, _} = invite.(operator_scope, signed_up.id)
      assert count.(signed_up.id) == 0

      tenant = %Samen.Scope{actor: %{id: Ecto.UUID.generate(), org_id: fresh.id, role: :owner, kind: :tenant, plane: :tenant, verified?: true}}
      assert {:error, _} = invite.(tenant, fresh.id)
      assert count.(fresh.id) == 0

      assert {:ok, %{role: :owner}, _raw} = invite.(operator_scope, fresh.id)
      assert count.(fresh.id) == 1
    end

    test "RED: the controller derives the operator authority itself: with no gate in front of it, anonymous, a tenant owner and a member below the console roles write nothing; CONTROL: the operator writes" do
      operator = operator!()
      owner = tenant_owner!()
      below = operator!()
      [membership] = memberships(below.email)
      membership |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:role, :member) |> Ash.update!()

      for {who, conn} <- [anonymous: build_conn(), tenant_owner: signed_in(owner), member_below_console: signed_in(below)] do
        name = "Ungated #{who}"
        assert redirected_to(post(conn, "/operator-bare/accounts", %{"form" => %{"name" => name}})) == "/login", "#{who} was not refused"
        assert account_named(name) == [], "#{who} wrote an account"
      end

      assert redirected_to(post(signed_in(operator), "/operator-bare/accounts", %{"form" => %{"name" => "Ungated Control"}})) == "/operator-bare/accounts"
      assert [_] = account_named("Ungated Control")
    end

    test "RED: the invitation action refuses a write the console did not vouch for, and an account opened with no operator on record; CONTROL: vouched, it passes" do
      operator = operator!()
      mount = Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, domain: Op, plane: Samen.Web.Plane.tenant(), labels: %{operator_org_id: @org_id, otp_app: @otp_app})
      {:ok, account, :none} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, credential_id(operator.email), %{"name" => "Direct Co"})
      actor = %{id: credential_id(operator.email), org_id: account.id, role: :member, kind: :tenant, plane: :tenant, verified?: true}
      scope = %Samen.Scope{actor: actor}
      account_mods = %{org: Identity.Org, membership: Identity.Membership}

      create = fn context ->
        Identity.Invitation
        |> Ash.Changeset.for_create(:create_for_account, %{org_id: account.id, email: [email()]}, scope: scope, context: context)
        |> Ash.create(scope: scope)
      end

      vouched = %{samen_operator_write: true, samen_account_mods: account_mods, samen_operator_org_id: @org_id}
      assert {:error, _} = create.(Map.delete(vouched, :samen_operator_write))
      assert {:error, _} = create.(%{vouched | samen_operator_write: false})
      assert {:error, _} = create.(Map.delete(vouched, :samen_operator_org_id))
      assert {:ok, %{role: :owner}} = create.(vouched)

      op_scope = %Samen.Scope{actor: %{actor | org_id: @org_id}}
      open = fn context ->
        Identity.Org
        |> Ash.Changeset.for_create(:open_account, %{name: "Audit Co #{System.unique_integer([:positive])}", org_id: @org_id}, scope: op_scope, context: context)
        |> Ash.create(scope: op_scope)
      end

      assert {:error, _} = open.(%{samen_operator_write: true})
      assert {:ok, _} = open.(%{samen_operator_write: true, samen_operator_id: actor.id})
    end

    test "a second owner invitation to the same address replaces the first (one live invitation); a non-binary organisation or address is no call at all" do
      operator = operator!()
      mount = Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, domain: Op, plane: Samen.Web.Plane.tenant(), labels: %{operator_org_id: @org_id, otp_app: @otp_app})
      {:ok, account, :none} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, credential_id(operator.email), %{"name" => "Twice Co"})
      scope = %Samen.Scope{actor: %{id: credential_id(operator.email), org_id: @org_id, role: :member, kind: :tenant, plane: :tenant, verified?: true}}
      address = email()

      assert {:ok, _, _} = Samen.Identity.Invite.create_for_account(invite_mods(), scope, account.id, address)
      assert {:ok, second, _} = Samen.Identity.Invite.create_for_account(invite_mods(), scope, account.id, address)
      live = Identity.Invitation |> Ash.Query.filter(org_id == ^account.id and status == "pending") |> Ash.read!(authorize?: false)
      assert Enum.map(live, & &1.id) == [second.id]

      assert_raise FunctionClauseError, fn -> apply(Samen.Identity.Invite, :create_for_account, [invite_mods(), scope, nil, address]) end
      assert_raise FunctionClauseError, fn -> apply(Samen.Identity.Invite, :create_for_account, [invite_mods(), scope, account.id, nil]) end
    end

    test "the owner invitation counts against the operator's own limit and the account's limit; an operator over the limit opens no account" do
      operator = operator!()
      mount = Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, domain: Op, plane: Samen.Web.Plane.tenant(), labels: %{operator_org_id: @org_id, otp_app: @otp_app})
      prev = Application.get_env(:samen_web, Samen.Web.RateLimit)
      on_exit(fn -> if prev, do: Application.put_env(:samen_web, Samen.Web.RateLimit, prev), else: Application.delete_env(:samen_web, Samen.Web.RateLimit) end)
      id = credential_id(operator.email)

      Application.put_env(:samen_web, Samen.Web.RateLimit, limits: %{invite_inviter: {1, 3_600_000}})
      {:ok, a, :sent} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, id, %{"name" => "Lim A", "owner_email" => email()})
      assert {:error, :rate_limited} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, id, %{"name" => "Lim B", "owner_email" => email()})
      assert account_named("Lim B") == []
      assert Identity.Invitation |> Ash.Query.filter(org_id == ^a.id) |> Ash.count!(authorize?: false) == 1

      Application.put_env(:samen_web, Samen.Web.RateLimit, limits: %{invite_org: {1, 3_600_000}})
      other = operator!()
      other_id = credential_id(other.email)
      {:ok, c, :sent} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, other_id, %{"name" => "Lim C", "owner_email" => email()})
      assert {:not_sent, :rate_limited} = Samen.Web.Operator.Accounts.invite_owner(mount, other_id, c, email())
    end

    defp book_mount, do: Samen.Web.Mount.new(:operator, Op, Samen.WebTest.Repo, domain: Op, plane: Samen.Web.Plane.tenant(), labels: %{operator_org_id: @org_id, otp_app: @otp_app})

    test "RED: a request that cannot be honoured creates no account: an owner address that is not one, nested values, no operator person, a read-only role" do
      operator = operator!()
      id = credential_id(operator.email)
      open = fn params, role, person -> Samen.Web.Operator.Accounts.open(book_mount(), role, person, params) end

      assert {:error, :invalid_owner} = open.(%{"name" => "Bad Address Co", "owner_email" => "not-an-address"}, :operator_admin, id)
      assert {:error, :invalid_input} = open.(%{"name" => "Nested Owner Co", "owner_email" => %{"x" => "1"}}, :operator_admin, id)
      assert {:error, :invalid_input} = open.(%{"name" => "Nested Plan Co", "plan" => %{"x" => "1"}}, :operator_admin, id)
      assert {:error, :invalid_input} = open.(%{"name" => %{"x" => "1"}}, :operator_admin, id)
      assert {:error, :invalid_input} = open.("not a map", :operator_admin, id)
      assert {:error, :no_operator} = open.(%{"name" => "Nobody Co"}, :operator_admin, nil)
      assert {:error, :forbidden} = open.(%{"name" => "Read Only Co"}, :operator_readonly, id)

      for name <- ["Bad Address Co", "Nested Owner Co", "Nested Plan Co", "Nobody Co", "Read Only Co"], do: assert(account_named(name) == [])

      # CONTROL: the same person with a good request opens
      assert {:ok, %{name: "Good Co"}, :none} = open.(%{"name" => "Good Co"}, :operator_admin, id)
    end

    test "nested posted values are answered with the invalid-input message by both doors and write nothing" do
      operator = operator!()
      conn = signed_in(operator)
      answer = post(conn, "/operator/accounts", %{"form" => %{"name" => "Nested Door Co", "owner_email" => %{"x" => "1"}}})
      assert redirected_to(answer) == "/operator/accounts"
      assert Phoenix.Flash.get(answer.assigns.flash || %{}, :error) =~ "not understood" or Phoenix.Flash.get(Plug.Conn.get_session(answer, "phoenix_flash") || %{}, :error) =~ "not understood"
      assert account_named("Nested Door Co") == []

      page = open_page(operator, AccountsLive, "/operator/accounts")
      assert {:ran, {_, socket, _}} = send_event(page, "save_new", %{"form" => %{"name" => "Nested Door Co", "plan" => %{"x" => "1"}}})
      assert socket.assigns.flash["error"] =~ "not understood"
      assert account_named("Nested Door Co") == []
    end

    test "both doors say the same words for the same outcome" do
      operator = operator!()
      conn = signed_in(operator)

      posted = post(conn, "/operator/accounts", %{"form" => %{"name" => "Words Co One"}})
      assert posted |> recycle() |> get("/operator/accounts") |> html_response(200) =~ "Account Words Co One created."

      page = open_page(operator, AccountsLive, "/operator/accounts")
      assert {:ran, {_, socket, _}} = send_event(page, "save_new", %{"form" => %{"name" => "Words Co Two"}})
      assert socket.assigns.flash["info"] == "Account Words Co Two created."
      assert Samen.Web.Operator.Accounts.message({:ok, %{name: "Words Co Two"}, :none}) == {:info, "Account Words Co Two created."}
    end

    test "the LiveView door on a deployment that sends no mail writes nothing for a posted owner and names member.add" do
      operator = operator!()
      Application.put_env(:samen_core, :mail_declared_none, true)
      page = open_page(operator, AccountsLive, "/operator/accounts")

      assert {:ran, {_, socket, _}} = send_event(page, "save_new", %{"form" => %{"name" => "No Mail Live Co", "owner_email" => email()}})
      assert socket.assigns.flash["error"] =~ "member.add"
      assert account_named("No Mail Live Co") == []

      assert {:ran, {_, socket, _}} = send_event(page, "save_new", %{"form" => %{"name" => "No Mail Live Plain Co"}})
      assert socket.assigns.flash["info"] =~ "created"
      assert [_] = account_named("No Mail Live Plain Co")
    end

    test "the LiveView door with no operator person in the session writes nothing" do
      operator = operator!()
      {view, socket, _path} = open_page(operator, AccountsLive, "/operator/accounts")
      socket = Phoenix.Component.assign(socket, :samen_operator_session, %{})
      {:noreply, socket} = view.handle_event("save_new", %{"form" => %{"name" => "Nobody Live Co"}}, socket)
      assert socket.assigns.flash["error"] =~ "No operator person"
      assert account_named("Nobody Live Co") == []
    end

    test "a send that fails leaves the account, names Invite an owner, and the account's page re-invites it" do
      operator = operator!()
      prev = Application.get_env(:samen_core, :delivery_env)
      Application.delete_env(:samen_core, :delivery_env)
      mount = book_mount()
      id = credential_id(operator.email)

      assert {:ok, account, {:not_sent, _cause}} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, id, %{"name" => "Failed Send Co", "owner_email" => email()})
      {:error, text} = Samen.Web.Operator.Accounts.message({:ok, account, {:not_sent, :no_mail_service}})
      assert text =~ "Invite an owner"
      refute text =~ "send it again"
      assert Samen.Web.Operator.Accounts.without_members?(mount, account.id)

      if prev, do: Application.put_env(:samen_core, :delivery_env, prev)
      page = open_page(operator, Samen.Web.Operator.AccountDetailLive, "/operator/accounts/:id", %{"id" => account.id})
      assert {:ran, {_, socket, _}} = send_event(page, "invite_owner", %{"form" => %{"owner_email" => email()}})
      assert socket.assigns.flash["info"] =~ "invited"
      assert [%{role: :owner, status: "pending"}] = Identity.Invitation |> Ash.Query.filter(org_id == ^account.id and status == "pending") |> Ash.read!(authorize?: false)
    end

    test "Invite an owner: the account's page offers it for an account with no member only, and its POST has the console's authority" do
      operator = operator!()
      conn = signed_in(operator)
      mount = book_mount()
      id = credential_id(operator.email)
      {:ok, bare, :none} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, id, %{"name" => "Bare Co"})
      {:ok, joined, :none} = Samen.Web.Operator.Accounts.open(mount, :operator_admin, id, %{"name" => "Joined Co"})
      owner = tenant_owner!()
      [m] = memberships(owner.email)
      m |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:org_id, joined.id) |> Ash.update!()

      assert html_response(get(conn, "/operator/accounts/#{bare.id}"), 200) =~ ~s(id="invite-owner-form")
      refute html_response(get(conn, "/operator/accounts/#{joined.id}"), 200) =~ ~s(id="invite-owner-form")

      assert {:error, :forbidden} = Samen.Web.Operator.Accounts.invite_owner_to(mount, :operator_readonly, id, bare.id, email())
      assert {:error, :no_operator} = Samen.Web.Operator.Accounts.invite_owner_to(mount, :operator_admin, nil, bare.id, email())
      assert {:error, :invalid_owner} = Samen.Web.Operator.Accounts.invite_owner_to(mount, :operator_admin, id, bare.id, "not-an-address")
      assert Identity.Invitation |> Ash.Query.filter(org_id == ^bare.id) |> Ash.count!(authorize?: false) == 0

      address = email()
      for path <- ["/operator/accounts/#{bare.id}/owner", "/operator-bare/accounts/#{bare.id}/owner"], who <- [build_conn(), signed_in(tenant_owner!())] do
        assert redirected_to(post(who, path, %{"form" => %{"owner_email" => address}})) == "/login"
      end

      assert Identity.Invitation |> Ash.Query.filter(org_id == ^bare.id) |> Ash.count!(authorize?: false) == 0
      answer = post(conn, "/operator/accounts/#{bare.id}/owner", %{"form" => %{"owner_email" => address}})
      assert redirected_to(answer) == "/operator/accounts/#{bare.id}"
      assert [%{role: :owner}] = Identity.Invitation |> Ash.Query.filter(org_id == ^bare.id) |> Ash.read!(authorize?: false)

      # an account that has a member refuses, with no row written
      refused = post(conn, "/operator/accounts/#{joined.id}/owner", %{"form" => %{"owner_email" => email()}})
      assert redirected_to(refused) == "/operator/accounts/#{joined.id}"
      assert Identity.Invitation |> Ash.Query.filter(org_id == ^joined.id) |> Ash.count!(authorize?: false) == 0
    end

    test "a deployment that sends no mail shows no owner field, names the server command, and a POSTed owner writes nothing; control: a POST without an owner still creates" do
      operator = operator!()
      conn = signed_in(operator)
      Application.put_env(:samen_core, :mail_declared_none, true)

      html = html_response(get(conn, "/operator/accounts"), 200)
      assert html =~ "new-account-no-mail"
      assert html =~ "member.add"
      refute html =~ ~s(id="new-account-nojs-owner")

      answer = post_account(conn, %{"name" => "No Mail Co", "owner_email" => email()})
      assert redirected_to(answer) == "/operator/accounts"
      assert account_named("No Mail Co") == []

      assert redirected_to(post_account(conn, %{"name" => "No Mail Plain Co"})) == "/operator/accounts"
      assert [_] = account_named("No Mail Plain Co")
    end

    test "an owner invitation that is not sent leaves the account, says so, and the invitation is not acceptable (send_failed)" do
      operator = operator!()
      prev = Application.get_env(:samen_core, :delivery_env)
      Application.delete_env(:samen_core, :delivery_env)
      on_exit(fn -> if prev, do: Application.put_env(:samen_core, :delivery_env, prev) end)

      conn = signed_in(operator)
      answer = post_account(conn, %{"name" => "Unsent Co", "owner_email" => email()})
      assert redirected_to(answer) == "/operator/accounts"
      assert [%{id: org_id}] = account_named("Unsent Co")
      invitations = Identity.Invitation |> Ash.Query.filter(org_id == ^org_id) |> Ash.read!(authorize?: false)
      assert Enum.all?(invitations, &(&1.status in ["send_failed", "sending"]))
    end
  end
end
