defmodule Driftwood.Freight do
  @moduledoc """
  Driftwood's Freight domain — the VERTICAL-authored resources with no kernel
  analogue (design §1.2, §1.5, §3.2, §1.4):

    * `Driftwood.Freight.Driver`        — composes `Samen.Fragments.CorePerson`
      (name/emails/phones vault) + the scalar vault field `pii_drv_cdl_number`
      + non-PII CDL/medical dates + the ELD provider (Tier-0 enum).
    * `Driftwood.Freight.Settlement`    — the carrier-settlement inputs stored as
      typed integer-cents columns. `Driftwood.Context` reshapes it into the netting
      calcs (gross / factoring_fee / net_payable / carryover).
    * `Driftwood.Freight.DispatchEvent` — the FMCSA-gated dispatch action (assigning
      a Driver to a Load). The `Driftwood.Policy.FmcsaDispatchGate` `before_action`
      change refuses an expired-CDL / expired-medical / out-of-service driver.

  These are all Tier-3 code composition: the substrate correctly refuses to let an
  `alias_resource` rename or a `reshape` mint storage, a relationship, or a
  validation, so the new nouns and the compliance gate are authored domain code.
  """
  # F1 (Gate-5 carry) — the versioned public API surface over freight. `AshJsonApi.Domain`
  # makes this domain routable (it generates the `json_api_match_route/2` dispatcher the
  # AshJsonApi controller calls). Safe here exactly as in `Demo.Crm`: the Freight resources
  # are top-level `defmodule`s (not nested in this module body), so the domain's `json_api/1`
  # macro import does not collide with the resource-level `json_api/1` on Driver /
  # DispatchEvent. Only Driver + DispatchEvent carry a resource `json_api` block.
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Driftwood.Freight.Driver)
    resource(Driftwood.Freight.Settlement)
    resource(Driftwood.Freight.DispatchEvent)
    # F1 — the two-key-class credential the public API auth resolver reads (dak_api_key).
    resource(Driftwood.Freight.ApiKey)
  end
end

