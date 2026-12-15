defmodule Samen.Crm.SequenceSendTest do
  @moduledoc """
  T75 (spec §I2) — CRM sequences actually send, via the C2 delivery chokepoint
  (T28), with reply-detection pause wired to the REAL T74 Mailbox seam.

  Mounted via `test/support/outreach_fixture.ex` (the new `Samen.Scopes.Outreach`
  blueprint) and `test/support/mailbox_fixture.ex` (a SECOND materialization of
  the existing T74 `Samen.Scopes.Mailbox` blueprint — proves reply-detection
  reads REAL `MailMessage` rows, never a third inbound path).

  Every guarantee has a green path AND a discriminating/red twin
  (`Samen.RedPath` anti-tautology discipline — CLAUDE.md):

    1. **Scheduled sends via C2** — an enrolled contact receives step 1 then step
       2 ON SCHEDULE (time-travel: `next_send_at` is genuinely in the future
       after step 1, a same-instant re-scan is a negative control, backdating it
       is what makes step 2 fire) — every delivery attempt goes through
       `Samen.Delivery.Chokepoint.send/2`, proven via the SAME
       `Samen.Delivery.FakeProvider` double the C2 suite uses.
    2. **Suppression is honored — PERMANENTLY** — a suppressed recipient's step
       NEVER reaches the provider (`FakeProvider.calls() == []` for that org);
       the enrollment stops `:stopped`/`:suppressed` and a SECOND due-scan
       proves it never resumes. An unsuppressed contact in the SAME org (the
       positive control) still delivers.
    3. **Reply-detection pause** — an inbound `MailMessage` (T74 Mailbox seam)
       pauses the enrollment before the next step is ever queued; a no-reply
       control in the same org proceeds and completes. Org-pinned: a
       same-`person_id` reply recorded under a DIFFERENT org is invisible.
    4. **Fail-honest keyless send** — with no adapter configured in a non-`:test`
       delivery env, the step outcome is `:blocked` (never `:delivered`) and
       `current_step` never advances past it.
    5. **Org-scope pins** — Sequence/Enrollment/StepSend reads are invisible
       across a two-org boundary (a positive control same-org read still works).
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Samen.Delivery.{Chokepoint, Deliverability, FakeProvider, ProviderEvent, Suppression, SuppressionCheck}
  alias Samen.Sequences
  alias Samen.Sequences.{MailboxReplyCheck, ReceiptLookup}
  alias SamenCore.Support.MailboxFixture
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence, StepSend}
  alias SamenCore.TestRepo

  setup do
    Samen.TestSandbox.shared!(TestRepo)

    prev_send_worker = Application.get_env(:samen_core, Samen.Sequences.SendWorker)
    prev_reply_check = Application.get_env(:samen_core, Samen.Sequences.ReplyCheck)
    prev_mailbox_reply_check = Application.get_env(:samen_core, Samen.Sequences.MailboxReplyCheck)
    prev_chokepoint = Application.get_env(:samen_core, Chokepoint)
    prev_suppression_check = Application.get_env(:samen_core, SuppressionCheck)
    prev_delivery_env = Application.get_env(:samen_core, :delivery_env)

    Application.put_env(:samen_core, Samen.Sequences.SendWorker,
      sequence_resource: Sequence,
      enrollment_resource: Enrollment,
      step_send_resource: StepSend,
      adapter: FakeProvider,
      adapter_config: %{configured: true}
    )

    Application.put_env(:samen_core, Samen.Sequences.ReplyCheck, module: Samen.Sequences.MailboxReplyCheck)

    Application.put_env(:samen_core, Samen.Sequences.MailboxReplyCheck,
      message_resource: MailboxFixture.MailMessage
    )

    Application.delete_env(:samen_core, Chokepoint)
    Application.delete_env(:samen_core, :delivery_env)
    FakeProvider.reset()

    on_exit(fn ->
      restore(Samen.Sequences.SendWorker, prev_send_worker)
      restore(Samen.Sequences.ReplyCheck, prev_reply_check)
      restore(Samen.Sequences.MailboxReplyCheck, prev_mailbox_reply_check)
      restore(Chokepoint, prev_chokepoint)
      restore(SuppressionCheck, prev_suppression_check)
      restore(:delivery_env, prev_delivery_env)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore(key, val), do: Application.put_env(:samen_core, key, val)

  # ── helpers ──────────────────────────────────────────────────────────────

  defp tenant_scope(org_id, role \\ :admin) do
    %Samen.Scope{actor: %{id: "u:#{org_id}", org_id: org_id, role: role, kind: :tenant, plane: :tenant}}
  end

  defp new_sequence(scope, org, steps, attrs \\ %{}) do
    Sequence
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{org_id: org, name: "Outbound intro", status: :active, steps: steps}, attrs),
      scope: scope
    )
    |> Ash.create!()
  end

  defp enroll(scope, org, sequence_id, person_id \\ nil) do
    Enrollment
    |> Ash.Changeset.for_create(
      :enroll,
      %{org_id: org, sequence_id: sequence_id, person_id: person_id || Ash.UUID.generate()},
      scope: scope
    )
    |> Ash.create!()
  end

  defp reload_enrollment(id), do: Ash.get!(Enrollment, id, authorize?: false)

  defp step_sends_for(enrollment_id) do
    StepSend
    |> Ash.Query.filter(enrollment_id == ^enrollment_id)
    |> Ash.Query.sort(step_index: :asc)
    |> Ash.read!(authorize?: false)
  end

  defp scan_and_drain do
    AshOban.Test.schedule_and_run_triggers(Enrollment)
    Oban.drain_queue(queue: :automation_timers, with_recursion: true)
  end

  defp inbound_reply!(org, person_id, occurred_at \\ DateTime.utc_now()) do
    mail_message!(org, person_id, direction: :inbound, occurred_at: occurred_at)
  end

  # MED-1 (T75 fix round): a generic mail-message writer so the direction and
  # subject_key conjuncts can each be pinned independently — `inbound_reply!/3`
  # stays the (unchanged) happy-path helper above.
  defp mail_message!(org, person_id, opts) do
    direction = Keyword.get(opts, :direction, :inbound)
    subject_key = Keyword.get(opts, :subject_key, "crm.person")
    occurred_at = Keyword.get(opts, :occurred_at, DateTime.utc_now())

    MailboxFixture.MailMessage
    |> Ash.Changeset.for_create(
      :create,
      %{
        org_id: org,
        direction: direction,
        external_id: "msg-#{Ash.UUID.generate()}",
        subject_key: subject_key,
        subject_id: person_id,
        occurred_at: DateTime.truncate(occurred_at, :second),
        subject: "Re: intro",
        body: "Thanks, I'm interested — let's talk.",
        counterparty_address: "contact@example.com"
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  @two_steps [
    %{"delay_hours" => 0, "subject" => "Step 1", "body" => "First touch"},
    %{"delay_hours" => 24, "subject" => "Step 2", "body" => "Follow-up"}
  ]

  # ---------------------------------------------------------------------------
  # 1. Scheduled sends via the C2 chokepoint (time-travel)

  describe "scheduled sends route through the C2 chokepoint" do
    test "an enrolled contact receives step 1 then step 2 ON SCHEDULE, both through Chokepoint.send" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)
      enrollment = enroll(scope, org, seq.id)

      assert enrollment.status == :active
      assert enrollment.current_step == 0
      # Step 1 has delay_hours: 0 — due immediately.
      assert DateTime.compare(enrollment.next_send_at, DateTime.utc_now()) in [:lt, :eq]

      scan_and_drain()

      [send_1] = step_sends_for(enrollment.id)
      assert send_1.step_index == 0
      assert send_1.status == :delivered
      assert send_1.provider_message_id != nil
      assert send_1.sent_at != nil

      after_step_1 = reload_enrollment(enrollment.id)
      assert after_step_1.status == :active
      assert after_step_1.current_step == 1
      # Step 2 has delay_hours: 24 — genuinely scheduled in the future.
      hours_out = DateTime.diff(after_step_1.next_send_at, DateTime.utc_now(), :second) / 3600
      assert hours_out > 23.0 and hours_out < 25.0

      # Negative control: re-scanning RIGHT NOW must NOT fire step 2 early.
      scan_and_drain()
      assert length(step_sends_for(enrollment.id)) == 1
      assert reload_enrollment(enrollment.id).current_step == 1

      # Time-travel: simulate 24h elapsing by backdating next_send_at directly
      # (the same "past = DateTime.add(-N)" idiom Samen.Automation.ReminderTest
      # uses for its own AshOban time-travel proof).
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(after_step_1, %{next_send_at: past})

      scan_and_drain()

      sends = step_sends_for(enrollment.id)
      assert length(sends) == 2
      [_send_1, send_2] = sends
      assert send_2.step_index == 1
      assert send_2.status == :delivered

      completed = reload_enrollment(enrollment.id)
      assert completed.status == :completed
      assert completed.current_step == 2
      assert completed.next_send_at == nil
      assert completed.completed_at != nil

      # Every delivery attempt genuinely reached the chokepoint's configured
      # adapter (Chokepoint.send/2 is the ONLY caller of adapter.deliver/2 —
      # T28's anti-tautology grep; this is the runtime witness of that fact).
      assert length(FakeProvider.calls()) == 2
    end

    test "a sequence with NO steps enrolls straight to :completed (honest: nothing to send)" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, [])
      enrollment = enroll(scope, org, seq.id)

      assert enrollment.status == :completed
      assert enrollment.next_send_at == nil
      assert enrollment.completed_at != nil

      scan_and_drain()
      assert step_sends_for(enrollment.id) == []
    end
  end

  # ---------------------------------------------------------------------------
  # MED-2 (T75 fix round): a stalled in-flight send (the worker never got to
  # run — crashed, discarded, vanished) is NOT a permanent silent stall. The
  # watchdog `next_send_at` (never `nil`) + `find_or_create_step_send/2`'s
  # REUSE of the SAME unresolved row is what makes recovery possible.

  describe "a stalled in-flight send recovers via the watchdog re-scan" do
    test "the enrollment is NEVER unselectable (next_send_at stays non-nil) and self-heals with NO duplicate StepSend row" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)
      enrollment = enroll(scope, org, seq.id)

      # Simulate "the worker never got to run": queue the step via the
      # due-scan trigger, but do NOT drain the Oban queue — modeling a
      # crashed/vanished job with nothing left to show for it.
      AshOban.Test.schedule_and_run_triggers(Enrollment)

      [in_flight_send] = step_sends_for(enrollment.id)
      assert in_flight_send.status == :queued

      in_flight = reload_enrollment(enrollment.id)
      assert in_flight.status == :active
      # MED-2: NEVER nil — a stalled enrollment is still due-scan-selectable.
      refute is_nil(in_flight.next_send_at)
      assert DateTime.compare(in_flight.next_send_at, DateTime.utc_now()) == :gt

      # Time-travel the watchdog window elapsing.
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(in_flight, %{next_send_at: past})

      # This time, actually drain — the worker (finally) runs.
      scan_and_drain()

      # Self-healed: exactly ONE StepSend row for step 0 (reused, not
      # duplicated), now genuinely delivered.
      sends = step_sends_for(enrollment.id) |> Enum.filter(&(&1.step_index == 0))
      assert length(sends) == 1
      [resolved] = sends
      assert resolved.id == in_flight_send.id
      assert resolved.status == :delivered

      recovered = reload_enrollment(enrollment.id)
      assert recovered.status == :active
      assert recovered.current_step == 1
    end
  end

  # ---------------------------------------------------------------------------
  # L8 (Phase-6 EDGE-LOW, documented) — at-least-once, not exactly-once

  describe "L8 — a StepSend left non-terminal after a GENUINE send is re-delivered (at-least-once, honestly documented, bounded)" do
    test "the watchdog re-selects and genuinely re-sends with the SAME send_id (the adapter's idempotency key) -- then stops once the write succeeds" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, [%{"delay_hours" => 0, "subject" => "S1", "body" => "B1"}])
      enrollment = enroll(scope, org, seq.id)

      scan_and_drain()

      enrollment = reload_enrollment(enrollment.id)
      assert enrollment.status == :completed
      assert enrollment.current_step == 1

      [delivered_send] = step_sends_for(enrollment.id)
      assert delivered_send.status == :delivered
      assert length(FakeProvider.calls()) == 1
      [{:deliver, %{message: first_message}}] = FakeProvider.calls()

      # Reconstruct the send_worker.ex moduledoc's documented boundary state:
      # a genuine send happened (the delivery above IS genuine — FakeProvider
      # really recorded it), but suppose the FOLLOW-ON writes (`mark/4`'s
      # StepSend update AND `resolve_outcome/3`'s enrollment `current_step`
      # advance) both failed to persist (a correlated DB blip within that
      # SAME `perform/1` call — `mark/4`'s own `rescue` swallows exactly this
      # to `:ok`, so Oban never sees a retryable error). The reachable
      # end-state left behind is: the StepSend row stays non-terminal, and
      # the enrollment stays on the SAME step with a past next_send_at (the
      # in-flight watchdog window that was already set BEFORE the send ran —
      # `Samen.Sequences.queue_step_send/3` — having simply elapsed). We
      # reconstruct that exact end-state directly via the SAME resource
      # actions the real code path uses (`:mark`, `Sequences.transition/2`),
      # not a mock -- this is a genuinely reachable row/enrollment shape,
      # not a hypothetical one.
      FakeProvider.reset()

      {:ok, _} =
        delivered_send
        |> Ash.Changeset.for_update(:mark, %{status: :queued}, authorize?: false)
        |> Ash.update()

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      {:ok, _} = Sequences.transition(enrollment, %{status: :active, current_step: 0, next_send_at: past})

      # The watchdog cycle legitimately re-selects the SAME row (find_or_create_step_send/2's
      # REUSE branch — status :queued) and genuinely re-delivers.
      scan_and_drain()

      assert length(FakeProvider.calls()) == 1
      [{:deliver, %{message: second_message}}] = FakeProvider.calls()

      # THE idempotency key an ESP adapter needs is already stable across the
      # duplicate: send_id is the StepSend row's OWN id, reused (never
      # re-minted) by find_or_create_step_send/2's REUSE path.
      assert second_message.send_id == first_message.send_id
      assert second_message.send_id == delivered_send.id

      # Bounded, not a runaway loop: THIS attempt's mark+transition writes
      # succeed normally (no injected failure this time), so the enrollment
      # reaches :completed and a THIRD due-scan cycle sends nothing further.
      recovered = reload_enrollment(enrollment.id)
      assert recovered.status == :completed

      [only_send] = step_sends_for(enrollment.id)
      assert only_send.id == delivered_send.id
      assert only_send.status == :delivered

      # An HONEST duplicate, not a cached/replayed response: the row's
      # provider_message_id now reflects the SECOND genuine chokepoint call's
      # OWN receipt, distinct from the first.
      refute only_send.provider_message_id == delivered_send.provider_message_id

      FakeProvider.reset()
      scan_and_drain()
      assert FakeProvider.calls() == []
    end
  end

  # ---------------------------------------------------------------------------
  # 2. Suppression is honored — PERMANENTLY (spec I2 done-criterion 3)

  describe "suppression at the C2 chokepoint stops the enrollment permanently" do
    test "a suppressed recipient's step NEVER reaches the provider; the enrollment stops for good" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)

      suppressed_person = Ash.UUID.generate()
      clean_person = Ash.UUID.generate()

      Application.put_env(:samen_core, Chokepoint, suppression_module: SuppressionCheck)
      Application.put_env(:samen_core, SuppressionCheck, repo: TestRepo)

      assert {:ok, _} =
               Suppression.suppress(TestRepo, %{
                 org_id: org,
                 subscriber_id: suppressed_person,
                 reason: "manual"
               })

      suppressed_enrollment = enroll(scope, org, seq.id, suppressed_person)
      clean_enrollment = enroll(scope, org, seq.id, clean_person)

      scan_and_drain()

      # RED: the suppressed contact's step is refused BEFORE the provider is
      # ever called.
      [suppressed_send] = step_sends_for(suppressed_enrollment.id)
      assert suppressed_send.status == :suppressed

      stopped = reload_enrollment(suppressed_enrollment.id)
      assert stopped.status == :stopped
      assert stopped.paused_reason == :suppressed
      assert stopped.next_send_at == nil
      # current_step untouched — the refused step never counts as sent.
      assert stopped.current_step == 0

      # ANTI-TAUTOLOGY / positive control: an unsuppressed contact in the SAME
      # org, same sequence, genuinely delivers.
      [clean_send] = step_sends_for(clean_enrollment.id)
      assert clean_send.status == :delivered

      # The FakeProvider recorded exactly ONE deliver call — the clean contact's.
      # The suppressed contact's send NEVER reached adapter.deliver/2.
      deliver_calls = Enum.filter(FakeProvider.calls(), fn {cb, _} -> cb == :deliver end)
      assert length(deliver_calls) == 1

      # PERMANENCE: a second due-scan must NOT resume sending — :stopped is not
      # :active, so the AshOban where-clause never selects this row again (unlike
      # the fail-honest :blocked path above, there is no retry backoff here: the
      # row is inert forever until an operator/tenant explicitly re-enrolls).
      scan_and_drain()
      assert reload_enrollment(suppressed_enrollment.id).status == :stopped
      assert length(step_sends_for(suppressed_enrollment.id)) == 1
    end
  end

  # ---------------------------------------------------------------------------
  # 3. Reply-detection pause (spec I2 done-criterion 2) — the REAL T74 seam

  describe "an inbound reply pauses the sequence before the next step ever queues" do
    test "a reply pauses enrollment A; a no-reply control (same org) proceeds to completion" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)

      replier = Ash.UUID.generate()
      no_reply = Ash.UUID.generate()

      replier_enrollment = enroll(scope, org, seq.id, replier)
      no_reply_enrollment = enroll(scope, org, seq.id, no_reply)

      # Step 1 (delay_hours: 0) fires for both.
      scan_and_drain()
      assert reload_enrollment(replier_enrollment.id).current_step == 1
      assert reload_enrollment(no_reply_enrollment.id).current_step == 1

      # The replier sends a reply — recorded on the REAL Mailbox seam.
      inbound_reply!(org, replier)

      # Force step 2 due for both (time-travel).
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(reload_enrollment(replier_enrollment.id), %{next_send_at: past})
      assert {:ok, _} = Sequences.transition(reload_enrollment(no_reply_enrollment.id), %{next_send_at: past})

      scan_and_drain()

      # RED: the replier's step 2 was NEVER queued — only step 1's StepSend exists.
      replier_final = reload_enrollment(replier_enrollment.id)
      assert replier_final.status == :paused
      assert replier_final.paused_reason == :replied
      assert length(step_sends_for(replier_enrollment.id)) == 1

      # ANTI-TAUTOLOGY / positive control: the no-reply enrollment proceeds and
      # completes — proving the pause is caused by the REPLY, not some global
      # freeze.
      no_reply_final = reload_enrollment(no_reply_enrollment.id)
      assert no_reply_final.status == :completed
      assert length(step_sends_for(no_reply_enrollment.id)) == 2
    end

    test "CROSS-ORG: a reply recorded for the SAME person_id under a DIFFERENT org never pauses this org's enrollment" do
      org_a = Ash.UUID.generate()
      org_b = Ash.UUID.generate()
      scope_a = tenant_scope(org_a)

      shared_person_id = Ash.UUID.generate()

      seq = new_sequence(scope_a, org_a, @two_steps)
      enrollment = enroll(scope_a, org_a, seq.id, shared_person_id)

      scan_and_drain()
      assert reload_enrollment(enrollment.id).current_step == 1

      # A reply for the SAME person_id value, but anchored to org_b — must be
      # invisible to org_a's reply check (Samen.Sequences.MailboxReplyCheck is
      # org-pinned).
      inbound_reply!(org_b, shared_person_id)

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      # NOT paused — org_b's reply is invisible across the boundary.
      assert final.status == :completed
      assert length(step_sends_for(enrollment.id)) == 2
    end

    # MED-1 (T75 fix round): the `direction == :inbound` conjunct in
    # Samen.Sequences.MailboxReplyCheck was UNPINNED — dropping it flips zero
    # tests, yet with I1 two-way sync the org's OWN sent mail lands as
    # `:outbound` rows on the SAME `crm.person` anchor. A regression here would
    # make EVERY sequence self-pause after step 1 (the org's own outbound copy
    # of that very step landing on the SAME anchor), silently, suite green.
    test "an OUTBOUND MailMessage on the SAME anchor does NOT pause the sequence (direction conjunct pinned)" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)

      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      scan_and_drain()
      assert reload_enrollment(enrollment.id).current_step == 1

      # The org's OWN sent mail (e.g. the I1 Mailbox sync recording a copy of
      # step 1 from the connected mailbox's Sent folder) — direction :outbound,
      # SAME "crm.person" anchor, SAME person_id.
      mail_message!(org, person, direction: :outbound)

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      # NOT paused — only an INBOUND message is a reply.
      assert final.status == :completed
      assert length(step_sends_for(enrollment.id)) == 2
    end

    # MED-1 (T75 fix round): the `subject_key == "crm.person"` conjunct was
    # ALSO unpinned. A message anchored to a DIFFERENT object (e.g. the
    # company, not this specific contact) must not pause a contact's sequence
    # just because it happens to carry the same `subject_id` value.
    test "an INBOUND message under a DIFFERENT subject_key does NOT pause the sequence (subject_key conjunct pinned)" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)

      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      scan_and_drain()
      assert reload_enrollment(enrollment.id).current_step == 1

      # Inbound, but anchored to "crm.company" (subject_id coincidentally ==
      # this person's id) — not a reply from THIS contact.
      mail_message!(org, person, direction: :inbound, subject_key: "crm.company")

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      assert final.status == :completed
      assert length(step_sends_for(enrollment.id)) == 2
    end
  end

  # ---------------------------------------------------------------------------
  # MED-3 (T75 fix round): a bounce/complaint webhook on a sequence step's
  # provider_message_id writes the SAME production `dlv_suppression` row every
  # other send family gets (Samen.Sequences.ReceiptLookup, the SAME
  # Samen.Delivery.Deliverability registration seam
  # Samen.Delivery.MarketingReceiptLookup uses) — closing the gap where only a
  # MANUALLY-suppressed person_id was ever protected.

  defp bounce_event(provider_message_id) do
    %ProviderEvent{
      provider: :postmark,
      event_id: "evt-bounce-#{System.unique_integer([:positive])}",
      kind: :bounce,
      provider_message_id: provider_message_id,
      occurred_at: DateTime.utc_now(),
      payload: %{"MessageID" => provider_message_id, "Type" => "HardBounce"}
    }
  end

  describe "a bounce on a sequence step's provider_message_id suppresses the recipient" do
    test "bounce -> dlv_suppression row -> the recipient's NEXT step is refused as :suppressed" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)

      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      # Step 1 genuinely delivers (FakeProvider), minting a real provider_message_id.
      scan_and_drain()
      [send_1] = step_sends_for(enrollment.id)
      assert send_1.status == :delivered
      assert is_binary(send_1.provider_message_id)

      Application.put_env(:samen_core, Chokepoint, suppression_module: SuppressionCheck)
      Application.put_env(:samen_core, SuppressionCheck, repo: TestRepo)

      # The bounce webhook arrives — matched via Samen.Sequences.ReceiptLookup,
      # the SAME Samen.Delivery.Deliverability domain handler every other send
      # family's bounces flow through.
      assert :ok =
               Deliverability.handle_event(bounce_event(send_1.provider_message_id),
                 repo: TestRepo,
                 receipt_lookup: ReceiptLookup.build(StepSend, Enrollment)
               )

      assert Suppression.suppressed?(TestRepo, org, person)

      # RED: step 2 is now refused at the C2 chokepoint — the SAME net every
      # other send family's suppression flows through.
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
      scan_and_drain()

      [_send_1, send_2] = step_sends_for(enrollment.id)
      assert send_2.status == :suppressed

      stopped = reload_enrollment(enrollment.id)
      assert stopped.status == :stopped
      assert stopped.paused_reason == :suppressed
    end

    test "CROSS-ORG: a bounce-derived suppression row for org A never suppresses org B's enrollment of the SAME person_id" do
      org_a = Ash.UUID.generate()
      org_b = Ash.UUID.generate()
      scope_a = tenant_scope(org_a)
      scope_b = tenant_scope(org_b)

      shared_person = Ash.UUID.generate()

      seq_a = new_sequence(scope_a, org_a, @two_steps)
      enrollment_a = enroll(scope_a, org_a, seq_a.id, shared_person)

      scan_and_drain()
      [send_a1] = step_sends_for(enrollment_a.id)
      assert send_a1.status == :delivered

      Application.put_env(:samen_core, Chokepoint, suppression_module: SuppressionCheck)
      Application.put_env(:samen_core, SuppressionCheck, repo: TestRepo)

      assert :ok =
               Deliverability.handle_event(bounce_event(send_a1.provider_message_id),
                 repo: TestRepo,
                 receipt_lookup: ReceiptLookup.build(StepSend, Enrollment)
               )

      assert Suppression.suppressed?(TestRepo, org_a, shared_person)
      # ANTI-TAUTOLOGY / positive control: org_b, same person_id value, is
      # UNTOUCHED — dlv_suppression's own compound key (org_id, subscriber_id)
      # scopes the bounce to the org whose step actually bounced.
      refute Suppression.suppressed?(TestRepo, org_b, shared_person)

      seq_b = new_sequence(scope_b, org_b, @two_steps)
      enrollment_b = enroll(scope_b, org_b, seq_b.id, shared_person)
      scan_and_drain()

      [send_b1] = step_sends_for(enrollment_b.id)
      assert send_b1.status == :delivered
      assert reload_enrollment(enrollment_b.id).status == :active
    end
  end

  # ---------------------------------------------------------------------------
  # MED-4 (T75 fix round): :resume bumps reply_cutoff_at, so a resumed
  # enrollment is not immediately re-paused by the SAME stale reply that
  # (correctly) paused it — but a NEW reply after resume DOES pause again.

  @three_steps [
    %{"delay_hours" => 0, "subject" => "Step 1", "body" => "First touch"},
    %{"delay_hours" => 0, "subject" => "Step 2", "body" => "Follow-up"},
    %{"delay_hours" => 0, "subject" => "Step 3", "body" => "Final touch"}
  ]

  describe ":resume bumps the reply-detection cutoff" do
    test "resume does NOT re-pause on the OLD reply, but a NEW reply after resume DOES pause" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @three_steps)

      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      # Step 1 fires.
      scan_and_drain()
      assert reload_enrollment(enrollment.id).current_step == 1

      # A reply pauses it (the SAME mechanism the reply-detection describe
      # block above already proves).
      inbound_reply!(org, person)
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
      scan_and_drain()

      paused = reload_enrollment(enrollment.id)
      assert paused.status == :paused
      assert paused.paused_reason == :replied
      assert paused.current_step == 1

      # Tenant explicitly resumes — no sleep first: `reply_cutoff_at` is microsecond
      # precise (#116), so a resume in the same second as the reply still lands after it.
      resumed =
        paused
        |> Ash.Changeset.for_update(:resume, %{}, scope: scope)
        |> Ash.update!()

      assert resumed.status == :active
      assert resumed.paused_reason == nil
      # MED-4: reply_cutoff_at is now STRICTLY AFTER the reply that paused it.
      assert DateTime.compare(resumed.reply_cutoff_at, paused.reply_cutoff_at) == :gt

      # RED (the bug this fix closes): scanning right after resume must NOT
      # re-pause on the SAME OLD reply — step 2 fires normally.
      scan_and_drain()

      after_resume = reload_enrollment(enrollment.id)
      assert after_resume.status == :active
      assert after_resume.current_step == 2
      assert length(step_sends_for(enrollment.id)) == 2

      # ANTI-TAUTOLOGY / positive control: a NEW reply, sent AFTER the resume,
      # DOES pause — proving reply detection is genuinely still live, not
      # disabled by the fix.
      inbound_reply!(org, person)
      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      assert final.status == :paused
      assert final.paused_reason == :replied
      assert final.current_step == 2
      # Step 3 was never queued.
      assert length(step_sends_for(enrollment.id)) == 2
    end
  end

  # ---------------------------------------------------------------------------
  # #116: a reply counts when WE learned of it after the cutoff (ingested_at, our clock)
  # and it was SENT after the enrollment began (occurred_at, the provider's clock).

  # Moves the enrollment's start and reply cutoff `seconds` into the past (time-travel).
  defp backdate_enrollment!(id, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds, :second)

    reload_enrollment(id)
    |> Ash.Changeset.for_update(:system_advance, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:enrolled_at, at)
    |> Ash.Changeset.force_change_attribute(:reply_cutoff_at, at)
    |> Ash.update!()
  end

  defp make_due!(enrollment_id) do
    past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
    assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment_id), %{next_send_at: past})
  end

  describe "#116: reply detection compares our clock with our clock" do
    test "delayed sync: a reply synced after a resume pauses, though it was sent before the resume" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @three_steps)
      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      scan_and_drain()
      assert reload_enrollment(enrollment.id).current_step == 1
      backdate_enrollment!(enrollment.id, 2 * 3600)

      # The contact replies an hour ago; the tenant, not having seen it, pauses and
      # resumes now; the mailbox sync only then ingests the reply.
      sent_at = DateTime.add(DateTime.utc_now(), -3600, :second)

      resumed =
        reload_enrollment(enrollment.id)
        |> Ash.Changeset.for_update(:pause, %{}, scope: scope)
        |> Ash.update!()
        |> Ash.Changeset.for_update(:resume, %{}, scope: scope)
        |> Ash.update!()

      reply = inbound_reply!(org, person, sent_at)
      assert DateTime.compare(reply.occurred_at, resumed.reply_cutoff_at) == :lt
      assert DateTime.compare(reply.ingested_at, resumed.reply_cutoff_at) == :gt

      make_due!(enrollment.id)
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      assert final.status == :paused
      assert final.paused_reason == :replied
      assert length(step_sends_for(enrollment.id)) == 1
    end

    test "a provider clock ahead of ours does not re-pause a resumed enrollment" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @three_steps)
      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      scan_and_drain()

      # The reply is stamped an hour ahead of us, and pauses the enrollment.
      inbound_reply!(org, person, DateTime.add(DateTime.utc_now(), 3600, :second))
      make_due!(enrollment.id)
      scan_and_drain()
      assert reload_enrollment(enrollment.id).paused_reason == :replied

      reload_enrollment(enrollment.id)
      |> Ash.Changeset.for_update(:resume, %{}, scope: scope)
      |> Ash.update!()

      scan_and_drain()

      after_resume = reload_enrollment(enrollment.id)
      assert after_resume.status == :active
      assert after_resume.current_step == 2
    end

    test "same second: a cutoff a microsecond after the reply's ingestion does not re-pause on it" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @three_steps)
      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      scan_and_drain()
      reply = inbound_reply!(org, person)

      # A resume that lands one microsecond after the reply was ingested — in the same
      # second, unless the reply was ingested at .999999. The stored cutoff keeps it.
      cutoff = DateTime.add(reply.ingested_at, 1, :microsecond)

      reload_enrollment(enrollment.id)
      |> Ash.Changeset.for_update(:system_advance, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:reply_cutoff_at, cutoff)
      |> Ash.update!()

      assert reload_enrollment(enrollment.id).reply_cutoff_at == cutoff

      make_due!(enrollment.id)
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      assert final.status == :active
      assert final.current_step == 2

      # Positive control: at the reply's own ingestion instant, it counts.
      floor = reload_enrollment(enrollment.id).enrolled_at
      assert MailboxReplyCheck.replied_since?(org, person, reply.ingested_at, floor)
      refute MailboxReplyCheck.replied_since?(org, person, cutoff, floor)
    end

    test "a first sync backfilling mail sent before the enrollment began does not pause it" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @three_steps)
      person = Ash.UUID.generate()
      enrollment = enroll(scope, org, seq.id, person)

      # A mailbox connected after enrollment: its first sync ingests last month's mail.
      inbound_reply!(org, person, DateTime.add(DateTime.utc_now(), -30 * 86_400, :second))
      scan_and_drain()

      after_backfill = reload_enrollment(enrollment.id)
      assert after_backfill.status == :active
      assert after_backfill.current_step == 1

      # Positive control: a reply sent after the enrollment began does pause it.
      inbound_reply!(org, person)
      make_due!(enrollment.id)
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      assert final.status == :paused
      assert final.paused_reason == :replied
      assert final.current_step == 1
    end
  end

  # ---------------------------------------------------------------------------
  # DELTA-2 (T75 closing round): reply_cutoff_at is a nullable column with no
  # default — a hand-nulled (or pre-MED-4-vintage) row must not crash the
  # due-scan. Fall back to enrolled_at, the cutoff's own original value.

  describe "a nil reply_cutoff_at does not crash the due-scan" do
    test "the due-scan completes normally (fallback to enrolled_at), no reply present" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)
      enrollment = enroll(scope, org, seq.id)

      scan_and_drain()
      assert reload_enrollment(enrollment.id).current_step == 1

      # Hand-null reply_cutoff_at (bypasses :system_advance's accept list via
      # force_change_attribute — the same mechanism the internal transitions
      # already use).
      reload_enrollment(enrollment.id)
      |> Ash.Changeset.for_update(:system_advance, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:reply_cutoff_at, nil)
      |> Ash.update!()

      assert reload_enrollment(enrollment.id).reply_cutoff_at == nil

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})

      # DID NOT RAISE (a FunctionClauseError here would fail this test as a
      # crash, not an assertion failure) — and, with no reply on record,
      # proceeds normally to completion.
      scan_and_drain()

      final = reload_enrollment(enrollment.id)
      assert final.status == :completed
      assert final.current_step == 2
    end
  end

  # ---------------------------------------------------------------------------
  # 4. Fail-honest keyless send (ADR-014 §3) — never fakes :delivered

  describe "keyless/fail-honest: no ESP configured => the honest blocked outcome" do
    test "an unconfigured adapter in a non-:test delivery env yields StepSend.status == :blocked, never :delivered" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)
      enrollment = enroll(scope, org, seq.id)

      Application.put_env(:samen_core, Samen.Sequences.SendWorker,
        sequence_resource: Sequence,
        enrollment_resource: Enrollment,
        step_send_resource: StepSend,
        adapter: nil,
        adapter_config: %{}
      )

      Application.put_env(:samen_core, :delivery_env, :prod)

      scan_and_drain()

      [send_1] = step_sends_for(enrollment.id)
      assert send_1.status == :blocked
      refute send_1.status == :delivered

      # MED-5 (T75 fix round): the enrollment surfaces this HONESTLY as
      # `:blocked` — no longer indistinguishable from a healthy `:active`
      # enrollment (paused_reason stays nil; :blocked is its own visible fact).
      blocked = reload_enrollment(enrollment.id)
      assert blocked.status == :blocked
      refute blocked.status == :active
      # current_step NEVER advances past a blocked step (Invariant D1, carried).
      assert blocked.current_step == 0
      # Retried later, not abandoned.
      assert DateTime.compare(blocked.next_send_at, DateTime.utc_now()) == :gt

      # The FakeProvider was never even reachable (adapter nil => Chokepoint
      # blocks before resolving any adapter).
      assert FakeProvider.calls() == []

      # MED-5 (no unbounded row flood): simulate THREE more retry cycles while
      # still unconfigured (backdating next_send_at each time, mirroring the
      # real watchdog/backoff cadence) — the SAME StepSend row is reused
      # (status/queued_at updated in place), never duplicated.
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)

      Enum.each(1..3, fn _ ->
        assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
        scan_and_drain()
      end)

      assert length(step_sends_for(enrollment.id)) == 1
      still_blocked = reload_enrollment(enrollment.id)
      assert still_blocked.status == :blocked
      assert still_blocked.current_step == 0

      # MED-5 (self-recovery, "resume-on-configure"): once an operator wires a
      # real adapter, the VERY NEXT successful send flips the enrollment back
      # to :active with ZERO manual "unblock" action — resolve_outcome/3's
      # success clause sets status unconditionally.
      Application.put_env(:samen_core, Samen.Sequences.SendWorker,
        sequence_resource: Sequence,
        enrollment_resource: Enrollment,
        step_send_resource: StepSend,
        adapter: FakeProvider,
        adapter_config: %{configured: true}
      )

      Application.delete_env(:samen_core, :delivery_env)

      assert {:ok, _} = Sequences.transition(reload_enrollment(enrollment.id), %{next_send_at: past})
      scan_and_drain()

      recovered = reload_enrollment(enrollment.id)
      assert recovered.status == :active
      assert recovered.current_step == 1
      # STILL the SAME single row for step 0 — resolved in place, not a fresh one.
      [resolved_send] = step_sends_for(recovered.id) |> Enum.filter(&(&1.step_index == 0))
      assert resolved_send.status == :delivered
      assert resolved_send.id == send_1.id
    end
  end

  # ---------------------------------------------------------------------------
  # 5. Org-scope pins — every new read is invisible across a two-org boundary

  describe "org-scope pins on the new Outreach reads" do
    test "CROSS-ORG: Sequence/Enrollment/StepSend rows are invisible to a different org's tenant read" do
      org_a = Ash.UUID.generate()
      org_b = Ash.UUID.generate()
      scope_a = tenant_scope(org_a)
      scope_b = tenant_scope(org_b)

      seq = new_sequence(scope_a, org_a, @two_steps)
      enrollment = enroll(scope_a, org_a, seq.id)
      scan_and_drain()
      [send_row] = step_sends_for(enrollment.id)

      # RED: org_b's own tenant-scoped read sees NONE of org_a's rows.
      assert Sequence |> Ash.Query.filter(id == ^seq.id) |> Ash.read!(scope: scope_b) == []
      assert Enrollment |> Ash.Query.filter(id == ^enrollment.id) |> Ash.read!(scope: scope_b) == []
      assert StepSend |> Ash.Query.filter(id == ^send_row.id) |> Ash.read!(scope: scope_b) == []

      # ANTI-TAUTOLOGY / positive control: org_a's OWN read finds them.
      assert [%{id: found_id}] = Sequence |> Ash.Query.filter(id == ^seq.id) |> Ash.read!(scope: scope_a)
      assert found_id == seq.id
      assert [_] = Enrollment |> Ash.Query.filter(id == ^enrollment.id) |> Ash.read!(scope: scope_a)
      assert [_] = StepSend |> Ash.Query.filter(id == ^send_row.id) |> Ash.read!(scope: scope_a)
    end

    # LOW-6b (T75 fix round): Samen.Sequences.fetch/3's org_id conjunct, pinned
    # with a real assertion (previously only exercised incidentally).
    test "CROSS-ORG: enrolling into ANOTHER org's sequence is refused" do
      org_a = Ash.UUID.generate()
      org_b = Ash.UUID.generate()
      scope_a = tenant_scope(org_a)
      scope_b = tenant_scope(org_b)

      seq_a = new_sequence(scope_a, org_a, @two_steps)

      # RED: org_b cannot enroll a contact into org_a's sequence.
      assert {:error, _} =
               Enrollment
               |> Ash.Changeset.for_create(
                 :enroll,
                 %{org_id: org_b, sequence_id: seq_a.id, person_id: Ash.UUID.generate()},
                 scope: scope_b
               )
               |> Ash.create()

      # ANTI-TAUTOLOGY / positive control: org_a enrolling into its OWN
      # sequence succeeds.
      assert {:ok, _} =
               Enrollment
               |> Ash.Changeset.for_create(
                 :enroll,
                 %{org_id: org_a, sequence_id: seq_a.id, person_id: Ash.UUID.generate()},
                 scope: scope_a
               )
               |> Ash.create()
    end
  end

  # ---------------------------------------------------------------------------
  # Authz round 6: enrolling, pausing, resuming and stopping an enrollment are member-or-above writes (they had NO
  # role rule: a `:viewer` could start a sequence's emails to a contact). Reads stay open to every role.
  describe "enrollment writes are member-or-above" do
    test "a VIEWER cannot enroll, pause, resume or stop; a member can, and a viewer still reads" do
      org = Ash.UUID.generate()
      admin = tenant_scope(org)
      viewer = tenant_scope(org, :viewer)
      member = tenant_scope(org, :member)
      seq = new_sequence(admin, org, @two_steps)

      attrs = %{org_id: org, sequence_id: seq.id, person_id: Ash.UUID.generate()}

      assert {:error, %Ash.Error.Forbidden{}} =
               Enrollment |> Ash.Changeset.for_create(:enroll, attrs, scope: viewer) |> Ash.create()

      assert [] = Ash.read!(Enrollment, authorize?: false) |> Enum.filter(&(&1.org_id == org))

      # positive control: a member enrolls, pauses and resumes
      {:ok, enrollment} = Enrollment |> Ash.Changeset.for_create(:enroll, attrs, scope: member) |> Ash.create()

      for action <- [:pause, :resume, :stop] do
        before = reload_enrollment(enrollment.id).status

        assert {:error, %Ash.Error.Forbidden{}} =
                 reload_enrollment(enrollment.id) |> Ash.Changeset.for_update(action, %{}, scope: viewer) |> Ash.update()

        assert reload_enrollment(enrollment.id).status == before, "a viewer's #{action} changed the enrollment"
      end

      assert {:ok, _} = reload_enrollment(enrollment.id) |> Ash.Changeset.for_update(:pause, %{}, scope: member) |> Ash.update()
      assert reload_enrollment(enrollment.id).status == :paused
      assert {:ok, _} = reload_enrollment(enrollment.id) |> Ash.Changeset.for_update(:resume, %{}, scope: member) |> Ash.update()
      assert {:ok, _} = reload_enrollment(enrollment.id) |> Ash.Changeset.for_update(:stop, %{}, scope: member) |> Ash.update()
      assert reload_enrollment(enrollment.id).status == :stopped

      # reads are not role-gated
      assert [_] = Enrollment |> Ash.read!(scope: viewer)
    end
  end

  # ---------------------------------------------------------------------------
  # Authz round 6: the system actions of Outreach were `bypass ... authorize_if(always())` for ANY actor, and `:due_scan`
  # is a read with no org filter. They belong to the worker (AshOban, no actor) and to Sequences' internal
  # `authorize?: false` calls: a tenant actor, an owner included, is refused.
  describe "the system actions are not for an actor" do
    defp two_orgs_with_an_enrollment_each do
      for org <- [Ash.UUID.generate(), Ash.UUID.generate()] do
        seq = new_sequence(tenant_scope(org), org, @two_steps)
        {org, enroll(tenant_scope(org, :member), org, seq.id)}
      end
    end

    test "a tenant actor of ANY role cannot run the cross-org :due_scan; the AshOban scan still does", _ do
      [{org_a, enrollment_a}, {_org_b, enrollment_b}] = two_orgs_with_an_enrollment_each()

      for role <- [:viewer, :member, :admin, :owner] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Ash.read(Enrollment, action: :due_scan, scope: tenant_scope(org_a, role)),
               "#{role} read the due scan"
      end

      # the ordinary read is org-scoped and still open (control: the refusal is the action's, not the resource's)
      assert [%{id: id}] = Ash.read!(Enrollment, scope: tenant_scope(org_a, :viewer))
      assert id == enrollment_a.id

      # positive control: the scheduler (no actor, AshOban) still scans every org and sends
      make_due!(enrollment_b.id)
      scan_and_drain()
      assert [%{status: :delivered}] = step_sends_for(enrollment_b.id)
    end

    test "a tenant actor of ANY role cannot run :system_advance or :advance_due on an enrollment", _ do
      org = Ash.UUID.generate()
      seq = new_sequence(tenant_scope(org), org, @two_steps)
      enrollment = enroll(tenant_scope(org, :member), org, seq.id)

      for role <- [:viewer, :member, :admin, :owner], action <- [:system_advance, :advance_due] do
        attrs = if action == :system_advance, do: %{status: :completed}, else: %{}

        assert {:error, %Ash.Error.Forbidden{}} =
                 reload_enrollment(enrollment.id)
                 |> Ash.Changeset.for_update(action, attrs, scope: tenant_scope(org, role))
                 |> Ash.update(),
               "#{role} ran #{action}"

        assert reload_enrollment(enrollment.id).status == :active
      end

      # positive control: the internal call (authorize?: false) is the one that works
      assert {:ok, %{status: :completed}} = Sequences.transition(reload_enrollment(enrollment.id), %{status: :completed})
    end

    test "a tenant actor of ANY role cannot queue, mark or requeue a StepSend", _ do
      org = Ash.UUID.generate()
      seq = new_sequence(tenant_scope(org), org, @two_steps)
      enrollment = enroll(tenant_scope(org, :member), org, seq.id)

      row =
        StepSend
        |> Ash.Changeset.for_create(:queue, %{org_id: org, enrollment_id: enrollment.id, step_index: 0}, authorize?: false)
        |> Ash.create!()

      for role <- [:viewer, :member, :admin, :owner] do
        scope = tenant_scope(org, role)

        assert {:error, %Ash.Error.Forbidden{}} =
                 StepSend |> Ash.Changeset.for_create(:queue, %{org_id: org, enrollment_id: enrollment.id, step_index: 1}, scope: scope) |> Ash.create(),
               "#{role} queued"

        assert {:error, %Ash.Error.Forbidden{}} =
                 row |> Ash.Changeset.for_update(:mark, %{status: :delivered}, scope: scope) |> Ash.update(),
               "#{role} marked"

        assert {:error, %Ash.Error.Forbidden{}} =
                 row |> Ash.Changeset.for_update(:requeue, %{}, scope: scope) |> Ash.update(),
               "#{role} requeued"
      end

      assert [%{step_index: 0, status: :queued}] = step_sends_for(enrollment.id)

      # positive control: the worker's own internal `:mark` and `:requeue` (authorize?: false) work
      assert {:ok, %{status: :delivered}} = row |> Ash.Changeset.for_update(:mark, %{status: :delivered}, authorize?: false) |> Ash.update()
    end
  end

  # ---------------------------------------------------------------------------
  # LOW-6c (T75 fix round): the SendWorker's `status in [:active, :blocked]`
  # guard, pinned live — the verifier's ATK9 proved this race reachable (a
  # manual pause landing between "queued" and "the worker actually runs").

  describe "a manual pause landing between queue and delivery is honored" do
    test "SendWorker's status guard skips delivery — the chokepoint is NEVER called" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      seq = new_sequence(scope, org, @two_steps)
      enrollment = enroll(scope, org, seq.id)

      # The due-scan queues the StepSend + enqueues SendWorker, WITHOUT
      # draining yet — the exact window ATK9 raced.
      AshOban.Test.schedule_and_run_triggers(Enrollment)

      [queued_send] = step_sends_for(enrollment.id)
      assert queued_send.status == :queued

      # The race: a human pauses the enrollment before the worker runs.
      reload_enrollment(enrollment.id)
      |> Ash.Changeset.for_update(:pause, %{}, scope: scope)
      |> Ash.update!()

      Oban.drain_queue(queue: :automation_timers, with_recursion: true)

      raced_send = step_sends_for(enrollment.id) |> List.first()
      assert raced_send.status == :skipped
      # The chokepoint (and therefore the adapter) was NEVER reached.
      assert FakeProvider.calls() == []
      # ANTI-TAUTOLOGY: the enrollment stays exactly as the human left it —
      # the race didn't silently flip it back to :active.
      assert reload_enrollment(enrollment.id).status == :paused
    end
  end

  describe "a plain-text step body is not sent as HTML" do
    test "the text body is the step's text as written; the HTML body is that text escaped, in paragraphs with line breaks" do
      Application.put_env(:samen_core, Samen.Sequences.SendWorker,
        sequence_resource: Sequence,
        enrollment_resource: Enrollment,
        step_send_resource: StepSend,
        adapter: Samen.Test.RecordingMailProvider,
        adapter_config: %{notify: self()}
      )

      org = Ash.UUID.generate()
      scope = tenant_scope(org)
      body = "Hi <b>there</b> & welcome\nsecond line\n\n<script>alert(1)</script>"
      seq = new_sequence(scope, org, [%{"delay_hours" => 0, "subject" => "S <1>", "body" => body}])
      _enrollment = enroll(scope, org, seq.id)

      scan_and_drain()

      assert_received {:recorded_delivery, _message, config}
      assert config.text_body == body
      assert config.subject == "S <1>"

      assert config.html_body ==
               "<p>Hi &lt;b&gt;there&lt;/b&gt; &amp; welcome<br>second line</p>" <>
                 "<p>&lt;script&gt;alert(1)&lt;/script&gt;</p>"
    end
  end
end
