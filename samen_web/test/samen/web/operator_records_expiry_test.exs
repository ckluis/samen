defmodule Samen.Web.OperatorRecordsExpiryTest do
  @moduledoc """
  What an OPEN operator record page shows ends with what admitted it (`Samen.Web.Operator.RecordsLive`, ADR-056 D4): every
  read asks the session and the grant again, and the page asks by itself at their expiry, and every ten seconds while a
  value is shown in clear.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  alias Samen.Impersonation
  alias Samen.Reveal.Grants
  alias Samen.Web.Operator.RecordsLive
  alias Samen.WebTest.{Approvals, Repo, SpineAccounts}
  alias Samen.WebTest.OperatorRecordsHarness, as: O

  @secret "EXPIRING-SECRET-08d1"

  setup do
    Approvals.wire!()
    people = O.setup_people()
    a_id = people.a.org.id
    record = O.seed!(a_id, %{name: "alpha-record", secret: @secret})
    grant = O.grant!(people.operator, record, a_id, people.a)
    socket = people.operator |> O.log_in() |> O.open(a_id) |> O.start_session()
    assert O.html(socket) =~ @secret
    Map.merge(people, %{a_id: a_id, record: record, grant: grant, socket: socket})
  end

  defp close!(socket), do: {:ok, _} = Impersonation.close(socket.assigns.session_info.session_id)

  defp timer_ms(socket) do
    case socket.assigns.recheck_timer do
      nil -> nil
      ref -> Process.read_timer(ref)
    end
  end

  test "with the session and the grant live, a recheck keeps the value", %{socket: socket} do
    again = O.recheck(socket)
    assert again.assigns.impersonation == :active
    assert O.html(again) =~ @secret
  end

  test "after the grant is revoked the next recheck masks the value; the row stays", %{socket: socket, grant: grant} do
    {:ok, _} = Grants.revoke(grant.id, %{actor_id: "test"})
    masked = O.recheck(socket)
    assert O.html(masked) =~ "alpha-record"
    assert_masked_dom!(O.html(masked), [@secret])
    refute O.html(masked) =~ "reveal-windows"
  end

  test "after the session is closed a recheck, a filter, a page turn, a toggle and a retry read nothing", %{socket: socket} do
    # control: the same events on the live session read
    assert [_] = O.event(socket, "filter", %{"filter" => "alpha"}).assigns.page.items
    close!(socket)

    for closed <- [
          O.recheck(socket),
          O.event(socket, "filter", %{"filter" => "alpha"}),
          O.event(socket, "paginate", %{"dir" => "next"}),
          O.event(socket, "paginate", %{"dir" => "prev"}),
          O.event(socket, "sort", %{"field" => "inserted_at"}),
          O.event(socket, "toggle_archived"),
          O.event(socket, "list_retry")
        ] do
      assert closed.assigns.impersonation == :denied
      assert closed.assigns.page.items == []
      html = O.html(closed)
      refute html =~ @secret
      refute html =~ "alpha-record"
      assert html =~ "open-session-form"
    end
  end

  test "a page turn reads nothing once the session is closed", ctx do
    for i <- 1..30, do: O.seed!(ctx.a_id, %{name: "bulk-#{i}"})
    first = O.event(ctx.socket, "list_retry")
    assert first.assigns.page.has_more
    assert [_ | _] = O.event(first, "paginate", %{"dir" => "next"}).assigns.page.items

    close!(ctx.socket)
    turned = O.event(first, "paginate", %{"dir" => "next"})
    assert turned.assigns.page.items == []
    assert turned.assigns.impersonation == :denied
  end

  test "a suspended operator's open page is emptied by the next recheck", %{socket: socket, operator: operator} do
    {:ok, _} = Samen.OperatorPlane.Suspension.suspend(%{operator_id: operator.credential.id, reason: "ticket 1"})
    suspended = O.recheck(socket)
    assert suspended.assigns.impersonation == :denied
    refute O.html(suspended) =~ @secret
    assert O.start_session(suspended).assigns.open_error
  end

  test "a person who is no longer an operator is sent away by the page's own message, with no read", %{socket: socket, operator: operator} do
    SpineAccounts.set_role!(operator, operator.org.id, :member)
    assert {:halt, sent} = Phoenix.LiveView.Lifecycle.handle_info(:recheck, socket)
    assert {:redirect, %{to: "/login"}} = sent.redirected
  end

  test "a recheck that cannot read drops the value instead of keeping it", %{socket: socket} do
    inject_read_faults([:records_page])
    {failed, _} = ExUnit.CaptureLog.with_log(fn -> O.recheck(socket) end)
    assert failed.assigns.impersonation == :unavailable
    refute O.html(failed) =~ @secret
    clear_read_faults()

    inject_read_faults([:operator_reveal_windows])
    {failed, _} = ExUnit.CaptureLog.with_log(fn -> O.recheck(socket) end)
    refute O.html(failed) =~ @secret
    clear_read_faults()
    assert O.html(O.event(failed, "retry_load")) =~ @secret
  end

  test "the open page asks again by itself: within ten seconds while a value is clear, else when the session ends", ctx do
    assert timer_ms(ctx.socket) in 1..10_000

    {:ok, _} = Grants.revoke(ctx.grant.id, %{actor_id: "test"})
    masked = O.recheck(ctx.socket)
    left = DateTime.diff(masked.assigns.session_info.expires_at, DateTime.utc_now(), :millisecond)
    assert left > 60_000
    assert_in_delta timer_ms(masked), left + 1_000, 2_000
    assert Process.read_timer(ctx.socket.assigns.recheck_timer) == false, "one timer at a time"

    close!(masked)
    closed = O.recheck(masked)
    assert timer_ms(closed) == nil
  end

  test "when the session's time is up the page asks by itself and shows nothing", %{socket: socket} do
    ends = DateTime.add(DateTime.utc_now(), 1, :second)
    Repo.query!("UPDATE imp_impersonation_session SET imp_expires_at = $1", [ends])
    socket = O.event(socket, "list_retry")
    assert O.html(socket) =~ @secret
    assert timer_ms(socket) in 1..2_100

    assert_receive :recheck, 5_000
    ended = O.recheck(socket)
    assert ended.assigns.impersonation == :denied
    refute O.html(ended) =~ @secret
    refute O.html(ended) =~ "alpha-record"
  end

  test "the wait is the earliest of the session's end, a window's end and the ten seconds, one second late" do
    now = ~U[2026-12-22 10:00:00Z]
    at = &DateTime.add(now, &1, :second)
    assert RecordsLive.recheck_in(at.(1800), [], false, now) == 1_801_000
    assert RecordsLive.recheck_in(at.(1800), [at.(900)], true, now) == 10_000
    assert RecordsLive.recheck_in(at.(1800), [at.(900), at.(4)], true, now) == 5_000
    assert RecordsLive.recheck_in(at.(2), [at.(900)], true, now) == 3_000
    assert RecordsLive.recheck_in(nil, [], false, now) == 10_000
    assert RecordsLive.recheck_in(at.(-60), [], false, now) == 1_000
  end
end
