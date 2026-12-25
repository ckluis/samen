defmodule Demo.Crm do
  @moduledoc """
  The Demo contact-manager domain (T1.9 dogfood).

  Uses every samen_core T1 feature:
    - base macro + abbrev transformer (self-qualifying storage)
    - catalog (tam_table / fld_field)
    - PII DSL: composite FullName/Emails + scalar pii_ field
    - vault round-trip (%Masked{} default + :reveal action + grant)
    - non_pii! reviewed plaintext column
    - crypto-shred
    - all 5 verifiers pass in CI gate
  """
  # T3.11 — AshJsonApi.Domain makes this domain routable (it generates the
  # `json_api_match_route/2` dispatcher the AshJsonApi controller calls). Safe here:
  # the CRM resources are top-level `defmodule`s (not nested in this module body), so
  # the domain's `json_api/1` macro import does not collide with the resource-level
  # `json_api/1` on Demo.Crm.Contact. Only Contact carries a resource `json_api` block.
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.Crm.Org)
    resource(Demo.Crm.Membership)
    resource(Demo.Crm.Contact)
  end
end

defmodule Demo.Crm.NonPiiSetup do
  @moduledoc """
  ADR-015 (default-deny classifier) one-time triage clearances for the Crm domain.

  Under default-deny, EVERY freeform (`:string`) column is excluded from the CDC
  projection and flagged by `pii_classify` unless vault-routed or cleared via a
  two-reviewer `non_pii!` registry entry. These are the Crm columns the A1 triage
  consciously CLEARED — all four are bounded label strings that should arguably
  have been enums (exactly the design's "genuinely-safe" example):

  | Table          | Column     | Rationale                                        |
  |----------------|------------|--------------------------------------------------|
  | org_org        | org_slug   | Machine-shaped URL routing slug — account label  |
  | org_org        | org_plan   | Bounded plan-tier label ("free"/…) — enum-shaped |
  | mbr_membership | mbr_role   | Bounded role label ("member"/…) — enum-shaped    |
  | mbr_membership | mbr_status | Bounded status label ("active"/…) — enum-shaped  |

  Deliberately NOT cleared (left excluded from the mirror, the conservative
  default): `org_org.org_name` (tenant-authored business name — may embed a
  natural person's name for sole proprietors) and `cnt_contact.cnt_display_name`
  (a person-derived display label — the H-2 example class). Both remain
  plaintext in the app plane by prior design; they simply never mirror to the
  analytics tier and re-flag if ever re-introduced as new columns.
  """

  @non_pii_columns [
    {"org_org", "org_slug", "org_org_id",
     "Machine-shaped URL routing slug for the tenant account — bounded charset, " <>
       "derived label, not subject data. ADR-015 A1 triage."},
    {"org_org", "org_plan", "org_org_id",
     "Bounded plan-tier label (\"free\"/\"pro\") — a should-be-enum status string, " <>
       "not subject data. ADR-015 A1 triage."},
    {"mbr_membership", "mbr_role", "mbr_org_id",
     "Bounded role label (\"member\"/\"admin\") — a should-be-enum status string, " <>
       "not subject data. ADR-015 A1 triage."},
    {"mbr_membership", "mbr_status", "mbr_org_id",
     "Bounded membership status label (\"active\"/…) — a should-be-enum status " <>
       "string, not subject data. ADR-015 A1 triage."}
  ]

  @doc "Register the Crm triage non-PII clearances. Idempotent."
  def register_all do
    Enum.each(@non_pii_columns, fn {table, column, subject_column, reason} ->
      case Samen.NonPii.register(%{
             table_name: table,
             column_name: column,
             cleared_by: "ADR-015-A1-triage-author",
             reviewed_by: "ADR-015-A1-gate-reviewer",
             reason: reason,
             subject_column: subject_column,
             redaction: "[REDACTED]"
           }) do
        {:ok, _} -> :ok
        # Already registered (idempotent run)
        {:error, _} -> :ok
      end
    end)

    :ok
  end
end