# ---------------------------------------------------------------------------
# Driver — composes CorePerson (single-table) + CDL/medical PII + Tier-0 ELD.
# design DECISION D (§1.5). pii_drv_cdl_number is the scalar vault field.
# ---------------------------------------------------------------------------
defmodule Driftwood.Freight.Driver do
  @moduledoc """
  A freight DRIVER. `use Samen.Resource, base: Samen.Fragments.CorePerson` folds the
  nine core-person columns (full_name/emails/phones vault-routed, job_title, custom,
  id/org_id/timestamps) into ONE physical table `drv_driver`, and adds the
  driver-specific fields:

    * `pii_drv_cdl_number` — the CDL number, the scalar `pii_` vault field
      (`pii_attribute :cdl_number, :string, vault: :pii_cdl`). Masked `••••` by
      default; plaintext only via `:reveal_driver` under a distinct-party grant.
    * `cdl_state`, `cdl_expiry`, `medical_card_expiry` — non-PII plain columns (a US
      state code + expiry dates are not subject-identifying alone). `cdl_state` and
      `cdl_expiry` trip `pii_classify`'s `cdl` name heuristic and are cleared via a
      reviewed `non_pii!` (design OR-2; `Driftwood.Freight.NonPiiSetup`).
    * `eld_provider` — a Tier-0 config enum (samsara/motive/geotab/other).
    * `status` — available/on_load/out_of_service/terminated (the FMCSA gate refuses
      out_of_service / terminated).
    * `carrier` — a `belongs_to` FK → the composed Company table (`fcm_company`),
      guarded by `Samen.Policy.SameOrgFk`.
  """
  use Samen.Resource,
    otp_app: :driftwood,
    domain: Driftwood.Freight,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    abbrev: "drv",
    base: Samen.Fragments.CorePerson

  resource do
    description(
      "Somebody who drives loads for a carrier, with their licence and medical card. Reads and writes are limited to the actor's own organization."
    )
  end

  postgres do
    table("drv_driver")
    repo(Driftwood.Repo)
  end

  # F1 (Gate-5 carry) — the public API surface over the PII-bearing Driver.
  #
  # ALLOWLIST (opt-in, default not-exposed). `show_fields` is the load-bearing control:
  # a field NOT named here is ABSENT from every payload (JSON:API + webhook), even via
  # `?fields=`. The names are CATALOG names (`:cdl_number`, `:full_name`, `:cdl_state`) —
  # NEVER storage names (`pii_drv_cdl_number`, `drv_full_name`). What marks
  # `cdl_number`/`full_name` as PII is their vault routing (the `pii do` below), not any
  # `pii_`/`drv_` prefix. Those vault fields serialize `••••` (masked) on the operator
  # plane WITHOUT a grant they are ABSENT; on the tenant plane they read in CLEAR.
  # Deliberately NOT allowlisted: `org_id` (internal routing — absent by omission) and
  # `custom` (the Tier-1 bag — never auto-published).
  json_api do
    type("driver")
    show_fields([
      :id,
      :cdl_state,
      :cdl_expiry,
      :medical_card_expiry,
      :status,
      :eld_provider,
      :full_name,
      :cdl_number
    ])

    # F3.7 — make the FILTER surface match the SERIALIZATION surface: a `?filter[org_id]`
    # side channel over a de-allowlisted field is closed by turning derive_filter? off
    # (cross-org is already defended by OrgScope; this closes the same-org residual).
    #
    # Lists sort and filter by fields stored in clear: `cdl_number` and `full_name` appear
    # in responses (per plane) but are vault-routed, so they are never sort or filter keys
    # (`sortable?: false`, `filterable?: false` on each attribute); a `?sort=` that names
    # one answers 400 `invalid_sort`.
    derive_filter?(false)

    routes do
      base("/drivers")
      # Bounded-by-default API read (WS-A design §1.1, ADR-016 §3): keyset pagination,
      # default_limit 50 / max_page_size 200 — no-page index reads are bounded; an
      # over-max page[limit] is clamped.
      get(:api_read)
      index(:api_read)
    end
  end

  attributes do
    attribute(:cdl_state, :string, public?: true,
      description: "State that issued the commercial driver's licence, as text."
    )
    # cdl_expiry is stored as ISO-8601 TEXT (not :date): it is a reviewed non_pii!
    # column (its name trips pii_classify's `cdl` heuristic), and the substrate's
    # non_pii redaction arm writes a TEXT sentinel over the plaintext on a
    # driver-erasure request — which only works against a text-typed column. Storing
    # the CDL validity date as ISO text makes crypto-shred erase it end-to-end
    # (design §5). The FMCSA gate parses it via Date.from_iso8601/1 (design §4).
    attribute(:cdl_expiry, :string, public?: true,
      description: "Last day the commercial driver's licence is valid, as a date in the form 2026-12-31. A dispatch is refused after that day, or when it is empty or not a date."
    )
    attribute(:medical_card_expiry, :date, public?: true,
      description: "Last day the driver's medical card is valid. A dispatch is refused after that day or when it is empty."
    )

    attribute(:eld_provider, :atom,
      public?: true,
      constraints: [one_of: [:samsara, :motive, :geotab, :other]],
      description: "Maker of the electronic logging device in the truck: samsara, motive, geotab or other."
    )

    attribute(:status, :atom,
      public?: true,
      default: :available,
      constraints: [one_of: [:available, :on_load, :out_of_service, :terminated]],
      description: "Whether the driver can take a load, available by default. A dispatch is refused for out_of_service and terminated; on_load is set by people and stops nothing."
    )
  end

  pii do
    vault(:pii_cdl)
    # Scalar pii_ field → column pii_drv_cdl_number (abbrev-prefixed scalar rule).
    pii_attribute(:cdl_number, :string, vault: :pii_cdl,
      description: "Number of the commercial driver's licence; vault-routed, read in clear on the owning organization's tenant plane, masked on other planes unless a reveal grant covers it. A dispatch checks that one is on file, without reading it."
    )
    reveal(:reveal_driver)
  end

  relationships do
    belongs_to :carrier, Samen.Scopes.Crm.Company do
      description("The company the driver drives for, empty for none; a write is refused unless it is in the same organization.")
      public?(true)
      attribute_type(:uuid)
      allow_nil?(true)
    end
  end

  # F3.5 same-org FK: a driver may only reference a same-org carrier.
  changes do
    change({Samen.Policy.SameOrgFk, relationships: [:carrier]})
  end

  # F1 (Gate-5 carry) — the two-key-classes PII-resolution rule on all reads (the SAME
  # `Samen.Api.PiiResolution` the tenant console F2 uses). Inert for plane-less internal
  # reads (leaves `%Masked{}` → ••••); on the API a `:tenant` key reads its own org's
  # CDL/name in CLEAR, and an `:operator` key sees `%Ash.ForbiddenField{}` (ABSENT)
  # without a live reveal grant. One read path serves the UI, the API, and the webhook.
  preparations do
    prepare(Samen.Api.PiiResolution)
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])

    # Bounded-by-default API read the JSON:API routes bind to (WS-A design §1.1,
    # ADR-016 §3). PII resolves per plane via the resource-level PiiResolution prep.
    read :api_read do
      pagination(
        keyset?: true,
        default_limit: 50,
        max_page_size: 200,
        required?: false,
        paginate_by_default?: true
      )
    end

    action :reveal_driver, :map do
      argument(:subject_id, :string, allow_nil?: false)

      run({Samen.Reveal.GrantProbe, label: :cdl_number})
    end
  end

  policies do
    policy action_type(:read) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action(:reveal_driver) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
      authorize_if(actor_present())
    end
  end
