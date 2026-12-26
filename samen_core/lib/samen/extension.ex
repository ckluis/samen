defmodule Samen.Extension do
  @moduledoc """
  Spark DSL extension carrying the first-class `samen do … end` section and the
  abbrev storage transformer.

  ## The `samen` section (S0.2 note F4)

  Every Samen resource carries its 3-letter abbrev in a first-class, introspectable
  DSL section rather than a module attribute:

      samen do
        abbrev "com"
      end

  `use Samen.Resource, abbrev: "com"` is sugar that injects this section for you,
  but the section is the source of truth. Storing the abbrev in the DSL (not a
  `Module.get_attribute/2` value) matters for two reasons the spike flagged:

    * **Introspection** — `Samen.Info.abbrev(Resource)` reads it back through
      Spark's normal `Extension.get_opt/4` surface, so the catalog, verifiers, and
      LLM-grounding artifacts can all query it uniformly.
    * **Fragment folding** — a `Spark.Dsl.Fragment` has no module attributes of
      the composing resource; a section, by contrast, folds cleanly, so a fragment
      could in principle carry shared `samen` config. (Today abbrev is always set
      by the composing resource, never the fragment — a fragment has no abbrev of
      its own — but the section makes that a data decision, not a macro accident.)

  ## Transformers

  Ordering-sensitive; see each transformer's moduledoc:

    * `Samen.Transformers.CoreAttributes` — injects `id`, `org_id`,
      `inserted_at`, `updated_at` on every resource (runs before AbbrevStorage so
      they get prefixed).
    * `Samen.Transformers.MaterializeCustomFields` — when a resource declares a
      `:custom` jsonb bag (Tier-1), injects `Samen.CustomFields.Change` so every
      write to the bag is validated-at-write against the org's `tnt_field`
      definitions (type + constraint + PII-shape containment). Opt-in: no bag, no
      change.
    * `Samen.Transformers.AbbrevStorage` — rewrites every attribute `:source` to
      `<abbrev>_<name>`.
    * `Samen.Transformers.NoPanColumns` — the HARD compile-time abort for the B5
      no-PAN invariant (ADR-038 §3.5; T23): a resource declaring a PAN/CVC-shaped
      attribute does not compile, in any plane, in any host. Pairs with the
      `Samen.Verifiers.NoPanColumns` verifier below (same rule; the transformer's
      `{:error, _}` is what reliably aborts the build in this Ash/Spark version —
      see `Samen.Aggregate.NoPiiTransformer` for the precedent).

  ## Verifiers

    * `Samen.Verifiers.AbbrevRegistry` — enforces the committed abbrev registry
      (permanence, 3-letter-lowercase, collision-free, never-recycled). See
      `Samen.AbbrevRegistry`.
    * `Samen.Verifiers.TntBoundary` — enforces the Tier-2 one-way boundary (T3.9):
      a system resource declaring a relationship to `Samen.CustomObjects.Record`
      (`tnt_record`) fails compile. The tenant regime references OUT to system rows
      as validated opaque IDs, never the reverse.
    * `Samen.Verifiers.NoPanColumns` — enforces the B5 no-PAN invariant (ADR-038
      §3.5; T23): NO resource, in ANY plane, in ANY host, may declare an attribute
      shaped like a raw card number (PAN) or a card security code (CVC/CVV). Wired
      here (the base extension, not just the aggregate one) because card-on-file
      is a structural, plane-independent, forever invariant — samen never stores a
      PAN, full stop.
  """
  use Spark.Dsl.Extension,
    sections: [
      %Spark.Dsl.Section{
        name: :samen,
        describe: """
        Samen resource configuration. Carries the permanent, registry-checked
        storage abbrev that prefixes every physical column of this resource.
        """,
        schema: [
          abbrev: [
            type: :string,
            required: false,
            doc:
              "The resource's permanent 3-letter lowercase storage abbrev " <>
                "(e.g. \"com\"). Usually set via `use Samen.Resource, abbrev:`."
          ],
          archivable: [
            type: :boolean,
            required: false,
            default: false,
            doc:
              "When true, attaches the E6 soft-delete substrate (ADR-040 §5): " <>
                "an `<abbrev>_archived_at` timestamp (NULL = live), a default read " <>
                "filter that EXCLUDES archived rows, a soft primary `:destroy`, and " <>
                "explicit `:archive` / `:restore` / `:archived` / `:destroy_permanently` " <>
                "actions. Usually set via `use Samen.Resource, archivable: true`."
          ],
          versioned: [
            type: :boolean,
            required: false,
            default: false,
            doc:
              "When true, attaches the E7 audit-on-write substrate (ADR-040 §6): " <>
                "ash_paper_trail generates a governed `<Resource>.Version` resource " <>
                "recording every create/update/destroy as an attributable, token-only " <>
                "diff. Usually set via `use Samen.Resource, versioned: true` " <>
                "(or `versioned: :snapshot`). See `versioned_mode`."
          ],
          versioned_mode: [
            type: {:one_of, [:changes_only, :snapshot]},
            required: false,
            default: :changes_only,
            doc:
              "The ash_paper_trail `change_tracking_mode` for a `versioned` resource " <>
                "(ADR-040 §6.3(5)): `:changes_only` (default — diff keys + new values, " <>
                "atomic-safe, smallest surface) or `:snapshot` (full prior-row " <>
                "reconstruction; CMS content, §6.5). `:full_diff` is refused " <>
                "substrate-wide (it forces `require_atomic? false`)."
          ],
          internal: [
            type: :boolean,
            required: false,
            default: false,
            doc:
              "When true, the resource is framework-internal: the kernel writes it and an admin reads it " <>
                "through its own read action's policy, so it is never offered to an external " <>
                "agent: no MCP tool is generated for it or for a relationship to it. Usually set via `use Samen.Resource, internal: true`."
          ],
          sends_events: [
            type: :boolean,
            required: false,
            default: false,
            doc:
              "Whether the app lists the resource in `event_resources`, so that its writes start and wake workflows " <>
                "(`Samen.Automation.EventSources`). Set by `use Samen.Resource`."
          ],
          framework: [
            type: :boolean,
            required: false,
            default: false,
            doc:
              "When true, the framework's own code declares the resource, so an app cannot edit its catalog texts: a " <>
                "synonym of it that names a table of the app's own is left out (`Samen.Catalog.Synonyms`). Set by the " <>
                "framework's blueprints via `use Samen.Resource, framework: true`; an app never sets it."
          ],
          open_writes: [
            type: :keyword_list,
            required: false,
            default: [],
            doc:
              "The write actions of a framework resource that an actor below the member role may run, each with the reason " <>
                "(`open_writes(update: \"a person marks their own notification read\")`). Every other create, update and destroy of " <>
                "such a resource needs at least the member role (`Samen.Transformers.SuiteWriteRights`)."
          ],
          owned_fields: [
            type: :keyword_list,
            required: false,
            default: [],
            doc:
              "The state fields of a framework resource, each with the actions that may take it as input " <>
                "(`owned_fields(status: [:publish])`); `[]` when only the framework sets it. No other action accepts the field " <>
                "(`Samen.Transformers.SuiteWriteRights`)."
          ],
          read_role: [
            type: {:one_of, [:viewer, :member]},
            required: false,
            default: :viewer,
            doc:
              "The lowest role that reads a framework resource; `:member` for what people wrote to each other or an agent did " <>
                "(`Samen.Transformers.SuiteReadRights`)."
          ],
          open_reads: [
            type: :keyword_list,
            required: false,
            default: [],
            doc:
              "The reads and generic actions of a framework resource that answer an actor without a role, each with the reason " <>
                "(`open_reads(read_public: \"the public help pages have no actor\")`)."
          ],
          operator_plane: [
            type: :boolean,
            required: false,
            default: false,
            doc:
              "When true, the table belongs to the operator plane and to no organization: no person of an organization reaches any " <>
                "action of it (`Samen.Transformers.SuiteReadRights`). Set by the framework's fleet blueprints via " <>
                "`operator_plane: true`; an app never sets it."
          ],
          keyset_sort: [
            type: :atom,
            required: false,
            doc:
              "The logical attribute the resource's DEFAULT keyset list page sorts by " <>
                "(ARCH-4). `Samen.Web.Reads` orders a page by `<sort>, id` in one direction, " <>
                "so the serving index is `(org_id, <sort>, id)`; nil (the default) means " <>
                "the page sorts by `id` and `(org_id, id)` serves it. Read by " <>
                "`Samen.Indexing` and `mix samen.verify.indexes`; usually set via " <>
                "`use Samen.Resource, keyset_sort: :name`. It must equal the " <>
                "`default_sort` field of the resource's list view."
          ],
          operator_fields: [
            type: {:list, :map},
            required: false,
            default: [],
            doc:
              "The fields the operator's config declares for this resource (`Samen.OperatorFields`). Set by " <>
                "`use Samen.Resource` from `config :samen_core, :operator_fields`, never by hand."
          ],
          embeddable: [
            type: {:list, :atom},
            required: false,
            default: [],
            doc:
              "The DECLARED embeddable fields (ADR-043 §7.2, D3/T67): the logical " <>
                "attribute names whose plain-text values may enter vector space for " <>
                "semantic search. DENY-BY-DEFAULT — a field is embeddable ONLY if listed " <>
                "here. A vault-routed (🔒) field listed here FAILS COMPILE " <>
                "(`Samen.Verifiers.EmbeddableNoPii`): a vector persists beyond any reveal " <>
                "grant and is invertible, so a vaulted value must NEVER enter vector space " <>
                "(grants never unlock embedding). Usually set via " <>
                "`use Samen.Resource, embeddable: [:notes]`; the base macro injects the " <>
                "`embeddable_fields/0` seam the `ai_prompt_masking` verifier + the embeddings " <>
                "plane read. NOTE (operator responsibility, §7.2): declaring a NON-vault " <>
                "free-text field embeddable can carry user-typed PII permanently into vector " <>
                "space — the cross-check keys on CLASSIFICATION, not content."
          ]
        ]
      }
    ],
    transformers: [
      Samen.Transformers.CoreAttributes,
      Samen.Transformers.MaterializeCustomFields,
      # ArchivableAttribute injects the ash_archival `archived_at` column as an
      # abbrev-PREFIXED, select-by-default attribute (the ADR-037 §5.3 C2(a) integration
      # duty): it runs BEFORE AbbrevStorage (so `<abbrev>_archived_at` is prefixed) and
      # BEFORE ash_archival's SetupArchival (whose own `add_new_attribute` then no-ops).
      # The soft-destroy rewrite + default read filter come from ash_archival, not here.
      Samen.Transformers.ArchivableAttribute,
      # SoftDestroy: every soft destroy of an archivable resource audits and signals as `:archive` does, so a plain
      # destroy takes the parts of a composition along too.
      Samen.Transformers.SoftDestroy,
      # ImpersonationAudit adds the P7-F1 impersonation-write audit change
      # (Samen.Audit.ImpersonationWrite) to EVERY resource as a global change (ADR-040
      # §6.6): an in-transaction, bulk-safe, fail-closed audit that fires on any write
      # whose actor carries the :impersonation marker, REGARDLESS of the resource's
      # `versioned`/E7 opt-in. A no-op for non-impersonated writes.
      Samen.Transformers.ImpersonationAudit,
      # OrgIdPinned: the tenant column is immutable after create and an actor's create is bound to
      # the actor's own org, on EVERY resource with an `org_id` (Samen.Policy.OrgIdPinned).
      Samen.Transformers.OrgIdPinned,
      # VersionedSelect adds Samen.Versioning.SelectForVersion to any `versioned true`
      # resource (ADR-040 §6): a change that loads the write result's attributes so
      # ash_paper_trail can build its diff (vault fields as vt_* tokens, INV-1). A no-op
      # otherwise. Via a transformer (not the `versioned` DSL) so it composes with a
      # resource that already declares its own `changes` block (e.g. CMS Page's cascade).
      Samen.Transformers.VersionedSelect,
      # EventSource: a resource the app lists in `event_resources` sends events to the workflows (ADR-061 §6).
      Samen.Transformers.EventSource,
      Samen.Transformers.EventSourceOrg,
      # VersionMeaning: a generated `<Resource>.Version` table describes itself in the catalog; no author writes that resource.
      Samen.Transformers.VersionMeaning,
      # OperatorFields: the operator's fields become attributes, before MaterializePii and AbbrevStorage give them their
      # columns; OperatorFieldsAccept lets the primary create and update take them (ADR-058 §6).
      Samen.Transformers.OperatorFields,
      Samen.Transformers.OperatorFieldsAccept,
      Samen.Transformers.AbbrevStorage,
      Samen.Transformers.NoPanColumns,
      # OperatorFieldsRules: who may write an operator's field, and which one has to be filled in.
      Samen.Transformers.OperatorFieldsRules,
      # SuiteWriteRights: a write of a framework resource needs at least the member role, and its state fields change
      # only through the actions that own them.
      Samen.Transformers.SuiteWriteRights,
      # SuiteReadRights: a read of a framework resource needs at least the viewer role, a reveal the member role; a table of the
      # operator plane is closed to every person of an organization.
      Samen.Transformers.SuiteReadRights,
      # SuiteRules: a framework resource answers nobody while its suite is off (ADR-059).
      Samen.Transformers.SuiteRules,
      # ApiKeyScopePolicy: on every resource exposed over JSON:API, an API key's declared scopes are
      # enforced by a policy placed FIRST in the list (so a later `bypass` cannot skip it).
      Samen.Transformers.ApiKeyScopePolicy,
      # VaultDerivedUnsortable: lists sort and filter by fields stored in clear. A public expression calculation over a
      # vault-routed attribute of its OWN resource declares `sortable? false` and `filterable? false`, or the resource FAILS
      # COMPILE (a transformer error aborts the build; a verifier error is only a warning).
      Samen.Transformers.VaultDerivedUnsortable
    ],
    verifiers: [
      Samen.Verifiers.AbbrevRegistry,
      Samen.Verifiers.TntBoundary,
      Samen.Verifiers.NoPanColumns,
      # ADR-043 §7.2 (D3/T67): a vault-routed field declared `embeddable` via the
      # `samen` section FAILS COMPILE — the by-construction "structurally un-embeddable"
      # layer (the TntBoundary precedent: a Spark verifier reliably aborts a
      # `use Samen.Resource` build). Inert unless `embeddable` is non-empty AND names a
      # 🔒 field, so it is a no-op for every existing resource.
      Samen.Verifiers.EmbeddableNoPii,
      # VaultDerivedUnsortable: a public aggregate or calculation derived from a vault-routed field THROUGH A RELATIONSHIP
      # declares `sortable? false` and `filterable? false` (a warning here, a failed gate in `vault_declared_parity`); the
      # references to the resource's own attributes are the transformer's build error.
      Samen.Verifiers.VaultDerivedUnsortable
    ]
end
