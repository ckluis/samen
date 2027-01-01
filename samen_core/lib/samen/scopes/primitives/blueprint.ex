defmodule Samen.Scopes.Primitives.Blueprint do
  @moduledoc false
  # Resource-definition macros for the Primitives scope (T3.7; ADR-004 blueprint).
  #
  # Objects: `notification🔒 · file · search · audit · webhook🔒 · feature_flag`
  # (doc §"The inherited 80%" scope table).
  #
  # ## PII map (🔒)
  #
  # | Resource     | Field          | Vault       | Column type                          |
  # |--------------|----------------|-------------|--------------------------------------|
  # | notification | rendered_body  | :pii_body   | scalar (column: pii_pnt_rendered_body)|
  # | webhook      | signing_secret | :pii_secret | scalar (column: pii_pwh_signing_secret)|
  #
  # Both are scalar `pii_attribute`s (not composite types) — `rendered_body` is
  # free-text rendered notification content that may contain PII (name, email, etc.);
  # `signing_secret` is an HMAC credential that must not appear in logs/spans.
  #
  # **Which check catches a FORGOTTEN 🔒 on these fields — precisely.** Neither
  # `rendered_body` nor `signing_secret` is in the C4 `pii_classify` name-token list
  # (`ssn·dob·mrn·cdl·tax_id·email·phone·address·…`), so `pii_classify` does NOT flag a
  # de-vault of either. The gate enforces vault *consequences* of a declaration that exists,
  # not the *presence* of the `pii do` block. The authoritative red paths for a de-vaulted
  # free-text field here are exactly two: (1) the `vault_declared_parity` verifier (C6, review
  # fix F3.1), which reads the DB and fails closed on a leftover `pii_pnt_rendered_body` /
  # `pii_pwh_signing_secret` column that no resource routes, and (2) this scope's
  # `primitives_scope_vault_routing_test.exs`. Do not assume `pii_classify` guards these fields.
  #
  # ## Search — tokenized index convention
  #
  # `SearchIndex` is a registry resource: one row per (resource_name, field_name) pair
  # that the host has indexed into a Postgres `tsvector`. The constraint is:
  #
  #   * `field_name` MUST NOT be a PII-declared column (vault-routed via `pii do`).
  #
  # The red-path proof: `Samen.Scopes.Primitives.SearchIndex.assert_no_pii_column/1`
  # raises if the registered field is vault-routed. The physical `tsvector` column lives
  # on the resource's own table (e.g. on `pfl_file`, a `pfl_search_vector` generated
  # column). The registry is the governance layer.
  #
  # ## Audit — rides T2.2, never a new table
  #
  # The scope-authoring guide §6 is explicit: "A scope never defines its own audit
  # table." Primitives writes to `aud_event` via `Samen.AuditEvent.insert/2`. See
  # `Samen.Scopes.Primitives.Audit`.
  #
  # ## Webhook🔒 — signing secret encrypted
  #
  # The HMAC signing secret is vault-routed so it never appears in:
  #   * application logs (no_plaintext_pii CI tier)
  #   * spans/traces (pii_reads verifier)
  #   * CDC / rollup / audit columns (aud_event token-only invariant)
  #
  # The actual HMAC computation in `Samen.Scopes.Primitives.WebhookSigner` reads the
  # decrypted secret only inside a reveal context.
  #
  # ## Tier-0 config rows
  #
  # `Webhook` is a Tier-0 config resource (per-endpoint subscription row — org admins
  # manage webhook endpoints without forking the product). `FeatureFlag` is the other
  # Tier-0 resource: per-org (or global) feature gate rows.
  #
  # ## Storage-name discipline
  #
  # Every column is `<abbrev>_<name>`. Scalar PII fields carry the `pii_` prefix
  # (e.g. `pii_pnt_rendered_body`, `pii_pwh_signing_secret`). The public catalog sees
  # only logical names.
  #
  # ## Soft-delete adoption (ADR-040 §5.9, T37e)
  #
  # `file`, `webhook`, `feature_flag` are `archivable: true`. `approval` (a separate
  # blueprint, `Samen.Approvals.Blueprint`) is explicitly NOT archivable per the
  # roster (its own decision-record state machine, T34) — untouched by this task.
  # `notification` (L — ledger; retention owns feed pruning), `notification_preference`
  # (settings row), and `search_index` (M — derived; follows its source) stay excluded.
  # No declared cascade for this scope (§5.4 default no-cascade — none of the three
  # adopted resources is a composition parent/child of another primitives resource).

  # ---------------------------------------------------------------------------
  # Notification — 🔒 PII: rendered_body (vault :pii_body). Org-scoped.
  # Stores a dispatched notification and its vault-routed rendered content.
  # ---------------------------------------------------------------------------
  defmacro define_notification(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Primitives.Notification — a dispatched notification 🔒 (doc scope table
        `notification🔒`).

        `rendered_body` is vault-routed PII: rendered notification content that may
        contain the recipient's name, email, or other personal data. Stored encrypted;
        masked by default; plaintext only via the declared reveal action under a grant.

        The `recipient_id` is an opaque UUID reference to the user/entity being
        notified — NOT PII itself (bounded ID). The `channel` and `event_type` are
        bounded enums, safe to log and label.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          keyset_sort: :inserted_at,
          abbrev: unquote(abbrev)

        samen do
          open_writes(
            update: "a person marks their own notification read, whatever their role",
            destroy: "a person removes a notification addressed to them, whatever their role"
          )
        end

        resource do
          description(
            "A notification for one recipient on one channel, with its delivery state. Samen.Notifications.Engine writes it unless the recipient's preference suppresses that event type and channel. Its text is vault-routed. People see their own; members also see the shared ones. No person creates one."
          )
        end

        meaning do
          synonyms(["alert"])
        end

        postgres do
          table("#{unquote(abbrev)}_notification")
          repo(unquote(repo))
        end

        attributes do
          # Opaque ID for the recipient user/entity. NOT PII (bounded UUID).
          attribute(:recipient_id, :uuid,
            public?: true,
            allow_nil?: false,
            description: "Id of the user or other entity the notification is for. The engine looks up that recipient's preference for the event type, and the digest batches a recipient's unread notifications."
          )

          attribute(:channel, :atom,
            public?: true,
            allow_nil?: false,
            default: :in_app,
            constraints: [one_of: [:in_app, :email, :sms, :push, :webhook]],
            description: "Route it takes, in_app by default. Through the engine an in-app notification is recorded as delivered and the others as pending, and email is suppressed unless the recipient's preference enables it."
          )

          # A namespaced event type (e.g. "invoice.created"). Bounded label.
          attribute(:event_type, :string,
            public?: true,
            allow_nil?: false,
            description: "Namespaced name of what happened, such as invoice.created. A recipient's preference is looked up by this exact text, and the digest counts notifications by it."
          )

          attribute(:status, :atom,
            public?: true,
            default: :pending,
            constraints: [one_of: [:pending, :sent, :delivered, :failed, :read]],
            description: "Delivery state, pending by default. Through the engine in-app rows start delivered and others pending; the email worker sets sent or failed. A person can only set read."
          )

          attribute(:sent_at, :utc_datetime,
            public?: true,
            description: "Time the engine recorded the notification, unless the caller supplies one; the email worker sets it again when the message is sent."
          )
          attribute(:read_at, :utc_datetime,
            public?: true,
            description: "When it was marked read, empty while unread. The inbox's mark-read actions set it together with status read, and the unread count is the rows where it is empty."
          )
          # Opaque metadata map: counts, retry info. Bounded fields only (no raw PII).
          attribute(:metadata, :map,
            public?: true,
            default: %{},
            description: "Free-form map of bounded extras. The engine stores a subject_ref in it (samen:<kind>:<id>, a reference to the record the notification is about) and the email worker adds the provider_message_id of a sent message."
          )
        end

        pii do
          vault(:pii_body)
          # Scalar PII: the rendered notification body may contain the recipient's
          # name, email, etc. Column carries the pii_ prefix: pii_pnt_rendered_body.
          pii_attribute(:rendered_body, :string,
            vault: :pii_body,
            description: "Notification text; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it; only a completion call can carry it in clear, if the host opts in and a grant covers it."
          )
          reveal(:reveal_notification)
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept(:*)
          end

          # A recipient's own marker, nothing else: the recipient, channel, event and body of a
          # delivered notification are not editable by an actor.
          update :update do
            primary?(true)
            require_atomic?(false)
            accept([:read_at, :status])

            # The one transition the inbox performs is "mark read" (`read_at` + `status: :read`). The engine and
            # its delivery workers move a row through :pending/:sent/:delivered/:failed with `authorize?: false`;
            # an actor, who can reach an ORG-addressed row that every member shares, may only set :read, so
            # one member cannot flip a shared SLA or invoice alert back to :failed or :pending for everyone.
            validate(attribute_equals(:status, :read),
              where: [changing(:status)],
              message: "an actor can only mark a notification read"
            )
          end

          action :reveal_notification, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :rendered_body})
          end
        end

        policies do
          # Two stacked axes (org, then recipient) on every read; the operator plane reads the org's
          # rows masked.
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type(:read) do
            authorize_if({Samen.Policy.RecipientOnly, operator_reads: true, org_addressed: true})
          end

          # Creating a notification is the notification engine's own write (`Samen.Notifications.Engine`
          # runs it with `authorize?: false`); no actor creates one, so none can address another user.
          policy action(:create) do
            forbid_if(always())
          end

          # A recipient marks their own notification read (the org's own, for a row addressed to the org); nobody
          # edits another recipient's.
          policy action(:update) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RecipientOnly, org_addressed: true})
            authorize_if(always())
          end

          # A recipient removes their own (a row addressed to them); an org admin may remove any of the org's. A row
          # addressed to the ORGANISATION is one shared row, so removing it clears the alert for every member and
          # admin: it needs an admin (marking it read stays a member's, as before).
          policy action(:destroy) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(Samen.Policy.RecipientOnly)
          end

          policy action(:reveal_notification) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # NotificationPreference — per-recipient dispatch preferences (no PII). Org-scoped.
  # One row per (recipient_id, event_type). The engine checks this BEFORE writing a
  # Notification record: a suppressed (in_app_enabled=false) event type creates NO
  # record — the red-path anti-tautology proof.
  # ---------------------------------------------------------------------------
  defmacro define_notification_preference(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Primitives.NotificationPreference — per-recipient, per-event dispatch
        preference (ADR-016 §2.3; WS-A design §2.3/§5).

        One row per `(recipient_id, event_type)` pair. The
        `Samen.Notifications.Engine` consults this BEFORE writing a `Notification`
        record: when `in_app_enabled` is `false` for the event type, the engine
        creates NO record and dispatches nothing (the suppressed-event red path).
        `email_enabled` gates the email channel (opt-in for digests).

        ## Digest cadence (C8, T30) — `digest_cadence` / `digest_timezone`

        A DIGEST preference is not naturally per-`event_type` (it batches
        UNREAD notifications across every type into one periodic email), so it
        rides a RESERVED sentinel row: `event_type == "__digest__"` — one extra
        row per recipient, not a new resource/abbrev (keeps the C8 schema
        change to two columns on an already-generated-per-mount resource,
        rather than a brand-new per-tenant Ash resource + registry
        allocation). `Samen.Notifications.Digest` is the sole reader/writer of
        that sentinel row; every OTHER `(recipient_id, event_type)` row is
        unaffected (both columns default identically everywhere, so an
        existing non-digest preference row is indistinguishable from before).

          * `digest_cadence` — `off | daily | weekly` (default `daily`, c11)
          * `digest_timezone` — an IANA tz database name (default `"Etc/UTC"`). Any
            other name is the zone of the digest; with the default it is the
            recipient's own (`Samen.Identity.TimeZone`).
          * `digest_last_sent_at` — nilable UTC timestamp; the due-check
            watermark `Samen.Notifications.Digest` reads/advances so a cadence
            fires at most once per period (never re-derived from send history).

        ## No PII by construction

        Every column is a bounded ID, enum, boolean, or a map of bounded ints:

          * `recipient_id` — opaque UUID (bounded reference, NOT subject PII)
          * `event_type`   — bounded namespaced label (e.g. `"invoice.created"`,
            or the reserved `"__digest__"` sentinel)
          * `in_app_enabled` / `email_enabled` — booleans (safe metrics)
          * `quiet_hours`   — a map of bounded ints (`%{start: 22, end: 7}`) — no
            free-text, no subject data
          * `digest_cadence` — bounded enum (`off | daily | weekly`)
          * `digest_timezone` — an IANA tz name (bounded catalog string, not PII)

        There is no `pii do` block: the resource carries no vault-routed field. This
        is the "bounded id + enums + bools" row in the WS-A data-model table.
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
            "One recipient's delivery settings for one event type, unique per recipient, event type and organization by a database index. The engine reads them before writing a notification; the reserved type __digest__ holds the digest settings. A member writes only their own."
          )
        end

        meaning do
          synonyms(["notification setting"])
        end

        postgres do
          table("#{unquote(abbrev)}_notification_preference")
          repo(unquote(repo))
        end

        attributes do
          # Opaque ID for the recipient user/entity. NOT PII (bounded UUID).
          attribute(:recipient_id, :uuid,
            public?: true,
            allow_nil?: false,
            description: "Id of the user or other entity the settings are for; the engine matches it to a notification's recipient_id. It cannot be changed after the row is created."
          )

          # The namespaced event type this preference governs (e.g. "invoice.created").
          # Bounded label — not subject PII.
          attribute(:event_type, :string,
            public?: true,
            allow_nil?: false,
            description: "Event type the settings govern, matched exactly against a notification's event type. The reserved value __digest__ marks the recipient's digest row, which Samen.Notifications.Digest reads and writes."
          )

          # In-app dispatch gate. Default-ON: notifications appear in the inbox
          # unless the recipient explicitly opts out for this event type.
          attribute(:in_app_enabled, :boolean,
            public?: true,
            default: true,
            description: "Whether the engine writes notifications of this event type on any channel other than email, true by default. When false it writes, dispatches and broadcasts nothing for them."
          )

          # Email dispatch gate. Default-OFF (opt-in for email/digests per §2.3).
          attribute(:email_enabled, :boolean,
            public?: true,
            default: false,
            description: "Whether the engine writes email-channel notifications of this event type, false by default; with no preference row at all, email is off too."
          )

          # Quiet-hours window as bounded ints (e.g. %{"start" => 22, "end" => 7}).
          # No free-text; the scheduler that honors this is a fast-follow (§2.6).
          attribute(:quiet_hours, :map,
            public?: true,
            default: %{},
            description: "Map recording a quiet-hours window by hour numbers, for example start 22 and end 7. It is stored for a scheduler; the notification engine and the digest do not read it."
          )

          # C8/T30 digest cadence — read on the RESERVED event_type == "__digest__"
          # sentinel row only (see moduledoc). Default :daily (c11).
          attribute(:digest_cadence, :atom,
            public?: true,
            default: :daily,
            constraints: [one_of: [:off, :daily, :weekly]],
            description: "How often the digest email goes out, read from the __digest__ row only; daily by default, and a recipient with no such row is treated as daily. Nothing is sent when the recipient has no unread notifications."
          )

          # C8/T30 — IANA tz name (e.g. "America/New_York"). Default UTC.
          attribute(:digest_timezone, :string,
            public?: true,
            default: "Etc/UTC",
            description: "Time zone of the digest alone, such as Europe/Amsterdam: its send hour and its days are counted in it. Etc/UTC, the default, means the time zone the person chose, then the default of the organization."
          )

          # C8/T30 — the due-check watermark (nilable; nil = never sent).
          attribute(:digest_last_sent_at, :utc_datetime,
            public?: true,
            description: "When the last digest was sent to the recipient, empty if never. The digest sends again once a day or a week has passed since it and the recipient's local hour has reached 08:00."
          )
        end

        actions do
          defaults([:read, :destroy, create: :*])

          # `recipient_id` is not editable: an update that repointed a row at another user would write
          # that user's alert settings (the create/update policies check the PRE-image's recipient).
          update :update do
            primary?(true)
            require_atomic?(false)

            accept([
              :org_id,
              :event_type,
              :in_app_enabled,
              :email_enabled,
              :quiet_hours,
              :digest_cadence,
              :digest_timezone,
              :digest_last_sent_at
            ])
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type(:read) do
            authorize_if({Samen.Policy.RecipientOnly, operator_reads: true})
          end

          # A recipient manages ONLY their own preferences (member+); org-scoped. Nobody, an admin
          # included, writes another user's: the notification engine and the digest read and advance
          # the rows with `authorize?: false`.
          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless(Samen.Policy.RecipientOnly)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # File — file record (no PII). Org-scoped.
  # Stores metadata + an opaque storage reference. The file content lives in
  # object storage (external); this is the governed catalog row.
  # ---------------------------------------------------------------------------
  defmacro define_file(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Primitives.File — a file metadata record (doc scope table `file`).

        Stores governance metadata about an uploaded file: an opaque `storage_key`
        (never rendered publicly), bounded `content_type`/`status` enums, and a
        `search_vector` tsvector column for full-text search over non-PII fields
        (`filename` and `content_type`).

        No PII: filename is a file system name (not a personal identifier in the
        doc's sense — not flagged 🔒). If a host's filenames ARE PII (e.g. a medical
        scan named after the patient), the host must vault them via a bounded-context
        override. The base resource does not vault filename.

        ## Soft-delete (ADR-040 §5.9, T37e + T37h)

        Archivable. No collision with the pre-existing content-status `status` enum
        (which merely carries an `:archived` VALUE for a different, quarantine/
        promotion-flow concept) — File declares no hand-authored `:archive`/
        `:restore`/`:archived` action of its own, so the E6 substrate's actions
        attach cleanly.

        `Samen.Files.ChokepointGuard` is registered `on: [:create, :update,
        :destroy]` (T37h widened it from `[:create, :update]` — ADR-040 §5.9
        footnote §, the guard-sanction duty T36/T37e left open). It only refuses a
        changeset that SETS/repoints `storage_key` (`sets_storage_key?/1`): the
        substrate's `:archive` (`destroy`-typed) and `:destroy_permanently`
        (`destroy`-typed) actions, and its `:restore` action (`update`-typed,
        `Samen.Archival.Restore` — `set_attribute(archived_at, nil)` only), never
        touch `storage_key`, so all three pass the guard's structural refusal
        UNCONDITIONALLY (proven, not assumed — `test/files_upload_test.exs`'s
        "archive/restore sanction" describe block). Widening the registration to
        `:destroy` closes the theoretical destroy-shaped twin of the update-shaped
        hole this guard's own moduledoc describes: previously a `:destroy`-typed
        action never even reached the guard (action-type filtered out), so archive/
        restore/destroy_permanently were "safe" only because no `:destroy`-typed
        action on this resource accepts `storage_key` as input — now they are
        SANCTIONED (structurally evaluated and ALLOWED), the same governed-by-
        construction posture create/update already had, not a convention nobody
        checks.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          keyset_sort: :inserted_at,
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "A stored file's record: name, type, size and an opaque reference to its bytes in object storage, with a quarantine status. A direct create or update that sets a storage key is refused; Samen.Files.upload sets it. Writes need the member role; reads stay in the organization. Archivable."
          )
        end

        meaning do
          synonyms(["upload"])
          field(:filename, synonyms: ["file name"])
          field(:size_bytes, units: "bytes")
        end

        postgres do
          table("#{unquote(abbrev)}_file")
          repo(unquote(repo))
        end

        attributes do
          # Human-readable filename — NOT PII in this base resource.
          attribute(:filename, :string,
            public?: true,
            allow_nil?: false,
            description: "Name of the file as uploaded. It is plain text, not vault-routed, so search can index it once it is registered in the search index."
          )

          # MIME content type. Bounded string (safe to label/log).
          attribute(:content_type, :string,
            public?: true,
            description: "MIME type of the file, such as application/pdf. Samen.Files.upload refuses a type that is not on its allowed list before anything is stored."
          )

          # File size in bytes. Safe metric.
          attribute(:size_bytes, :integer,
            public?: true,
            description: "Size of the stored content, set by Samen.Files.upload from the data it received. Upload refuses anything over the configured maximum, 25 MiB by default, before anything is stored."
          )

          # Opaque storage backend key (used internally by the host's storage adapter).
          # NOT PII — it is a system reference, not subject identity data.
          # public?: true so the default create action accepts it; the catalog/verifiers
          # cover it once registered.
          attribute(:storage_key, :string,
            public?: true,
            allow_nil?: false,
            description: "Opaque reference to the file's bytes in object storage. Samen.Files.upload mints it; a direct create or update that sets or changes it is refused. Rows made by a clone can share one key."
          )

          # Quarantine-by-default is fail-CLOSED (ADR-026 §2, decision 3): a freshly
          # uploaded file is HELD, not trusted. The framework never asserts a file is
          # clean it has not scanned — the honest default posture is `:quarantined`
          # (not previewable/downloadable) until a `Samen.Files.Scanner` promotes it.
          # Flipping this back to `:active` FAILS the fail-closed red-path (RP-FI-3).
          attribute(:status, :atom,
            public?: true,
            default: :quarantined,
            constraints: [one_of: [:active, :archived, :deleted, :quarantined, :infected]],
            description: "Quarantined by default, which is how every upload starts. Samen.Files.promote makes a file active on a clean scan verdict and infected when the scanner found something, and no person can set it. Samen.Files previews or fetches the bytes of an active file only."
          )

          # Opaque reference to the creating actor. Bounded ID.
          attribute(:uploaded_by_id, :uuid,
            public?: true,
            description: "Id of the user who uploaded the file, recorded by Samen.Files.upload from the acting scope; empty when none was given."
          )

          # Opaque metadata for integration-specific fields.
          attribute(:metadata, :map,
            public?: true,
            default: %{},
            description: "Free-form map for integration-specific details about the file; the framework itself writes nothing to it."
          )

          # Tsvector search index — only non-PII columns (filename + content_type).
          # The search convention: this column is populated via a DB-level trigger or
          # UPDATE after insert; the SearchIndex registry governs what fields feed it.
          # See §"Search — tokenized index convention" in the scope moduledoc.
          attribute(:search_vector, :string,
            public?: false,
            description: "Text-search vector over filename and content type. A database trigger fills it on hosts that install one and it is empty elsewhere; Samen.Search does not read it and matches the registered fields directly."
          )
        end

        actions do
          defaults([:read, :destroy])

          # `status` is NOT an actor input on any write. A member who could write it could set
          # `:active` on a quarantined file and skip the scan that `Samen.Files.promote/3`,
          # `previewable?/1` and `fetch_bytes` rely on. A new row takes the resource default
          # (`:quarantined`); only the system action `:promote` (below) sets `:active`. `archived_at` is no input either:
          # archiving and restoring go through the audited `:archive`/`:restore` actions.
          create :create do
            primary?(true)
            accept([:filename, :content_type, :size_bytes, :storage_key, :uploaded_by_id, :metadata, :org_id])
          end

          # Not atomic: the `:promote` forbid policy below cannot be rendered into an atomic filter.
          #
          # What a person may change: the name and the metadata. `content_type`, `size_bytes` and `uploaded_by_id`
          # are facts the UPLOAD recorded (`Samen.Files.upload/3` enforces the type allowlist and size cap, then stamps
          # them): the byte route serves inline with the STORED content type, so a writable one would let a member
          # turn a scanned text/plain file into text/html or javascript (same-origin script) and skip `enforce/4`.
          # `storage_key` stays an input only because `ChokepointGuard` refuses any change to it outside the upload path.
          update :update do
            primary?(true)
            require_atomic?(false)
            accept([:filename, :storage_key, :metadata, :org_id])
          end

          # The promotion path's own write (`Samen.Files.promote/3` after a clean scan). No input; it is
          # run only as that function's internal `authorize?: false` call, and no actor may run it.
          update :promote do
            require_atomic?(false)
            accept([])
            change(set_attribute(:status, :active))
          end

          # The same path's write after a scan that found something.
          update :mark_infected do
            require_atomic?(false)
            accept([])
            change(set_attribute(:status, :infected))
          end
        end

        # ADR-026 §2 decision 2 / RP-FI-1 / AC-G14-2 — governed-by-construction. The
        # public default `:create` AND `:update` both accept `storage_key` (`public?: true`),
        # so WITHOUT this guard a direct `Ash.create` could mint — or a direct `Ash.update`
        # could REPOINT — a `storage_key`-bearing row that skips size/type enforcement + the
        # `file.uploaded` audit — an ungoverned file row. A create-only guard left an
        # update-shaped hole (create a governed row, then `Ash.update` its `storage_key` to
        # an arbitrary key). Registering on `:create`/`:update`/`:destroy` makes the "no
        # ungoverned file row" guarantee STRUCTURAL on every write REGARDLESS of action
        # type: a create/update/destroy that sets/repoints a `storage_key` is REFUSED
        # unless it came through `Samen.Files.upload/3` (which stamps the private
        # chokepoint marker). `:destroy` (T37h, ADR-040 §5.9 footnote §) is the E6
        # archive/restore sanction: the soft `:destroy`/`:archive`/`:destroy_permanently`
        # actions are `destroy`-typed and none of them touch `storage_key`, so this
        # widening is a pure closed-world tightening — it does not change observable
        # behavior for archive/restore, only makes their pass-through STRUCTURAL rather
        # than an accident of action-type filtering. Sabotaging the chokepoint — or
        # narrowing this back to `on: [:create, :update]` — FAILS RP-FI-1 (create/update)
        # and the T37h archive-sanction red path (a forged `storage_key` on a `:destroy`-
        # typed changeset would then slip through unrefused).
        changes do
          change(Samen.Files.ChokepointGuard, on: [:create, :update, :destroy])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # `:promote` marks a file clean, `:mark_infected` the opposite: the scan verdict, never a request. No actor, an admin included.
          policy action([:promote, :mark_infected]) do
            forbid_if(always())
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # SearchIndex — tokenized index convention registry. Org-scoped. No PII.
  # One row per (resource_name, field_name) pair the host has indexed via tsvector.
  # CONSTRAINT: field_name MUST NOT be a PII-declared column.
  # ---------------------------------------------------------------------------
  defmacro define_search_index(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Primitives.SearchIndex — the tokenized index convention registry (doc scope
        table `search`).

        Each row declares that a specific (resource_name, field_name) is indexed into
        a Postgres `tsvector` column on the resource's table. This is the governance
        layer for search: it is not a search engine, it is a catalog of what has been
        indexed and under what conditions.

        ## The PII constraint

        A PII-declared column (vault-routed via `pii do`) MUST NOT be registered as a
        search field. Vault-routed columns hold encrypted ciphertext tokens — indexing
        them into a tsvector would index ciphertext, not plaintext, making the search
        useless; and it would create an untokenized path to a vaulted column (the
        verifier's pii_reads check would flag it). The constraint is enforced by:

          1. A runtime guard: `assert_no_pii_column/2` (called at register time).
          2. A test red path: `primitives_scope_search_pii_red_path_test.exs`.

        ## Search over non-PII columns only

        Only columns NOT declared as `pii_attribute` may be registered. The demo uses
        `file.filename` and `file.content_type` — both are plain string attributes.

        ## tsvector convention

        The physical tsvector column (e.g. `pfl_file.pfl_search_vector`) is a plain
        `:string` attribute on the resource, populated by the host's DB trigger or
        migration. This registry row maps the logical field name to the tsvector index.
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
            "A registry entry saying that one field of one resource is searchable by Samen.Search. Only enabled entries count. A write that names a vault-routed field, or a resource the app does not know, is refused. Writes need the admin role; reads stay in the organization."
          )
        end

        meaning do
          synonyms(["search registration"])
        end

        postgres do
          table("#{unquote(abbrev)}_search_index")
          repo(unquote(repo))
        end

        attributes do
          # The fully-qualified resource module name (e.g. "Demo.PrimitivesScope.File").
          attribute(:resource_name, :string,
            public?: true,
            allow_nil?: false,
            description: "Module name of the indexed resource, as text such as Demo.PrimitivesScope.File. Samen.Search matches it to the inspect form of each resource it is asked to search."
          )

          # The logical field name on the resource (e.g. "filename").
          # CONSTRAINT: must NOT be a PII-declared column (enforced by assert_no_pii_column/2).
          attribute(:field_name, :string,
            public?: true,
            allow_nil?: false,
            description: "Name of the attribute that is searched. A vault-routed field is refused when the entry is written; Samen.Search skips a name that is not an attribute of the resource."
          )

          # The tsvector column name on the resource's physical table (e.g. "pfl_search_vector").
          attribute(:vector_column, :string,
            public?: true,
            allow_nil?: false,
            description: "Name of the database column meant to hold the text-search vector, such as pfl_search_vector. It is recorded for reference; Samen.Search builds its match from the registered field names instead."
          )

          # Human-readable description of this index entry.
          attribute(:description, :string,
            public?: true,
            description: "Free-text note saying what the entry covers, for people reading the registry."
          )

          attribute(:enabled, :boolean,
            public?: true,
            default: true,
            description: "Whether Samen.Search uses the entry, true by default; search reads only enabled entries."
          )

          # The Postgres ts_config for the tsvector (e.g. "english").
          attribute(:ts_config, :string,
            public?: true,
            default: "english",
            description: "Postgres text-search configuration used for the match, english by default. Samen.Search applies one configuration per resource, taken from one of its enabled entries."
          )
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        # A vault-routed field is never registered (the query path's guard, applied at write time too).
        changes do
          change(Samen.Scopes.Primitives.SearchIndexPiiChange, on: [:create, :update])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Webhook — 🔒 PII: signing_secret (vault :pii_secret). Tier-0 config rows.
  # One row per webhook endpoint subscription per org. HMAC signing secret encrypted.
  # ---------------------------------------------------------------------------
  defmacro define_webhook(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Primitives.Webhook — a webhook endpoint subscription 🔒 (doc scope table
        `webhook🔒`).

        `signing_secret` is vault-routed PII: the HMAC signing secret for this
        endpoint (must not appear in logs, spans, CDC, or rollup columns). Stored
        encrypted; masked by default; plaintext only via the declared reveal action
        under a grant.

        This is also a **Tier-0 config resource**: org admins register webhook
        endpoints (URL + event subscription) without forking the product. The host's
        webhook delivery machinery (T3.13 scope or Oban job) looks up the endpoint
        URL + decrypts the signing secret at delivery time.

        ## Egress guard on `url` (issue #25)

        `url` is tenant-supplied, so it is an SSRF surface. `Samen.Egress.UrlValidation`
        refuses a literal private/link-local/metadata address or a non-http(s) scheme at
        write time; `Samen.Egress.Guard.check/2` in `Samen.Webhook.DeliveryWorker`
        re-checks it RESOLVING on every delivery attempt (DNS changes between
        registration and delivery, so the delivery-time check is the authority).

        ## Webhook delivery (doc §external-surface)

        Outbound events are Oban-backed: at-least-once, capped exponential backoff,
        DLQ, per-event idempotency keys, HMAC body + timestamp signing (anti-replay).
        The `status` tracks delivery posture (`:active`, `:paused`, `:failed`).

        ## Soft-delete (ADR-040 §5.9, T37e)

        Archivable. No declared cascade (§5.4 default no-cascade — a webhook
        endpoint is a standalone Tier-0 config row). No action-name collision:
        no hand-authored `:archive`/`:restore`/`:archived` action exists on this
        resource. Archived rows keep their vaulted `signing_secret` token (trash,
        not erasure, §5.1) and mask by plane exactly like a live row.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "A webhook endpoint an organization registers: delivery URL, subscribed event types, delivery state and a vault-routed signing secret. Writes need the admin role in the actor's own organization, and the URL is checked on every create and update. Archivable."
          )
        end

        meaning do
          synonyms(["webhook endpoint"])
          field(:url, synonyms: ["callback url"])
        end

        postgres do
          table("#{unquote(abbrev)}_webhook")
          repo(unquote(repo))
        end

        attributes do
          # The endpoint URL to deliver events to. NOT PII — it is a system address.
          # Guarded at write time by `Samen.Egress.UrlValidation` (see `validations`
          # below) and again, resolving, at delivery time (issue #25).
          attribute(:url, :string,
            public?: true,
            allow_nil?: false,
            description: "Address events are posted to. A create or update is refused for a literal private, loopback or link-local address, or a scheme other than https (http is accepted in dev and test); the delivery worker checks the resolved address again on every attempt."
          )

          # A human-readable label for this endpoint. NOT PII.
          attribute(:label, :string,
            public?: true,
            description: "Name a person gave the endpoint to tell it apart from others; plain text that delivery does not read."
          )

          # Event types subscribed to (e.g. ["invoice.created", "user.updated"]).
          attribute(:event_types, {:array, :string},
            public?: true,
            default: [],
            description: "Event types the endpoint subscribes to, such as invoice.created. The endpoint filter in Samen.Webhook keeps an endpoint when its list holds the event type, and reads an empty list as every type."
          )

          attribute(:status, :atom,
            public?: true,
            default: :active,
            constraints: [one_of: [:active, :paused, :failed, :deleted]],
            description: "Delivery state, active by default. The endpoint filter in Samen.Webhook keeps only active endpoints; the framework's delivery worker does not change it."
          )

          # Delivery posture counters. Bounded integers — safe to log.
          attribute(:failure_count, :integer,
            public?: true,
            default: 0,
            description: "Number of failed deliveries, 0 by default. The framework's delivery worker does not write it, so it holds what a host or integration recorded."
          )
          attribute(:last_delivered_at, :utc_datetime,
            public?: true,
            description: "When a delivery to the endpoint last succeeded, as recorded by whoever writes it; the framework's delivery worker does not set it."
          )

          # Opaque metadata for integration-specific fields.
          attribute(:metadata, :map,
            public?: true,
            default: %{},
            description: "Free-form map for integration-specific details about the endpoint; the framework itself writes nothing to it."
          )
        end

        pii do
          vault(:pii_secret)
          # Scalar PII: the HMAC signing secret. Column: pii_pwh_signing_secret.
          # This is a per-endpoint credential — must not appear in logs/spans/CDC.
          pii_attribute(:signing_secret, :string,
            vault: :pii_secret,
            description: "Secret that signs each delivery (HMAC, in the Samen-Signature header); vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          reveal(:reveal_webhook)
        end

        validations do
          # Issue #25 / T161 §5.3 — a tenant-registered egress URL cannot be SAVED
          # pointing at cloud instance metadata, loopback, RFC1918 or a non-http(s)
          # scheme. This is the LITERAL check (no DNS on a write path); the resolving
          # authority is `Samen.Egress.Guard.check/2` in `Samen.Webhook.DeliveryWorker`,
          # because DNS can change between registration and delivery.
          validate({Samen.Egress.UrlValidation, attribute: :url}, on: [:create, :update])
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          action :reveal_webhook, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :signing_secret})
          end
        end

        policies do
          # Only admins+ may manage webhook endpoints (Tier-0 config-row convention).
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end

          policy action(:reveal_webhook) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # FeatureFlag — Tier-0 config rows (no PII). Org-scoped.
  # One row per named flag per org (or global). Admin-gated writes.
  # ---------------------------------------------------------------------------
  defmacro define_feature_flag(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Primitives.FeatureFlag — Tier-0 config rows for feature flags (doc scope table
        `feature_flag`).

        One row per named flag per org. The flag's `enabled` boolean controls the
        feature gate. Org admins toggle flags without forking the product (the bottom
        rung of the malleability ladder — config rows). No PII.

        Global flags (org_id nil / system-level) are an operator-plane concern handled
        outside the tenant policy. The base resource is org-scoped for tenant-plane
        use; system-level flags use `authorize?: false` in operator contexts.

        ## Soft-delete (ADR-040 §5.9, T37e)

        Archivable. No declared cascade (§5.4 default no-cascade — a feature flag
        is a standalone Tier-0 config row). No action-name collision: the custom
        `:create`/`:update` actions here are named `:create`/`:update` (not
        `:archive`/`:restore`/`:archived`), so the E6 substrate's reserved names
        attach without a rename. No PII.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          keyset_sort: :name,
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "A named switch with a percentage rollout, targeting rules and optional weighted variants, evaluated by Samen.FeatureFlags. Writes need the admin role; a target rule keyed on a PII-named or non-allowlisted attribute is refused on create and update."
          )
        end

        meaning do
          synonyms(["feature toggle"])
          field(:rollout_pct, units: "percent", synonyms: ["rollout percentage"])
          field(:enabled, synonyms: ["switch"])
        end

        postgres do
          table("#{unquote(abbrev)}_feature_flag")
          repo(unquote(repo))
        end

        attributes do
          # The flag name — a namespaced identifier (e.g. "billing.invoice_pdf").
          attribute(:name, :string,
            public?: true,
            allow_nil?: false,
            description: "Flag name such as billing.invoice_pdf, which Samen.FeatureFlags evaluates by. The engine reads only the owner organization's row of that name; two rows of one name there make the flag off."
          )

          # Human-readable description. NOT PII.
          attribute(:description, :string,
            public?: true,
            description: "Free-text note on what the flag controls, for the people who manage it."
          )

          # The gate value. Bounded boolean (safe to log as a metric).
          attribute(:enabled, :boolean,
            public?: true,
            default: false,
            description: "Master switch, false by default. When false the flag is off for everyone, whatever the rollout, rules or variants say."
          )

          # Rollout percentage (0-100). For gradual rollout config.
          attribute(:rollout_pct, :integer,
            public?: true,
            default: 100,
            description: "Share of organizations the flag is on for when no rule applies, 100 by default. An organization always lands in the same bucket, so raising it only adds organizations. Evaluation clamps values outside 0 to 100."
          )

          # Bounded lifecycle state.
          attribute(:stage, :atom,
            public?: true,
            default: :beta,
            constraints: [one_of: [:beta, :ga, :deprecated, :archived]],
            description: "Label for where the flag is in its life, beta by default. Evaluation does not read it."
          )

          # Targeting rules (bounded jsonb list). Each rule keys ONLY off governed
          # NON-PII attributes (org_id, plan, tier, stage, role, region) — a rule
          # keyed on a PII-classified attribute is REFUSED at write by the
          # NonPiiTargeting validation (ADR-020 §2 decision 3; G6 RP-F3).
          attribute(:target_rules, {:array, :map},
            public?: true,
            default: [],
            description: "List of rules, each with an attribute, an operator (eq, in, neq, not_in), values and an outcome (on, off, allow, deny or a variant). Only org_id, plan, tier, stage, role and region may be keyed on; a create or update with another attribute is refused."
          )

          # Multivariate variants (bounded name→weight map) for the experiment seam
          # (ADR-020 §7 / design §3.4). Empty for a plain on/off flag.
          attribute(:variants, :map,
            public?: true,
            default: %{},
            description: "Map of variant names to positive weights for experiments, empty for a plain on/off flag. A flag that is on gives each organization one variant, the same every time, in proportion to the weights."
          )

          # Opaque metadata for integration-specific flag config.
          attribute(:metadata, :map,
            public?: true,
            default: %{},
            description: "Free-form map for integration-specific flag settings; evaluation does not read it."
          )
        end

        actions do
          defaults([:read, :destroy])

          create :create do
            primary?(true)
            accept(:*)
            # RP-F3: refuse a target rule keyed on a PII-classified attribute
            # (name/email/phone/…) at the WRITE boundary — by construction, a PII
            # subject key can NEVER reach evaluate/2.
            validate(Samen.FeatureFlags.NonPiiTargeting)
          end

          update :update do
            primary?(true)
            require_atomic?(false)
            accept(:*)
            validate(Samen.FeatureFlags.NonPiiTargeting)
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # Writes require admin+: config-row convention (guide §7).
          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end
end
