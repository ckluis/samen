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
  defp console_paths do
    paths =
      for %{verb: :get, path: "/operator" <> _ = path} <- Phoenix.Router.routes(@router), uniq: true do
        Regex.replace(~r/:[a-z_]+/, path, "11111111-1111-4111-8111-111111111111")
      end

    assert length(paths) >= 15, "the router mounts fewer console routes than expected: #{inspect(paths)}"
    paths
  end

  defp assert_refused_everywhere(conn) do
    for path <- console_paths() do
      refused = get(conn, path)
      assert redirected_to(refused) == "/login", "#{path} was not refused: #{refused.status}"
    end
  end

  defp assert_admitted_everywhere(conn) do
    for path <- console_paths() do
      answer = get(conn, path)
      refute answer.status == 302 and redirected_to(answer) == "/login", "#{path} refused the operator"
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
