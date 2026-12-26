defmodule Samen.Scopes.Mailbox.Blueprint do
  @moduledoc false
  # Resource-definition macros for the **Mailbox** scope (spec §I1, T74; ADR-004
  # blueprint) — the persistence half of the CRM two-way email sync seam.
  #
  # Objects: `connection🔒 · mail_message🔒`.
  #
  # ## PII map (🔒)
  #
  # | Resource      | Field                 | Vault       | Column                          |
  # |---------------|-----------------------|-------------|---------------------------------|
  # | connection    | address               | `:pii_email`| scalar: `pii_<abbrev>_address`  |
  # | mail_message  | counterparty_address  | `:pii_email`| scalar: `pii_<abbrev>_counterparty_address` |
  # | mail_message  | subject               | `:pii_body` | scalar: `pii_<abbrev>_subject`  |
  # | mail_message  | body                  | `:pii_body` | scalar: `pii_<abbrev>_body`     |
  #
  # Every free-text or address-bearing column on this scope is vault-routed — there
  # is deliberately NO plaintext address, subject, or body column anywhere (INV-1).
  # A subject line is treated as PII for the same reason `Support.Message.body` is:
  # real mail subjects carry names, order numbers, and medical/financial context.
  #
  # ## The CRM anchor (CRM-agnostic, no FK)
  #
  # `mail_message` carries the SAME generic `(subject_key, subject_id)` object-ref
  # anchor `Samen.Scopes.Work.Task` uses (ADR-041 §6.1) — `"crm.person"` or
  # `"crm.company"` — plus a secondary `company_id`, so a message matched to a person
  # ALSO appears on that person's company timeline (zero timeline loss). No FK into
  # the CRM scope: the Mailbox scope mounts independently of it, and a host that has
  # not mounted CRM still gets a working mailbox.
  #
  # ## Not archivable
  #
  # Neither resource declares `archivable: true`. A synced mailbox record is a
  # reflection of an external system, not tenant-authored content with a trash
  # affordance; the erasure story for it is crypto-shred of the subject's vault rows
  # (ADR-001), not soft delete.

  @doc false
  def links, do: [mail_message: [:connection]]

  # ---------------------------------------------------------------------------
  # Connection — 🔒 PII: address (vault :pii_email). Per-user, org-scoped.
  # ---------------------------------------------------------------------------
  defmacro define_connection(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Mailbox.Connection — ONE user's connected mailbox 🔒 (spec §I1).

        `address` is vault-routed PII (`:pii_email`): the mailbox owner's own email
        address, masked by default, plaintext only via the declared reveal action
        under a grant. `external_account_id` and `cursor` are the PROVIDER's opaque
        handles — bounded identifiers, not PII, and never interpreted by core.

        `status` is the honest connection state. It is set from what the provider
        actually did: a row is `:connected` only after a real handshake returned an
        account. There is no "assume connected" path. A sync the provider could not answer makes it `:error`,
        with the reason in `last_error`, until the next one that works.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        # what people wrote to each other: read from the member role up (Samen.Transformers.SuiteReadRights)
        samen do
          read_role(:member)
        end

        resource do
          description(
            "The mailbox of one user, connected so that its mail appears with the people it was exchanged with. Samen.Mailbox.Sync writes it and no person does. Reads need the member role in the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_connection")
          repo(unquote(repo))
        end

        attributes do
          # The owning user (per-user mailbox connect). Opaque uuid, not PII.
          attribute(:user_id, :uuid, public?: true, allow_nil?: false,
            description: "Id of the user whose mailbox it is, as the app gives it when connecting."
          )

          # Which adapter minted this connection (an underscored module label, e.g.
          # "fake_provider" / "imap"). Bounded label, host-authored, never user input.
          attribute(:provider, :string, public?: true, allow_nil?: false,
            description: "Name of the adapter that made the connection, such as my_imap."
          )

          # The provider's opaque handle for the connected mailbox.
          attribute(:external_account_id, :string, public?: true,
            description: "The mail provider's own id of the mailbox; Samen passes it back as it is."
          )

          # The provider's opaque sync position (IMAP UIDNEXT, Gmail historyId,
          # Graph deltaLink). Bounded, opaque, never interpreted here.
          attribute(:cursor, :string, public?: true,
            description: "How far the mailbox was read, in the provider's own notation. The next sync goes on from there."
          )

          attribute(:status, :atom,
            public?: true,
            allow_nil?: false,
            default: :disconnected,
            constraints: [one_of: [:connected, :disconnected, :error]],
            description: "Whether the mailbox is connected: connected after the provider accepted it, disconnected after it was released, which keeps its messages. A sync that cannot reach it sets error, with the reason in last_error, until one can."
          )

          attribute(:connected_at, :utc_datetime, public?: true,
            description: "When the provider accepted the connection."
          )
          attribute(:last_synced_at, :utc_datetime, public?: true,
            description: "When a sync last finished reading a page of messages; empty before the first."
          )

          # Bounded diagnostic for the :error state (adapter-authored reason atom as
          # a label). Never a vendor payload, never PII.
          attribute(:last_error, :atom,
            public?: true,
            constraints: [one_of: [:not_configured, :not_implemented, :auth_failed, :unreachable]],
            description: "Why the last sync did not reach the mailbox; empty after one that did. A reason that is not one of these leaves the row as it was; the caller of the sync has it."
          )
        end

        pii do
          vault(:pii_email)
          # Scalar PII: the mailbox owner's address. Column: pii_<abbrev>_address.
          pii_attribute(:address, :string, vault: :pii_email,
            description: "The user's own email address; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          reveal(:reveal_connection)
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          # The grant is checked for the actor that RUNS the action, never for an id the caller names: a
          # caller-supplied `actor_id` let any actor ride another person's grant. No actor, no grant.
          action :reveal_connection, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :address})
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # Written ONLY by `Samen.Mailbox.Sync`, which runs every write as an `authorize?: false` call: no person, role
          # or surface creates, edits or deletes a mailbox row (the `File.promote` / `ApiKey.mark_used` precedent).
          policy action_type([:create, :update, :destroy]) do
            forbid_if(always())
          end

          policy action(:reveal_connection) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # MailMessage — 🔒 PII: subject/body (:pii_body) + counterparty_address
  # (:pii_email). Org-scoped, anchored to the CRM via the generic object-ref.
  # ---------------------------------------------------------------------------
  defmacro define_mail_message(module, otp_app, domain, repo, abbrev, connection_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Mailbox.MailMessage — ONE synced or sent email 🔒 (spec §I1).

        `subject`, `body` (vault `:pii_body`) and `counterparty_address` (vault
        `:pii_email`) are vault-routed: masked by default, plaintext only through
        `Samen.Api.PiiResolution` on a plane that may read them. There is NO
        plaintext content column on this table.

        `direction` records BOTH legs of the two-way sync: `:inbound` (mail that
        arrived in the connected mailbox) and `:outbound` (mail sent AS the mailbox,
        whether composed here or picked up from the provider's Sent folder).

        The CRM anchor is the generic `(subject_key, subject_id)` object-ref
        (`"crm.person"` / `"crm.company"`) plus a secondary `company_id` — no FK
        into the CRM scope.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        # what people wrote to each other: read from the member role up (Samen.Transformers.SuiteReadRights)
        samen do
          read_role(:member)
        end

        resource do
          description(
            "One email received in a connected mailbox or sent from it, shown with the person or company it was exchanged with. Samen.Mailbox.Sync writes it and no person does. Reads need the member role in the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_mail_message")
          repo(unquote(repo))
        end

        attributes do
          attribute(:direction, :atom,
            public?: true,
            allow_nil?: false,
            default: :inbound,
            constraints: [one_of: [:inbound, :outbound]],
            description: "Whether the email arrived in the mailbox, inbound, or was sent from it, outbound."
          )

          # The provider's own immutable message id — the idempotency/dedupe key.
          # Bounded identifier, not PII.
          attribute(:external_id, :string, public?: true,
            description: "The mail provider's own id of the message. An id that is already recorded in the organization is not recorded again."
          )

          # SHA-256 of the provider thread id / RFC-5322 reference — non-reversible,
          # so a Message-ID embedding an address cannot land in a plain column.
          attribute(:thread_key, :string, public?: true,
            description: "Fingerprint of the thread the provider put the message in, or of the message itself without one; the provider's own id cannot be read from it."
          )

          # The provider's timestamp: when the message was sent or received, on THEIR clock.
          attribute(:occurred_at, :utc_datetime, public?: true,
            description: "When the email was sent or received by the provider's clock; the time of recording if the provider gives none."
          )

          # When this row was written, on OUR clock, to the microsecond. Reply detection
          # (`Samen.Sequences.MailboxReplyCheck`) compares this with the enrollment's
          # cutoff, server clock against server clock: a reply synced late, or stamped by
          # a provider clock ahead of ours, still lands on the right side of a resume.
          create_timestamp(:ingested_at, type: :utc_datetime_usec, public?: true,
            description: "When Samen recorded the email, by its own clock. Whether somebody answered an outreach sequence is decided with this time."
          )

          # The generic CRM-agnostic object-ref anchor (ADR-041 §6.1 shape).
          attribute(:subject_key, :string, public?: true,
            description: "Kind of record the email is shown with: crm.person or, when no person has the address, crm.company. Empty when neither was found."
          )
          attribute(:subject_id, :uuid, public?: true,
            description: "Id of the record the email is shown with, of the kind named by subject_key; empty when none was found."
          )

          # Secondary anchor: a person-anchored message also shows on the company
          # timeline. Plain uuid, no FK (the Mailbox scope mounts independently).
          attribute(:company_id, :uuid, public?: true,
            description: "Id of the company the email is shown with as well, found through the person or the domain of the address; empty for none."
          )
        end

        pii do
          vault(:pii_body)
          vault(:pii_email)
          # Scalar PII, pii_ column prefix: pii_<abbrev>_subject / _body / _counterparty_address.
          pii_attribute(:subject, :string, vault: :pii_body,
            description: "Subject line of the email; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          pii_attribute(:body, :string, vault: :pii_body,
            description: "Text of the email; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          pii_attribute(:counterparty_address, :string, vault: :pii_email,
            description: "Address of the other side: the sender of a received email, the first recipient of a sent one; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          reveal(:reveal_mail_message)
        end

        relationships do
          belongs_to :connection, unquote(connection_mod) do
            description("The connected mailbox the email came through.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          # The grant is checked for the actor that RUNS the action, never for an id the caller names: a
          # caller-supplied `actor_id` let any actor ride another person's grant. No actor, no grant.
          action :reveal_mail_message, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :body})
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # Written ONLY by `Samen.Mailbox.Sync`, which runs every write as an `authorize?: false` call: no person, role
          # or surface creates, edits or deletes a mailbox row (the `File.promote` / `ApiKey.mark_used` precedent).
          policy action_type([:create, :update, :destroy]) do
            forbid_if(always())
          end

          policy action(:reveal_mail_message) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end
end