# ---------------------------------------------------------------------------
# Org: the tenant anchor. A plain Samen resource (no PII).
# ---------------------------------------------------------------------------
defmodule Demo.Crm.Org do
  @moduledoc "An organization (tenant anchor). Plain Samen resource — no PII."
  use Samen.Resource,
    otp_app: :demo,
    domain: Demo.Crm,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "org"

  postgres do
    table("org_org")
    repo(Demo.Repo)
  end

  resource do
    description("An organization that owns data in the demo host: the tenant that other records are scoped to.")
  end

  attributes do
    attribute(:name, :string,
      public?: true,
      allow_nil?: false,
      description: "Name of the organization; required."
    )

    attribute(:slug, :string,
      public?: true,
      description: "Short URL-style label for the organization; no format or uniqueness rule is enforced."
    )

    attribute(:plan, :string,
      public?: true,
      default: "free",
      description: "Plan tier of the organization as free text; defaults to free and no fixed list is enforced."
    )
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
      forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
      authorize_if(Samen.Policy.OrgScope)
    end
  end
end

# ---------------------------------------------------------------------------
# Membership: joins an org and a contact. No PII.
# ---------------------------------------------------------------------------
defmodule Demo.Crm.Membership do
  @moduledoc "Membership: a contact belongs to an org. No PII."
  use Samen.Resource,
    otp_app: :demo,
    domain: Demo.Crm,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "mbr"

  postgres do
    table("mbr_membership")
    repo(Demo.Repo)
  end

  resource do
    description("Links a contact to the organization it belongs to, with the role and status of that link.")
  end

  attributes do
    attribute(:role, :string,
      public?: true,
      default: "member",
      description: "Role the contact holds in the organization as free text; defaults to member, no fixed list enforced."
    )

    attribute(:status, :string,
      public?: true,
      default: "active",
      description: "State of the membership as free text; defaults to active and no fixed list is enforced."
    )
  end

  relationships do
    belongs_to :contact, Demo.Crm.Contact do
      description("The contact this membership belongs to.")
      public?(true)
      attribute_type(:uuid)
      allow_nil?(false)
    end
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])
  end

  changes do
    change({Samen.Policy.SameOrgFk, relationships: [:contact]})
  end

  policies do
    policy action_type(:read) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
      authorize_if(Samen.Policy.OrgScope)
    end
  end
end

