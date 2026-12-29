defmodule Samen.Billing.UsageMirror do
  @moduledoc """
  The **usage-record mirror port** `Samen.Billing.UsageReporter` reads/writes
  through (B8; T25; ADR-038 §3.1 `report_usage/2` + idempotency-key rule).

  Same "port" pattern as `Samen.Billing.Mirror` / `Samen.Billing.InvoiceMirror` /
  `Samen.Billing.CheckoutMirror` / `Samen.Billing.DunningMirror`: a HOST-injected
  module (config slot `:billing_usage_mirror`) is the ONLY thing that knows how to
  read/write the host's concrete `Usage` resource
  (`Samen.Scopes.Billing.Blueprint.define_usage/6` — already ships a `reported_at`
  column: `nil` == pending, a timestamp == reported. No new schema is needed for
  this port).

      config :samen_core, :billing_usage_mirror, {Samen.Billing.PlatformUsageMirror, platform}

  ## Why a separate port from `Samen.Billing.Mirror`

  Usage reporting is not event-driven convergence (there is no inbound webhook
  that names a usage record) — it is a periodic BATCH pull of whatever rows are
  pending, so the read/write shape is different in kind from every other billing
  port: `read_pending/2` scans for a bounded batch instead of looking up one row
  by provider id, and `mark_reported/3` is a bulk, ALL-OR-NOTHING stamp instead of
  a single upsert.

  ## Implementations

    * `Samen.Billing.FakeUsageMirror` — in-memory, ships in lib (test infra
      precedent, mirrors `FakeMirror`/`FakeInvoiceMirror`/`FakeDunningMirror`/
      `FakeCheckoutMirror`). Proves `Samen.Billing.UsageReporter`'s
      batching/idempotency/no-data-loss properties hermetically — no DB, no
      vendor credentials.
    * `Samen.Billing.PlatformUsageMirror` reads the usage of the operator's book, in the suite Billing. Without `:billing_usage_mirror`,
      `Samen.Billing.UsageReportWorker` does nothing.
  """

  @type ref :: term()

  @type pending_record :: %{
          required(:id) => String.t(),
          required(:metric) => atom(),
          required(:quantity) => integer(),
          # The total the provider already has; a larger one is sent whole.
          required(:reported_quantity) => non_neg_integer(),
          # The provider's own billing period: it takes the last total of one.
          required(:period_start) => DateTime.t() | nil,
          required(:period_end) => DateTime.t() | nil,
          # When `quantity` was counted. Without it a total stands for the moment it is sent.
          optional(:counted_at) => DateTime.t() | nil,
          # When the subscription was cancelled within the period.
          optional(:closed_at) => DateTime.t() | nil,
          required(:subscription_id) => String.t(),
          # The provider's id for the customer the usage is of. Resolved by the
          # mirror impl; this port stays vendor-generic (INV-4).
          required(:customer_ref) => String.t() | nil
        }

  @doc """
  Read up to `limit` pending usage records — those with unreported usage,
  `quantity > reported_quantity` (T163; ADR-051 P2: a tally can grow after it was
  first reported, so "has it ever been reported" is not the test),
  oldest-first (stable ordering so repeated calls under a persistent backlog make
  forward progress instead of starving older rows). Fewer than `limit` (including
  zero) is a completely normal result — NOT an error.
  """
  @callback read_pending(ref(), limit :: pos_integer()) ::
              {:ok, [pending_record()]} | {:error, term()}

  @doc """
  Mark exactly the given records as reported at `reported_at`. Each mark is
  `{id, to}`: set that record's `reported_quantity` to `to`, the quantity that was
  just SENT (not the record's current quantity, which a rebuild may have grown
  since it was read). `reported_quantity` only ever moves forward.

  MUST be all-or-nothing for the given id list: either every id is stamped or
  none are. `Samen.Billing.UsageReporter` calls this ONLY after the provider has
  confirmed the WHOLE batch was accepted — a partial marking here would silently
  create either a double-report (an id marked pending gets re-sent even though
  the provider already has it) or a drop (an id marked reported that the provider
  never actually received), so implementations must use a single atomic write
  (one `UPDATE ... WHERE id IN (...)`, one transaction), never a per-id loop that
  can fail halfway.

  Returns `{:ok, count}` — the number of rows actually stamped (lets the caller
  detect a `count != length(marks)` short-write, e.g. a row deleted between read and
  mark).
  """
  @callback mark_reported(
              ref(),
              marks :: [{id :: String.t(), to :: pos_integer()}],
              reported_at :: DateTime.t()
            ) ::
              {:ok, non_neg_integer()} | {:error, term()}
end