end

# ---------------------------------------------------------------------------
# Settlement — the carrier-settlement STORED inputs (typed integer cents).
# The netting math is a Driftwood.Context reshape over this (design DECISION S).
# ---------------------------------------------------------------------------
defmodule Driftwood.Freight.Settlement do
  @moduledoc """
  The carrier settlement: `net_payable = linehaul − advances − factoring_fee −
  claim deductions`, clamped at 0 with the shortfall booked as `carryover`
  (design §3, DECISION S + DECISION N).

  This resource STORES the settlement inputs as typed integer-cents columns (correct
  money — never float). The DERIVED netting fields (gross / factoring_fee /
  net_raw / net_payable / carryover) are added by `Driftwood.Context`'s
  `reshape Settlement` as `calculate … expr(...)` computed at query time — the
  substrate's anti-corruption layer (the doc's exact "reshape money" idiom). The
  kernel Billing Invoice stays UNCORRUPTED, used as-is for the shipper AR side.
  """
  use Samen.Resource,
    otp_app: :driftwood,
    domain: Driftwood.Freight,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "stl"

  resource do
    description(
      "What a carrier is paid for a load, as the amounts it is worked out from; the fee, the net amount and a shortfall are calculated when it is read. Reads and writes are limited to the actor's own organization."
    )
  end

  meaning do
    field(:linehaul_cents, units: "cents")
    field(:advances_cents, units: "cents")
    field(:fuel_surcharge_cents, units: "cents")
    field(:accessorial_cents, units: "cents")
    field(:claim_deduction_cents, units: "cents")
    field(:factoring_rate_bps, units: "basis points")
  end

  postgres do
    table("stl_settlement")
    repo(Driftwood.Repo)
  end

  attributes do
    # Stored inputs (integer cents; factoring_rate_bps is basis points 0..10000).
    attribute(:linehaul_cents, :integer, public?: true, default: 0,
      description: "Agreed price for moving the load, before anything is added or taken off."
    )
    attribute(:advances_cents, :integer, public?: true, default: 0,
      description: "Money the carrier already had for the load; it is taken off what is paid."
    )
    attribute(:fuel_surcharge_cents, :integer, public?: true, default: 0,
      description: "Extra paid for fuel; it counts toward the gross amount."
    )
    attribute(:accessorial_cents, :integer, public?: true, default: 0,
      description: "Extra paid for other services, such as waiting or unloading; it counts toward the gross amount."
    )
    attribute(:claim_deduction_cents, :integer, public?: true, default: 0,
      description: "Taken off what is paid because of a claim for loss or damage."
    )
    attribute(:factoring_rate_bps, :integer, public?: true, default: 0,
      description: "Share of the gross amount kept as the factoring fee, where 100 is one percent; the fee is rounded down to a cent."
    )
    attribute(:currency, :string, public?: true, default: "USD",
      description: "Currency code of the amounts, USD by default. It is a label: nothing is converted."
    )

    attribute(:status, :atom,
      public?: true,
      default: :draft,
      constraints: [one_of: [:draft, :approved, :paid]],
      description: "How far the settlement is: draft, the default, approved or paid. It is a note for people: no money moves with it."
    )
  end

  relationships do
    belongs_to :load, Samen.Scopes.Crm.Opportunity do
      description("The load that is paid for, empty for none; a write is refused unless it is in the same organization.")
      public?(true)
      attribute_type(:uuid)
      allow_nil?(true)
    end

    belongs_to :carrier, Samen.Scopes.Crm.Company do
      description("The company that is paid, empty for none; a write is refused unless it is in the same organization.")
      public?(true)
      attribute_type(:uuid)
      allow_nil?(true)
    end
  end

  changes do
    change({Samen.Policy.SameOrgFk, relationships: [:load, :carrier]})
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])
  end

  policies do
    policy action_type(:read) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
      authorize_if(Samen.Policy.OrgScope)
    end
  end