# ---------------------------------------------------------------------------
# Contact: the PII-bearing resource.
#
# Features exercised (T1.9):
#   - composite PII: FullName (pii_name vault) + Emails (pii_email vault)
#   - scalar pii_ field: dob → pii_cnt_dob (pii_dob vault)
#   - non_pii! reviewed column: :notes (plaintext-at-rest, raw DDL column)
#   - :reveal action declared first-class
#   - shred flow: Samen.Erasure.shred/2 erases the contact
# ---------------------------------------------------------------------------
defmodule Demo.Crm.Contact do
  @moduledoc """
  A contact with composite PII (FullName + Emails) and a scalar pii_ field (dob).

  The `cnt_notes` column is plaintext-at-rest by design (registered as a `non_pii!`
  override in the seed). The `:reveal_contact` action is the declared reveal entry
  point — the T1.9 LiveView page calls it under a grant to show plaintext.
  """
  use Samen.Resource,
    otp_app: :demo,
    domain: Demo.Crm,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    abbrev: "cnt"

  postgres do
    table("cnt_contact")
    repo(Demo.Repo)
  end

  # T3.11 — the public API surface over a PII-bearing CRM resource.
  #
  # ALLOWLIST (opt-in, default not-exposed). `show_fields` is the load-bearing
  # control: a field NOT named here is ABSENT from every payload, even via
  # `?fields=` (AshJsonApi filters the final field set through `show_field?`, which
  # requires `field in show_fields`). So `active` is exposed, but a newly added
  # storage column is absent by omission until it is explicitly allowlisted — the
  # `newly added storage column does not appear` red path proves this.
  #
  # The names are CATALOG names (`:full_name`, `:emails`, `:display_name`) — never
  # storage names (`com_name`, `pii_cnt_dob`). What marks `full_name`/`emails`/`dob`
  # as PII is their vault routing (the `pii do` below), not any `pii_` prefix. Those
  # PII fields serialize `••••` (masked) or absent-on-operator-plane (see the API
  # masking layer). Deliberately NOT allowlisted: `notes` (the non_pii! plaintext
  # column) — a plaintext-at-rest field is never auto-published.
  json_api do
    type("contact")
    show_fields([:id, :display_name, :active, :full_name, :emails, :dob])

    # F3.7 — make the FILTER surface match the SERIALIZATION surface. AshJsonApi
    # derives a `?filter[…]` parameter from the resource's public attributes by
    # default (`derive_filter?` default true) — and Ash's filter parser accepts ANY
    # public attribute, INCLUDING one kept OFF `show_fields` (e.g. `org_id`, an
    # internal-routing column). That let `?filter[org_id]=…` act as a real predicate:
    # a hit/miss side channel over a field the allowlist omits from the body (Gate-3
    # §F3.7). With `derive_filter?` off no `filter` param is a predicate, so a non-allowlisted
    # field cannot influence the result set, and the endpoint's `Samen.Api.UnsupportedFilter`
    # answers it 400 `invalid_filter`. Cross-org is already defended by OrgScope's FilterCheck; this closes
    # the residual same-org side channel over a de-allowlisted field.
    #
    # Lists sort and filter by fields stored in clear. `full_name`, `emails` and `dob` appear in
    # responses (per plane) but are vault-routed, so they are never sort or filter keys
    # (`sortable?: false`, `filterable?: false` on each attribute): a `?sort=` that names one
    # answers 400 `invalid_sort`. A field kept off `show_fields` (e.g. `org_id`) is refused as a
    # sort key by AshJsonApi's own check (`show_field?/2`), also a 400 `invalid_sort`.
    derive_filter?(false)

    routes do
      base("/contacts")
      # Bind the public routes to the BOUNDED `:api_read` (keyset pagination, default_limit
      # 50 / max_page_size 200) — the API is bounded by default (AC-G1-6 / RP-G1-6).
      get(:api_read)
      index(:api_read)
    end
  end

  resource do
    description(
      "A person known to the demo organization; name, emails and date of birth are vault-routed (clear on the owning organization's tenant plane, masked or omitted on other planes without a reveal grant)."
    )
  end

  attributes do
    # Plain non-PII string (not flagged by pii_classify — not a known PII name).
    attribute(:display_name, :string,
      public?: true,
      allow_nil?: false,
      description: "Label used to show the contact in lists; required free text kept apart from the vault-routed full name."
    )

    # A non-PII boolean — not a pii_ column, not a PII name. Proves pii_classify
    # does not flag everything.
    attribute(:active, :boolean,
      public?: true,
      default: true,
      description: "Whether the contact is currently active; defaults to true."
    )

    # NOTE: `org_id` is injected by Samen.Transformers.CoreAttributes (public?: true,
    # allow_nil?: false → the NOT NULL `cnt_org_id` column). It is the tenant boundary
    # the org-scope policy filters on for the API's tenant-key cross-org denial proof.
    # It is deliberately NOT in the API allowlist (`show_fields`) — the org boundary
    # is internal routing, absent from the public payload by omission.
  end

  pii do
    # Vault declarations
    vault(:pii_name)
    vault(:pii_email)
    vault(:pii_dob)

    # Composite PII: FullName + Emails — the standard T1.9 composite pair.
    pii_attribute(:full_name, Samen.Type.FullName,
      vault: :pii_name,
      description: "The contact's full name; vault-routed, read in clear on the owning organization's tenant plane, masked or omitted on other planes unless a reveal grant covers it."
    )
    pii_attribute(:emails, Samen.Type.Emails,
      vault: :pii_email,
      description: "The contact's email addresses; vault-routed, read in clear on the owning organization's tenant plane, masked or omitted on other planes unless a reveal grant covers it."
    )

    # Scalar pii_ field: date of birth. Storage column: pii_cnt_dob.
    pii_attribute(:dob, :date,
      vault: :pii_dob,
      description: "The contact's date of birth; vault-routed, read in clear on the owning organization's tenant plane, masked or omitted on other planes unless a reveal grant covers it."
    )

    # Declare :reveal_contact as the reveal action. C3 pii_reads will not flag
    # vault-field reads inside this action.
    reveal(:reveal_contact)
  end

  relationships do
    has_many :memberships, Demo.Crm.Membership do
      description("The organization memberships this contact holds.")
      public?(true)
    end
  end

  # T3.11 — the API PII-resolution rule on all reads. Inert for plane-less internal
  # reads (leaves `%Masked{}` → `••••`); on the API it makes tenant-plane keys read
  # own-org PII in clear, and operator-plane keys see `%Ash.ForbiddenField{}` (absent)
  # without a grant. The same read path serves UI + API.
  preparations do
    prepare(Samen.Api.PiiResolution)
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])

    # BOUNDED-by-default API read (WS-A design §1.1, ADR-016 §3, AC-G1-6 / RP-G1-6): a
    # SEPARATE read action the JSON:API `index`/`get` routes bind to, with keyset
    # pagination — default_limit 50 / max_page_size 200 / paginate_by_default? true. An
    # AshJsonApi index read with NO `page` params returns a BOUNDED page (never the full
    # set); a `page[limit]` above max_page_size is CLAMPED, never honored. Kept DISTINCT
    # from the plain `:read` so internal/UI callers (`Ash.read!`, and Samen.Web.Reads
    # which supplies its OWN `limit`) keep returning a plain list — the API bound does not
    # leak into the internal read semantics.
    read :api_read do
      pagination(
        keyset?: true,
        default_limit: 50,
        max_page_size: 200,
        required?: false,
        paginate_by_default?: true
      )
    end

    # The declared reveal action. Called under a grant to expose plaintext.
    # In production this would load and return the plaintext fields; for the
    # dogfood we prove the boundary is declaration-driven, not name-matched.
    action :reveal_contact, :map do
      argument(:subject_id, :string, allow_nil?: false)

      run({Samen.Reveal.GrantProbe, label: :emails})
    end
  end

  # T3.11 — the org-scope policy the tenant-plane API key runs under, on READS: a
  # tenant key scoped to org A reads only org A's contacts (the FilterCheck makes org
  # B's rows not exist → the `tenant key cross-org request denied` red path). This is
  # the load-bearing API boundary.
  #
  # Writes are left unauthorized (`always()`) so the T1.9 PII-vault dogfood — which
  # seeds contacts directly via `Ash.create` with no scoped actor — keeps working;
  # Contact is the T1.9 dogfood surface, and write-side org-scope is proven on the
  # policy-gated Identity scope (T3.1), not re-litigated here. The reveal action
  # carries its own grant gate (default-deny) inside its run/2.
  policies do
    # READS are org-scoped — the load-bearing API tenant boundary. A public API request
    # ALWAYS carries a scoped api_key actor; an actor-less API read (no/invalid key)
    # hits the FilterCheck's nil-org branch and sees ZERO rows (fail closed — the
    # boundary never opens by omission). The T1.9 PII-vault dogfood seeds/reads with
    # `authorize?: false`, so it is unaffected by this policy.
    policy action_type(:read) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
      authorize_if(Samen.Policy.OrgScope)
    end

    # Writes are left unauthorized (`always()`): the T1.9 dogfood seeds contacts via
    # `Ash.create` with no scoped actor, and write-side org-scope is proven on the
    # policy-gated Identity scope (T3.1). The reveal action carries its own grant gate.
    policy action_type([:create, :update, :destroy]) do
      description("open: no surface of the demo serves a contact write; the vault dogfood creates contacts without an actor")
      authorize_if(always())
    end

    policy action(:reveal_contact) do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
      authorize_if(actor_present())
    end
  end
end
