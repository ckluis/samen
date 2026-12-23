defmodule Samen.Web.OperatorRecordsLiveTest do
  @moduledoc """
  ADR-056 D4: the operator's record drill-in (`/operator/records/:org_id`). An organisation's records are listed only inside
  an active, ledgered impersonation session for that organisation, and nothing can be written from the page.

  Driven as a REAL signed-in operator over the generated app's operator wiring (`Samen.WebTest.OperatorRecordsHarness`).
  Every refusal has the positive control: the same request with a session, or by the person who may.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  alias Samen.Impersonation
  alias Samen.Web.Operator.RecordsLive
  alias Samen.Web.Settings.SecurityLive
  alias Samen.WebTest.Analytics.ProductEvent
  alias Samen.WebTest.OperatorRecordsHarness, as: O
  alias Samen.WebTest.Records.Loose
  alias Samen.WebTest.{RoleHarness, SpineAccounts}

  @endpoint Samen.WebTest.OperatorSignInEndpoint
  @secret "OPERATOR-SECRET-7c1e"

  setup do
    people = O.setup_people()
    O.seed!(people.a.org.id, %{name: "alpha-record", secret: @secret})
    O.seed!(people.b.org.id, %{name: "bravo-record", secret: "OTHER-SECRET-11"})
    Map.merge(people, %{a_id: people.a.org.id, b_id: people.b.org.id})
  end

  defp names(socket), do: Enum.map(socket.assigns.page.items, & &1.name)

  # -- the session ---------------------------------------------------------------------------------------------------

  test "without a session the page shows the reason form and no row; opening one lists the rows", ctx do
    login = O.log_in(ctx.operator)
    html = O.dead_render(login, ctx.a_id)
    assert html =~ ~s(id="open-session-form")
    assert html =~ ~s(phx-submit="open_session")
    refute html =~ "alpha-record"
    refute html =~ "record-row"

    socket = O.open(login, ctx.a_id)
    assert socket.assigns.impersonation == :denied
    assert names(socket) == []

    refused = O.start_session(socket, "  ")
    assert refused.assigns.open_error =~ "reason"
    assert Impersonation.list_for_org(ctx.a_id) == []
    assert O.start_session(socket, "ada@example.test").assigns.open_error =~ "not the person"
    assert O.event(socket, "open_session").assigns.open_error =~ "reason"
    assert O.event(socket, "open_session", %{"reason" => %{"x" => "y"}}).assigns.open_error =~ "reason"
    assert Impersonation.list_for_org(ctx.a_id) == []

    opened = O.start_session(socket)
    assert opened.assigns.impersonation == :active
    assert names(opened) == ["alpha-record"]
    assert O.html(opened) =~ "alpha-record"
    refute O.html(opened) =~ "open-session-form"
    assert O.dead_render(login, ctx.a_id) =~ "alpha-record"
  end

  test "a session for one organisation lists that organisation only; another's address shows the form", ctx do
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    html = O.html(socket)
    assert html =~ "alpha-record"
    refute html =~ "bravo-record"

    other = O.patch(socket, ctx.b_id)
    assert other.assigns.impersonation == :denied
    assert O.html(other) =~ "open-session-form"
    refute O.html(other) =~ "bravo-record"
    refute O.html(other) =~ "alpha-record"

    assert names(O.patch(other, ctx.a_id)) == ["alpha-record"]
    assert O.patch(socket, "not-a-uuid").assigns.impersonation == :denied
  end

  test "a resource whose policy lets reads through shows only the session's organisation", ctx do
    O.seed!(ctx.a_id, %{name: "loose-alpha"}, Loose)
    O.seed!(ctx.b_id, %{name: "loose-bravo"}, Loose)

    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id, O.loose_path()) |> O.start_session()
    assert names(socket) == ["loose-alpha"]
    assert socket |> O.patch(ctx.b_id) |> O.start_session() |> names() == ["loose-bravo"]
  end

  test "another operator's session admits nobody else", ctx do
    second = SpineAccounts.accept_into!(ctx.operator, :admin)
    _ = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()

    socket = second |> O.log_in() |> O.open(ctx.a_id)
    assert socket.assigns.impersonation == :denied
    assert names(socket) == []
    assert names(O.start_session(socket)) == ["alpha-record"]
  end

  test "a person who is no operator is sent to the sign-in page", ctx do
    login = O.log_in(ctx.a)
    assert redirected_to(get(login.conn, "/operator/records/#{ctx.a_id}")) == "/login"
    assert O.dead_render(O.log_in(ctx.operator), ctx.a_id) =~ "open-session-form"
  end

  test "the session that admitted the view is on the tenant's Security page", ctx do
    security = fn ->
      login = RoleHarness.log_in(ctx.a)
      socket = RoleHarness.live_socket(login, SecurityLive, "/protected-settings/security", ctx.a_id)
      {:noreply, socket} = SecurityLive.handle_params(%{"org" => ctx.a_id}, "http://localhost/x", socket)
      render_html(SecurityLive, socket.assigns)
    end

    refute security.() =~ "ticket 98765"
    page = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session("ticket 98765")
    assert names(page) == ["alpha-record"]

    html = security.()
    assert html =~ "ticket 98765"
    assert html =~ ctx.operator.credential.id
  end

  test "an organisation outside the operator's scope is refused before the form, and a crafted open writes no session", ctx do
    Application.put_env(:samen_web_security_test_host, :fleet_resolution, {__MODULE__, :scope_of, [ctx.b_id]})
    on_exit(fn -> Application.delete_env(:samen_web_security_test_host, :fleet_resolution) end)

    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id)
    assert socket.assigns.impersonation == :out_of_scope
    assert O.html(socket) =~ "not in your scope"
    refute O.html(socket) =~ "open-session-form"

    assert O.start_session(socket).assigns.impersonation != :active
    assert Impersonation.list_for_org(ctx.a_id) == []

    # control: the organisation inside the scope opens; and so does this one once no scope is configured
    assert names(socket |> O.patch(ctx.b_id) |> O.start_session()) == ["bravo-record"]
    Application.delete_env(:samen_web_security_test_host, :fleet_resolution)
    assert names(socket |> O.patch(ctx.a_id) |> O.start_session()) == ["alpha-record"]
  end

  def scope_of(org_id, _operator_id), do: {:accounts, MapSet.new([org_id])}

  # -- read only -----------------------------------------------------------------------------------------------------

  test "crafted write events change no row", ctx do
    login = O.log_in(ctx.operator)

    for {path, resource} <- [{O.item_path(), Samen.WebTest.Records.Item}, {O.loose_path(), Loose}] do
      live = O.seed!(ctx.a_id, %{name: "live-one"}, resource)
      gone = O.seed!(ctx.a_id, %{name: "archived-one"}, resource)
      {:ok, _} = Samen.Archival.archive(gone, scope: Samen.Web.TenantActor.system_scope(login_mount(resource), ctx.a_id))
      before = O.rows(resource)
      assert length(before) >= 2

      active = login |> O.open(ctx.a_id, path) |> O.start_session()
      assert "live-one" in names(active)
      archived = O.event(active, "toggle_archived")
      assert names(archived) == ["archived-one"], "the archived record is on the page a restore would act on"

      for socket <- [active, archived],
          {name, params} <- [
            {"create", %{"record" => %{"name" => "written", "org_id" => ctx.a_id}}},
            {"archive_record", %{"id" => live.id}},
            {"restore_record", %{"id" => gone.id}},
            {"restore", %{"id" => gone.id}},
            {"select", %{"id" => live.id}},
            {"bulk", %{"action" => "archive"}},
            {"something_else", %{}}
          ] do
        after_event = O.event(socket, name, params)
        assert after_event.assigns.flash["error"] =~ "read-only", "#{name} was not refused"
        assert after_event.assigns.page == socket.assigns.page
        # the same event straight at the view, without the page's hooks
        {:noreply, direct} = RecordsLive.handle_event(name, params, socket)
        assert direct.assigns.flash["error"] =~ "read-only"
      end

      assert O.rows(resource) == before
    end
  end

  test "the page offers no write control, and the list mixin is given no resource to write to", ctx do
    html = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session() |> O.html()
    assert html =~ "alpha-record"
    for control <- ["create", "archive_record", "restore_record", "restore", "bulk", "select"], do: refute(html =~ ~s(phx-click="#{control}"))
    refute html =~ "record-form"
    refute html =~ ~s(name="record[)
    assert RecordsLive.__list_config__().resource == nil
  end

  test "an operator's filter is not counted as the organisation's own search", ctx do
    Application.put_env(:samen_core, Samen.Analytics, product_event_resource: ProductEvent)
    on_exit(fn -> Application.delete_env(:samen_core, Samen.Analytics) end)
    # the organisation's own events: the operator's sign-in counts for the operator's organisation
    count = fn -> ProductEvent |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false) |> Enum.count(&(&1.org_id == ctx.a_id)) end
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session() |> O.event("filter", %{"filter" => "alpha"})
    assert names(socket) == ["alpha-record"]
    assert count.() == 0

    # control: the mixin does count a search of the organisation's own list
    mount = login_mount(Samen.WebTest.Records.Item)
    own = %Phoenix.LiveView.Socket{} |> Phoenix.Component.assign(:org_id, ctx.a_id)
    own = Samen.Web.ListLive.init(own, Samen.Web.Records.IndexLive, mount, Samen.Web.TenantActor.system_scope(mount, ctx.a_id))
    _ = Samen.Web.ListLive.handle_list_event("filter", %{"filter" => "alpha"}, own)
    assert count.() == 1
  end

  # -- the filter ----------------------------------------------------------------------------------------------------

  test "the filter matches what the operator reads in clear and never a protected value", ctx do
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    assert names(O.event(socket, "filter", %{"filter" => "alpha"})) == ["alpha-record"]
    assert names(O.event(socket, "filter", %{"filter" => @secret})) == []
    assert names(O.event(socket, "filter", %{"filter" => "vt_"})) == []

    # an organisation's own personal field, stored in clear in the custom bag
    {:ok, _} =
      Samen.CustomFields.define_field(
        %{org_id: ctx.a_id, table_name: "wrl_item", field_name: "nickname", type: :string, pii_declared: true, erasure_specs: [%{table_name: "wrl_item"}]},
        Samen.WebTest.Repo
      )

    O.seed!(ctx.a_id, %{name: "loose-alpha", custom: %{"nickname" => "BAG-SECRET-55"}}, Loose)
    assert Enum.any?(List.flatten(O.rows(Loose)), &(&1["wrl_custom"]["nickname"] == "BAG-SECRET-55"))

    loose = ctx.operator |> O.log_in() |> O.open(ctx.a_id, O.loose_path()) |> O.start_session()
    assert names(O.event(loose, "filter", %{"filter" => "loose"})) == ["loose-alpha"]
    assert names(O.event(loose, "filter", %{"filter" => "BAG-SECRET"})) == []
    refute O.html(loose) =~ "BAG-SECRET"
  end

  test "archived records are listed by the toggle, still inside the session", ctx do
    gone = O.seed!(ctx.a_id, %{name: "archived-one", secret: @secret})
    {:ok, _} = Samen.Archival.archive(gone, scope: Samen.Web.TenantActor.system_scope(login_mount(Samen.WebTest.Records.Item), ctx.a_id))

    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    assert names(socket) == ["alpha-record"]
    toggled = O.event(socket, "toggle_archived")
    assert names(toggled) == ["archived-one"]
    refute O.html(toggled) =~ @secret
  end

  # -- failures ------------------------------------------------------------------------------------------------------

  test "a failed read shows no row and offers a retry; it is neither an empty list nor the reason form", ctx do
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    assert names(socket) == ["alpha-record"]

    inject_read_faults([:records_page])
    {failed, _log} = ExUnit.CaptureLog.with_log(fn -> O.event(socket, "list_retry") end)
    assert failed.assigns.impersonation == :unavailable
    assert names(failed) == []
    html = O.html(failed)
    refute html =~ "alpha-record"
    refute html =~ "open-session-form"
    refute html =~ "No records yet"
    assert html =~ "retry_load"

    clear_read_faults()
    assert names(O.event(failed, "retry_load")) == ["alpha-record"]
  end

  # -- the mount -----------------------------------------------------------------------------------------------------

  test "the account page links to the records only where the console mounts them", ctx do
    login = O.log_in(ctx.operator)
    html = login.conn |> get("/operator/accounts/#{ctx.a_id}") |> html_response(200)
    assert html =~ ~s(href="/operator/records/#{ctx.a_id}")

    without = render_live(Samen.Web.Operator.AccountDetailLive, build_operator_mount(ctx.operator.org.id), [ctx.a_id])
    refute without =~ "account-records-link"
    assert without =~ "account-activity-link"

    paths = Enum.map(Phoenix.Router.routes(Samen.WebTest.OperatorOtherPathRouter), & &1.path)
    assert "/ops/activity/:org_id" in paths
    refute "/ops/records/:org_id" in paths
  end

  test "a console that names half of the records mount does not compile" do
    for records <- ["[domain: Samen.WebTest.Records]", "[resource: Samen.WebTest.Records.Item]", "[]"] do
      name = "Samen.WebTest.HalfRecordsRouter#{System.unique_integer([:positive])}"

      source = """
      defmodule #{name} do
        use Phoenix.Router
        import Phoenix.LiveView.Router
        import Samen.Web.Router

        scope "/" do
          samen_operator_routes(Samen.WebTest.Operator, repo: Samen.WebTest.Repo, records: #{records})
        end
      end
      """

      assert_raise ArgumentError, ~r/records: needs both keys/, fn -> Code.eval_string(source) end
    end

    assert Samen.Web.Router.__records_labels__(%{x: 1}, nil) == %{x: 1}
  end

  test "a mount whose resource the record screen does not serve shows nothing", ctx do
    socket = ctx.operator |> O.log_in() |> O.open(ctx.a_id) |> O.start_session()
    mount = socket.assigns.samen_mount
    broken = %{mount | labels: Map.put(mount.labels, :records_resource, Samen.WebTest.Records.Open)}
    unserved = socket |> Phoenix.Component.assign(:samen_mount, broken) |> O.patch(ctx.a_id)
    assert names(unserved) == []
    assert O.html(unserved) =~ "Records unavailable"

    # an organisation-scoped resource without the inserted_at keyset sort, in its own domain
    unsorted = %{mount | labels: Map.merge(mount.labels, %{records_domain: Samen.WebTest.Docs, records_resource: Samen.WebTest.Docs.Note})}
    unserved = socket |> Phoenix.Component.assign(:samen_mount, unsorted) |> O.patch(ctx.a_id)
    assert names(unserved) == []
    assert O.html(unserved) =~ "Records unavailable"

    # control: the console's own mount serves on the same socket
    refute socket |> O.patch(ctx.a_id) |> O.html() =~ "Records unavailable"
    assert names(socket) == ["alpha-record"]
  end

  defp login_mount(resource), do: Samen.Web.Mount.new(:records, Samen.WebTest.Records, Samen.WebTest.Repo, labels: %{records_resource: resource})
end
