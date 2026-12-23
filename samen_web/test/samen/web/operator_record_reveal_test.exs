defmodule Samen.Web.OperatorRecordRevealTest do
  @moduledoc """
  ADR-056 D4: an operator asks for the protected fields of ONE record of the organisation they hold a session for. The
  page's event and the plain POST (`POST <operator>/records/:org_id/reveal`) run one function,
  `Samen.Web.Operator.RecordReveal.request/4`. A request grants nothing.

  Driven with REAL sign-ins, the real router and its CSRF pipeline, and the real approvals engine. Every refusal has the
  positive control.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Ecto.Query
  import Phoenix.ConnTest

  alias Samen.Reveal.{Grants, RevealGrant, RevealRequest}
  alias Samen.Web.Operator.{Impersonation, RecordReveal}
  alias Samen.Web.RateLimit
  alias Samen.WebTest.OperatorRecordsHarness, as: O
  alias Samen.WebTest.{Records, Repo}

  @endpoint Samen.WebTest.OperatorSignInEndpoint
  @secret "REQUESTED-SECRET-55d0"

  setup do
    Samen.WebTest.Approvals.wire!()
    people = O.setup_people()
    record = O.seed!(people.a.org.id, %{name: "alpha-record", secret: @secret})
    foreign = O.seed!(people.b.org.id, %{name: "bravo-record", secret: "FOREIGN-SECRET-9"})
    login = O.log_in(people.operator)
    Map.merge(people, %{record: record, foreign: foreign, login: login, a_id: people.a.org.id, b_id: people.b.org.id})
  end

  defp to(org_id, base \\ "/operator"), do: "#{base}/records/#{org_id}/reveal"
  defp requests, do: Repo.all(from(q in RevealRequest, order_by: q.inserted_at))
  defp flash(conn, kind), do: Phoenix.Flash.get(conn.assigns.flash, kind)
  defp session!(ctx, org_id \\ nil), do: {:ok, _} = Samen.Impersonation.open(Samen.OperatorPlane.Actor.new(ctx.operator.credential.id, :operator_admin), org_id || ctx.a_id, "ticket 4242")
  defp ask(ctx, org_id, params, base \\ "/operator"), do: ctx.login |> O.crafted() |> post(to(org_id, base), params)

  defp events(org_id) do
    {:ok, events} = Samen.AuditChain.reveal_events_result(org_id)
    events
  end

  test "without JavaScript the row's own form files one request; the value stays masked", ctx do
    session!(ctx)
    form = "request-reveal-#{ctx.record.id}"
    html = O.dead_render(ctx.login, ctx.a_id)
    assert O.form!(html, form) =~ ~s(value="ticket 4242"), "the reason starts as the session's"
    assert html =~ "all protected fields"

    conn = O.submit(ctx.login, ctx.a_id, form, %{})
    assert redirected_to(conn) == "/operator/records/#{ctx.a_id}"

    assert [req] = requests()
    assert req.subject_id == ctx.record.id
    assert req.requestor_id == ctx.operator.credential.id
    assert req.org_id == ctx.a_id
    assert req.resource == "Samen.WebTest.Records.Item"
    assert req.action == "reveal_wrr"
    assert req.reason == "ticket 4242"
    assert req.status == "pending"
    assert Repo.all(RevealGrant) == []

    page = O.follow(conn)
    assert_masked_dom!(page, [@secret])
    assert_leak_detected!(String.replace(page, mask(), @secret), @secret)
    assert page =~ "Requested"
    refute page =~ ~s(id="#{form}"), "a pending record offers no second request"

    # the organisation's owner sees it in the queue and decides; then, and only then, the same page shows the value
    assert [%{request_id: id}] = Grants.pending_for_org(ctx.a_id, repo: Repo)
    assert id == req.id
    {:ok, _} = Grants.approve(req.id, %{granted_by: ctx.a.credential.id, org_id: ctx.a_id})
    clear = O.dead_render(ctx.login, ctx.a_id)
    assert clear =~ @secret
    refute clear =~ ~s(id="#{form}"), "a record shown in clear needs no request"
  end

  test "the request is on the organisation's own chain, in the same transaction, and on no other", ctx do
    session!(ctx)
    _ = ask(ctx, ctx.a_id, %{"record_id" => ctx.record.id, "reason" => "ticket 77"})
    assert Enum.any?(events(ctx.a_id), &(&1.subject_id == ctx.record.id and &1.detail =~ "event=requested" and &1.actor_id == ctx.operator.credential.id))
    refute Enum.any?(events(ctx.b_id), &(&1.subject_id == ctx.record.id))

    lanes = Repo.all(from(e in Samen.AuditChain.Entry, where: e.subject_id == ^ctx.record.id, select: e.org_id, distinct: true))
    assert lanes == [ctx.a_id], "every entry about the record is on its organisation's chain (none on the operators' own)"
  end

  test "a record of another organisation, an unknown id and a malformed id file nothing", ctx do
    session!(ctx)

    for {base, foreign, own} <- [
          {"/operator", ctx.foreign, ctx.record},
          {"/operator-bare", O.seed!(ctx.b_id, %{name: "loose-foreign"}, Records.Loose), O.seed!(ctx.a_id, %{name: "loose-own", secret: "LOOSE-1"}, Records.Loose)}
        ] do
      before = length(requests())

      answers =
        for id <- [foreign.id, Ash.UUID.generate(), "nonsense", %{"x" => "y"}] do
          conn = ask(ctx, ctx.a_id, %{"record_id" => id, "reason" => "ticket 4242"}, base)
          assert redirected_to(conn) == "#{base}/records/#{ctx.a_id}"
          flash(conn, :error)
        end

      assert [same] = Enum.uniq(answers), "the answer does not tell another organisation's record from none"
      assert same =~ "not in this account"
      assert length(requests()) == before

      _ = ask(ctx, ctx.a_id, %{"record_id" => own.id, "reason" => "ticket 4242"}, base)
      assert length(requests()) == before + 1
    end
  end

  test "who asks, for which organisation and what is never taken from the request", ctx do
    session!(ctx)

    _ =
      ask(ctx, ctx.a_id, %{
        "record_id" => ctx.record.id,
        "reason" => "ticket 4242",
        "requestor_id" => ctx.b.credential.id,
        "operator_id" => ctx.b.credential.id,
        "org" => ctx.b_id,
        "resource" => "Samen.Other",
        "action" => "other",
        "subject_id" => ctx.foreign.id
      })

    assert [req] = requests()
    assert {req.requestor_id, req.org_id, req.subject_id} == {ctx.operator.credential.id, ctx.a_id, ctx.record.id}
    assert {req.resource, req.action} == {"Samen.WebTest.Records.Item", "reveal_wrr"}
  end

  test "without an active session for that organisation nothing is filed", ctx do
    params = %{"record_id" => ctx.record.id, "reason" => "ticket 4242"}
    session!(ctx, ctx.b_id)
    conn = ask(ctx, ctx.a_id, params)
    assert flash(conn, :error) =~ "session"
    assert requests() == []

    {:ok, session} = session!(ctx)
    {:ok, _} = Samen.Impersonation.close(session.id)
    _ = ask(ctx, ctx.a_id, params)
    assert requests() == []

    session!(ctx)
    _ = ask(ctx, ctx.a_id, params)
    assert [_] = requests()
  end

  test "an account outside the operator's scope files nothing, session or not", ctx do
    host = Samen.WebTest.SecurityHost.otp_app()
    session!(ctx)
    Application.put_env(host, :fleet_resolution, {__MODULE__, :scope_of, [ctx.b_id]})
    on_exit(fn -> Application.delete_env(host, :fleet_resolution) end)
    conn = ask(ctx, ctx.a_id, %{"record_id" => ctx.record.id, "reason" => "ticket 4242"})
    assert flash(conn, :error) =~ "not in your scope"
    assert requests() == []
  end

  def scope_of(org_id, _operator_id), do: {:accounts, MapSet.new([org_id])}

  test "a person who is no operator files nothing, with the gate in front of the route and without it", ctx do
    session!(ctx)
    params = %{"record_id" => ctx.record.id, "reason" => "ticket 4242"}

    for account <- [ctx.a, ctx.b], base <- ["/operator", "/operator-bare"] do
      conn = account |> O.log_in() |> O.crafted() |> post(to(ctx.a_id, base), params)
      assert redirected_to(conn) =~ "/login"
    end

    assert redirected_to(post(build_conn(), to(ctx.a_id, "/operator-bare"), params)) =~ "/login"
    assert requests() == []
    _ = ask(ctx, ctx.a_id, params)
    assert [_] = requests()
  end

  test "an operator role that may not write files nothing and is offered no form", ctx do
    session!(ctx)
    params = %{"record_id" => ctx.record.id, "reason" => "ticket 4242"}

    Application.put_env(:samen_web, :test_console_role, :operator_readonly)
    on_exit(fn -> Application.delete_env(:samen_web, :test_console_role) end)
    conn = ask(ctx, ctx.a_id, params, "/operator-roles")
    assert flash(conn, :error) =~ "role"
    assert requests() == []
    page = ctx.login.conn |> get("/operator-roles/records/#{ctx.a_id}") |> html_response(200)
    assert page =~ "alpha-record"
    refute page =~ "request-reveal-"

    Application.put_env(:samen_web, :test_console_role, :operator_support)
    page = ctx.login.conn |> get("/operator-roles/records/#{ctx.a_id}") |> html_response(200)
    assert page =~ "request-reveal-"
    _ = ask(ctx, ctx.a_id, params, "/operator-roles")
    assert [_] = requests()
  end

  test "a POST without the page's CSRF token files nothing", ctx do
    session!(ctx)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      ctx.login |> O.browser() |> post(to(ctx.a_id), %{"record_id" => ctx.record.id, "reason" => "ticket 4242"})
    end

    assert requests() == []
  end

  test "a missing reason, a malformed one or personal data files nothing and is not repeated", ctx do
    session!(ctx)

    for {reason, words} <- [{nil, "reason"}, {"  ", "reason"}, {%{"x" => "y"}, "reason"}, {"ada@example.test", "not the person"}] do
      conn = ask(ctx, ctx.a_id, %{"record_id" => ctx.record.id, "reason" => reason})
      assert flash(conn, :error) =~ words
      refute flash(conn, :error) =~ "ada@"
    end

    assert requests() == []
  end

  test "a second request for a record that has one pending files nothing; after the decision a new one is filed", ctx do
    session!(ctx)
    params = %{"record_id" => ctx.record.id, "reason" => "ticket 4242"}
    _ = ask(ctx, ctx.a_id, params)
    conn = ask(ctx, ctx.a_id, params)
    assert flash(conn, :info) =~ "already"
    assert [req] = requests()

    # another operator's pending request does not stand in the way of this one's, nor this one's for another record
    other = O.seed!(ctx.a_id, %{name: "second-record", secret: "S-2"})
    _ = ask(ctx, ctx.a_id, %{params | "record_id" => other.id})
    assert length(requests()) == 2

    {:ok, _} = Grants.deny(req.id, %{denied_by: ctx.a.credential.id, org_id: ctx.a_id})
    _ = ask(ctx, ctx.a_id, params)
    assert length(requests()) == 3
  end

  test "several requests at once for one record file one", ctx do
    session!(ctx)
    mount = O.open(ctx.login, ctx.a_id).assigns.samen_mount
    asks = %{mount: mount, operator_id: ctx.operator.credential.id, operator_role: :operator_admin}

    outcomes =
      1..6
      |> Enum.map(fn _ -> Task.async(fn -> RecordReveal.request(asks, ctx.a_id, ctx.record.id, "ticket 4242") end) end)
      |> Task.await_many(30_000)

    assert Enum.count(outcomes, &match?({:ok, _}, &1)) == 1
    assert Enum.count(outcomes, &(&1 == {:error, :already_requested})) == 5
    assert [_] = requests()
  end

  test "the page's event and the POST file the same request", ctx do
    socket = ctx.login |> O.open(ctx.a_id) |> O.start_session()
    second = O.seed!(ctx.a_id, %{name: "second-record", secret: "S-2"})
    after_event = O.event(socket, "request_reveal", %{"record_id" => ctx.record.id, "reason" => "ticket 4242"})
    assert after_event.assigns.flash["info"] =~ "request"
    assert O.html(after_event) =~ "Requested"
    _ = ask(ctx, ctx.a_id, %{"record_id" => second.id, "reason" => "ticket 4242"})

    assert [event, posted] = Enum.map(requests(), &Map.take(&1, [:requestor_id, :org_id, :resource, :action, :reason, :status]))
    assert event == posted

    # the event asks the session itself, at the moment it is sent
    third = O.seed!(ctx.a_id, %{name: "third-record", secret: "S-3"})
    entry = Impersonation.active_entry(ctx.operator.credential.id, ctx.a_id)
    {:ok, _} = Samen.Impersonation.close(entry.session_id)
    refused = O.event(after_event, "request_reveal", %{"record_id" => third.id, "reason" => "ticket 4242"})
    assert length(requests()) == 2
    assert refused.assigns.page.items == []
  end

  test "requests are limited per operator", ctx do
    session!(ctx)
    RateLimit.reset()
    prev = Application.get_env(:samen_web, RateLimit)
    Application.put_env(:samen_web, RateLimit, limits: %{operator_reveal_request: {2, 3_600_000}})
    on_exit(fn -> if prev, do: Application.put_env(:samen_web, RateLimit, prev), else: Application.delete_env(:samen_web, RateLimit) end)
    records = for i <- 1..3, do: O.seed!(ctx.a_id, %{name: "r#{i}", secret: "S#{i}"})
    answers = for r <- records, do: ask(ctx, ctx.a_id, %{"record_id" => r.id, "reason" => "ticket 4242"})
    assert flash(List.last(answers), :error) =~ "Too many"
    assert length(requests()) == 2
  end

  test "an archived record can be asked for, and a request that cannot be written says so", ctx do
    session!(ctx)
    {:ok, _} = Samen.Archival.archive(ctx.record, scope: Samen.Web.TenantActor.system_scope(mount(), ctx.a_id))
    params = %{"record_id" => ctx.record.id, "reason" => "ticket 4242"}

    Samen.Web.Reads.Guard.inject_faults([:operator_reveal_request])
    on_exit(fn -> Samen.Web.Reads.Guard.clear_faults() end)
    conn = ask(ctx, ctx.a_id, params)
    assert flash(conn, :error) =~ "Nothing was"
    assert requests() == []
    Samen.Web.Reads.Guard.clear_faults()

    _ = ask(ctx, ctx.a_id, params)
    assert [_] = requests()
  end

  defp mount, do: Samen.Web.Mount.new(:records, Records, Repo, labels: %{records_resource: Records.Item})

  test "every outcome has words" do
    for code <- RecordReveal.codes() do
      assert {kind, text} = RecordReveal.message(code)
      assert kind in [:info, :error] and is_binary(text)
    end

    assert length(RecordReveal.codes()) == 11
  end
end
