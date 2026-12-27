defmodule Samen.AI.ModelCall do
  @moduledoc """
  `Samen.AI.ModelCall` — one row per model call `Samen.AI.Chokepoint` dispatched (plan O1;
  ADR-043 §3.2b amendment): the stored half of the model-call trace (`Samen.AI.Trace`).

  ## What a row holds

  The org (or `nil` for a system call), the call kind, the agent definition name, the dispatched
  provider module's name, a pattern-checked model id, the token counts, the latency, and the
  closed-set outcome, error kind and `simulated` flag. Its id IS the call id the telemetry event
  and the OpenTelemetry span carry.

  NO content column exists: no prompt, completion, summary, actor id or user id. A token count
  reveals a prompt's length, which ADR-043 §3.2b allows. Rows are not tied to a person
  (ADR-046): an erased org's rows go with the retention window (`Samen.AI.Trace.retention_days/0`,
  default 30 days).

  ## Writes and reads

  Kernel-only writes (any actor is refused by policy): `Samen.AI.Trace` creates a row through `:record` after the call returns,
  best-effort and only when `config :samen_core, :samen_ai_model_call_repo` names the host's
  repo; the daily retention sweep destroys. Reads are org-scoped (`Samen.Policy.OrgScope`) and
  need an admin (`Samen.Policy.RoleAtLeast`). The resource is `internal: true` (`Samen.Info.internal?/1`), so no
  MCP tool is generated for it.

  ## Billing

  The per-turn token log (`Samen.AI.Agent.Turn`, ADR-047 §6) stays the billing source. A trace row
  is a separate record of the same call and is not deduplicated against it; it is not usage
  metering (ADR-051).
  """
  use Samen.Resource,
    framework: true,
    otp_app: :samen_core,
    domain: Samen.AI.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "sam",
    internal: true,
    keyset_sort: :inserted_at

  resource do
    description(
      "One row per model call the AI chokepoint dispatched: the org, the call kind, the agent, " <>
        "the provider and model, token counts, latency and the closed-set outcome. No prompt or completion text."
    )
  end

  require Samen.Repo

  postgres do
    table("ai_model_call")
    repo(Samen.Repo.compiled!(:samen_ai_model_call_repo))
  end

  attributes do
    # The call id (`Samen.AI.Trace`'s UUIDv7), the same value the event and the span carry.
    attribute(:id, :uuid,
      primary_key?: true,
      allow_nil?: false,
      writable?: true,
      public?: true,
      default: &Ash.UUID.generate/0,
      description: "The call id the trace event and span also carry (a time-ordered UUID minted per call)."
    )

    # Nil for a system call (no scope), unlike every tenant-owned table.
    attribute(:org_id, :uuid,
      public?: true,
      allow_nil?: true,
      description: "The organization the call was made for; empty for a call made with no scope."
    )

    attribute(:kind, :atom,
      public?: true,
      allow_nil?: false,
      constraints: [one_of: [:complete, :embed]],
      description: "Whether the call was a completion or an embedding."
    )
    attribute(:agent, :string,
      public?: true,
      description: "The agent definition name when the agent loop made the call, else empty."
    )
    attribute(:provider, :string,
      public?: true,
      description: "The name of the provider module the call was dispatched to."
    )
    attribute(:model, :string,
      public?: true,
      description: "The model that answered, or was asked for, when it is a bounded identifier."
    )

    attribute(:input_tokens, :integer,
      public?: true,
      allow_nil?: false,
      default: 0,
      description: "Input tokens the provider reported for the call, zero when it reported none."
    )
    attribute(:cached_input_tokens, :integer,
      public?: true,
      allow_nil?: false,
      default: 0,
      description: "Input tokens served from the provider prompt cache, zero when none were reported."
    )
    # Empty is not 0: a row from before the column, or a provider that does not say it.
    attribute(:cache_write_input_tokens, :integer,
      public?: true,
      description: "How many of the input tokens were written to the provider prompt cache; empty when that is not known."
    )
    attribute(:output_tokens, :integer,
      public?: true,
      allow_nil?: false,
      default: 0,
      description: "Output tokens the provider reported for the call, zero when it reported none."
    )
    attribute(:latency_ms, :integer,
      public?: true,
      allow_nil?: false,
      description: "Milliseconds the provider call took, measured around the dispatch alone."
    )

    attribute(:outcome, :atom,
      public?: true,
      allow_nil?: false,
      constraints: [one_of: [:ok, :error]],
      description: "Whether the provider call returned a result or an error."
    )
    attribute(:error_kind, :string,
      public?: true,
      description: "The closed error kind of a failed call, never an error message."
    )
    attribute(:simulated, :boolean,
      public?: true,
      allow_nil?: false,
      description: "Whether the provider declared itself a keyless simulation rather than a live model."
    )
  end

  actions do
    defaults([:read, :destroy])

    create :record do
      description("Record one dispatched model call (kernel-only: `Samen.AI.Trace`).")

      accept([
        :id,
        :org_id,
        :kind,
        :agent,
        :provider,
        :model,
        :input_tokens,
        :cached_input_tokens,
        :cache_write_input_tokens,
        :output_tokens,
        :latency_ms,
        :outcome,
        :error_kind,
        :simulated
      ])
    end
  end

  policies do
    # Both must pass: the actor's org (`OrgScope` narrows the rows) AND an admin's role.
    policy action_type(:read) do
      authorize_if({Samen.Policy.RoleAtLeast, role: :admin})
    end

    policy action_type(:read) do
      authorize_if(Samen.Policy.OrgScope)
    end

    # Kernel-only writes: the trace records and the sweep destroys, both with `authorize?: false`. An
    # actor of any plane or role is refused, so the table is kernel-only by policy, not merely by having no route.
    policy action_type([:create, :destroy]) do
      forbid_if(always())
    end
  end
end
