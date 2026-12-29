defmodule Samen.Scopes.Outreach.Blueprint do
  @moduledoc false
  # Resource-definition macros for the **Outreach** scope (ADR-004 blueprint; ADR-061 §9): emails that a workflow sends to the app's contacts.
  #
  # Objects: `sequence · enrollment · step_send`. None of the three carries PII. A `Sequence` is the door through which members enroll contacts
  # in a workflow (`Samen.Sequences.Door`). A `StepSend` is one email and what became of it (`Samen.Automation.EmailWorker`). An `Enrollment`
  # is a contact who went through a sequence before workflows sent its emails: a record of the past that nothing changes any more.
  #
  # ## Independent of CRM (no FK, mirrors the Mailbox precedent)
  #
  # `person_id` is a plain `:uuid` attribute, NOT an Ash relationship into the CRM scope's `Person` resource, so this scope mounts
  # independently of CRM. Every read that touches `person_id` is bounded by an explicit `org_id` filter.
  #
  # ## Fail-honest (ADR-014 §3)
  #
  # An email is `:delivered` only when the app's mail provider accepted it. One that cannot be sent as it should be is `:blocked` with the
  # reason, and the run does not pass its step. A contact who may not be mailed is `:suppressed`, and the run ends.

  @doc false
  def links, do: [enrollment: [:sequence], step_send: [:enrollment]]

  @doc false
  def mount, do: {:__outreach__, sequence: :sequence, enrollment: :enrollment, step_send: :step_send, contact: {:crm, :person}}

  # ---------------------------------------------------------------------------
  # Sequence — the door to a workflow that sends emails. Org-scoped. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_sequence(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Outreach.Sequence — a workflow that members may enroll contacts in (`Samen.Sequences.Door`). It names the workflow, which sends the
        emails. Org-scoped; an admin writes it.

        `steps` holds the emails of a sequence from before its workflow, for the enrollments that got them. Nothing reads it to send, and
        nothing writes it.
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
            "A workflow that sends emails, as something a contact can be enrolled in. Creating and changing one needs the admin role, enrolling a contact in it the member role; reads need the viewer role in the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_sequence")
          repo(unquote(repo))
        end

        attributes do
          attribute(:name, :string, public?: true, allow_nil?: false,
            description: "Name of the sequence, required."
          )

          attribute(:status, :atom,
            public?: true,
            default: :draft,
            constraints: [one_of: [:draft, :active, :archived]],
            description: "Whether members may enroll contacts: they may while it is active, and not while it is draft, the default, or archived."
          )

          attribute(:steps, {:array, :map}, public?: true, writable?: false, default: [],
            description: "The emails of a sequence from before its workflow, for its enrollments: each with subject, body and delay_hours. Empty for every other one."
          )

          # Written by `:hand_over` only.
          attribute(:workflow_id, :uuid, public?: true, writable?: false,
            description: "Id of the workflow that sends the emails: enrolling a contact starts a run of it. Empty when there is none, and then no contact can be enrolled."
          )
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          # Enroll a contact in the workflow of this sequence (`Samen.Sequences.Door`). The row itself is not changed.
          update :enroll_person do
            accept([])
            require_atomic?(false)
            argument(:person_id, :uuid, allow_nil?: false)
            change(Samen.Sequences.Door)
          end

          # Internal-only: the row becomes the door to a workflow (`Samen.Sequences.Door`).
          update :hand_over do
            accept([])
            require_atomic?(false)
            argument(:workflow_id, :uuid, allow_nil?: false)

            change(fn changeset, _ctx ->
              Ash.Changeset.force_change_attribute(changeset, :workflow_id, Ash.Changeset.get_argument(changeset, :workflow_id))
            end)
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action(:hand_over) do
            forbid_if(always())
          end

          policy action(:enroll_person) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
            authorize_if(always())
          end

          policy action([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Enrollment — a contact who went through a sequence before workflows sent its emails. Org-scoped, never changed. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_enrollment(module, otp_app, domain, repo, abbrev, sequence_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Outreach.Enrollment — a contact who went through a sequence before workflows sent its emails, with where they stopped. A record of the
        past: no action makes or changes one, and an admin may delete it. `person_id` is a plain opaque uuid (no FK).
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
            "One contact who went through the emails of a sequence before workflows sent them. A record of the past: an admin may only delete it, and reads need the viewer role in the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_enrollment")
          repo(unquote(repo))
        end

        attributes do
          attribute(:person_id, :uuid, public?: true, writable?: false, allow_nil?: false,
            description: "Id of the contact who got the emails, the id of a person row in the app's contacts."
          )

          attribute(:status, :atom,
            public?: true,
            writable?: false,
            default: :active,
            constraints: [one_of: [:active, :paused, :completed, :stopped, :blocked]],
            description: "How it ended: completed after the last email, stopped by a person or because the contact may not be mailed."
          )

          attribute(:current_step, :integer, public?: true, writable?: false, default: 0, allow_nil?: false,
            description: "Position in the sequence of the email that would have come next, counted from 0."
          )
          attribute(:next_send_at, :utc_datetime, public?: true, writable?: false,
            description: "When the next email would have been due; empty for an enrollment that has ended."
          )

          attribute(:paused_reason, :atom,
            public?: true,
            writable?: false,
            constraints: [one_of: [:replied, :suppressed, :manual]],
            description: "Why it was paused or stopped: replied when the contact answered, manual when a person did it, suppressed when the address was on the suppression list."
          )

          attribute(:enrolled_at, :utc_datetime_usec, public?: true, writable?: false,
            description: "When the contact was enrolled."
          )
          attribute(:completed_at, :utc_datetime, public?: true, writable?: false,
            description: "When the last email was done; empty for a stopped enrollment."
          )
          attribute(:reply_cutoff_at, :utc_datetime_usec, public?: true, writable?: false,
            description: "Since when an answer of the contact counted: the time of the enrollment, or of the last time it was resumed."
          )
        end

        relationships do
          belongs_to :sequence, unquote(sequence_mod) do
            description("The sequence whose emails the contact got.")
            public?(true)
            attribute_type(:uuid)
            attribute_writable?(false)
            allow_nil?(false)
          end
        end

        actions do
          defaults([:read, :destroy])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type(:destroy) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # StepSend — one step's send outcome (queued/handed_to_provider/delivered/blocked/suppressed/
  # failed/skipped). Org-scoped, system-written only. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_step_send(module, otp_app, domain, repo, abbrev, enrollment_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Outreach.StepSend — one email to a contact and what became of it (spec §I2). Written
        `:queued` in the move that takes a workflow run to its `email` step, resolved by
        `Samen.Automation.EmailWorker` to exactly one of `:delivered | :blocked |
        :suppressed | :failed | :skipped` — NEVER `:delivered` unless a
        configured C2 adapter genuinely returned `{:ok, _}` (ADR-014 §3
        Invariant D1, carried here unchanged). Org-scoped; system-written only
        (tenant plane can READ its own send history, never write it directly).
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
            "One email of a workflow to one contact, and what became of it. The framework writes it; an admin may only delete it, and reads need the viewer role in the actor's own organization."
          )
        end

        meaning do
          field(:custom, unused: true)
        end

        postgres do
          table("#{unquote(abbrev)}_step_send")
          repo(unquote(repo))
        end

        attributes do
          attribute(:step_index, :integer, public?: true, allow_nil?: false,
            description: "Position of the email's step in the workflow, counted from 0; for an email of an enrollment, its position in the sequence."
          )

          # `:handed_to_provider`: a worker took it, and the provider's answer is not stored yet (`Samen.Delivery.Claim`).
          attribute(:status, :atom,
            public?: true,
            default: :queued,
            constraints: [one_of: [:queued, :handed_to_provider, :delivered, :blocked, :suppressed, :failed, :skipped]],
            description: "What became of the email: queued, handed_to_provider while the answer is awaited, delivered once the mail provider accepted it, blocked, suppressed when the contact may not be mailed, skipped when it was no longer due, or failed when its fate is not known."
          )

          # Why it is blocked, suppressed or failed.
          attribute(:reason, :atom, public?: true, constraints: [one_of: Samen.Sequences.reasons()],
            description: "Why the email is blocked, suppressed or failed; empty otherwise."
          )
          attribute(:queued_at, :utc_datetime, public?: true,
            description: "When the email was last put in line to be sent."
          )
          # When a worker took it, before it called the provider (`Samen.Delivery.Claim`).
          attribute(:taken_at, :utc_datetime, public?: true,
            description: "When a worker took the email, just before it called the mail provider; empty before that."
          )
          attribute(:sent_at, :utc_datetime, public?: true,
            description: "When the mail provider accepted the email; empty unless it did."
          )
          attribute(:provider_message_id, :string, public?: true,
            description: "The mail provider's own id of the accepted email, empty when it gave none."
          )
          attribute(:custom, :map, public?: false,
            description: "Not used and always empty: only the framework writes the row, and no action takes extra fields for it."
          )

          # The run, the number of the move that led to its step, and the contact. Empty for an email of an enrollment.
          attribute(:run_id, :uuid, public?: true,
            description: "Id of the workflow run the email belongs to; empty for an email of an enrollment."
          )
          attribute(:visit, :integer, public?: true,
            description: "Number of the move that led the workflow run to this email's step, so that a step reached twice sends twice; empty for an email of an enrollment."
          )
          attribute(:person_id, :uuid, public?: true,
            description: "Id of the contact the email of a workflow run goes to; empty for an email of an enrollment, which names the contact itself."
          )
        end

        relationships do
          # Empty for an email of a workflow run.
          belongs_to :enrollment, unquote(enrollment_mod) do
            description("The enrollment the email belongs to, empty for an email of a workflow run; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
          end
        end

        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:enrollment]})
        end

        actions do
          defaults([:read, :destroy])

          # Internal-only: the email of a step a workflow run has moved to (`Samen.Automation.EmailWorker`).
          create :queue_of_run do
            accept([:org_id, :run_id, :visit, :person_id, :step_index])
            validate(present([:run_id, :visit, :person_id]))
            change(set_attribute(:status, :queued))
            change(fn changeset, _ctx -> Ash.Changeset.force_change_attribute(changeset, :queued_at, DateTime.utc_now() |> DateTime.truncate(:second)) end)
          end
        end

        policies do
          # Internal-only: `Samen.Automation.EmailWorker` runs it as an `authorize?: false` call. No actor may queue an email.
          policy action(:queue_of_run) do
            forbid_if(always())
          end

          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type(:destroy) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end
end
