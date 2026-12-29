defmodule Samen.Billing.Dunning do
  @moduledoc """
  The vendor-generic B7 dunning logic (T24; ADR-038 §3.5 "B7 dunning (T24):
  driven exclusively from `:invoice_payment_failed` normalized events — never
  from polling, never simulated. Retry schedule is mirrored provider truth;
  the grace-period entitlement policy is core logic on the mirror").

  `samen_core` owns this logic (INV-4) — the vendor adapter package only
  translates + transports (`fetch_object(:invoice, …)`); it never decides
  org-scoping, the grace boundary, or what the mirror row looks like.

  `Samen.Billing.WebhookDispatch` (the shared T19 seam's billing consumer)
  wires THIS module onto the clean hook `Samen.Billing.Reconciler` already
  leaves for `:invoice_payment_failed` (`{:ok, :deferred_dunning}`) — the
  subscription-lifecycle reconciler is untouched by this task. Recovery
  (`recover/2`) is wired onto the SIBLING kinds `:invoice_paid`, `:invoice_voided` and
  `:invoice_uncollectible` (also routed to `Samen.Billing.Invoice`, T22).

  ## Until when the features stay

  A failed payment leaves the features for a number of days from the FIRST failure of the invoice:

      config :samen_core, :billing_grace_days, 14

  14 is the default and 0 is at once. The day is written on the case (`grace_until`), and another failure of the same invoice does not move it. It is never
  before the end of what is paid already. It comes sooner when the provider says that the subscription is unpaid, cancelled or never began
  (`:unpaid`, `:cancelled`, `:inactive`): then the features end with what is paid. `hold/4` applies the same to the events of the subscription.

  ## `reconcile/2` — open / advance (done-criterion 1)

  1. No `object_id` ref (the invoice's own provider id — the webhook object IS
     the invoice, exactly like `Samen.Billing.Invoice`) ⇒ `{:ok, :ignored}`.
  2. Idempotency + out-of-order gate (`gate/2` — the SAME two-clause shape
     `Samen.Billing.Reconciler.gate/2` uses, ADR-038 §3.4(2)/(3), applied here
     to the dunning case instead of the subscription mirror):
       * an EXACT replay of the event that already produced the current case's
         state (`last_event_id` match) is `{:ok, :duplicate}` — skips a wasted
         authoritative re-fetch;
       * a DIFFERENT event whose `occurred_at` is strictly OLDER than the
         case's stored `watermark` (the last-applied event's `occurred_at`) is
         `{:ok, :stale}` — DISCARDED before any fetch/write/entitlement-clip.
         This is what stops a stale, distinct-event-id `:invoice_payment_failed`
         arriving AFTER a later `:invoice_paid` recovery from re-opening the
         case or re-clipping a paid customer's entitlement to grace. A TIE
         (`occurred_at == watermark`) is NOT stale — it PROCEEDS, exactly
         matching the Reconciler's own tie semantics (`DateTime.compare/2 ==
         :lt` is the only short-circuit; `:eq`/`:gt` both proceed).
  3. Authoritative re-fetch (ADR-038 §3.4(1) — never trust the webhook payload
     for state): `provider.fetch_object(:invoice, invoice_id, provider_config)`.
     The retry-schedule fields (`attempt_count`, `next_payment_attempt`) are
     MIRRORED VERBATIM from this snapshot — never recomputed here. An invoice that
     was paid or voided since opens no case, and closes the one it has.
  4. `dunning_mirror.write_case/2` upserts the case row, keyed on
     `provider_invoice_id` — creates on first delivery, UPDATES THE SAME ROW
     on every subsequent delivery (a further retry attempt re-mirrors the
     CURRENT attempt_count/next_payment_attempt onto the same row — "the
     retry schedule advances" IS this idempotent re-mirror, not a growing
     list).
  5. Grace-period entitlement (done-criterion 2): `mirror.apply_entitlement/3`
     is called with `{:grace_until, day}` for the invoice's subscription (see "Until when
     the features stay"). If the day passes before a recovery, the already-existing
     `expires_at`-vs-now check (`Samen.Billing.Entitlements.entitled_direct?/4`) flips
     to not-entitled — no separate "drop" code path is needed.
  6. Best-effort notification (done-criterion 3): a `:payment_failed`
     lifecycle email is enqueued via `Samen.Delivery.Lifecycle.deliver/2`,
     which routes through `Samen.Delivery.Chokepoint` (suppression honored)
     exactly like every other C2 send family. This RIDES ALONGSIDE the
     dunning-case write and NEVER fails/aborts it (mirrors
     `Samen.Delivery.Lifecycle`'s own "best-effort, never raises" contract).

  ## `recover/2` — close (done-criterion 1 + 2 "recovered" control)

  An invoice without a case is `{:ok, :ignored}` — a true no-op, never a spurious write. The SAME `gate/2` as `reconcile/2` runs (an exact-event-id
  replay is `{:ok, :duplicate}`, an event older than the watermark `{:ok, :stale}`), so neither direction clobbers a newer state. Otherwise:

    * paid: the case is `:recovered`, a best-effort `:payment_recovered` lifecycle email is enqueued, and the features have no end again
      (`mirror.apply_entitlement/3` with `:active`), but only when no other invoice of the subscription is owed. While one is, they end when that one says.
    * voided: the case is `:void`, and the features come back in the same way.
    * uncollectible: the case is `:uncollectible` and the features do NOT come back; they end on the day of the case. A later invoice of the subscription that is
      paid gives them back, and takes the day off the case.

  Whether another invoice is owed is asked at the provider, for each case the mirror names (`c:Samen.Billing.DunningMirror.holding/2`).

  ## E5 escalation client (ADR-039 §7.4 — T41 adoption seam)

  `reconcile/2` and `recover/2` keep every line above VERBATIM. They ADDITIONALLY
  ride `Samen.Automation.Escalate.open/2` (`kind: "dunning"`, `dedupe_key:
  provider_invoice_id`, `deadline_at:` the day the features end) on open/
  advance, and `Escalate.resolve/3` (`{org_id, "dunning", provider_invoice_id}`,
  `:resolved`) when the case closes. Best-effort, same posture as the existing lifecycle
  email: never re-decides, never aborts the case/entitlement write above, and is
  skipped (not attempted) when no `org_id` is available (a bare invoice webhook
  carries none of its own — see below) — mirrors this module's own
  "notification is side-effect-only, never gates the outcome" discipline.

  ## Org resolution for notifications (an honest, host-injectable seam)

  A bare invoice webhook carries no `org_id` of its own (ingress happens before
  org attribution — the same posture `Samen.Billing.AshInvoiceMirror` documents).
  `opts[:org_id]` is caller-supplied (in production, `Samen.Billing.WebhookDispatch`
  resolves it via an OPTIONAL `:billing_dunning_org_resolver` config function,
  same host-injectable shape as `Samen.Delivery.Chokepoint`'s suppression
  module). Absent an org_id, `Samen.Delivery.Lifecycle.deliver/2` degrades to
  its own honest `{:ok, :skipped}` — the dunning-case/entitlement writes above
  are UNAFFECTED either way (notification is side-effect-only, never gates the
  case/entitlement outcome).
  """

  alias Samen.Billing.ProviderEvent
  alias Samen.Delivery.Lifecycle

  @closes %{invoice_paid: :recovered, invoice_voided: :void, invoice_uncollectible: :uncollectible}
  @closing Map.keys(@closes)

  @type opts :: [
          provider: module(),
          provider_config: map(),
          dunning_mirror: module(),
          dunning_mirror_ref: term(),
          mirror: module(),
          mirror_ref: term(),
          org_id: String.t() | nil,
          grace_days: non_neg_integer(),
          notify: boolean()
        ]

  @type outcome ::
          {:ok, :applied, map()}
          | {:ok, :duplicate}
          | {:ok, :recovered, map()}
          | {:ok, :ignored}
          | {:error, term()}

  @doc """
  Open or advance a dunning case from a normalized `:invoice_payment_failed`
  `Samen.Billing.ProviderEvent`. See the moduledoc for the full per-step
  contract. Any other kind is `{:ok, :ignored}` (defensive —
  `Samen.Billing.WebhookDispatch` only ever routes `:invoice_payment_failed`
  here, via the reconciler's `{:ok, :deferred_dunning}` hook).
  """
  @spec reconcile(ProviderEvent.t(), opts()) :: outcome()
  def reconcile(%ProviderEvent{kind: :invoice_payment_failed, provider_refs: refs} = event, opts) do
    refs = refs || %{}

    case Map.get(refs, :object_id) do
      nil -> {:ok, :ignored}
      invoice_id -> open_or_advance(invoice_id, refs, event, opts)
    end
  end

  def reconcile(%ProviderEvent{}, _opts), do: {:ok, :ignored}

  @doc """
  Close the case of an invoice that was paid, voided or given up as uncollectible (`:invoice_paid`, `:invoice_voided`, `:invoice_uncollectible`). See
  the moduledoc. Any other kind, and an invoice that needs nothing, is `{:ok, :ignored}`: most paid invoices never failed.
  """
  @spec recover(ProviderEvent.t(), opts()) :: outcome()
  def recover(%ProviderEvent{kind: kind, provider_refs: refs} = event, opts) when kind in @closing do
    refs = refs || %{}

    case Map.get(refs, :object_id) do
      nil -> {:ok, :ignored}
      invoice_id -> close_case(invoice_id, refs, event, opts)
    end
  end

  def recover(%ProviderEvent{}, _opts), do: {:ok, :ignored}

  @doc """
  What an event of the subscription itself may do to its features while an invoice of it is owed: `action` as it is when none is, and never later than
  the end the owed invoices give otherwise. `snapshot` is the subscription as the provider told it. `Samen.Billing.Reconciler` asks this.
  """
  @spec hold(Samen.Billing.Mirror.entitlement_action(), String.t(), map(), keyword()) :: {:ok, Samen.Billing.Mirror.entitlement_action()} | {:error, term()}
  def hold(action, subscription_id, snapshot, opts) do
    with {:ok, owed} <- owed(subscription_id, nil, opts) do
      {:ok, held(action, ends(owed, snapshot), stopped?(snapshot))}
    end
  end

  defp held(action, nil, _stopped), do: action
  defp held(:active, at, _stopped), do: {:grace_until, at}
  defp held(:none, at, stopped), do: if(stopped, do: {:grace_until, at}, else: :none)
  defp held({:grace_until, nil}, at, _stopped), do: {:grace_until, at}
  defp held({:grace_until, %DateTime{} = ends}, at, _stopped), do: {:grace_until, Enum.min([ends, at], DateTime)}

  @doc "How many days a failed payment leaves the features (`config :samen_core, :billing_grace_days`, 14 without it; 0 is at once)."
  @spec grace_days() :: non_neg_integer()
  def grace_days, do: :samen_core |> Application.get_env(:billing_grace_days, 14) |> days!()

  defp days!(days) when is_integer(days) and days >= 0, do: days
  defp days!(other), do: raise(ArgumentError, "config :samen_core, :billing_grace_days is a number of days, 0 or more; it is #{inspect(other)}")

  # ---------------------------------------------------------------------------
  # open / advance

  defp open_or_advance(invoice_id, refs, event, opts) do
    dunning_mirror = Keyword.fetch!(opts, :dunning_mirror)
    dunning_mirror_ref = Keyword.fetch!(opts, :dunning_mirror_ref)
    provider = Keyword.fetch!(opts, :provider)
    provider_config = Keyword.get(opts, :provider_config, %{})

    with {:ok, state} <- dunning_mirror.read_state(dunning_mirror_ref, invoice_id),
         :proceed <- gate(state, event),
         {:ok, %{} = snapshot} <- provider.fetch_object(:invoice, invoice_id, provider_config),
         :owed <- settled(snapshot),
         subscription_id = Map.get(refs, :subscription_id) || Map.get(snapshot, :provider_subscription_id),
         {:ok, subscription} <- subscription(subscription_id, opts),
         {:ok, others} <- owed(subscription_id, invoice_id, opts) do
      paid_until = paid_until(snapshot, subscription)
      grace_until = grace_until(state, event, paid_until, opts)

      case_attrs = %{
        provider_invoice_id: invoice_id,
        provider_subscription_id: subscription_id,
        status: if(Map.get(snapshot, :status) == :uncollectible, do: :uncollectible, else: :open),
        attempt_count: Map.get(snapshot, :attempt_count),
        next_payment_attempt: Map.get(snapshot, :next_payment_attempt),
        grace_until: grace_until,
        occurred_at: event.occurred_at,
        last_event_id: event.event_id
      }

      ends = ends([%{grace_until: grace_until, invoice: snapshot} | others], subscription)

      # the features first: when they cannot be written the event is tried again, and a case written before would call that a repeat
      with :ok <- apply_action(opts, subscription_id, {:grace_until, ends}), {:ok, applied} <- dunning_mirror.write_case(dunning_mirror_ref, case_attrs) do
        notify(opts, :payment_failed, refs, subscription_id)
        escalate_open(opts, invoice_id, refs, grace_until)
        {:ok, :applied, applied}
      end
    else
      {:short, outcome} -> outcome
      {:settled, status} -> close_settled(status, invoice_id, refs, event, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  # The invoice was paid or voided since: that event can arrive before the failure, when there is no case to compare with.
  defp settled(%{status: :paid}), do: {:settled, :recovered}
  defp settled(%{status: :void}), do: {:settled, :void}
  defp settled(_snapshot), do: :owed

  defp close_settled(status, invoice_id, refs, event, opts) do
    case Keyword.fetch!(opts, :dunning_mirror).read_state(Keyword.fetch!(opts, :dunning_mirror_ref), invoice_id) do
      {:ok, %{exists: true} = state} -> do_close(status, invoice_id, refs, event, state, opts)
      {:ok, _no_case} -> {:ok, :ignored}
      {:error, reason} -> {:error, reason}
    end
  end

  # From the first failure; another failure of the same invoice does not move it. Never before the end of what is paid already.
  defp grace_until(%{status: status, grace_until: %DateTime{} = first}, _event, _paid_until, _opts) when status in [:open, :uncollectible], do: first

  defp grace_until(_state, event, paid_until, opts) do
    days = opts |> Keyword.get_lazy(:grace_days, &grace_days/0) |> days!()
    at = event.occurred_at |> DateTime.add(days * 86_400, :second) |> DateTime.truncate(:second)
    if paid_until, do: Enum.max([at, paid_until], DateTime), else: at
  end

  # What was paid before this invoice. One that renews the subscription bills the period that begins where `period_end` is. One that does not, such as the
  # difference of a change of plan, leaves the period that runs paid.
  defp paid_until(%{renews: false}, %{current_period_end: %DateTime{} = ends}), do: ends
  defp paid_until(invoice, _subscription), do: Map.get(invoice, :period_end)

  # ---------------------------------------------------------------------------
  # the owed invoices of a subscription

  # The provider tried long enough and stopped: what is not paid is not kept any longer.
  defp stopped?(%{status: status}), do: status in [:cancelled, :unpaid, :inactive]
  defp stopped?(_unknown), do: false

  defp ends([], _subscription), do: nil

  defp ends(owed, subscription) do
    stopped = stopped?(subscription)
    owed |> Enum.map(&if(stopped, do: paid_until(&1.invoice, subscription) || DateTime.utc_now(:second), else: &1.grace_until)) |> Enum.min(DateTime)
  end

  # The other cases of the subscription that still hold its features, each asked at the provider: one that was paid or voided since holds nothing.
  defp owed(subscription_id, except, opts) do
    with {:ok, cases} <- holding(subscription_id, opts) do
      Enum.reduce_while(cases, {:ok, []}, fn case, {:ok, owed} ->
        if case.provider_invoice_id == except do
          {:cont, {:ok, owed}}
        else
          case fetch(:invoice, case.provider_invoice_id, opts) do
            {:ok, %{status: status}} when status in [:paid, :void] -> {:cont, {:ok, owed}}
            {:ok, invoice} -> {:cont, {:ok, [Map.put(case, :invoice, invoice || %{period_end: case.grace_until}) | owed]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end
      end)
    end
  end

  defp holding(nil, _opts), do: {:ok, []}

  defp holding(subscription_id, opts) do
    mirror = Keyword.get(opts, :dunning_mirror)

    if mirror && Code.ensure_loaded?(mirror) && function_exported?(mirror, :holding, 2),
      do: mirror.holding(Keyword.fetch!(opts, :dunning_mirror_ref), subscription_id),
      else: {:ok, []}
  end

  defp subscription(nil, _opts), do: {:ok, nil}
  defp subscription(id, opts), do: fetch(:subscription, id, opts)

  defp fetch(kind, id, opts) do
    case Keyword.fetch!(opts, :provider).fetch_object(kind, id, Keyword.get(opts, :provider_config, %{})) do
      {:ok, %{} = object} -> {:ok, object}
      {:error, reason} when reason in [:not_found, :not_implemented] -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  # The idempotency + out-of-order gate (mirrors `Samen.Billing.Reconciler.gate/2`
  # EXACTLY — same two clauses, same tie semantics, ADR-038 §3.4(2)/(3)):
  #
  #   1. an EXACT replay of the event that already produced the current case's
  #      state (`last_event_id` match) is a no-op (`{:ok, :duplicate}`) —
  #      checked FIRST, before any watermark comparison;
  #   2. a DIFFERENT event whose `occurred_at` is strictly OLDER than the
  #      case's stored watermark is DISCARDED (`{:ok, :stale}`) — never
  #      re-opens a recovered case, never re-clips entitlement. A TIE
  #      (`occurred_at == watermark`) is NOT stale — it proceeds, exactly like
  #      the Reconciler (`:lt` is the only short-circuit; `:eq`/`:gt` proceed).
  #
  # Used by BOTH `open_or_advance/4` and `close_case/4` — the watermark guard
  # is symmetric (a stale recovery can no more clobber a newer dunning-open
  # than a stale failure can clobber a newer recovery).
  defp gate(%{last_event_id: last_id}, %ProviderEvent{event_id: event_id})
       when not is_nil(last_id) and last_id == event_id do
    {:short, {:ok, :duplicate}}
  end

  defp gate(%{exists: true, watermark: %DateTime{} = watermark}, %ProviderEvent{occurred_at: occurred_at}) do
    case DateTime.compare(occurred_at, watermark) do
      :lt -> {:short, {:ok, :stale}}
      _ -> :proceed
    end
  end

  defp gate(_state, _event), do: :proceed

  # ---------------------------------------------------------------------------
  # close / recover

  defp close_case(invoice_id, refs, event, opts) do
    case Keyword.fetch!(opts, :dunning_mirror).read_state(Keyword.fetch!(opts, :dunning_mirror_ref), invoice_id) do
      {:ok, %{exists: false}} ->
        no_case(invoice_id, refs, event, opts)

      {:ok, state} ->
        case gate(state, event) do
          {:short, outcome} -> outcome
          :proceed -> do_close(@closes[event.kind], invoice_id, refs, event, state, opts)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # This invoice never failed: nothing to do, unless an earlier one was given up. A later one that is paid ends that.
  defp no_case(invoice_id, %{subscription_id: subscription_id}, %{kind: :invoice_paid} = event, opts) do
    with {:ok, [_ | _] = cases} <- holding(subscription_id, opts),
         true <- Enum.all?(cases, &(&1.status == :uncollectible and before?(&1.watermark, event.occurred_at))),
         {:ok, invoice} <- fetch(:invoice, invoice_id, opts),
         # one over nothing is paid by itself
         true <- Map.get(invoice || %{}, :amount_paid_cents) != 0,
         :ok <- apply_action(opts, subscription_id, :active),
         :ok <- release(cases, opts) do
      {:ok, :recovered, %{provider_invoice_id: invoice_id}}
    else
      {:error, reason} -> {:error, reason}
      _nothing_held -> {:ok, :ignored}
    end
  end

  defp no_case(_invoice_id, _refs, _event, _opts), do: {:ok, :ignored}

  defp before?(%DateTime{} = last, %DateTime{} = at), do: DateTime.compare(last, at) == :lt
  defp before?(_last, _at), do: true

  # A case that was given up holds the features as long as it names a day.
  defp release(cases, opts) do
    Enum.reduce_while(cases, :ok, fn case, :ok ->
      case Keyword.fetch!(opts, :dunning_mirror).write_case(Keyword.fetch!(opts, :dunning_mirror_ref), %{provider_invoice_id: case.provider_invoice_id, grace_until: nil}) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Closed already, by a DIFFERENT, non-stale event (e.g. a provider redelivering `invoice.paid` under a new event id): a safe no-op, never a redundant
  # re-notify/re-restore. One that was given up can still be paid.
  defp do_close(_status, _invoice_id, _refs, _event, %{status: closed}, _opts) when closed in [:recovered, :void], do: {:ok, :duplicate}
  defp do_close(:uncollectible, _invoice_id, _refs, _event, %{status: :uncollectible}, _opts), do: {:ok, :duplicate}

  defp do_close(status, invoice_id, refs, event, state, opts) do
    subscription_id = Map.get(refs, :subscription_id) || Map.get(state, :provider_subscription_id)

    case_attrs = %{
      provider_invoice_id: invoice_id,
      provider_subscription_id: subscription_id,
      status: status,
      occurred_at: event.occurred_at,
      last_event_id: event.event_id
    }

    with :ok <- give_back(status, invoice_id, subscription_id, opts),
         {:ok, applied} <- Keyword.fetch!(opts, :dunning_mirror).write_case(Keyword.fetch!(opts, :dunning_mirror_ref), case_attrs) do
      if status == :recovered, do: notify(opts, :payment_recovered, refs, subscription_id)
      escalate_resolve(opts, invoice_id)
      {:ok, if(status == :recovered, do: :recovered, else: :applied), applied}
    end
  end

  # An invoice that is given up was not paid: the features end when they would have.
  defp give_back(:uncollectible, _invoice_id, _subscription_id, _opts), do: :ok

  defp give_back(status, invoice_id, subscription_id, opts) do
    with {:ok, others} <- owed(subscription_id, invoice_id, opts) do
      {given_up, open} = Enum.split_with(others, &(&1.status == :uncollectible))

      if open == [] and (given_up == [] or status == :recovered) do
        with :ok <- apply_action(opts, subscription_id, :active), do: release(given_up, opts)
      else
        with {:ok, subscription} <- subscription(subscription_id, opts), do: apply_action(opts, subscription_id, {:grace_until, ends(others, subscription)})
      end
    end
  end

  # ---------------------------------------------------------------------------
  # entitlement (via the narrow Mirror.apply_entitlement/3 seam — never
  # write_snapshot/3, which would clobber the subscription reconciler's own
  # watermark/last_event_id bookkeeping)

  # The end is never nil here (`grace_until/4`, `ends/2`): T151, a `{:grace_until, nil}` would mean features without an end.
  defp apply_action(_opts, nil, _action), do: :ok

  defp apply_action(opts, subscription_id, action) do
    Keyword.fetch!(opts, :mirror).apply_entitlement(Keyword.fetch!(opts, :mirror_ref), subscription_id, action) |> applied()
  end

  # A subscription the book does not hold has no features to change: an invoice can be for something else.
  defp applied({:error, :unknown_subscription}), do: :ok
  defp applied({:error, reason}), do: {:error, reason}
  defp applied(_written), do: :ok

  # ---------------------------------------------------------------------------
  # notification — best-effort, rides alongside the case/entitlement write,
  # NEVER affects the returned outcome (mirrors Samen.Delivery.Lifecycle's own
  # "never raises, caller-safe" contract; the inner rescue is defense in depth
  # since Lifecycle.deliver/2 already never raises).

  defp notify(opts, event, refs, subscription_id) do
    if Keyword.get(opts, :notify, true) do
      org_id = Keyword.get(opts, :org_id)
      subscriber_id = Map.get(refs, :customer_id) || subscription_id

      Lifecycle.deliver(event, org_id: org_id, subscriber_id: subscriber_id)
    end

    :ok
  rescue
    e ->
      Samen.Observability.Failure.report_write(:dunning_notify, Keyword.get(opts, :org_id), e)
      :ok
  end

  # ---------------------------------------------------------------------------
  # E5 escalation client (ADR-039 §7.4) — best-effort, rides alongside the
  # case/entitlement write above, NEVER affects the returned outcome (the SAME
  # posture as `notify/4`). Skipped (not attempted) with no `org_id` — a bare
  # invoice webhook carries none of its own (see moduledoc "Org resolution").

  defp escalate_open(opts, invoice_id, _refs, grace_until) do
    case Keyword.get(opts, :org_id) do
      nil ->
        :ok

      org_id ->
        Samen.Automation.Escalate.open(%{
          org_id: org_id,
          kind: "dunning",
          dedupe_key: invoice_id,
          subject_ref: "samen:billing.invoice:#{invoice_id}",
          deadline_at: grace_until,
          chain: nil
        })

        :ok
    end
  rescue
    e ->
      Samen.Observability.Failure.report_write(:dunning_escalate_open, Keyword.get(opts, :org_id), e)
      :ok
  end

  defp escalate_resolve(opts, invoice_id) do
    case Keyword.get(opts, :org_id) do
      nil ->
        :ok

      org_id ->
        Samen.Automation.Escalate.resolve({org_id, "dunning", invoice_id}, :resolved)
        :ok
    end
  rescue
    e ->
      Samen.Observability.Failure.report_write(:dunning_escalate_resolve, Keyword.get(opts, :org_id), e)
      :ok
  end
end