end

# ---------------------------------------------------------------------------
# DispatchEvent — the FMCSA-gated dispatch action (Driver → Load). design DECISION A.
# ---------------------------------------------------------------------------
defmodule Driftwood.Freight.DispatchEvent do
  @moduledoc """
  Assigning a Driver to a Load — the FMCSA-gated action (design §1.4 DECISION A,
  §4 DECISION F). `Activity → CheckCall` (the routine event stream) is an
  `alias_resource` in `Driftwood.Context`; DISPATCH is authored domain code here
  because an alias/reshape cannot add the driver/load FKs or the compliance
  validation.

  The `:dispatch` create action runs `Driftwood.Policy.FmcsaDispatchGate` as a
  `before_action` change: it refuses when the driver's medical card or CDL is
  expired/missing, the CDL vault token is absent/shredded, or the driver is
  out_of_service/terminated. The ordinary OrgScope policy gates WHO may dispatch;
  the change is the load-bearing legality gate.
  """
  use Samen.Resource,
    otp_app: :driftwood,
    domain: Driftwood.Freight,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    abbrev: "dsp"

  resource do
    description(
      "A driver sent out with a load. The dispatch action is refused for a driver whose licence or medical card is missing or expired, or who is out of service. Reads and writes are limited to the actor's own organization."
    )
  end

  postgres do
    table("dsp_dispatch_event")
    repo(Driftwood.Repo)
  end

  # F1 (Gate-5 carry) — a load-status event IS the subject of the `load.status` webhook
  # (a dispatch's status: dispatched/in_transit/delivered/cancelled). This resource is
  # non-PII, so its allowlisted payload proves the opt-in / storage-name / custom-bag
  # controls on a freight event WITHOUT any decrypt: `status`, `dispatched_at`, and the
  # FK ids are catalog names; `org_id` and the `custom` bag are ABSENT by omission.
  json_api do
    derive_filter?(false)
    type("dispatch_event")
    show_fields([:id, :status, :dispatched_at, :driver_id, :load_id])
  end

  attributes do
    attribute(:status, :atom,
      public?: true,
      default: :dispatched,
      constraints: [one_of: [:dispatched, :in_transit, :delivered, :cancelled]],
      description: "How far the trip is: dispatched, the default, in_transit, delivered or cancelled. People set it."
    )

    attribute(:dispatched_at, :utc_datetime, public?: true,
      description: "When the driver was sent out, as the write says; it may be empty."
    )
  end

  relationships do
    belongs_to :driver, Driftwood.Freight.Driver do
      description("The driver who is sent; a write is refused unless they are in the same organization.")
      public?(true)
      attribute_type(:uuid)
      allow_nil?(false)
    end

    belongs_to :load, Samen.Scopes.Crm.Opportunity do
      description("The load the driver takes; a write is refused unless it is in the same organization.")
      public?(true)
      attribute_type(:uuid)
      allow_nil?(false)
    end
  end

  # Same-org FK guard on both FKs (a dispatch may only join a same-org driver+load).
  changes do
    change({Samen.Policy.SameOrgFk, relationships: [:driver, :load]})
  end

  actions do
    defaults([:read, :destroy, update: :*])

    # The FMCSA-gated dispatch action. The gate change refuses an illegal dispatch.
    # org_id is set from the acting scope (the actor's org) so the same-org-FK guard
    # and OrgScope have a tenant boundary to check against.
    create :dispatch do
      accept([:driver_id, :load_id, :status, :dispatched_at])
      change(set_attribute(:org_id, actor(:org_id)))
      change({Driftwood.Policy.FmcsaDispatchGate, []})
    end

    # A plain create WITHOUT the gate — used only to prove the gate is the thing
    # that refuses (a control), never used in the real dispatch workflow. No actor may run it.
    create :create_ungated do
      accept([:driver_id, :load_id, :status, :dispatched_at])
      change(set_attribute(:org_id, actor(:org_id)))
    end
  end

  policies do
    # The create without the compliance check is a control for the tests, which run it with `authorize?: false`.
    policy action(:create_ungated) do
      forbid_if(always())
    end

    policy action_type(:read) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
      authorize_if(Samen.Policy.OrgScope)
    end
  end
