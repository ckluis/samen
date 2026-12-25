defmodule Samen.Delivery.ThrottleSnoozeIsolationTest do
  @moduledoc """
  Issue #45 regression guard — the exact isolation bug in
  `Samen.Delivery.ThrottleSnoozeTest`, reproduced directly so it can never come
  back unnoticed.

  ## The mechanism

  `Samen.AuditEvent.insert/2` writes `subject_id` into a plain TEXT column, so a test that audits something under an id that is no
  UUID leaves such a row behind when its connection is not wrapped in a per-test sandbox transaction.

  That row then poisons `Samen.Rollup.refresh/2`: the `daily_event_count`
  rollup spec (`config/config.exs`) casts `aud_subject_id::uuid` —
  `ERROR 22P02 invalid input syntax for type uuid: "s2"` — failing every later
  test in that run that rebuilds rollups (14–17 tests: `PostShredOracleTest`,
  `ErasureTest`, `RollupTest`, `RetentionSweepTest`, `AI.AgentFoldSourceTest`).

  ## Why an INDEPENDENT reader connection, not "check after the test ends"

  Reading `aud_event` back on the SAME connection that just wrote it would see
  its own uncommitted work either way (ordinary "read your own writes") and
  prove nothing about survival. The only thing that distinguishes "rolled back
  with this test" from "genuinely committed" is a SEPARATE Postgres session:
  under the default READ COMMITTED isolation, a second connection can never
  see another session's still-open (sandboxed) transaction — so if the write
  went through the checkout below, an independent reader sees nothing, full
  stop, no timing/ordering involved. If the write instead escaped the sandbox
  (no checkout, or one bypassed as `sandbox: false`), it is genuinely
  auto-committed the instant it happens, and the SAME independent reader sees
  it immediately. A `Task` gives us that second, distinct connection cheaply,
  entirely within this one test — no dependency on `mix test` seed, test
  order, or process-exit timing.

  ## Why this reproduces the bug directly rather than "just omit the checkout"

  Under `test_helper.exs`'s default `Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)`, a write from a process that never checked out
  raises `DBConnection.OwnershipError`, which a caller that audits on the side rescues, so nothing is ever written. The bug bites when the
  connection is genuinely NOT sandbox-isolated for this process — the state
  `Ecto.Adapters.SQL.Sandbox.checkout(repo, sandbox: false)` deliberately
  creates (the documented Ecto escape hatch for a real, non-rollback
  connection), and the state a suite can transiently fall into via an
  unrelated timing race. This test reproduces THAT state directly and
  deterministically, entirely locally (no effect on any other test's
  connection), rather than depending on winning an actual race.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Samen.AuditEvent
  alias SamenCore.TestRepo

  test "a blocked-audit write never survives this test — no non-UUID aud_subject_id row leaks (issue #45)" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo)

    subject_id = "iso-#{System.unique_integer([:positive])}"

    assert {:ok, _} =
             AuditEvent.insert(TestRepo, %{event_type: "system", subject_id: subject_id, detail: "marketing.send.blocked reason=adapter_unconfigured"})

    # not vacuous: the row is there on the connection that wrote it
    assert TestRepo.exists?(from(a in AuditEvent, where: a.subject_id == ^subject_id))

    # An INDEPENDENT reader connection (its own Postgres session, via a
    # separate process) — see the moduledoc for why this, and not the same
    # connection, is what proves survival.
    leaked =
      Task.async(fn ->
        :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo, sandbox: false)
        rows = TestRepo.all(from(a in AuditEvent, where: a.subject_id == ^subject_id))
        Ecto.Adapters.SQL.Sandbox.checkin(TestRepo)
        rows
      end)
      |> Task.await()

    assert leaked == [],
           "a non-UUID aud_subject_id row (#{inspect(leaked)}) is visible to an INDEPENDENT " <>
             "connection while this test is still running — the write escaped the sandbox " <>
             "(the exact throttle_snooze_test.exs omission, issue #45) instead of staying " <>
             "inside this test's own, still-open transaction"
  end
end
