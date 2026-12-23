defmodule Samen.WebTest.OperatorRecordsHarness do
  @moduledoc """
  Drives the operator's record drill-in (`Samen.Web.Operator.RecordsLive`) as a REAL signed-in operator: a spine login
  through `Samen.WebTest.OperatorSignInEndpoint`, the route's own mount session, the real
  `Samen.Web.Operator.Authz` hooks, and events, patches and messages delivered in the channel's order (lifecycle hooks
  first, then the view).
  """
  import ExUnit.Assertions
  import Phoenix.ConnTest, except: [patch: 2]

  alias Phoenix.LiveView.Lifecycle
  alias Samen.Web.Operator.{Authz, RecordsLive}
  alias Samen.WebTest.{Records, Repo, SecurityHost, SpineAccounts}

  @endpoint Samen.WebTest.OperatorSignInEndpoint
  @router Samen.WebTest.OperatorSignInRouter
  @otp_app SecurityHost.otp_app()

  @doc "The console whose resource is `Records.Item` / the one over `Records.Loose`."
  def item_path, do: "/operator/records/:org_id"
  def loose_path, do: "/operator-bare/records/:org_id"

  @doc "Arms the host and registers an operator and two tenants (`a`, `b`: the owners). Call from `setup`."
  def setup_people do
    for {app, key, value} <- [
          {:samen_core, :delivery_env, :test},
          {@otp_app, :auth_required?, true},
          {@otp_app, :operator_authority, {Authz, :operator_org_member_role, [@otp_app, Samen.WebTest.Operator]}}
        ],
        do: put_env(app, key, value)

    operator = SpineAccounts.register!()
    put_env(@otp_app, :operator_org_id, operator.org.id)
    %{operator: operator, a: SpineAccounts.register!(), b: SpineAccounts.register!()}
  end

  defp put_env(app, key, value) do
    prev = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(app, key, v)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  @doc "Signs `account` in through the real `POST /login`: the conn and its session."
  def log_in(account) do
    conn = post(build_conn(), "/login", %{"login" => %{"email" => account.email, "password" => SpineAccounts.password()}})
    assert redirected_to(conn)
    %{conn: recycle(conn), session: Plug.Conn.get_session(conn)}
  end

  @doc "The page as the browser first gets it (the dead render through the real router)."
  def dead_render(login, org_id), do: login.conn |> get("/operator/records/#{org_id}") |> html_response(200)

  @doc "A browser: CSRF protection on (`Phoenix.ConnTest` skips it by default). `crafted/1` leaves it off, to reach the action."
  def browser(login), do: Plug.Conn.put_private(login.conn, :plug_skip_csrf_protection, false)
  def crafted(login), do: Plug.Conn.put_private(login.conn, :plug_skip_csrf_protection, true)

  @doc "The page's own form `id`, read off the served page and submitted like a browser with no script would, `typed` filled in."
  def submit(login, org_id, id, typed) do
    served = login |> browser() |> get("/operator/records/#{org_id}")
    form = served |> html_response(200) |> form!(id)
    [_, to] = Regex.run(~r/action="([^"]*)"/, form)
    assert form =~ ~s(method="post")

    fields =
      for [input] <- Regex.scan(~r/<input[^>]*>/, form),
          [_, name] <- [Regex.run(~r/name="([^"]*)"/, input)],
          into: %{},
          do: {name, with([_, value] <- Regex.run(~r/value="([^"]*)"/, input), do: value)}

    assert Map.has_key?(fields, "_csrf_token")
    served |> recycle() |> Plug.Conn.put_private(:plug_skip_csrf_protection, false) |> post(to, Map.merge(fields, typed))
  end

  @doc "The form with that id in `html`."
  def form!(html, id) do
    case Regex.run(~r/<form[^>]*id="#{id}".*?<\/form>/s, html) do
      [form] -> form
      nil -> flunk("the page has no form #{id}")
    end
  end

  @doc "The page a redirect leads to."
  def follow(conn), do: conn |> recycle() |> get(redirected_to(conn)) |> html_response(200)

  @doc "The OPEN page: the route's mount session, the operator hooks, `mount/3` and the first `handle_params/3`."
  def open(login, org_id, path \\ "/operator/records/:org_id") do
    session = Map.merge(login.session, mount_session(path))
    params = %{"org_id" => org_id}
    socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, :__changed__, %{})

    socket = %{
      socket
      | assigns: Map.put(socket.assigns, :flash, %{}),
        private: Map.put(socket.private, :lifecycle, %Lifecycle{}),
        view: RecordsLive,
        router: @router,
        transport_pid: self()
    }

    {:cont, socket} = Authz.on_mount(:require_operator, params, session, socket)
    {:ok, socket} = RecordsLive.mount(params, session, socket)
    patch(socket, org_id)
  end

  defp mount_session(path) do
    Enum.find_value(Phoenix.Router.routes(@router), fn
      %{path: ^path, metadata: %{phoenix_live_view: {_view, _action, _opts, live_session}}} -> live_session.extra[:session]
      _ -> nil
    end) || flunk("no route #{path}")
  end

  @doc "A patch to the drill-in of `org_id` on the open page."
  def patch(socket, org_id) do
    params = %{"org_id" => org_id}
    uri = "http://localhost/operator/records/#{org_id}"
    {:cont, socket} = Lifecycle.handle_params(params, uri, socket)
    {:noreply, socket} = RecordsLive.handle_params(params, uri, socket)
    socket
  end

  @doc "An event as the channel delivers it."
  def event(socket, name, params \\ %{}) do
    case Lifecycle.handle_event(name, params, socket) do
      {:halt, socket} ->
        socket

      {:cont, socket} ->
        {:noreply, socket} = RecordsLive.handle_event(name, params, socket)
        socket
    end
  end

  @doc "The page's own `:recheck` message, as the channel delivers it."
  def recheck(socket) do
    {:cont, socket} = Lifecycle.handle_info(:recheck, socket)
    {:noreply, socket} = RecordsLive.handle_info(:recheck, socket)
    socket
  end

  @doc "The rendered page."
  def html(socket), do: Samen.WebTest.DataCase.render_html(RecordsLive, socket.assigns)

  @doc "Opens a session for `org_id` through the page's own form; the page after it."
  def start_session(socket, reason \\ "ticket 4242"), do: event(socket, "open_session", %{"reason" => reason})

  @doc "Creates a record in `org_id` through the resource's governed create."
  def seed!(org_id, attrs, resource \\ Records.Item) do
    mount = Samen.Web.Mount.new(:records, Records, Repo, labels: %{records_resource: resource})

    resource
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org_id), scope: Samen.Web.TenantActor.system_scope(mount, org_id))
    |> Ash.create!()
  end

  @doc "Every row of `resource` as stored (all organisations, archived ones too), to prove nothing was written."
  def rows(resource \\ Records.Item) do
    table = AshPostgres.DataLayer.Info.table(resource)
    %{rows: rows} = Ecto.Adapters.SQL.query!(Repo, "SELECT to_jsonb(t) FROM #{table} t ORDER BY 1", [])
    rows
  end

  @doc "A live grant for `requestor` over `record`, approved by `approver` (needs `Samen.WebTest.Approvals.wire!/0`)."
  def grant!(requestor, record, org_id, approver, opts \\ %{}) do
    {:ok, req} =
      Samen.Reveal.Grants.request(%{
        subject_id: record.id,
        requestor_id: requestor.credential.id,
        reason: "ticket 4242",
        resource: "Samen.WebTest.Records.Item",
        action: "reveal_wrr",
        org_id: org_id
      })

    {:ok, grant} = Samen.Reveal.Grants.approve(req, Map.merge(%{granted_by: approver.credential.id, org_id: org_id}, opts))
    grant
  end
end
