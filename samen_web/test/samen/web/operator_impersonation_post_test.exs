defmodule Samen.Web.OperatorImpersonationPostTest do
  @moduledoc """
  ADR-056 D4: the plain POST that opens an audited impersonation session (`POST <operator>/impersonation/:org_id`), for a
  browser without JavaScript. The page's own event and the POST run one function
  (`Samen.Web.Operator.Impersonation.open_for_records/5`).

  Driven with REAL sign-ins, the real router and its CSRF pipeline. Every refusal has the positive control.
  """
  use Samen.WebTest.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest

  alias Samen.Impersonation
  alias Samen.Web.Operator.Impersonation, as: Door
  alias Samen.Web.RateLimit
  alias Samen.WebTest.OperatorRecordsHarness, as: O

  @endpoint Samen.WebTest.OperatorSignInEndpoint
  @host Samen.WebTest.SecurityHost.otp_app()

  setup do
    people = O.setup_people()
    O.seed!(people.a.org.id, %{name: "alpha-record", secret: "POST-SECRET-31"})
    Map.merge(people, %{a_id: people.a.org.id, b_id: people.b.org.id})
  end

  defp to(org_id, base \\ "/operator"), do: "#{base}/impersonation/#{org_id}"
  defp sessions(org_id), do: Impersonation.list_for_org(org_id)
  defp flash(conn, kind), do: Phoenix.Flash.get(conn.assigns.flash, kind)
  def scope_of(org_id, _operator_id), do: {:accounts, MapSet.new([org_id])}

  test "without JavaScript the page's own form opens a session with a reason and leads to the masked records", ctx do
    login = O.log_in(ctx.operator)
    conn = O.submit(login, ctx.a_id, "open-session-form", %{"reason" => "ticket 4242"})
    assert redirected_to(conn) == "/operator/records/#{ctx.a_id}"

    assert [%{operator_id: operator_id, reason: "ticket 4242", active?: true}] = sessions(ctx.a_id)
    assert operator_id == ctx.operator.credential.id

    html = O.follow(conn)
    assert html =~ "alpha-record"
    assert html =~ "••••"
    refute html =~ "POST-SECRET-31"
    assert html =~ "Session opened"

    # on the organisation's own ledger
    entries = Samen.WebTest.Repo.all(from(e in Samen.AuditChain.Entry, where: e.org_id == ^ctx.a_id and e.event_type == "impersonation"))
    assert [%{actor_id: ^operator_id}] = entries
  end

  test "a person who is no operator opens nothing, with the gate in front of the route and without it", ctx do
    for account <- [ctx.a, ctx.b], base <- ["/operator", "/operator-bare"] do
      conn = account |> O.log_in() |> O.crafted() |> post(to(ctx.a_id, base), %{"reason" => "ticket 4242"})
      assert redirected_to(conn) =~ "/login"
    end

    for base <- ["/operator", "/operator-bare"] do
      conn = build_conn() |> post(to(ctx.a_id, base), %{"reason" => "ticket 4242"})
      assert redirected_to(conn) =~ "/login"
    end

    assert sessions(ctx.a_id) == []
    _ = ctx.operator |> O.log_in() |> O.crafted() |> post(to(ctx.a_id, "/operator-bare"), %{"reason" => "ticket 4242"})
    assert [_] = sessions(ctx.a_id)
  end

  test "an operator role that may not write opens nothing, by POST or by the page's event", ctx do
    login = O.log_in(ctx.operator)

    for role <- [:operator_readonly, :operator_break_glass] do
      assert {:error, :not_authorized} = Door.open_for_records(ctx.operator.credential.id, role, ctx.a_id, "ticket 4242", @host)
    end

    with_role(:operator_readonly, fn ->
      conn = login |> O.crafted() |> post(to(ctx.a_id, "/operator-roles"), %{"reason" => "ticket 4242"})
      assert redirected_to(conn) == "/operator-roles/records/#{ctx.a_id}"
      assert flash(conn, :error) =~ "role"
    end)

    readonly = login |> O.open(ctx.a_id) |> Phoenix.Component.assign(:samen_operator_role, :operator_readonly)
    {:noreply, refused} = Samen.Web.Operator.RecordsLive.handle_event("open_session", %{"reason" => "ticket 4242"}, readonly)
    assert refused.assigns.open_error =~ "role"
    assert sessions(ctx.a_id) == []

    with_role(:operator_support, fn ->
      login |> O.crafted() |> post(to(ctx.a_id, "/operator-roles"), %{"reason" => "ticket 4242"})
    end)

    assert [_] = sessions(ctx.a_id)
  end

  defp with_role(role, fun) do
    Application.put_env(:samen_web, :test_console_role, role)
    fun.()
  after
    Application.delete_env(:samen_web, :test_console_role)
  end

  test "a POST without the page's CSRF token opens nothing", ctx do
    login = O.log_in(ctx.operator)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      login |> O.browser() |> post(to(ctx.a_id), %{"reason" => "ticket 4242"})
    end

    assert sessions(ctx.a_id) == []
    _ = O.submit(login, ctx.a_id, "open-session-form", %{"reason" => "ticket 4242"})
    assert [_] = sessions(ctx.a_id)
  end

  test "a missing reason, a malformed one, personal data or a malformed organisation id opens nothing", ctx do
    login = O.log_in(ctx.operator)

    for {params, words} <- [
          {%{}, "reason for access is required"},
          {%{"reason" => "   "}, "reason for access is required"},
          {%{"reason" => %{"x" => "y"}}, "reason for access is required"},
          {%{"reason" => "ada@example.test"}, "not the person"}
        ] do
      conn = login |> O.crafted() |> post(to(ctx.a_id), params)
      assert redirected_to(conn) == "/operator/records/#{ctx.a_id}"
      assert flash(conn, :error) =~ words
      refute flash(conn, :error) =~ "ada@"
    end

    assert sessions(ctx.a_id) == []

    for bad <- ["not-an-id", "..%2f..%2flogin", "%2f%2fevil.example"] do
      conn = login |> O.crafted() |> post(to(bad), %{"reason" => "ticket 4242"})
      assert String.starts_with?(redirected_to(conn), "/operator/records/")
      assert flash(conn, :error)
    end
  end

  test "an organisation outside the operator's account scope gets no session", ctx do
    Application.put_env(@host, :fleet_resolution, {__MODULE__, :scope_of, [ctx.b_id]})
    on_exit(fn -> Application.delete_env(@host, :fleet_resolution) end)
    login = O.log_in(ctx.operator)
    conn = login |> O.crafted() |> post(to(ctx.a_id), %{"reason" => "ticket 4242"})
    assert flash(conn, :error) =~ "not in your scope"
    assert sessions(ctx.a_id) == []

    _ = login |> O.crafted() |> post(to(ctx.b_id), %{"reason" => "ticket 4242"})
    assert [_] = sessions(ctx.b_id)
  end

  test "openings are limited per operator, the POST and the event together", ctx do
    RateLimit.reset()
    prev = Application.get_env(:samen_web, RateLimit)
    Application.put_env(:samen_web, RateLimit, limits: %{operator_session_open: {2, 3_600_000}})
    on_exit(fn -> if prev, do: Application.put_env(:samen_web, RateLimit, prev), else: Application.delete_env(:samen_web, RateLimit) end)

    login = O.log_in(ctx.operator)
    page = O.open(login, ctx.b_id)
    for _ <- 1..2, do: login |> O.crafted() |> post(to(ctx.a_id), %{"reason" => "ticket 4242"})
    assert length(sessions(ctx.a_id)) == 2

    conn = login |> O.crafted() |> post(to(ctx.a_id), %{"reason" => "ticket 4242"})
    assert flash(conn, :error) =~ "Too many"
    assert O.start_session(page).assigns.open_error =~ "Too many"
    assert length(sessions(ctx.a_id)) == 2
    assert sessions(ctx.b_id) == []

    RateLimit.reset()
    assert O.start_session(page).assigns.impersonation == :active
  end

  test "the POST doors exist only on a console that mounts the records" do
    posts = fn router -> for %{verb: :post, path: path} <- Phoenix.Router.routes(router), do: path end
    assert "/operator/impersonation/:org_id" in posts.(Samen.WebTest.OperatorSignInRouter)
    assert "/operator/records/:org_id/reveal" in posts.(Samen.WebTest.OperatorSignInRouter)
    refute Enum.any?(posts.(Samen.WebTest.OperatorOtherPathRouter), &(&1 =~ "impersonation" or &1 =~ "reveal"))
  end
end
