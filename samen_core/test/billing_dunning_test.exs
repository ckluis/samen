defmodule Samen.Billing.DunningTest do
  @moduledoc """
  Core-side, VENDOR-FREE proof of the B7 dunning logic (T24; ADR-038 §3.5).

  Mirrors `samen_stripe/test/dunning_test.exs`'s done-criteria 1-2 with a
  test-local provider double (no Stripe, no `samen_stripe`) so `samen_core`
  proves dunning-case routing/idempotency/retry-advance + the grace-period
  entitlement seam on its OWN — the INV-4 posture (core green with every
  adapter absent).

  ADDITIONALLY proves done-criterion 3 — dunning notifications route through
  `Samen.Delivery.Chokepoint` (suppression honored) — using the REAL
  `Samen.Delivery.Lifecycle.EmailWorker` + `Samen.Delivery.FakeProvider`,
  the SAME pattern `samen_core/test/delivery/lifecycle_send_test.exs` uses
  (Oban + the `SamenCore.TestRepo` sandbox are available here; `samen_stripe`'s
  test env is a plain `ExUnit.start()` with no DB, so that proof cannot live
  there).
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Samen.Billing.{Dunning, FakeDunningMirror, FakeMirror, ProviderEvent}
  alias Samen.Delivery.{Chokepoint, FakeProvider}
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias SamenCore.TestRepo

  defmodule LocalProvider do
    @moduledoc "A vendor-free Samen.Billing.Provider double: serves a canned invoice snapshot."
    @behaviour Samen.Billing.Provider

    @impl true
    def configured?(config), do: Map.get(config, :configured, true) == true

    @impl true
    def fetch_object(:invoice, _id, %{snapshot: snap}), do: {:ok, snap}
    def fetch_object(_kind, _id, _config), do: {:error, :not_found}

    @impl true
    def create_checkout_session(_a, _c), do: {:error, :not_implemented}
    @impl true
    def create_portal_session(_a, _c), do: {:error, :not_implemented}
    @impl true
    def cancel_subscription(_i, _o, _c), do: {:error, :not_implemented}
    @impl true
    def change_subscription(_i, _ch, _c), do: {:error, :not_implemented}
    @impl true
    def report_usage(_b, _c), do: {:error, :not_implemented}
    @impl true
    def verify_and_parse_event(_r, _h, _c), do: {:error, :not_implemented}
    @impl true
    def redact_payload(p), do: p
  end

  @invoice_id "in_1"
  @cus_id "cus_1"
  @sub_id "sub_1"
  # what was paid until then ends before the 14 days from the first failure do
  @period_end ~U[2026-07-09 00:00:00Z]
  @grace_until ~U[2026-07-24 00:00:00Z]

  defp snap(overrides \\ %{}) do
    Map.merge(
      %{
        provider_customer_id: @cus_id,
        provider_subscription_id: @sub_id,
        status: :open,
        period_end: @period_end,
        attempt_count: 1,
        next_payment_attempt: ~U[2026-07-25 00:00:00Z]
      },
      overrides
    )
  end

  defp event(kind, refs, occurred_at \\ ~U[2026-07-10 00:00:00Z]) do
    %ProviderEvent{
      provider: :fake,
      event_id: "evt_#{kind}_#{System.unique_integer([:positive])}",
      kind: kind,
      occurred_at: occurred_at,
      provider_refs: refs,
      payload: %{}
    }
  end

  defp refs(overrides \\ %{}) do
    Map.merge(%{object_id: @invoice_id, customer_id: @cus_id, subscription_id: @sub_id}, overrides)
  end

  defp opts(dunning_ref, mirror_ref, snapshot \\ nil, extra \\ []) do
    Keyword.merge(
      [
        provider: LocalProvider,
        provider_config: %{snapshot: snapshot || snap()},
        dunning_mirror: FakeDunningMirror,
        dunning_mirror_ref: dunning_ref,
        mirror: FakeMirror,
        mirror_ref: mirror_ref,
        notify: false
      ],
      extra
    )
  end

  # Mirrors `Samen.Billing.Entitlements`'s own predicate: granted &&
  # (expires_at is nil OR expires_at is in the future).
  defp entitled?(row, now),
    do: row.granted == true and (is_nil(row.expires_at) or DateTime.compare(row.expires_at, now) == :gt)

  # ---------------------------------------------------------------------------
  # done-criterion 1 — reconcile/2 open/advance, idempotent
  # ---------------------------------------------------------------------------

  describe "reconcile/2 — :invoice_payment_failed opens/advances a dunning case" do
    test "opens a case mirroring attempt_count/next_payment_attempt verbatim, with 14 days from the failure" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      assert {:ok, :applied, _} = Dunning.reconcile(event(:invoice_payment_failed, refs()), opts(dref, mref))

      c = FakeDunningMirror.get_case(dref, @invoice_id)
      assert c.status == :open
      assert c.provider_subscription_id == @sub_id
      assert c.attempt_count == 1
      assert c.next_payment_attempt == ~U[2026-07-25 00:00:00Z]
      assert c.grace_until == @grace_until
    end

    test "a second, DIFFERENT event for the SAME invoice advances the retry schedule on the SAME row" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      Dunning.reconcile(event(:invoice_payment_failed, refs()), opts(dref, mref))

      advanced = snap(%{attempt_count: 2, next_payment_attempt: ~U[2026-07-28 00:00:00Z]})
      assert {:ok, :applied, _} = Dunning.reconcile(event(:invoice_payment_failed, refs()), opts(dref, mref, advanced))

      assert FakeDunningMirror.change_count(dref) == 2
      c = FakeDunningMirror.get_case(dref, @invoice_id)
      assert c.attempt_count == 2
      assert c.next_payment_attempt == ~U[2026-07-28 00:00:00Z]
    end

    test "no invoice ref (object_id absent) is ignored, never errors" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      assert {:ok, :ignored} = Dunning.reconcile(event(:invoice_payment_failed, %{}), opts(dref, mref))
      assert FakeDunningMirror.change_count(dref) == 0
    end

    defmodule RefusingMirror do
      @moduledoc "The entitlement of the subscription cannot be written: `ref` is the reason."
      def apply_entitlement(reason, _subscription, _action), do: {:error, reason}
    end

    test "features that cannot be written are an error, and the same event does it again; a subscription nobody knows is none" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, "pro")
      ev = event(:invoice_payment_failed, refs())
      broken = opts(dref, :timeout, nil, mirror: RefusingMirror)
      assert {:error, :timeout} = Dunning.reconcile(ev, broken)
      assert {:ok, :applied, _} = Dunning.reconcile(ev, opts(dref, mref))
      assert [%{expires_at: @grace_until}] = FakeMirror.list_entitlements(mref, @sub_id)

      paid = event(:invoice_paid, refs(), ~U[2026-07-11 00:00:00Z])
      assert {:error, :timeout} = Dunning.recover(paid, broken)
      assert {:ok, :recovered, _} = Dunning.recover(paid, opts(dref, mref))
      assert [%{expires_at: nil}] = FakeMirror.list_entitlements(mref, @sub_id)

      assert {:ok, :applied, _} = Dunning.reconcile(event(:invoice_payment_failed, refs(%{object_id: "in_2"})), opts(dref, :unknown_subscription, nil, mirror: RefusingMirror))
    end

    test "a transient fetch failure surfaces {:error, _} for the worker to retry/DLQ" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      failing_opts = opts(dref, mref) |> Keyword.put(:provider_config, %{})

      assert {:error, :not_found} = Dunning.reconcile(event(:invoice_payment_failed, refs()), failing_opts)
      assert FakeDunningMirror.change_count(dref) == 0
    end

    test "the exact same event replayed twice is a no-op (single change)" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      ev = event(:invoice_payment_failed, refs())
      o = opts(dref, mref)

      assert {:ok, :applied, _} = Dunning.reconcile(ev, o)
      assert {:ok, :duplicate} = Dunning.reconcile(ev, o)
      assert FakeDunningMirror.change_count(dref) == 1
    end

    test "a subscription-lifecycle kind reaching Dunning.reconcile/2 is a defensive no-op" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      assert {:ok, :ignored} = Dunning.reconcile(event(:subscription_updated, refs()), opts(dref, mref))
      assert FakeDunningMirror.change_count(dref) == 0
    end
  end

  # ---------------------------------------------------------------------------
  # done-criterion 1 (recovery) + done-criterion 2 (grace-period entitlement)
  # ---------------------------------------------------------------------------

  describe "recover/2 — :invoice_paid closes an open case + restores entitlement" do
    test "closes the case; entitlement expires_at is CLEARED (full access restored)" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, :advanced_reporting)

      Dunning.reconcile(event(:invoice_payment_failed, refs()), opts(dref, mref))
      [ent] = FakeMirror.list_entitlements(mref, @sub_id)
      assert ent.expires_at == @grace_until

      assert {:ok, :recovered, _} = Dunning.recover(event(:invoice_paid, refs()), opts(dref, mref))

      c = FakeDunningMirror.get_case(dref, @invoice_id)
      assert c.status == :recovered

      [ent2] = FakeMirror.list_entitlements(mref, @sub_id)
      assert ent2.expires_at == nil
      assert entitled?(ent2, DateTime.add(@grace_until, 365 * 86_400, :second))
    end

    test "an invoice that never failed is a true no-op (no spurious case created)" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      assert {:ok, :ignored} = Dunning.recover(event(:invoice_paid, refs()), opts(dref, mref))
      assert FakeDunningMirror.get_case(dref, @invoice_id) == nil
      assert FakeDunningMirror.change_count(dref) == 0
    end

    test "recovery replayed twice is a no-op" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      Dunning.reconcile(event(:invoice_payment_failed, refs()), opts(dref, mref))
      ev = event(:invoice_paid, refs())
      o = opts(dref, mref)

      assert {:ok, :recovered, _} = Dunning.recover(ev, o)
      assert {:ok, :duplicate} = Dunning.recover(ev, o)
      assert FakeDunningMirror.change_count(dref) == 2
    end

    test "a non-invoice-paid kind reaching recover/2 is a defensive no-op" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      assert {:ok, :ignored} = Dunning.recover(event(:invoice_finalized, refs()), opts(dref, mref))
    end
  end

  describe "grace-period policy (done-criterion 2): active through grace end, then drops" do
    test "entitled before grace end; not entitled after (no recovery arrived)" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, :advanced_reporting)

      Dunning.reconcile(event(:invoice_payment_failed, refs()), opts(dref, mref))
      [ent] = FakeMirror.list_entitlements(mref, @sub_id)

      assert entitled?(ent, DateTime.add(@grace_until, -3600, :second))
      refute entitled?(ent, DateTime.add(@grace_until, 3600, :second))
    end

    test "T151: a nil period_end does NOT grant INDEFINITE entitlement (bounded grace)" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, :advanced_reporting)

      # A malformed/partial snapshot: payment failed, but period_end is absent (nil).
      # Pre-fix this mirrored `{:grace_until, nil}` → NULL expires_at → entitled forever.
      Dunning.reconcile(
        event(:invoice_payment_failed, refs(), DateTime.utc_now()),
        opts(dref, mref, snap(%{period_end: nil}))
      )

      [ent] = FakeMirror.list_entitlements(mref, @sub_id)

      # The invariant: expires_at is BOUNDED (never NULL), so it is NOT indefinite.
      refute is_nil(ent.expires_at),
             "a nil period_end must NOT produce a NULL expires_at (indefinite entitlement)"

      # And the bounded grace really does end — far in the future the customer is NOT entitled.
      refute entitled?(ent, DateTime.add(DateTime.utc_now(), 365 * 86_400, :second)),
             "a nil-period_end failed payment must never grant open-ended entitlement"

      # Non-vacuous: the grace is still a real, near-term window (entitled right now).
      assert entitled?(ent, DateTime.utc_now())
    end
  end

  defmodule Book do
    @moduledoc "A provider that answers for each invoice and subscription what the test put in its config."
    def configured?(_), do: true
    def fetch_object(kind, id, book), do: Map.get(book, {kind, id}, {:error, :not_found})
  end

  describe "until when the features stay after a failed payment" do
    @day0 ~U[2026-07-10 00:00:00Z]

    setup do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, "pro")
      opts = &(opts(dref, mref, nil, provider: Book, provider_config: Map.new(&1, fn {key, object} -> {key, {:ok, object}} end)))
      fail = fn invoice, day, book, more -> Dunning.reconcile(event(:invoice_payment_failed, refs(%{object_id: invoice}), day(day)), Keyword.merge(opts.(book), more)) end
      close = fn kind, invoice, day, book -> Dunning.recover(event(kind, refs(%{object_id: invoice}), day(day)), opts.(book)) end
      until = fn -> mref |> FakeMirror.list_entitlements(@sub_id) |> hd() |> Map.fetch!(:expires_at) end
      case = &FakeDunningMirror.get_case(dref, &1)
      {:ok, opts: opts, fail: fail, close: close, until: until, case: case}
    end

    defp day(n), do: DateTime.add(@day0, n * 86_400)
    defp owed(more \\ %{}), do: snap(more)

    test "the days count from the first failure, and another failure of the invoice does not move them", ctx do
      assert {:ok, :applied, _} = ctx.fail.("in_1", 0, %{{:invoice, "in_1"} => owed()}, [])
      assert ctx.until.() == day(14)
      assert {:ok, :applied, _} = ctx.fail.("in_1", 6, %{{:invoice, "in_1"} => owed(%{attempt_count: 2})}, [])
      assert %{attempt_count: 2, grace_until: at} = ctx.case.("in_1")
      assert {at, ctx.until.()} == {day(14), day(14)}
    end

    test "0 days is at once, another number is that many, and a value that is no number of days is refused by name", ctx do
      for {days, last} <- [{0, 0}, {3, 3}] do
        assert {:ok, :applied, _} = ctx.fail.("in_#{days}", 0, %{{:invoice, "in_#{days}"} => owed()}, grace_days: days)
        assert ctx.case.("in_#{days}").grace_until == day(last)
      end

      before = Application.get_env(:samen_core, :billing_grace_days)
      on_exit(fn -> if before, do: Application.put_env(:samen_core, :billing_grace_days, before), else: Application.delete_env(:samen_core, :billing_grace_days) end)
      Application.put_env(:samen_core, :billing_grace_days, 5)
      assert Dunning.grace_days() == 5
      Application.put_env(:samen_core, :billing_grace_days, "5")
      assert_raise ArgumentError, ~r/billing_grace_days/, &Dunning.grace_days/0
    end

    test "never before the end of what is paid already", ctx do
      assert {:ok, :applied, _} = ctx.fail.("in_1", 0, %{{:invoice, "in_1"} => owed(%{period_end: day(40)})}, [])
      assert ctx.until.() == day(40)
      # the difference of a change of plan leaves the period that runs paid; CONTROL: an invoice that renews does not
      book = &%{{:invoice, &1} => owed(%{renews: &2}), {:subscription, @sub_id} => %{status: :past_due, current_period_end: day(200)}}
      assert {:ok, :applied, _} = ctx.fail.("in_2", 0, book.("in_2", false), grace_days: 0)
      assert ctx.case.("in_2").grace_until == day(200)
      assert {:ok, :applied, _} = ctx.fail.("in_3", 0, book.("in_3", true), grace_days: 0)
      assert ctx.case.("in_3").grace_until == day(0)
    end

    test "sooner when the provider says that the subscription stopped, by the failure or by an event of the subscription", ctx do
      for status <- [:unpaid, :cancelled, :inactive] do
        book = %{{:invoice, "in_1"} => owed(), {:subscription, @sub_id} => %{status: status, current_period_end: day(30)}}
        assert {:ok, :applied, _} = ctx.fail.("in_1", 0, book, [])
        assert ctx.until.() == @period_end
        # the case keeps its day
        assert ctx.case.("in_1").grace_until == day(14)
        hold = &Dunning.hold(&1, @sub_id, %{status: &2, current_period_end: day(30)}, ctx.opts.(book))
        assert {:ok, {:grace_until, @period_end}} = hold.({:grace_until, day(30)}, status)
        assert {:ok, {:grace_until, @period_end}} = hold.(:none, status)
        # CONTROL: while the provider still tries, the days hold
        assert {:ok, :none} = hold.(:none, :past_due)
        assert hold.(:active, :active) == {:ok, {:grace_until, day(14)}}
        assert hold.({:grace_until, day(3)}, :past_due) == {:ok, {:grace_until, day(3)}}
      end
    end

    test "an event of the subscription is left as it is when nothing is owed", ctx do
      hold = &Dunning.hold(:active, @sub_id, %{status: :active}, ctx.opts.(&1))
      assert {:ok, :active} = hold.(%{})
      ctx.fail.("in_1", 0, %{{:invoice, "in_1"} => owed()}, [])
      assert {:ok, {:grace_until, _}} = hold.(%{{:invoice, "in_1"} => owed()})
      # paid at the provider, and its event is still on the way
      assert {:ok, :active} = hold.(%{{:invoice, "in_1"} => owed(%{status: :paid})})
      assert {:ok, :active} = Dunning.hold(:active, @sub_id, %{status: :active}, provider: Book)
    end

    test "the features come back when no other invoice of the subscription is owed, and not before", ctx do
      book = %{{:invoice, "in_1"} => owed(), {:invoice, "in_2"} => owed()}
      ctx.fail.("in_1", 0, book, [])
      ctx.fail.("in_2", 5, book, [])
      assert ctx.until.() == day(14)
      assert {:ok, :recovered, _} = ctx.close.(:invoice_paid, "in_1", 6, book)
      assert ctx.until.() == day(19)
      assert ctx.case.("in_1").status == :recovered
      assert {:ok, :recovered, _} = ctx.close.(:invoice_paid, "in_2", 7, book)
      assert ctx.until.() == nil
    end

    test "a voided invoice closes its case and gives the features back; one that is given up closes it and does not", ctx do
      book = %{{:invoice, "in_1"} => owed(), {:invoice, "in_2"} => owed()}
      ctx.fail.("in_1", 0, book, [])
      assert {:ok, :applied, _} = ctx.close.(:invoice_voided, "in_1", 1, book)
      assert {ctx.case.("in_1").status, ctx.until.()} == {:void, nil}
      # a failure that arrives after it, with another id
      assert {:ok, :duplicate} = ctx.fail.("in_1", 2, %{{:invoice, "in_1"} => owed(%{status: :void})}, [])

      ctx.fail.("in_2", 3, book, [])
      assert {:ok, :applied, _} = ctx.close.(:invoice_uncollectible, "in_2", 4, book)
      assert {ctx.case.("in_2").status, ctx.until.()} == {:uncollectible, day(17)}
      assert {:ok, :duplicate} = ctx.close.(:invoice_uncollectible, "in_2", 5, book)
      # nor does an event of the subscription, which the provider calls active again
      assert Dunning.hold(:active, @sub_id, %{status: :active}, ctx.opts.(%{{:invoice, "in_2"} => owed(%{status: :uncollectible})})) == {:ok, {:grace_until, day(17)}}
      # the invoice itself can still be paid
      assert {:ok, :recovered, _} = ctx.close.(:invoice_paid, "in_2", 6, book)
      assert {ctx.case.("in_2").status, ctx.until.()} == {:recovered, nil}
    end

    test "after an invoice that was given up, the next one that is paid gives the features back for good", ctx do
      gone = %{{:invoice, "in_1"} => owed(%{status: :uncollectible}), {:invoice, "in_9"} => owed(%{status: :paid, amount_paid_cents: 0})}
      ctx.fail.("in_1", 0, gone, [])
      assert ctx.case.("in_1").status == :uncollectible
      # one over nothing, and one from before
      assert {:ok, :ignored} = ctx.close.(:invoice_paid, "in_9", 5, gone)
      assert {:ok, :ignored} = ctx.close.(:invoice_paid, "in_8", -1, gone)
      assert ctx.until.() == day(14)
      assert {:ok, :recovered, _} = ctx.close.(:invoice_paid, "in_8", 30, Map.put(gone, {:invoice, "in_8"}, owed(%{status: :paid, amount_paid_cents: 5000})))
      assert ctx.until.() == nil
      assert {:ok, :active} = Dunning.hold(:active, @sub_id, %{status: :active}, ctx.opts.(gone))
      assert ctx.case.("in_1").status == :uncollectible
    end
  end

  # ---------------------------------------------------------------------------
  # ATTEMPT 2 FIX — out-of-order guard (ADR-038 §3.4(3), mirrors
  # Samen.Billing.Reconciler.gate/2 exactly). Reproduces the live-verifier bug:
  # a stale, DISTINCT-event-id `:invoice_payment_failed` arriving AFTER an
  # `:invoice_paid` recovery must be discarded (`:stale`) — it must NEVER
  # re-open a recovered case or re-clip a paid customer's entitlement back to
  # grace, just because its event_id differs from the one that closed it.
  # ---------------------------------------------------------------------------

  describe "out-of-order guard (attempt 2 fix): stale events after recovery never re-open" do
    @t1 ~U[2026-07-10 00:00:00Z]
    @t0_stale ~U[2026-07-12 00:00:00Z]
    @t2_recovery ~U[2026-07-15 00:00:00Z]
    @t3_newer ~U[2026-07-20 00:00:00Z]

    test "RED-on-revert: a stale payment_failed (distinct event_id, older than the recovery) is discarded — case stays CLOSED, entitlement stays ACTIVE" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, :advanced_reporting)

      # Open, then recover (a genuine paid-in-full customer).
      assert {:ok, :applied, _} = Dunning.reconcile(event(:invoice_payment_failed, refs(), @t1), opts(dref, mref))
      assert {:ok, :recovered, _} = Dunning.recover(event(:invoice_paid, refs(), @t2_recovery), opts(dref, mref))

      [ent_after_recovery] = FakeMirror.list_entitlements(mref, @sub_id)
      assert ent_after_recovery.expires_at == nil

      # A STALE :invoice_payment_failed — a DISTINCT event_id, occurred_at
      # BEFORE the recovery — arrives late (e.g. a delayed/retried webhook
      # delivery). This must be discarded, never re-applied.
      assert {:ok, :stale} =
               Dunning.reconcile(event(:invoice_payment_failed, refs(), @t0_stale), opts(dref, mref))

      c = FakeDunningMirror.get_case(dref, @invoice_id)
      assert c.status == :recovered, "a stale failure must NOT re-open the recovered case"

      [ent_final] = FakeMirror.list_entitlements(mref, @sub_id)
      assert ent_final.expires_at == nil,
             "a stale failure must NOT re-clip a paid customer's entitlement back to grace"

      # No third write at all — the stale event never reached write_case/2.
      assert FakeDunningMirror.change_count(dref) == 2
    end

    test "control: a genuinely NEWER payment_failed after recovery legitimately re-opens (a real new dunning cycle)" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, :advanced_reporting)

      Dunning.reconcile(event(:invoice_payment_failed, refs(), @t1), opts(dref, mref))
      Dunning.recover(event(:invoice_paid, refs(), @t2_recovery), opts(dref, mref))

      assert {:ok, :applied, _} =
               Dunning.reconcile(event(:invoice_payment_failed, refs(), @t3_newer), opts(dref, mref))

      c = FakeDunningMirror.get_case(dref, @invoice_id)
      assert c.status == :open, "a genuinely NEWER failure is a real new dunning cycle, not stale"

      [ent] = FakeMirror.list_entitlements(mref, @sub_id)
      assert ent.expires_at == DateTime.add(@t3_newer, 14 * 86_400)
    end

    test "tie: occurred_at EQUAL to the recovery watermark proceeds (T21 tie semantics — not stale)" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, :advanced_reporting)

      Dunning.reconcile(event(:invoice_payment_failed, refs(), @t1), opts(dref, mref))
      Dunning.recover(event(:invoice_paid, refs(), @t2_recovery), opts(dref, mref))

      # SAME timestamp as the recovery — a tie is NOT `:lt`, so it PROCEEDS,
      # exactly matching Samen.Billing.Reconciler.gate/2's own tie semantics
      # (defined, deterministic — not stale-by-omission).
      assert {:ok, :applied, _} =
               Dunning.reconcile(event(:invoice_payment_failed, refs(), @t2_recovery), opts(dref, mref))

      c = FakeDunningMirror.get_case(dref, @invoice_id)
      assert c.status == :open
    end

    test "the stale guard is symmetric: a stale invoice_paid after a NEWER re-open cannot clobber it" do
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()
      FakeMirror.seed_entitlement(mref, @sub_id, :advanced_reporting)

      Dunning.reconcile(event(:invoice_payment_failed, refs(), @t1), opts(dref, mref))
      Dunning.recover(event(:invoice_paid, refs(), @t2_recovery), opts(dref, mref))
      Dunning.reconcile(event(:invoice_payment_failed, refs(), @t3_newer), opts(dref, mref))

      # A stale invoice_paid (distinct event_id, older than the t3 re-open)
      # must not close the newer case.
      assert {:ok, :stale} =
               Dunning.recover(event(:invoice_paid, refs(), @t0_stale), opts(dref, mref))

      c = FakeDunningMirror.get_case(dref, @invoice_id)
      assert c.status == :open, "a stale recovery must NOT close the newer, still-open case"

      [ent] = FakeMirror.list_entitlements(mref, @sub_id)
      assert ent.expires_at == DateTime.add(@t3_newer, 14 * 86_400), "a stale recovery must NOT restore entitlement early"
    end
  end

  # ---------------------------------------------------------------------------
  # done-criterion 3 — notifications route through Samen.Delivery.Chokepoint
  # (suppression honored)
  # ---------------------------------------------------------------------------

  describe "notifications route through Samen.Delivery.Chokepoint (suppression honored)" do
    @env_keys [:delivery_provider, :delivery_provider_overrides, :delivery_env]
    @app_keys [EmailWorker, Chokepoint]

    setup do
      Samen.TestSandbox.shared!(TestRepo)

      prev_env = for k <- @env_keys, into: %{}, do: {k, Application.get_env(:samen_core, k)}
      prev_app = for k <- @app_keys, into: %{}, do: {k, Application.get_env(:samen_core, k)}

      FakeProvider.reset()

      on_exit(fn ->
        for {k, v} <- prev_env, do: restore(k, v)
        for {k, v} <- prev_app, do: restore(k, v)
      end)

      :ok
    end

    defp restore(key, nil), do: Application.delete_env(:samen_core, key)
    defp restore(key, val), do: Application.put_env(:samen_core, key, val)

    defp configure_fake_provider do
      Application.put_env(:samen_core, :delivery_provider, {FakeProvider, %{configured: true}})
      Application.delete_env(:samen_core, :delivery_provider_overrides)
      Application.delete_env(:samen_core, EmailWorker)
    end

    defp delivered_to?(org_id, subscriber_id) do
      Enum.any?(FakeProvider.calls(), fn
        {:deliver, %{message: m}} -> m.org_id == org_id and m.to_subscriber_id == subscriber_id
        _ -> false
      end)
    end

    # The most recently-enqueued EmailWorker job row (Oban `testing: :manual`
    # writes the row without auto-executing it — same posture
    # `delivery_lifecycle_test.exs`'s enqueue-seam test relies on).
    defp latest_job(worker_name) do
      TestRepo.one(
        from(j in Oban.Job, where: j.worker == ^worker_name, order_by: [desc: j.id], limit: 1)
      )
    end

    defmodule PairSuppression do
      @moduledoc "Test-only suppression check: a fixed set of (org_id, subscriber_id) pairs."
      def suppressed?(org_id, subscriber_id) do
        Process.get(:billing_dunning_test_suppressed, MapSet.new())
        |> MapSet.member?({org_id, subscriber_id})
      end
    end

    defp suppress!(org_id, subscriber_id) do
      Application.put_env(:samen_core, Chokepoint, suppression_module: PairSuppression)
      current = Process.get(:billing_dunning_test_suppressed, MapSet.new())
      Process.put(:billing_dunning_test_suppressed, MapSet.put(current, {org_id, subscriber_id}))
    end

    test "a payment_failed case enqueues a lifecycle notification that reaches the configured provider" do
      configure_fake_provider()
      org_id = Ash.UUID.generate()
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      assert {:ok, :applied, _} =
               Dunning.reconcile(
                 event(:invoice_payment_failed, refs()),
                 opts(dref, mref, nil, notify: true, org_id: org_id)
               )

      job = latest_job("Samen.Delivery.Lifecycle.EmailWorker")
      assert job.args["event"] == "payment_failed"
      assert job.args["org_id"] == org_id
      assert job.args["subscriber_id"] == @cus_id

      assert :ok = EmailWorker.perform(%Oban.Job{args: job.args})
      assert delivered_to?(org_id, @cus_id)
    end

    test "recovery enqueues a payment_recovered notification" do
      configure_fake_provider()
      org_id = Ash.UUID.generate()
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      Dunning.reconcile(event(:invoice_payment_failed, refs()), opts(dref, mref, nil, notify: false))

      assert {:ok, :recovered, _} =
               Dunning.recover(event(:invoice_paid, refs()), opts(dref, mref, nil, notify: true, org_id: org_id))

      job = latest_job("Samen.Delivery.Lifecycle.EmailWorker")
      assert job.args["event"] == "payment_recovered"

      assert :ok = EmailWorker.perform(%Oban.Job{args: job.args})
      assert delivered_to?(org_id, @cus_id)
    end

    test "a SUPPRESSED recipient is refused AT THE CHOKEPOINT — the provider is NEVER called" do
      configure_fake_provider()
      org_id = Ash.UUID.generate()
      suppress!(org_id, @cus_id)
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      Dunning.reconcile(
        event(:invoice_payment_failed, refs()),
        opts(dref, mref, nil, notify: true, org_id: org_id)
      )

      job = latest_job("Samen.Delivery.Lifecycle.EmailWorker")
      assert {:error, :suppressed} = EmailWorker.perform(%Oban.Job{args: job.args})
      refute delivered_to?(org_id, @cus_id)
      assert FakeProvider.calls() == [], "a suppressed dunning email must NEVER reach the provider"
    end

    test "ANTI-TAUTOLOGY: an UNsuppressed recipient (different customer, same org) genuinely dispatches" do
      configure_fake_provider()
      org_id = Ash.UUID.generate()
      suppress!(org_id, "cus_other_suppressed")
      dref = FakeDunningMirror.new()
      mref = FakeMirror.new()

      Dunning.reconcile(
        event(:invoice_payment_failed, refs()),
        opts(dref, mref, nil, notify: true, org_id: org_id)
      )

      job = latest_job("Samen.Delivery.Lifecycle.EmailWorker")
      assert :ok = EmailWorker.perform(%Oban.Job{args: job.args})
      assert delivered_to?(org_id, @cus_id)
    end
  end
end
