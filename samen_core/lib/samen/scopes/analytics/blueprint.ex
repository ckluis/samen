defmodule Samen.Scopes.Analytics.Blueprint do
  @moduledoc false
  # Resource-definition macro for the Analytics scope (WS-B / G12; ADR-021).
  #
  # Object: `product_event🔓` (`pae`) — the governed, token-blind product-analytics
  # event ledger. One `use Samen.Scopes.Analytics` in a host domain expands into
  # `<Namespace>.ProductEvent` in the host's `otp_app`/`repo`, so its columns catalogue
  # into the host's `tam_table`/`fld_field`, the host verifiers scan it, and it mirrors
  # through the vault-excluded CDC projection for free.
  #
  # ## Token-blind by construction (the moat — ADR-021 §3)
  #
  # Every column is a bounded id (uuid ref), a bounded enum/string label, a
  # per-subject HMAC pseudonym token, a bounded map, or a timestamp — the same
  # discipline as `mov`/`WideEvent`. There is NO `pii do` block and NO subject
  # identity column: a name/email/freeform value CANNOT enter a `pae` row by
  # construction. `pae_actor_ref` is a per-subject-keyed HMAC pseudonym
  # (`Samen.WideEvent.for_subject/2`), NOT a raw user id — so destroying the subject's
  # KMS DEK on shred renders it unlinkable across live + CDC mirror simultaneously
  # (erasure for free), and there is no subject column to redact.
  #
  # ## Append-only
  #
  # No `:update` / `:destroy` action is exposed — a captured event is an immutable
  # historical fact. Rows are written ONLY through `Samen.Analytics.track/1` (the
  # best-effort capture API), which validates the event name against the bounded
  # `Samen.Analytics.Catalog` and refuses any PII-bearing payload BEFORE this
  # resource is ever touched (the payload is dropped, never persisted).

  # ---------------------------------------------------------------------------
  # ProductEvent (`pae`) — the append-only, token-blind product-analytics ledger
  # (WS-B / G12; ADR-021). One row per captured product event, appended by
  # `Samen.Analytics.track/1`. Org-scoped. No PII by construction.
  # ---------------------------------------------------------------------------
  defmacro define_product_event(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Analytics.ProductEvent (`pae`) — the governed, token-blind product-analytics
        event ledger (ADR-021; WS-B / G12). One row is appended per captured product
        event by `Samen.Analytics.track/1`, carrying:

          * `org_id` — the tenant (bounded id);
          * `actor_ref` — a per-subject HMAC pseudonym (`WideEvent.for_subject/2`),
            NOT a raw user id, NOT PII (nil when the subject is absent/shredded);
          * `event_name` — an enum from the bounded `Samen.Analytics.Catalog`
            (never freeform); the resource constraint mirrors the catalog;
          * `entity_ref` — a bounded id/token of the entity the event is about;
          * `props` — a bounded map, structurally validated against the event's
            catalog key schema (no freeform string keys) and value-classified against
            the PII oracle at capture (a PII-shaped value is refused before write);
          * `occurred_at` — when the event happened.

        ## Append-only + token-blind

        No update/destroy is exposed (an event is an immutable fact). Every column is
        a bounded id/enum/token/map/timestamp — no `pii do` block, no subject
        identity column. This is what lets `pae` mirror cleanly through the
        vault-excluded CDC projection (`project(ProductEvent)` returns all columns)
        and inherit post-shred erasure for free (the pseudonym's key is destroyed).

        Org-scoped: `OrgScope` read; `:append` is the system door only (the `track/1` framework
        emit writes with `authorize?: false`, like the notifications engine + `mov`; no actor may run it).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "One captured product-analytics event: which registered event happened in an organization and when, with a few bounded props and no user identity beyond a pseudonym. Samen.Analytics.track writes it. Reads are limited to the actor's own organization; no person can create one directly."
          )
        end

        meaning do
          synonyms(["analytics event"])
        end

        postgres do
          table("#{unquote(abbrev)}_product_event")
          repo(unquote(repo))
        end

        attributes do
          # A per-subject HMAC pseudonym (WideEvent.for_subject/2) — a one-way handle
          # keyed on the subject's own KMS DEK, NOT a raw user id and NOT PII. Nil
          # when the subject is absent or already shredded (the row still records the
          # org-scoped fact; it simply loses the actor linkage). Bounded, opaque.
          attribute(:actor_ref, :string,
            public?: true,
            description: "Pseudonym of the user behind the event: a keyed hash made with that user's own key, never the user id. Samen.Analytics.track derives it from subject_id and leaves it empty when there is no subject or the subject was erased."
          )

          # The event name — an enum from the bounded Samen.Analytics.Catalog. NOT
          # freeform: track/1 refuses an unregistered name before this resource is
          # touched, and the DB-level constraint mirrors the catalog as a second gate.
          attribute(:event_name, :atom,
            public?: true,
            allow_nil?: false,
            description: "Registered name of what happened. Samen.Analytics.track refuses any name outside its catalog before writing, and the attribute accepts only the five catalog names.",
            constraints: [
              one_of: [
                :"session.signed_in",
                :"first_run.completed",
                :"record.created",
                :"search.used",
                :"flag.assignment"
              ]
            ]
          )

          # A bounded id/token of the entity the event is about (a record id, a flag
          # name token, etc.). Opaque, non-PII.
          attribute(:entity_ref, :string,
            public?: true,
            description: "Opaque id or token of the thing the event is about, such as a record id. Samen.Analytics.track refuses the whole event when the value looks like personal data or a vault token."
          )

          # The bounded event kind (a coarse, low-cardinality classifier for grouping
          # in the seed funnel/retention read). Derived from the event name.
          attribute(:event_kind, :atom,
            public?: true,
            description: "Coarse group of the event for funnel and retention reads, set by Samen.Analytics.track from the event name: session, onboarding, record, search or experiment.",
            constraints: [
              one_of: [:session, :onboarding, :record, :search, :experiment]
            ]
          )

          # The structurally-validated props map. Keys are bounded catalog labels
          # (track/1 default-denies unregistered keys) and values are PII-classified
          # at capture. Never a freeform-string carrier by contract.
          attribute(:props, :map,
            public?: true,
            default: %{},
            description: "Bounded details of the event. Through Samen.Analytics.track only keys registered for the event are accepted (record.created: resource, entity_kind; search.used: surface, result_count; flag.assignment: flag_name, variant); another key, or a personal-data-shaped value, refuses the event."
          )

          attribute(:occurred_at, :utc_datetime,
            public?: true,
            allow_nil?: false,
            description: "When the event happened, to the second; Samen.Analytics.track uses the time it is given or else the time of capture."
          )
        end

        actions do
          # Append-only: read + a bounded create action ONLY. No update/destroy — a
          # captured event is an immutable fact. (Erasure is via the subject's KMS DEK
          # destruction rendering actor_ref unlinkable, not a per-row destroy.)
          defaults([:read])

          create :append do
            accept([
              :actor_ref,
              :event_name,
              :entity_ref,
              :event_kind,
              :props,
              :occurred_at,
              :org_id
            ])
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # `:append` is the SYSTEM door. `Samen.Analytics.track/1` applies the gates (a registered event name,
          # catalogued prop keys, no PII-shaped `entity_ref` or value) and then writes with `authorize?: false`
          # (a system-emitted row, like the notifications engine + `mov`). A direct actor write would skip
          # every one of those gates, so no actor, an admin included, may run it.
          policy action(:append) do
            forbid_if(always())
          end
        end
      end
    end
  end
end
