defmodule Samen.Billing.UsageReporter do
  @moduledoc """
  B8 — metered-usage batching + reporting (T25; ADR-038 §3.1 `report_usage/2` +
  idempotency-key rule; consumer map: "T25 (B8 usage) | §3.1 report_usage +
  idempotency-key rule").

  Vendor-generic (INV-4): this module names no vendor. It reads pending
  `UsageRecord` rows through the host-injected `Samen.Billing.UsageMirror` port
  and reports them through the host-configured `Samen.Billing.Provider` — exactly
  the same "core owns policy, the adapter only translates + transports" split
  every other billing consumer (`Reconciler`, `Checkout`, `Invoice`, `Dunning`)
  follows.

  ## The correctness contract (`report_pending/1`)

    1. **Fail-honest gate FIRST** (ADR-014/ADR-038 §3.2): an unconfigured
       provider is checked BEFORE the mirror is even read — `{:error,
       :not_configured}`, immediately, no batch built, no mirror call made.
       Pending records are untouched; they simply keep accumulating until a host
       configures a provider (done-criterion 3 — "records accumulate, reporter
       returns :not_configured, nothing marked sent").
    2. Reads up to `:limit` (default #{inspect(500)}) pending records
       (`UsageMirror.read_pending/2`, oldest-first). Zero pending rows is a true
       no-op: `{:ok, %{reported: 0}}` — never an error, never a wasted provider
       call.
    3. Builds ONE batch of TOTALS. A record is pending while `quantity >
       reported_quantity`, and its batch item carries the whole `total` of the period so
       far, with the time it stands for. The provider takes the LAST total of a period
       and adds nothing up, so a total that arrives twice, a day later or after a lost
       answer, bills the same. See "The time of a total".
    4. Calls `provider.report_usage/2` ONCE for the whole batch — never split,
       never partially dispatched.
    5. `{:ok, _}` from the provider ⇒ `UsageMirror.mark_reported/3` stamps EVERY
       record in the batch, ALL AT ONCE (the port's own all-or-nothing contract),
       moving each `reported_quantity` to exactly the total that was SENT —
       not to the record's current quantity, which a rebuild may have grown in the
       meantime (the next run sends the larger total).
       Marking only ever follows a provider success for the EXACT batch that was
       marked — there is no window where a row is marked reported without the
       provider having accepted it.
    6. `{:error, reason}` from the provider ⇒ NOTHING is marked. Every record in
       the batch stays pending for the next run — no partial marking, no data
       loss (done-criterion 2). When the answer refuses what was sent (a 4xx, such as an
       item that no longer exists), each record is sent alone under the same key: those
       the provider takes are marked, and the first refusal is returned. A retry is
       always safe, also when the provider took a part of the failed call: a total that
       is there twice is the same total.

  ## The time of a total

  The last total is the one with the latest time, so `reported_at/2` gives a larger total a later one, and always within the period of the record:

    * a total stands for the moment it was counted (`:counted_at` of the record), not for the moment it is sent. A slow report cannot overtake a newer one,
      and a retry of the same total is the same event with the same key;
    * the last six hours of a period also hold what is counted in the three days after it, in the same order. A total of a period that ended is still one of
      that period, and never of the next;
    * a total of a subscription that was cancelled in the period (`:closed_at`) stands before the cancellation.

  Reporting usage is experimental: `docs/compatibility.md`.
  """

  alias Samen.Billing.UsageMirror

  @default_limit 500

  @type opts :: [
          provider: module(),
          provider_config: map(),
          usage_mirror: module(),
          usage_mirror_ref: UsageMirror.ref(),
          limit: pos_integer()
        ]

  @type outcome :: {:ok, %{reported: non_neg_integer()}} | {:error, term()}

  @doc """
  Batch-report every currently-pending usage record (bounded by `:limit`) through
  the configured provider. See the moduledoc for the full step-by-step contract.

  Required opts: `:provider` (a `Samen.Billing.Provider` impl), `:usage_mirror`
  (a `Samen.Billing.UsageMirror` impl), `:usage_mirror_ref`. Optional:
  `:provider_config` (default `%{}`), `:limit` (default #{@default_limit}).
  """
  @spec report_pending(opts()) :: outcome()
  def report_pending(opts) do
    provider = Keyword.fetch!(opts, :provider)
    provider_config = Keyword.get(opts, :provider_config, %{})

    if provider.configured?(provider_config) do
      do_report(provider, provider_config, opts)
    else
      {:error, :not_configured}
    end
  end

  @doc "The key of one total of a `UsageRecord` at one time: the same total at the same time has the same key, and nothing else has it."
  @spec idempotency_key(String.t(), pos_integer(), DateTime.t()) :: String.t()
  def idempotency_key(usage_record_id, total, %DateTime{} = at) when is_binary(usage_record_id) and is_integer(total) and total > 0,
    do: "usage:#{usage_record_id}:#{total}@#{DateTime.to_unix(at)}"

  @tail 6 * 3600
  @after_end 72 * 3600
  # a provider takes no event older than 35 days
  @oldest 34 * 86_400

  @doc "The time a total stands for: see the moduledoc. `now` is for the total that waited longer than a provider takes."
  @spec reported_at(map(), DateTime.t()) :: DateTime.t()
  def reported_at(record, now) do
    counted = unix(Map.get(record, :counted_at) || now)
    starts = unix(Map.get(record, :period_start)) || 0

    at =
      case unix(Map.get(record, :period_end)) do
        nil -> counted
        ends -> counted |> within(max(ends - @tail, starts), ends - 1, ends + @after_end) |> max(min(unix(now) - @oldest, ends - 1))
      end

    closed = unix(Map.get(record, :closed_at))
    DateTime.from_unix!(max(if(closed, do: min(at, closed - 1), else: at), starts))
  end

  # As it is until `tail`; from there on the time until `late` is put together into the time until `last`.
  defp within(at, tail, _last, _late) when at <= tail, do: at
  defp within(at, tail, last, late), do: min(tail + div((at - tail) * (last - tail), late - tail), last)

  defp unix(%DateTime{} = at), do: DateTime.to_unix(at)
  defp unix(nil), do: nil

  # ---------------------------------------------------------------------------

  defp do_report(provider, provider_config, opts) do
    usage_mirror = Keyword.fetch!(opts, :usage_mirror)
    usage_mirror_ref = Keyword.fetch!(opts, :usage_mirror_ref)
    limit = Keyword.get(opts, :limit, @default_limit)

    case usage_mirror.read_pending(usage_mirror_ref, limit) do
      {:ok, records} ->
        # Defensive: a record whose total was sent is not pending, whatever the
        # mirror returned. It is neither sent nor marked.
        case Enum.filter(records, &pending?/1) do
          [] -> {:ok, %{reported: 0}}
          pending -> report_batch(provider, provider_config, usage_mirror, usage_mirror_ref, pending)
        end


      {:error, reason} ->
        {:error, reason}
    end
  end

  defp report_batch(provider, provider_config, usage_mirror, usage_mirror_ref, records) do
    case provider.report_usage(Enum.map(records, &to_batch_item/1), provider_config) do
      {:ok, _result} ->
        # Mark each record at exactly the quantity that was SENT (its `total`).
        marks = Enum.map(records, &{&1.id, Map.get(&1, :quantity)})

        case usage_mirror.mark_reported(usage_mirror_ref, marks, DateTime.utc_now()) do
          {:ok, count} -> {:ok, %{reported: count}}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        # NOTHING of this call is marked. One total that is refused must not hold up the others for ever, so each is asked for alone; one that
        # was taken already is the same total again.
        if refused?(reason) and match?([_, _ | _], records),
          do: one_by_one(records, &report_batch(provider, provider_config, usage_mirror, usage_mirror_ref, [&1])),
          else: {:error, reason}
    end
  end

  # The first refusal is the answer; an error that is no refusal ends the round.
  defp one_by_one(records, report) do
    Enum.reduce_while(records, {:ok, %{reported: 0}}, fn record, answer ->
      case {report.(record), answer} do
        {{:ok, %{reported: one}}, {:ok, %{reported: count}}} -> {:cont, {:ok, %{reported: count + one}}}
        {{:ok, _one}, refusal} -> {:cont, refusal}
        {{:error, reason}, _} -> if(refused?(reason), do: {:cont, first(answer, reason)}, else: {:halt, {:error, reason}})
      end
    end)
  end

  defp first({:error, _} = refusal, _reason), do: refusal
  defp first(_none, reason), do: {:error, reason}

  # An answer about what was sent. One about the key (401, 403), the pace (429) or a question still open (408, 409) is the same for every total.
  defp refused?({:http_error, status}) when is_integer(status), do: status in 400..499 and status not in [401, 403, 408, 409, 429]
  defp refused?(reason), do: reason == :missing_customer_ref

  defp to_batch_item(record) do
    at = reported_at(record, DateTime.utc_now())

    %{
      usage_record_id: record.id,
      idempotency_key: idempotency_key(record.id, record.quantity, at),
      metric: Map.get(record, :metric),
      total: record.quantity,
      timestamp: at,
      subscription_id: Map.get(record, :subscription_id),
      customer_ref: Map.get(record, :customer_ref)
    }
  end

  defp pending?(record), do: is_integer(Map.get(record, :quantity)) and record.quantity > (Map.get(record, :reported_quantity) || 0)
end