end

# ---------------------------------------------------------------------------
# ApiKey — F1 (Gate-5 carry). The two-key-class credential the public `/api/v1` auth
# resolver reads. Bound to ONE plane (:tenant | :operator) and its org. Mirrors the
# Identity-scope ApiKey shape (samen_core blueprint) but is self-contained on the
# freight vertical (no Identity mount — driftwood keeps its resource surface small).
# ---------------------------------------------------------------------------
defmodule Driftwood.Freight.ApiKey do
  @moduledoc """
  A scoped API credential (doc §external-surface "two key classes"). Bound to one plane
  (`:tenant`/`:operator`) and its minting org. Its effective authority is `∩` the
  minter's role — a key can never out-reach its actor (`Samen.Scope.ApiKey.authorized?/4`).

  The `token_digest` column stores a SHA-256 digest of the key, never the key itself
  (the raw key is shown once at mint and never persisted in clear). It is a one-way
  digest — NOT PII, NOT vault-routed (a credential, not subject data), and `public?:
  false` so it is never catalogued/rendered.

  The `minter_user_id` is the id the built actor carries (so an audit of an API-driven
  action attributes to a real minter, not a synthetic user). Org-scoped like every
  tenant-plane resource.
  """
  use Samen.Resource,
    otp_app: :driftwood,
    domain: Driftwood.Freight,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "dak"

  resource do
    description(
      "A key for the app's API, held by a program instead of a person. Only a fingerprint is stored. Creating and revoking one needs the admin role, and it cannot be changed; reads are limited to the actor's own organization."
    )
  end

  postgres do
    table("dak_api_key")
    repo(Driftwood.Repo)
  end

  # This resource has NO expiry column (F3.4 does not hold for Freight keys; see CHANGELOG). Declared here, on the
  # resource, so `Samen.Scope.ApiKey.active_query/3` builds the lookup without an expiry filter instead of raising.
  @doc false
  def samen_key_expiryless?, do: true

  attributes do
    # SHA-256 digest of the key material. One-way; the raw key is never stored.
    attribute(:token_digest, :string, public?: false, allow_nil?: false,
      description: "SHA-256 fingerprint a presented key is compared with; the key itself is stored nowhere."
    )

    attribute(:plane, :atom,
      public?: true,
      allow_nil?: false,
      default: :tenant,
      constraints: [one_of: [:tenant, :operator]],
      description: "Which side the key reads as: tenant, the default, for the organization, or operator, where protected values are left out without a grant."
    )

    # Declared scopes as a bounded map: %{family => [:read,:write]}. Effective authority
    # is the intersection with the minter's role at USE time.
    attribute(:scopes, :map, public?: true, default: %{},
      description: "What the key may do: for each kind of record, or all, a list of read and write. At least one is required, and the role of the person who made the key limits it further."
    )

    # The role of the minter — the actor ceiling this key inherits.
    attribute(:minter_role, :atom,
      public?: true,
      constraints: [one_of: Samen.Scope.Role.all()],
      description: "Role the key acts with at most, no higher than that of the person who makes it; required. If that person's role is lowered later, the key follows."
    )

    # The minter user id the built actor carries (attribution). Non-PII opaque id.
    attribute(:minter_user_id, :string, public?: true,
      description: "Id of the user who made the key and whom its writes are attributed to. The key works while they are an active member."
    )

    attribute(:revoked_at, :utc_datetime, public?: true,
      description: "When the key was revoked, empty for a live one. A revoked key stays refused; the key has no date it ends by itself."
    )
  end

  actions do
    defaults([:read, :destroy])

    # `minter_role` is bounded by `Samen.Policy.MinterRoleCeiling` (policy below); a key is
    # born live (`revoked_at` is not an input) and `token_digest` is `public?: false`.
    create :create do
      primary?(true)
      accept([:org_id, :plane, :scopes, :minter_role, :minter_user_id])
      validate(present(:minter_role))
      # A key is created only with scopes inside the grammar and at least one of them (`Samen.Scope.ApiKey.Grammar`).
      validate(Samen.Scope.ApiKey.ValidScopes)

      # A key minted through an authorized actor is attributed to THAT actor: the supplied
      # `minter_user_id` is overridden, because at use time it becomes the key's `actor.id`
      # (an admin must not mint a key that acts as the owner's user). Only a system/seed path
      # (`authorize?: false`, no actor) may attribute a key to someone else.
      #
      # And that actor must be a USER who can actually be that minter at use time: a UUID with an ACTIVE membership in
      # the key's own org (`Samen.Scope.ApiKey.membership_for_user/3`, the very lookup the key plug runs). Otherwise
      # a key is minted that can never authenticate (an opaque or fixture id such as "user-7"), which looks live in
      # the settings list and fails every request. A lookup that FAILS refuses too: an unverifiable minter is not a
      # valid one.
      change(fn changeset, ctx ->
        case ctx.actor do
          %{id: id} when not is_nil(id) ->
            changeset = Ash.Changeset.force_change_attribute(changeset, :minter_user_id, to_string(id))

            # The lookup is a DATABASE read, so it runs in a `before_action` hook, never while the changeset is
            # built (a build that queries rides on whatever sandbox owner is shared, and `Samen.OrgIdPinnedGuard`
            # walks every create's build with no database).
            #
            # The org is read from the changeset INSIDE the hook: the one the row is about to be written
            # under, not the one the changeset carried when this change ran (a `force_change_attribute(:org_id, …)`
            # between the build and the create must not leave the minter checked against the old org).
            Ash.Changeset.before_action(changeset, fn changeset ->
              org_id = Ash.Changeset.get_attribute(changeset, :org_id)

              case Samen.Scope.ApiKey.membership_for_user(Samen.Scopes.Identity.Membership, org_id, id) do
                {:ok, _membership} ->
                  changeset

                _ ->
                  Ash.Changeset.add_error(changeset,
                    field: :minter_user_id,
                    message: "the minting actor must be a user with an active membership in this org"
                  )
              end
            end)

          nil ->
            changeset

          _ ->
            Ash.Changeset.add_error(changeset, field: :minter_user_id, message: "the minting actor has no id")
        end
      end)
    end

    # No generic update: role/plane/scopes/digest are immutable after mint and revocation
    # is one-way (sets `revoked_at` once, takes no input).
    update :revoke do
      primary?(true)
      accept([])
      require_atomic?(false)

      # `revoked_at` becomes `coalesce(revoked_at, now)` IN THE UPDATE: it never depends on what the
      # record in hand happens to carry (a row read with `select` omitting `revoked_at` is
      # `%Ash.NotLoaded{}`; an `is_nil` test on it failed OPEN, answering `{:ok, _}` with the key
      # still live), and a second revoke keeps the original instant even under concurrency.
      change(Samen.Scope.ApiKey.RevokeOnce)
    end
  end

  policies do
    policy action_type(:read) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
      authorize_if(Samen.Policy.OrgScope)
    end

    # Only admins+ may mint or revoke keys; org-scoped.
    policy action_type([:create, :update, :destroy]) do
      forbid_unless(Samen.Policy.OrgScope)
      forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
      authorize_if(always())
    end

    # No escalation: a minted key may not act above the actor that mints it.
    policy action(:create) do
      forbid_unless(Samen.Policy.MinterRoleCeiling)
      authorize_if(always())
    end
  end
end
