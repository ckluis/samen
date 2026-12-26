defmodule Samen.Scopes.Chat.Blueprint do
  @moduledoc false
  # Resource-definition macros for the **Chat** scope (ADR-012 §2.2) — the flagship
  # cross-plane realtime chat model. A library-authored blueprint (ADR-004 shape); the pages of a chat
  # are `samen_web`'s. Every resource is a normal `use Samen.Resource`, so it
  # inherits the SAME vault routing, `pii_reads`/`no_plaintext_pii` verifiers, `OrgScope`,
  # `SameOrgFk`, and catalog wiring as every other scope — the chat scope is a THIN new
  # blueprint, not a fork.
  #
  # ## The four resources
  #
  # | Resource                | Abbrev | PII | Role |
  # |-------------------------|--------|-----|------|
  # | `ChatThread`            | `*t`   | no  | a conversation that may span two planes |
  # | `ChatParticipant`       | `*p`   | 🔒  | membership + the cross-plane grant carrier; `full_name` vaulted |
  # | `ChatMessage`           | `*m`   | 🔒  | one message; `body` vaulted (Support.Message shape) |
  # | `ChatDisclosureSetting` | `*d`   | no  | Tier-0 per-org identity-disclosure config |
  #
  # ## PII — participant identity + message body (🔒)
  #
  # Two resources carry 🔒 PII, and each is vaulted BY CONSTRUCTION so masking falls out of
  # the kernel resolver per the viewer's plane:
  #
  # - `ChatMessage.body` → `pii_attribute :body, :string, vault: :pii_body` +
  #   `reveal :reveal_message` — copied VERBATIM from `Support.Message` (ADR-012 §2.1: "reuse
  #   where it's free"). Free-text conversation content; clear to the tenant, `••••` to the
  #   operator, same as everything else.
  # - `ChatParticipant.full_name` → `pii_attribute :full_name, Samen.Type.FullName, vault:
  #   :pii_name` + `reveal :reveal_participant`. This is the participant's REAL identity. The
  #   3-state identity model (§5) resolves this ONE field on the tenant-plane actor (clear) when
  #   consent is stored, or the operator-plane actor (`••••`) otherwise — a PLANE CHOICE for one
  #   subject, never a bespoke masking branch. The non-PII `handle` is always safe to render on
  #   either plane (the label the unmasked card never leaks a real name through).
  #
  # The message body's vault and the participant identity's vault are ORTHOGONAL: the disclosure
  # setting governs the participant card; the body's vault governs the message text (ADR-012 §5
  # state 3 — identity disclosure ≠ content disclosure).
  #
  # ## Cross-plane grant is DATA, not a live-actor trust (§2.3)
  #
  # `ChatParticipant.party` (`:tenant | :operator`) records which plane each participant acts
  # from. A cross-plane thread is OWNED BY THE TENANT ORG; the operator reaches it through the
  # existing impersonation bridge carrying the tenant `org_id`, so `OrgScope` is satisfied for
  # BOTH parties with NO new policy. The grant is checked against the live actor at render.
  #
  # ## Soft-delete adoption (ADR-040 §5.9, T37e; reconciled T125) — `thread ▸cascade participant
  # ## ▸cascade message`
  #
  # `ChatThread` is `archivable: true` and is the roster's cascade PARENT: archiving a thread
  # cascades to archive its `ChatParticipant`s AND `ChatMessage`s at the SAME instant
  # (`Samen.Scopes.Chat.CascadeArchive`, §5.4 — "neither is meaningful without its thread");
  # restoring a thread restores exactly the same-instant-archived members
  # (`Samen.Scopes.Chat.CascadeRestore`) — a participant/message archived independently stays
  # archived (the same-instant match, T124-microsecond-safe per the CMS `page ▸cascade block`
  # precedent this mirrors).
  #
  # `ChatParticipant` and `ChatMessage` are ALSO `archivable: true` — the archival SUBSTRATE
  # (the `archived_at` column, the default-read exclusion, the `:archive`/`:restore`/`:archived`
  # actions the cascade modules invoke) must exist on both for the cascade to have anything to
  # set/match/restore, exactly as CMS's `Block` carries its own full substrate as the cascade
  # TARGET of `page ▸cascade block`.
  #
  # **POSTURE (T125, ADR-040 §5.4/§5.9 reconciled — INDEPENDENT-ARCHIVABLE CHILDREN
  # EVERYWHERE):** `ChatMessage` is an ORDINARY independently-archivable composition child, same
  # as CMS's `Block` — an authorized (org-scoped) actor CAN archive/restore a message directly,
  # and the thread's cascade still sweeps every still-live message at parent-archive time; a
  # message archived independently stays archived across a later thread restore (the
  # same-instant match, §5.4). `ChatParticipant` is the ONE documented exception (§5.9 ¶): it
  # is the cross-plane grant carrier, so it KEEPS its own, resource-specific
  # `policy action([:archive, :restore]) do forbid_if(always()) end` (archiving a participant
  # must retire its grants; only the thread's `authorize?: false` cascade may do that) — the same
  # "reachable ONLY via the internal cascade call; any actor-based attempt is refused" posture
  # `Samen.Scopes.Identity.Blueprint`'s pre-actor `:accept`/`:expire` transitions use.
  # `ChatMessage` carries NO such lock — its policy is the plain `OrgScope`-only default,
  # matching `ChatThread`/CMS `Block`'s independent-archivability posture. (Pre-T125, this
  # scope locked BOTH `ChatParticipant` and `ChatMessage`; T125 reconciled the cross-scope
  # inconsistency the T37f verifier flagged — see `_orch/verify/T37f-verdict.json` finding
  # F3 and ADR-040 §5.4/§5.9 — by relaxing `ChatMessage` to match CMS's default, while
  # preserving `ChatParticipant`'s lock for its own, orthogonal, grant-carrier reason.)

  # which resources of the scope a definition refers to, after its own five arguments, and which one has archival signals (`Samen.Suite`)
  @doc false
  def links, do: [chat_thread: [:chat_participant, :chat_message], chat_participant: [:chat_thread], chat_message: [:chat_thread, :chat_participant]]

  @doc false
  def signals, do: [:chat_thread]

  # ---------------------------------------------------------------------------
  # ChatThread — a conversation that may span two planes. Org-scoped. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_chat_thread(
             module,
             otp_app,
             domain,
             repo,
             abbrev,
             participant_mod,
             message_mod,
             signals_mod
           ) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Chat.ChatThread — a conversation that may span the tenant↔operator plane boundary
        (ADR-012 §2.2). Org-scoped, owned by the TENANT org. No PII.

        `disclosure_mode` is the tenant-wide identity setting SNAPSHOTTED at thread create
        (`:masked | :tenant_wide | :initiator_opt_in`) so flipping the org setting later never
        retroactively exposes old threads. `context_ref` is an OPTIONAL `samen:<key>:<id>`
        object ref this thread is "about" (rendered via the SAME unfurl resolver).

        ## Soft-delete (ADR-040 §5.9, T37e)

        Archivable — and the cascade PARENT of `thread ▸cascade participant ▸cascade message`
        (§5.4): archiving a thread cascades to archive its `ChatParticipant`s and
        `ChatMessage`s at the same instant (`Samen.Scopes.Chat.CascadeArchive`); restoring a
        thread restores exactly the same-instant-archived members
        (`Samen.Scopes.Chat.CascadeRestore`) — a member archived independently stays archived.
        The thread only emits `:archived`/`:restored` (`<ChatThread>.Archival`, issue #96
        D3); the cascades are the participant's and the message's listeners.
        No action-name collision: no hand-authored `:archive`/`:restore`/`:archived` action
        exists here. `:archive`/`:restore`/`:archived` are TYPE-matched by the existing
        `action_type([:create, :update, :destroy])`/`action_type(:read)` policy blocks below
        (no separate policy needed — unlike CMS's Page/Post, this scope's generic policies are
        already type-based, not name-based).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true,
          archival_signals: unquote(signals_mod)

        # what people wrote to each other: read from the member role up (Samen.Transformers.SuiteReadRights)
        samen do
          read_role(:member)
        end

        resource do
          description(
            "A conversation inside an organization, or between the organization and support. Archiving it archives its participants and messages too. Reads and writes need the member role in the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_thread")
          repo(unquote(repo))
        end

        attributes do
          # Non-PII thread label ("Rate confirmation for load #4471").
          attribute(:subject, :string, public?: true,
            description: "One line saying what the conversation is about, stored in clear; it may be empty."
          )

          # A cross_plane thread has a SaaS participant; a tenant_internal one does not.
          attribute(:kind, :atom,
            public?: true,
            default: :cross_plane,
            constraints: [one_of: [:tenant_internal, :cross_plane]],
            description: "Whether support takes part: cross_plane for a conversation with support, the default, or tenant_internal for one inside the organization."
          )

          attribute(:status, :atom,
            public?: true,
            default: :open,
            constraints: [one_of: [:open, :closed]],
            description: "Whether the conversation is open or closed, open by default. A closed one takes no new messages until it is opened again."
          )

          # The tenant-wide identity disclosure setting, snapshot at create (§5).
          attribute(:disclosure_mode, :atom,
            public?: true,
            default: :masked,
            constraints: [one_of: [:masked, :tenant_wide, :initiator_opt_in]],
            description: "Whose real names support sees: tenant_wide for everybody's; masked, the default, and initiator_opt_in for those of participants who share theirs. The organization's setting is copied when the conversation starts, and a later change of it does not reach here."
          )

          # An OPTIONAL Samen object ref this thread is pinned to (opaque; not PII).
          attribute(:context_ref, :string, public?: true,
            description: "Reference to the object the conversation is about, in the form samen:key:id; empty for none."
          )
        end

        relationships do
          # The thread ▸cascade participant / thread ▸cascade message composition
          # (ADR-040 §5.4). Inverse of ChatParticipant/ChatMessage's `belongs_to :thread`.
          has_many :participants, unquote(participant_mod) do
            public?(true)
            destination_attribute(:thread_id)
          end

          has_many :messages, unquote(message_mod) do
            public?(true)
            destination_attribute(:thread_id)
          end
        end

        changes do
          change(Samen.Scopes.Chat.StatusAudit, on: [:update])
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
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
  # ChatParticipant — 🔒 PII: full_name (vault :pii_name). The cross-plane grant carrier.
  # ---------------------------------------------------------------------------
  defmacro define_chat_participant(module, otp_app, domain, repo, abbrev, thread_mod) do
    thread_signals = Module.concat(Macro.expand(thread_mod, __CALLER__), Archival)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        Chat.ChatParticipant — membership + the cross-plane grant carrier 🔒 (ADR-012 §2.2).

        `party` (`:tenant | :operator`) records WHICH plane this participant acts from — the
        cross-plane seam. `full_name` is the participant's REAL identity (vault-routed PII);
        `handle` is the always-safe non-PII display label. `identity_shared` is the
        per-conversation initiator opt-in (§5 state 2). Org-scoped.

        ## Soft-delete (ADR-040 §5.9, T37e) — cascade child, NO independent archive

        Archivable (substrate only): carries `archived_at` + the `:archive`/`:restore`/
        `:archived` actions so `Samen.Scopes.Chat.CascadeArchive`/`CascadeRestore` (declared on
        `ChatThread`) have something to set/match/restore — but per the roster's ¶ footnote
        ("has NO independent archive: it cascades with its thread only"), the `policies` block
        below explicitly `forbid_if(always())`s any actor-driven `:archive`/`:restore` call;
        the ONLY path that ever archives/restores a participant is the thread's cascade,
        which runs `authorize?: false` (bypassing policy checks entirely, same as every other
        cascade in this foundry). An archived participant retires its `full_name` 🔒 vault
        token from default reads on BOTH planes, same as a live row's masking (§5.1) — the
        `full_name` masking-on-archived 3-proof (T37e) exercises exactly this row.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        # what people wrote to each other: read from the member role up (Samen.Transformers.SuiteReadRights)
        samen do
          read_role(:member)
        end

        resource do
          description(
            "One person, agent or member of support staff in a conversation. Reads and writes need the member role in the actor's own organization, and it is archived and restored only with its conversation."
          )
        end

        meaning do
          field(:online_at, unused: true)
        end

        postgres do
          table("#{unquote(abbrev)}_participant")
          repo(unquote(repo))
        end

        attributes do
          # Which plane this participant acts from — the cross-plane seam (§2.3). Not PII.
          attribute(:party, :atom,
            public?: true,
            default: :tenant,
            constraints: [one_of: [:tenant, :operator]],
            description: "Which side the participant belongs to: tenant, the default, for the organization, or operator for support."
          )

          attribute(:principal_kind, :atom,
            public?: true,
            default: :user,
            constraints: [one_of: [:user, :agent, :operator_staff]],
            description: "What the participant is: a user of the organization, the default, an agent, or operator_staff for a member of support staff."
          )

          # The referenced identity id (opaque; not PII).
          attribute(:principal_id, :string, public?: true,
            description: "Id of who takes part, as text. For a user it is the id of the person's user row, and a mention in a message reaches their inbox through it; empty means that no inbox is known."
          )

          # A non-PII display handle — safe to render on either plane (§5.4).
          attribute(:handle, :string, public?: true,
            description: "Short name shown to everybody in the conversation, stored in clear and never masked. A mention with an at sign uses it."
          )

          # The per-conversation initiator opt-in (§5 state 2). Default masked-floor.
          attribute(:identity_shared, :boolean, public?: true, default: false,
            description: "Whether the participant lets support see their real name in this conversation; off by default."
          )

          attribute(:role, :atom,
            public?: true,
            default: :member,
            constraints: [one_of: [:member, :owner]],
            description: "Part played in the conversation: owner for the one who started it, member otherwise. It gives no rights."
          )

          attribute(:online_at, :utc_datetime, public?: false,
            description: "Not used and always empty: who is there is known from the live connection, which the page shows, and is not stored."
          )
        end

        pii do
          vault(:pii_name)
          # Composite PII: full_name routes by vault name (no pii_ prefix on the column).
          # The participant's REAL identity, resolved clear/•••• per the chosen plane (§5.1).
          pii_attribute(:full_name, Samen.Type.FullName, vault: :pii_name,
            description: "Real name of the participant; vault-routed. The organization reads it in clear; support reads it in clear only when the conversation or the participant shares it, or under a grant. AI egress masks it."
          )
          reveal(:reveal_participant)
        end

        relationships do
          belongs_to :thread, unquote(thread_mod) do
            description("The conversation the participant is in; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end
        end

        # The thread ▸ participant cascade (§5.4), both directions, as listeners of the
        # thread's archival signals (issue #96 D3).
        signals_in do
          from unquote(thread_signals) do
            on(:archived, :cascade_thread_archived)
            on(:restored, :cascade_thread_restored)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          action :cascade_thread_archived do
            argument(:signal, unquote(Module.concat(thread_signals, Archived)), allow_nil?: false)
            run(Samen.Scopes.Chat.CascadeArchive)
          end

          action :cascade_thread_restored do
            argument(:signal, unquote(Module.concat(thread_signals, Restored)), allow_nil?: false)
            run(Samen.Scopes.Chat.CascadeRestore)
          end

          action :reveal_participant, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :full_name})
          end
        end

        # A participant may only reference a same-org thread.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:thread]})
        end

        policies do
          # The cascade listeners run as the actor who archived/restored the thread,
          # whose thread write was already authorized; they are reachable ONLY as
          # listeners of that signal, never called directly.
          bypass action(:cascade_thread_archived) do
            authorize_if(signal_in(unquote(thread_signals), :archived))
          end

          bypass action(:cascade_thread_restored) do
            authorize_if(signal_in(unquote(thread_signals), :restored))
          end

          policy action_type([:read, :create, :update, :destroy]) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # No independent archive or removal (§5.4 ¶ footnote): reachable ONLY via the
          # thread's `authorize?: false` cascade calls (`Samen.Scopes.Chat.
          # CascadeArchive`/`CascadeRestore`, the listeners above); any actor-based attempt is refused
          # — the same "pre-actor / system transition" posture
          # `Samen.Scopes.Identity.Blueprint`'s `:accept`/`:expire` use. Placed
          # AFTER the broad `action_type` policy above so BOTH policies match
          # `:archive`/`:restore` (they are `:destroy`/`:update`-typed) — Ash
          # requires every matching policy to authorize, so this one alone
          # forbidding is enough to close the actor-driven path regardless of
          # ordering.
          policy action([:archive, :destroy, :destroy_permanently, :restore]) do
            forbid_if(always())
          end

          policy action(:reveal_participant) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # ChatMessage — 🔒 PII: body (vault :pii_body). The Support.Message shape, verbatim.
  # ---------------------------------------------------------------------------
  defmacro define_chat_message(module, otp_app, domain, repo, abbrev, thread_mod, participant_mod) do
    thread_signals = Module.concat(Macro.expand(thread_mod, __CALLER__), Archival)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        Chat.ChatMessage — a single message 🔒 (ADR-012 §2.2). `body` is vault-routed PII
        (masked by default; plaintext only via the declared reveal action under a grant) —
        the EXACT `Support.Message` pii declaration, so the free-text vault routing is
        inherited verbatim, not reinvented.

        `refs` are the object refs parsed out of `body` AT SEND TIME (on the plaintext, before
        the body is vaulted) so unfurl never re-parses ciphertext (§4.2). Opaque strings; not
        PII. `sender_party` is denormalized (`:tenant | :operator`) for cheap broadcast render.

        ## Soft-delete (ADR-040 §5.9, T37e; reconciled T125) — cascade child,
        ## INDEPENDENTLY-ARCHIVABLE (posture A)

        Archivable — carries `archived_at` + the `:archive`/`:restore`/`:archived` actions.
        The thread's cascade (`Samen.Scopes.Chat.CascadeArchive`/`CascadeRestore`) still
        sweeps every still-live message at thread-archive time (same-instant), but — per
        T125's reconciliation of ADR-040 §5.4/§5.9 — a `ChatMessage` is ALSO an ORDINARY
        independently-archivable resource: an authorized (org-scoped) actor may call
        `:archive`/`:restore` on it directly, exactly like CMS's `Block`. A message archived
        independently stays archived across a later thread restore (the same-instant match,
        §5.4) — this is now the SAME posture as `ChatParticipant` was NOT: unlike
        `ChatParticipant` (the cross-plane grant carrier, which keeps its own
        `forbid_if(always())` lock for a resource-specific reason — see
        `Samen.Scopes.Chat.Blueprint` moduledoc), `ChatMessage` carries no such lock. An
        archived message keeps its `body` 🔒 vault token and masks by plane exactly like a
        live row (§5.1) — trash, not erasure.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        # what people wrote to each other: read from the member role up (Samen.Transformers.SuiteReadRights)
        samen do
          read_role(:member)
        end

        resource do
          description(
            "What one participant wrote in a conversation, or a note of the system in it. It can be archived on its own or with its conversation. Reads and writes need the member role in the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_message")
          repo(unquote(repo))
        end

        attributes do
          # Denormalized sender plane for cheap rendering / broadcast. Not PII.
          attribute(:sender_party, :atom,
            public?: true,
            default: :tenant,
            constraints: [one_of: [:tenant, :operator]],
            description: "Which side the message comes from: tenant, the default, for the organization, or operator for support."
          )

          attribute(:kind, :atom,
            public?: true,
            default: :message,
            constraints: [one_of: [:message, :system, :join, :leave]],
            description: "What the entry is: a message somebody wrote, the default, a note of the system, or that somebody joined or left."
          )

          # The parsed object refs found in `body` at send time (opaque). Not PII.
          attribute(:refs, {:array, :string}, public?: true, default: [],
            description: "References to objects found in the text when it was sent, in the form samen:key:id. Each reader sees such an object with their own rights."
          )

          # Attachment storage_keys (T61 / C7). Opaque governed pointers minted ONLY by
          # `Samen.Files.upload/3` (the chokepoint) and stored here via
          # `Samen.Scopes.Chat.Attachments` — never a raw `storage_key` write. Not PII
          # (an opaque key, never a personal identifier). The referenced File rows land
          # `:quarantined` (fail-closed) and become viewable only after a clean scan; the
          # File itself is org-scoped, so an attachment on org A's message is unreachable
          # from org B (the File's own `OrgScope` read policy).
          attribute(:attachments, {:array, :string}, public?: true, default: [],
            description: "Storage keys of the files sent with the message. A file can be opened after a clean scan, with the rights of the file itself."
          )
        end

        pii do
          vault(:pii_body)
          # Scalar PII: body is free-text. Column: pii_<abbrev>_body. Copied from
          # Support.Message — clear to the tenant, •••• to the operator, by construction.
          pii_attribute(:body, :string, vault: :pii_body,
            description: "Text of the message; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          reveal(:reveal_message)
        end

        relationships do
          belongs_to :thread, unquote(thread_mod) do
            description("The conversation the message belongs to; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end

          belongs_to :participant, unquote(participant_mod) do
            description("The participant who wrote it; a write is refused unless they are in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end
        end

        # The thread ▸ message cascade (§5.4), both directions, as listeners of the
        # thread's archival signals (issue #96 D3).
        signals_in do
          from unquote(thread_signals) do
            on(:archived, :cascade_thread_archived)
            on(:restored, :cascade_thread_restored)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          action :cascade_thread_archived do
            argument(:signal, unquote(Module.concat(thread_signals, Archived)), allow_nil?: false)
            run(Samen.Scopes.Chat.CascadeArchive)
          end

          action :cascade_thread_restored do
            argument(:signal, unquote(Module.concat(thread_signals, Restored)), allow_nil?: false)
            run(Samen.Scopes.Chat.CascadeRestore)
          end

          action :reveal_message, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :body})
          end
        end

        # A message may only reference a same-org thread/participant.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:thread, :participant]})
          change(Samen.Scopes.Chat.OpenThread)
        end

        policies do
          # The cascade listeners run as the actor who archived/restored the thread,
          # whose thread write was already authorized; they are reachable ONLY as
          # listeners of that signal, never called directly.
          bypass action(:cascade_thread_archived) do
            authorize_if(signal_in(unquote(thread_signals), :archived))
          end

          bypass action(:cascade_thread_restored) do
            authorize_if(signal_in(unquote(thread_signals), :restored))
          end

          # T125 (ADR-040 §5.4/§5.9 reconciled, posture A): NO
          # `forbid_if(always())` lock here — a ChatMessage is an ordinary,
          # independently-archivable composition child, matching CMS's
          # `Block`. `:archive`/`:restore` are `:destroy`/`:update`-typed, so
          # they are already covered by the broad `action_type` policy above
          # (OrgScope-gated, any org member) — no separate policy needed.
          # Contrast `ChatParticipant`, which KEEPS its own lock (the
          # cross-plane grant-carrier exception, §5.9 ¶).
          policy action_type([:read, :create, :update, :destroy]) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action(:reveal_message) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # ChatDisclosureSetting — Tier-0 per-org config: expose participant identity to support.
  # Org-scoped. Admin-gated. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_chat_disclosure_setting(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Chat.ChatDisclosureSetting — a Tier-0 per-org config row (ADR-012 §5 state 3). One row
        per org. When `expose_identity_to_support` is ON, a cross-plane thread created for that
        org is stamped `disclosure_mode = :tenant_wide` at create time (a snapshot). Admin-gated
        writes. Org-scoped. No PII — it is an org-level policy flag.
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
            "The choice of an organization whether support sees the real names of its people in new conversations. Writes need the admin role; reads are limited to the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_disclosure_setting")
          repo(unquote(repo))
        end

        attributes do
          # The tenant-wide consent flag — expose participant identity to SaaS support.
          attribute(:expose_identity_to_support, :boolean, public?: true, default: false,
            description: "Whether new conversations show support the real names of everybody in them; off by default. Conversations that exist keep what they started with, and the text of messages stays masked either way."
          )
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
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
end
