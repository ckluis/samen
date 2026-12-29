defmodule Samen.Billing.UsageReporterTest do
  @moduledoc """
  Core-side, VENDOR-FREE proof of the B8 usage-reporting batching worker (T25;
  ADR-038 §3.1 `report_usage/2` + idempotency-key rule).

  Uses the core `Samen.Billing.FakeProvider` (no `samen_stripe`, no network) +
  `Samen.Billing.FakeUsageMirror` — the INV-4 posture (core proves the full
  batching/idempotency/no-data-loss/fail-honest contract with every adapter
  absent). `samen_stripe/test/usage_test.exs` proves the SAME contract again
  through the real Stripe HTTP-shaped adapter (cassette/captured-request
  transport).

  Done-criteria proven here (T25 handoff):
    1. Pending records batch into ONE `report_usage/2` call carrying
       quantity/timestamp/idempotency-key per record; a successful report marks
       every record reported; a re-run does NOT re-send them (mark_count stays
       flat, no second provider call).
    2. Provider failure leaves every record in the batch PENDING (no data loss);
       a later retry (once the provider recovers) succeeds and marks them.
    3. An unconfigured provider: `report_pending/1` returns `{:error,
       :not_configured}`, the mirror is never even read, nothing is marked sent
       (fail-honest, ADR-014).
  """
  use ExUnit.Case, async: false

  alias Samen.Billing.{FakeProvider, FakeUsageMirror, UsageReporter}

  setup do
    FakeProvider.reset()
    :ok
  end

  defp seed_two_pending(mirror_ref) do
    FakeUsageMirror.seed(mirror_ref, %{
      id: "ur_1",
      metric: :api_calls,
      quantity: 42,
      period_start: ~U[2026-07-01 00:00:00Z],
      period_end: ~U[2026-07-31 23:59:59Z],
      subscription_id: "sub_row_1",
      customer_ref: "cus_1"
    })

    FakeUsageMirror.seed(mirror_ref, %{
      id: "ur_2",
      metric: :seats,
      quantity: 3,
      period_start: ~U[2026-07-01 00:00:00Z],
      period_end: ~U[2026-07-31 23:59:59Z],
      subscription_id: "sub_row_2",
      customer_ref: "cus_2"
    })

    mirror_ref
  end

  defp opts(mirror_ref, overrides \\ []) do
    Keyword.merge(
      [
        provider: FakeProvider,
        provider_config: %{configured: true},
        usage_mirror: FakeUsageMirror,
        usage_mirror_ref: mirror_ref
      ],
      overrides
    )
  end

  # The provider bills the LAST total of a period, so a tally that grew after it was
  # reported sends its whole total again, and never the difference.
  defmodule GrowingProvider do
    @moduledoc false
    # A provider that, while the batch is "in flight", grows the mirrored tally —
    # a rebuild landing between read_pending and mark_reported.
    def configured?(_config), do: true

    def report_usage(batch, %{mirror: ref, grow: {id, to}} = config) do
      row = Samen.Billing.FakeUsageMirror.get(ref, id)
      Samen.Billing.FakeUsageMirror.seed(ref, %{row | quantity: to})
      Samen.Billing.FakeProvider.report_usage(batch, Map.drop(config, [:mirror, :grow]))
    end
  end

  defp seed_one(mirror_ref, quantity, reported_quantity) do
    FakeUsageMirror.seed(mirror_ref, %{
      id: "ur_1",
      metric: :api_calls,
      quantity: quantity,
      reported_quantity: reported_quantity,
      period_start: ~U[2026-07-01 00:00:00Z],
      period_end: ~U[2026-07-31 23:59:59Z],
      subscription_id: "sub_row_1",
      customer_ref: "cus_1"
    })
  end

  # Chronological (FakeProvider.calls/0 is newest-first).
  defp batches, do: for({:report_usage, %{batch: b}} <- Enum.reverse(FakeProvider.calls()), do: b)

  describe "T163 P2: totals — a grown tally sends its whole total, and a repeat is the same total" do
    test "a tally that grew after it was reported sends its total, under a key of its own" do
      mirror_ref = FakeUsageMirror.new() |> seed_one(42, 0)
      assert {:ok, %{reported: 1}} = UsageReporter.report_pending(opts(mirror_ref))
      assert %{reported_quantity: 42} = FakeUsageMirror.get(mirror_ref, "ur_1")

      # A rebuild grows the tally from 42 to 50 (late events in the same period).
      seed_one(mirror_ref, 50, 42)
      assert {:ok, %{reported: 1}} = UsageReporter.report_pending(opts(mirror_ref))

      assert [[first], [second]] = batches()
      assert first.total == 42
      assert second.total == 50, "the provider takes the last total: the difference alone would bill 8"
      refute second.idempotency_key == first.idempotency_key
      # an adapter that adds up what it gets finds nothing to add
      refute Map.has_key?(second, :quantity)
      assert %{reported_quantity: 50} = FakeUsageMirror.get(mirror_ref, "ur_1")
    end

    test "POSITIVE CONTROL: an unchanged, fully reported tally is not sent at all" do
      mirror_ref = FakeUsageMirror.new() |> seed_one(42, 42)
      assert {:ok, %{reported: 0}} = UsageReporter.report_pending(opts(mirror_ref))
      assert batches() == []
    end

    test "a retried total is the same item: key, total and time" do
      mirror_ref = FakeUsageMirror.new()
      FakeUsageMirror.seed(mirror_ref, Map.merge(FakeUsageMirror.new() |> seed_one(50, 42) |> FakeUsageMirror.get("ur_1"), %{counted_at: ~U[2026-07-20 00:00:00Z]}))

      FakeProvider.configure_report_usage_result({:error, :temporary_outage})
      assert {:error, :temporary_outage} = UsageReporter.report_pending(opts(mirror_ref))
      assert %{reported_quantity: 42} = FakeUsageMirror.get(mirror_ref, "ur_1")

      FakeProvider.configure_report_usage_result(nil)
      assert {:ok, %{reported: 1}} = UsageReporter.report_pending(opts(mirror_ref))

      assert [[failed], [retried]] = batches()
      assert failed == retried
      assert retried.total == 50
    end

    test "growth DURING a report is marked at the value SENT, and goes out with the next total" do
      mirror_ref = FakeUsageMirror.new() |> seed_one(42, 0)

      grow_opts =
        opts(mirror_ref,
          provider: GrowingProvider,
          provider_config: %{configured: true, mirror: mirror_ref, grow: {"ur_1", 50}}
        )

      assert {:ok, %{reported: 1}} = UsageReporter.report_pending(grow_opts)
      # The provider was sent 42; the tally is now 50. Marking it 50 would silently
      # drop the 8 that arrived mid-flight.
      assert %{quantity: 50, reported_quantity: 42} = FakeUsageMirror.get(mirror_ref, "ur_1")

      assert {:ok, %{reported: 1}} = UsageReporter.report_pending(opts(mirror_ref))
      assert [[first], [second]] = batches()
      assert {first.total, second.total} == {42, 50}
    end
  end

  describe "the time of a total" do
    @from ~U[2026-07-01 00:00:00Z]
    @to ~U[2026-08-01 00:00:00Z]

    defp at(counted, more \\ %{}, now \\ ~U[2026-08-01 12:00:00Z]),
      do: UsageReporter.reported_at(Map.merge(%{period_start: @from, period_end: @to, counted_at: counted}, more), now)

    test "a later count has a later time, over the end of the period too, and never one of the next period or one that lies ahead" do
      counts = for hours <- 0..(24 * 33), do: DateTime.add(@from, hours, :hour)
      times = Enum.map(counts, &at/1)
      assert times == Enum.sort(times, DateTime)
      assert Enum.all?(Enum.zip(counts, times), fn {count, time} -> DateTime.compare(time, count) != :gt and DateTime.compare(time, @to) == :lt end)
      # each of them has its own, a quarter of an hour apart, until three days after the end
      close = for minutes <- 0..(76 * 4), do: at(DateTime.add(@to, minutes * 15 - 240, :minute))
      assert length(Enum.uniq(close)) == length(close)
      assert at(~U[2026-07-10 08:00:00Z]) == ~U[2026-07-10 08:00:00Z]
      assert at(~U[2026-06-01 00:00:00Z]) == @from
      assert at(~U[2026-09-15 00:00:00Z]) == ~U[2026-07-31 23:59:59Z]
    end

    test "a total of a cancelled subscription stands before the cancellation; one that waited too long is brought within what a provider takes" do
      closed = ~U[2026-07-10 00:00:00Z]
      assert at(~U[2026-07-12 00:00:00Z], %{closed_at: closed}) == ~U[2026-07-09 23:59:59Z]
      assert at(~U[2026-07-08 00:00:00Z], %{closed_at: closed}) == ~U[2026-07-08 00:00:00Z]

      year = %{period_end: ~U[2027-07-01 00:00:00Z]}
      assert at(~U[2026-07-02 00:00:00Z], year, ~U[2026-12-31 00:00:00Z]) == ~U[2026-11-27 00:00:00Z]
      assert at(nil, year, ~U[2026-12-31 00:00:00Z]) == ~U[2026-12-31 00:00:00Z]
    end
  end

  describe "done-criterion 1: batch + idempotency + not re-sent" do
    test "pending records batch into one report_usage/2 call, carrying total/timestamp/idempotency-key" do
      mirror_ref = FakeUsageMirror.new() |> seed_two_pending()

      assert {:ok, %{reported: 2}} = UsageReporter.report_pending(opts(mirror_ref))

      assert [{:report_usage, %{batch: batch}}] = FakeProvider.calls()
      assert length(batch) == 2

      item1 = Enum.find(batch, &(&1.usage_record_id == "ur_1"))
      assert {item1.total, item1.metric, item1.customer_ref} == {42, :api_calls, "cus_1"}
      assert item1.timestamp == ~U[2026-07-31 23:59:58Z]
      assert item1.idempotency_key == UsageReporter.idempotency_key("ur_1", 42, item1.timestamp)

      item2 = Enum.find(batch, &(&1.usage_record_id == "ur_2"))
      assert item2.idempotency_key == UsageReporter.idempotency_key("ur_2", 3, item2.timestamp)
      # Anti-tautology: the two keys are genuinely distinct per record.
      refute item1.idempotency_key == item2.idempotency_key
    end

    test "reported records are marked, and a re-run does NOT re-send them" do
      mirror_ref = FakeUsageMirror.new() |> seed_two_pending()

      assert {:ok, %{reported: 2}} = UsageReporter.report_pending(opts(mirror_ref))
      assert %{reported_at: %DateTime{}} = FakeUsageMirror.get(mirror_ref, "ur_1")
      assert %{reported_at: %DateTime{}} = FakeUsageMirror.get(mirror_ref, "ur_2")
      assert FakeUsageMirror.mark_count(mirror_ref) == 1

      FakeProvider.reset()
      assert {:ok, %{reported: 0}} = UsageReporter.report_pending(opts(mirror_ref))
      # No pending rows left ⇒ no second provider call, no second mark.
      assert FakeProvider.calls() == []
      assert FakeUsageMirror.mark_count(mirror_ref) == 1
    end

    test "the SAME idempotency key is reused if a still-pending batch is re-run" do
      mirror_ref = FakeUsageMirror.new() |> seed_two_pending()

      # First attempt fails provider-side (nothing marked — see done-criterion 2
      # below), so the SAME records are still pending on the next run.
      FakeProvider.configure_report_usage_result({:error, :temporary_outage})
      assert {:error, :temporary_outage} = UsageReporter.report_pending(opts(mirror_ref))
      [{:report_usage, %{batch: first_batch}}] = FakeProvider.calls()

      FakeProvider.reset()
      FakeProvider.configure_report_usage_result(nil)
      assert {:ok, %{reported: 2}} = UsageReporter.report_pending(opts(mirror_ref))
      [{:report_usage, %{batch: retry_batch}}] = FakeProvider.calls()

      first_keys = first_batch |> Enum.map(& &1.idempotency_key) |> Enum.sort()
      retry_keys = retry_batch |> Enum.map(& &1.idempotency_key) |> Enum.sort()
      assert first_keys == retry_keys
    end
  end

  describe "done-criterion 2: provider failure ⇒ no data loss" do
    test "records stay pending on provider failure, and a later retry succeeds and marks them" do
      mirror_ref = FakeUsageMirror.new() |> seed_two_pending()

      FakeProvider.configure_report_usage_result({:error, :temporary_outage})
      assert {:error, :temporary_outage} = UsageReporter.report_pending(opts(mirror_ref))

      # No data loss: both records are STILL pending, nothing marked.
      assert %{reported_at: nil} = FakeUsageMirror.get(mirror_ref, "ur_1")
      assert %{reported_at: nil} = FakeUsageMirror.get(mirror_ref, "ur_2")
      assert FakeUsageMirror.mark_count(mirror_ref) == 0

      FakeProvider.reset()
      FakeProvider.configure_report_usage_result(nil)
      assert {:ok, %{reported: 2}} = UsageReporter.report_pending(opts(mirror_ref))
      assert %{reported_at: %DateTime{}} = FakeUsageMirror.get(mirror_ref, "ur_1")
      assert %{reported_at: %DateTime{}} = FakeUsageMirror.get(mirror_ref, "ur_2")
    end
  end

  defmodule PickyProvider do
    @moduledoc "Refuses the batch that holds the customer `cus_gone`, and takes any other."
    def configured?(_config), do: true

    def report_usage(batch, %{answer: answer}) do
      if pid = Process.whereis(:picky_calls), do: Agent.update(pid, &(&1 ++ [Enum.map(batch, fn i -> i.usage_record_id end)]))
      if Enum.any?(batch, &(&1.customer_ref == "cus_gone")), do: {:error, answer}, else: {:ok, %{reported: length(batch)}}
    end
  end

  describe "one total the provider refuses" do
    setup do
      start_supervised!(%{id: :picky, start: {Agent, :start_link, [fn -> [] end, [name: :picky_calls]]}})
      mirror_ref = FakeUsageMirror.new() |> seed_two_pending()
      FakeUsageMirror.seed(mirror_ref, %{FakeUsageMirror.get(mirror_ref, "ur_1") | customer_ref: "cus_gone"})
      %{mirror_ref: mirror_ref, run: &UsageReporter.report_pending(opts(mirror_ref, provider: PickyProvider, provider_config: %{answer: &1}))}
    end

    test "does not hold up the others: each goes alone, what was taken is marked, and the refusal is the answer", ctx do
      assert {:error, {:http_error, 404}} = ctx.run.({:http_error, 404})
      assert Agent.get(:picky_calls, & &1) == [["ur_1", "ur_2"], ["ur_1"], ["ur_2"]]
      assert %{reported_at: nil} = FakeUsageMirror.get(ctx.mirror_ref, "ur_1")
      assert %{reported_at: %DateTime{}, reported_quantity: 3} = FakeUsageMirror.get(ctx.mirror_ref, "ur_2")
    end

    test "CONTROL: an answer that is about the provider or the key is not asked again, one by one", ctx do
      for answer <- [:timeout, {:http_error, 500}, {:http_error, 401}, {:http_error, 403}, {:http_error, 409}, {:http_error, 429}], do: assert({:error, ^answer} = ctx.run.(answer))
      assert ctx.mirror_ref |> FakeUsageMirror.mark_count() == 0
      assert Agent.get(:picky_calls, &length/1) == 6
    end
  end

  describe "done-criterion 3: unconfigured provider is fail-honest" do
    test "unconfigured provider refuses, mirror is never read, nothing is marked sent" do
      mirror_ref = FakeUsageMirror.new() |> seed_two_pending()

      assert {:error, :not_configured} =
               UsageReporter.report_pending(opts(mirror_ref, provider_config: %{}))

      # Never even reached the provider (guarded() only records CONFIGURED calls).
      assert FakeProvider.calls() == []

      # Records accumulate, untouched — still pending.
      assert %{reported_at: nil} = FakeUsageMirror.get(mirror_ref, "ur_1")
      assert %{reported_at: nil} = FakeUsageMirror.get(mirror_ref, "ur_2")
      assert FakeUsageMirror.mark_count(mirror_ref) == 0
    end
  end

  describe "empty backlog" do
    test "zero pending records is a true no-op, never an error" do
      mirror_ref = FakeUsageMirror.new()

      assert {:ok, %{reported: 0}} = UsageReporter.report_pending(opts(mirror_ref))
      assert FakeProvider.calls() == []
    end
  end
end
