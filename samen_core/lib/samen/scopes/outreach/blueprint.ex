defmodule Samen.Scopes.Outreach.Blueprint do
  @moduledoc false
  # Resource-definition macros for the **Outreach** scope (spec §I2, T75; ADR-004
  # blueprint) — "CRM sequences actually send". This is a genuinely NEW capability,
  # not a resurfacing: today's Marketing scope (ADR-011) covers single-blast
  # campaigns; Outreach adds tenant-defined MULTI-STEP sequences that enroll a CRM
  # contact and progress them through timed steps, sending through the SAME C2
  # delivery chokepoint the rest of the platform uses (`Samen.Delivery.Chokepoint`,
  # T28) — never a parallel send path.
  #
  # Objects: `sequence · enrollment · step_send`. NONE of the three carry PII: a
  # `Sequence`'s `steps` are tenant-AUTHORED template config (subject/body strings a
  # human wrote, not subject data — same non-PII posture as `Marketing.Template`);
  # an `Enrollment.person_id` is an OPAQUE reference to a CRM contact (the same
  # "plain uuid, no FK" posture `Samen.Scopes.Mailbox.MailMessage.company_id` uses),
  # never the identity data itself; a `StepSend` carries only bounded ids/enums.
  #
  # ## Independent of CRM (no FK, mirrors the Mailbox precedent)
  #
  # `Enrollment.person_id` is a plain `:uuid` attribute, NOT an Ash relationship
  # into the CRM scope's `Person` resource. This scope therefore mounts
  # independently of CRM (exactly like `Samen.Scopes.Mailbox` mounts independently
  # of it) — a host without CRM can still run sequences against whatever contact
  # ids it supplies; a host WITH CRM enrolls real `Person` ids. Org-pinning for
  # every read that touches `person_id` is enforced by explicit `org_id` filters in
  # application code (`Samen.Sequences`), never by relationship traversal.
  #
  # ## Sends ONLY through the C2 chokepoint (never a parallel path)
  #
  # A due step is queued (`StepSend`, `status: :queued`) and handed to
  # `Samen.Sequences.SendWorker`, which builds a token-only `Samen.Delivery.Message`
  # and calls `Samen.Delivery.Chokepoint.send/2` — the SAME single chokepoint
  # `Samen.Scopes.Marketing.SendWorker` / `Samen.Delivery.Lifecycle.EmailWorker` /
  # `Samen.Delivery.AuthMailer` route through (T28's anti-tautology grep for
  # `.deliver(` outside the chokepoint covers this module too: it never calls an
  # adapter directly). Suppression is therefore enforced by the SAME
  # `Samen.Delivery.Chokepoint.suppressed?/2` net every other send family uses —
  # Outreach does not invent its own suppression list.
  #
  # ## Reply-detection pause — reads the EXISTING T74 Mailbox seam, never a third
  # inbound path
  #
  # `Samen.Sequences.ReplyCheck` is a host-injectable check
  # (`config :samen_core, Samen.Sequences.ReplyCheck, module: ...`), mirroring the
  # Chokepoint's own `suppression_module` seam: unwired degrades to `{:ok, false}`
  # (never auto-pauses — the honest "no reply source configured" absence), a
  # RAISING check fails CLOSED on the SEND side (the step is retried later rather
  # than fired without knowing whether a reply already arrived).
  # `Samen.Sequences.MailboxReplyCheck` is the real, production implementation:
  # it queries the ALREADY-SHIPPED `Samen.Mailbox.MailMessage`-shaped resource
  # (`subject_key == "crm.person" and subject_id == person_id and direction ==
  # :inbound`, org-pinned) — the SAME generic object-ref anchor the T74 Mailbox
  # sync engine writes. No new inbound ingestion mechanism is introduced anywhere
  # in this scope.
  #
  # ## Fail-honest scheduling (mirrors Reminder/Escalation, ADR-039 §5.9)
  #
  # `Enrollment` carries an AshOban `:sequence_step_due` trigger (queue
  # `:automation_timers`, `scheduler_cron("* * * * *")`, explicit — mirrors
  # `Automation.Reminder`'s `:reminder_due` trigger line for line). A step that
  # cannot actually be sent (`{:error, :adapter_unconfigured}` — no ESP wired,
  # ADR-014 §3) is recorded `StepSend.status == :blocked` and the enrollment's
  # `current_step` is NEVER advanced past it — a blocked step retries, it is never
  # silently treated as delivered. A suppressed recipient's `StepSend.status ==
  # :suppressed` and the enrollment transitions to `:stopped` PERMANENTLY (spec
  # I2 done-criterion 3).

  @doc false
  def links, do: [enrollment: [:sequence, :step_send], step_send: [:enrollment]]

  @doc false
  def mount, do: {:__outreach__, sequence: :sequence, enrollment: :enrollment, step_send: :step_send, contact: {:crm, :person}}

  # ---------------------------------------------------------------------------
  # Sequence — tenant-authored multi-step outreach definition. Org-scoped. No PII
  # (steps are tenant-authored template config, not subject data).
  # ---------------------------------------------------------------------------
  defmacro define_sequence(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Outreach.Sequence — a tenant-defined multi-step outreach sequence (spec
        §I2). `steps` is a bounded, ordered jsonb list of
        `%{"delay_hours" => non_neg_integer, "subject" => string, "body" =>
        string}` maps — tenant-authored template config, not PII (same posture as
        `Marketing.Template`). Validated + normalized at write time by
        `Samen.Sequences.ValidateSteps`. Org-scoped. Admin-gated writes.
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
            "A series of emails sent to a contact one after another, with a wait before each. Creating and changing one needs the admin role, enrolling a contact in it the member role; reads need the viewer role in the actor's own organization."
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
            description: "How the sequence is marked: draft, the default; active, the only one contacts can be enrolled in; archived, which sends nothing more. A sequence with a workflow is active while members may enroll."
          )

          attribute(:steps, {:array, :map}, public?: true, default: [],
            description: "The emails in order, at most 50. Each has a subject, a body, and delay_hours: how long to wait after the email before it, or after the enrollment for the first one."
          )

          # The workflow that sends these emails (ADR-061 §9). A contact who is enrolled then starts a run of it, and no new enrollment is
          # made. Written by `:hand_over` only.
          attribute(:workflow_id, :uuid, public?: true, writable?: false,
            description: "Id of the workflow that sends these emails now; empty while the sequence sends them itself. With one, enrolling a contact starts a run of the workflow and makes no enrollment."
          )
        end

        changes do
          change(Samen.Sequences.ValidateSteps)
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

          # Internal-only: from now on the workflow sends these emails (`Samen.Sequences.Convert`, `Samen.Sequences.Door`).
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

          # A member may enroll a contact, as `Enrollment.:enroll` lets them.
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
  # Enrollment — one CRM contact's membership in a Sequence. Org-scoped. No PII
  # (`person_id` is an opaque reference, never the identity data itself).
  # ---------------------------------------------------------------------------
  defmacro define_enrollment(module, otp_app, domain, repo, abbrev, sequence_mod, step_send_mod) do
    resolved = Macro.expand(module, __CALLER__)
    # a queued job holds the name of its worker, so an adopted suite keeps the names of the app's own mount
    stored = Samen.Suite.Names.stored(resolved)
    scheduler_mod = Module.concat(stored, SequenceStepDueScheduler)
    worker_mod = Module.concat(stored, SequenceStepDueWorker)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        Outreach.Enrollment — one CRM contact's membership in a `Sequence` (spec
        §I2). `person_id` is a plain opaque uuid (no FK — mirrors
        `Samen.Scopes.Mailbox.MailMessage.company_id`'s "the scope mounts
        independently" posture). `current_step` points at the step NOT YET
        confirmed sent; it only advances on a genuine `{:ok, receipt}` from the
        C2 chokepoint (`Samen.Sequences.advance/2`) — a blocked/failed
        step never fakes progress. `status :stopped` is PERMANENT (suppression);
        `status :paused` with `paused_reason :replied` is the reply-detection
        pause (spec I2 done-criterion 2).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [AshOban],
          abbrev: unquote(abbrev)

        resource do
          description(
            "One contact going through the emails of a sequence, with the step reached and when the next one is due. Enrolling, pausing and stopping need the member role; reads need the viewer role in the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_enrollment")
          repo(unquote(repo))
        end

        attributes do
          attribute(:person_id, :uuid, public?: true, allow_nil?: false,
            description: "Id of the contact who gets the emails, the id of a person row in the app's contacts."
          )

          # T75 fix round MED-5: `:blocked` is a VISIBLE, honest status — a step
          # that could not be sent because no ESP adapter is configured
          # (ADR-014 §3 `:adapter_unconfigured`) surfaces here, not as
          # indistinguishable-from-healthy `:active`. `:blocked` is STILL
          # due-scan-eligible (the AshOban `where` below includes it) so it
          # self-recovers the instant an operator wires an adapter — no manual
          # "unblock" action needed; a successful send's `advance/2`
          # sets `:active`/`:completed` regardless of the prior
          # status.
          attribute(:status, :atom,
            public?: true,
            default: :active,
            constraints: [one_of: [:active, :paused, :completed, :stopped, :blocked]],
            description: "How it stands: active; paused, also when its sequence is archived; blocked while no email can be sent, which is tried again by itself; completed after the last step; stopped for good, by a person or because the contact may not be mailed."
          )

          attribute(:current_step, :integer, public?: true, default: 0, allow_nil?: false,
            description: "Position in the sequence of the email that comes next, counted from 0. It goes up when the mail provider took the email or a person says to go on."
          )
          attribute(:next_send_at, :utc_datetime, public?: true,
            description: "When the enrollment is looked at next: the next email is sent then, or a failed attempt made again. Empty when nothing is due."
          )

          attribute(:paused_reason, :atom,
            public?: true,
            constraints: [one_of: [:replied, :suppressed, :manual]],
            description: "Why it is paused or stopped: replied when the contact answered, manual when a person paused it or archived its sequence, suppressed when the address is on the suppression list. A paused one without a reason asks a person whether to go on or send again."
          )

          # Microseconds, like `reply_cutoff_at`: both bound the reply check.
          attribute(:enrolled_at, :utc_datetime_usec, public?: true,
            description: "When the contact was enrolled. It never changes, and an answer sent before it does not count as a reply."
          )
          attribute(:completed_at, :utc_datetime, public?: true,
            description: "When the last step was done; empty before that and for a stopped enrollment."
          )

          # T75 fix round MED-4: the reply-detection cutoff. Distinct from
          # `enrolled_at` (a permanent fact, never updated): `:resume` bumps
          # THIS to "now" so a reply that correctly paused the enrollment does
          # not immediately re-pause it on the very next scan after resume —
          # only a NEW reply (after the resume) does. `Samen.Sequences.handle_due/3`
          # reads THIS field for "ingested after the cutoff" and `enrolled_at` only as
          # the "sent after the enrollment began" floor. Microseconds, so a resume in the
          # same second as the reply it follows does not re-pause on that reply.
          attribute(:reply_cutoff_at, :utc_datetime_usec, public?: true,
            description: "A reply recorded after this time pauses the enrollment. It starts as the time of the enrollment, and resuming sets it to now, so an answer that is already known does not pause it again."
          )
        end

        relationships do
          belongs_to :sequence, unquote(sequence_mod) do
            description("The sequence whose emails the contact gets; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end
        end

        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:sequence]})
        end

        actions do
          defaults([:read, :destroy])

          # Tenant-facing enroll. Computes the initial current_step/status/
          # next_send_at from the Sequence's own steps (Samen.Sequences.initial_state/1)
          # — a sequence with zero steps enrolls straight to :completed (honest: there
          # was nothing to send).
          create :enroll do
            accept([:org_id, :sequence_id, :person_id])

            change(fn changeset, _ctx ->
              sequence_id = Ash.Changeset.get_attribute(changeset, :sequence_id)
              org_id = Ash.Changeset.get_attribute(changeset, :org_id)

              case Samen.Sequences.fetch(unquote(sequence_mod), sequence_id, org_id) do
                {:ok, %{workflow_id: workflow_id}} when not is_nil(workflow_id) ->
                  Ash.Changeset.add_error(changeset,
                    field: :sequence_id,
                    message: "a workflow sends the emails of this sequence now: enroll the contact with `:enroll_person` of the sequence"
                  )

                {:ok, sequence} ->
                  if message = Samen.Sequences.not_active(sequence),
                    do: Ash.Changeset.add_error(changeset, field: :sequence_id, message: message),
                    else: Ash.Changeset.change_attributes(changeset, Samen.Sequences.initial_state(sequence))

                {:error, _reason} ->
                  Ash.Changeset.add_error(changeset,
                    field: :sequence_id,
                    message: "sequence not found for this org — enrollment refused"
                  )
              end
            end)
          end

          update :pause do
            accept([:paused_reason])
            require_atomic?(false)

            change(set_attribute(:status, :paused))
            change(set_attribute(:next_send_at, nil))

            change(fn changeset, _ctx ->
              case Ash.Changeset.get_argument_or_attribute(changeset, :paused_reason) do
                nil -> Ash.Changeset.force_change_attribute(changeset, :paused_reason, :manual)
                _ -> changeset
              end
            end)
          end

          # Only a paused enrollment goes on. A stopped one has ended: its contact may not be mailed, or a person stopped it.
          update :resume do
            accept([])
            require_atomic?(false)
            change(filter(expr(^ref(:status) == :paused)))
            change(set_attribute(:status, :active))
            change(set_attribute(:paused_reason, nil))

            # T75 fix round MED-4: bump BOTH next_send_at (retry immediately)
            # AND reply_cutoff_at (to "now") — without the latter, the SAME
            # stale reply that (correctly) paused this enrollment would
            # re-pause it on the very next scan, making :resume a permanent
            # no-op for a reply-paused enrollment.
            change(fn changeset, _ctx ->
              now = DateTime.utc_now()

              changeset
              |> Ash.Changeset.force_change_attribute(:next_send_at, DateTime.truncate(now, :second))
              |> Ash.Changeset.force_change_attribute(:reply_cutoff_at, now)
            end)

            # An archived sequence sends nothing: its enrollments wait until it is active again.
            change(fn changeset, _ctx -> Samen.Sequences.unless_archived(changeset, unquote(sequence_mod)) end)
          end

          update :stop do
            accept([:paused_reason])
            require_atomic?(false)
            change(set_attribute(:status, :stopped))
            change(set_attribute(:next_send_at, nil))
          end

          # A person's answer about an email whose fate is not known (`Samen.Sequences.ask/1`): leave it and go on to the next
          # step, or send it once more, as a new email.
          update :go_on do
            accept([])
            require_atomic?(false)
            change({Samen.Sequences.Answer, answer: :go_on})
          end

          update :send_again do
            accept([])
            require_atomic?(false)
            change({Samen.Sequences.Answer, answer: :send_again})
          end

          # Internal cross-org system read used ONLY by the AshOban
          # :sequence_step_due scheduler (bypass-authorized below).
          read :due_scan do
            pagination(keyset?: true, required?: false)
            prepare({Samen.Jobs.OverdueHold, due: :next_send_at})
          end

          # The operator's answer to an enrolment held as overdue (`Samen.Jobs.Overdue`). No actor runs them.
          update :release_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :next_send_at, release: true})
          end

          update :drop_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :next_send_at})
            change(set_attribute(:status, :stopped))
            change(set_attribute(:next_send_at, nil))
          end

          # System maintenance action driven by the :sequence_step_due AshOban
          # trigger — reply-check, then either pauses on reply or queues the due
          # step's StepSend + enqueues Samen.Sequences.SendWorker.
          update :advance_due do
            accept([])
            require_atomic?(false)

            change(fn changeset, _ctx ->
              changeset
              |> Ash.Changeset.filter({:status, [in: [:active, :blocked]]})
              |> Ash.Changeset.after_action(fn _changeset, result ->
                # The row as it is now, held until this transaction ends. The scan's record need not carry its organization.
                {:ok, %{org_id: org_id}} = Samen.Sequences.fetch_by_id(unquote(module), result.id)
                enrollment = Samen.Sequences.lock(Samen.Sequences.Mount.of(unquote(module)), result.id, org_id)

                if enrollment && enrollment.status in [:active, :blocked] do
                  Samen.Sequences.handle_due(enrollment, unquote(sequence_mod), unquote(step_send_mod))
                end

                {:ok, result}
              end)
            end)
          end

          # Internal-only state setter — the ONE write path
          # `Samen.Sequences.transition/2` uses for every automated transition
          # (reply-pause, retry-backoff, delivered/suppressed/blocked outcomes).
          # Never tenant-writable (bypass-only policy below).
          update :system_advance do
            accept([:status, :paused_reason, :current_step, :next_send_at, :completed_at])
            require_atomic?(false)
          end
        end

        oban do
          triggers do
            trigger :sequence_step_due do
              action(:advance_due)
              queue(:automation_timers)
              scheduler_cron("* * * * *")
              scheduler_module_name(unquote(scheduler_mod))
              worker_module_name(unquote(worker_mod))
              read_action(:due_scan)
              worker_read_action(:due_scan)
              stream_with(:full_read)
              actor_persister(:none)
              max_attempts(3)

              # T75 fix round MED-5: `:blocked` is ALSO due-scan-eligible (not
              # just `:active`) — an enrollment made honestly `:blocked` by a
              # missing ESP adapter still gets re-considered on its watchdog/
              # retry cadence, so it self-recovers the instant one is wired.
              where(
                expr(
                  ^ref(:status) in [:active, :blocked] and not is_nil(^ref(:next_send_at)) and
                    ^ref(:next_send_at) <= now()
                )
              )
            end
          end
        end

        policies do
          # The worker's own two actions: the AshOban `:sequence_step_due` trigger scans every org (`:due_scan`, a read
          # with no org filter) and advances what is due (`:advance_due`). It runs with no actor and says so
          # (`AshOban.Checks.AshObanInteraction`); an actor of any role, an owner included, is refused below.
          bypass action([:advance_due, :due_scan]) do
            authorize_if(AshOban.Checks.AshObanInteraction)
          end

          # Nothing an actor may run: the cross-org worker actions (above, when they are not the worker's) and the
          # internal state setter `Samen.Sequences.transition/2` runs as an `authorize?: false` call (the
          # `ApiKey.mark_used` / `File.promote` precedent).
          policy action([:advance_due, :due_scan, :system_advance, :release_held, :drop_held]) do
            forbid_if(always())
          end

          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # Member-or-above, like every other CRM/Work write: an enrollment is a send decision (it starts a
          # sequence's emails to a contact), so a `:viewer` may read the list but not change it.
          policy action([:enroll, :pause, :resume, :stop, :go_on, :send_again]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
            authorize_if(always())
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
        Outreach.StepSend — the honest per-step send outcome (spec §I2). Created
        `:queued` by `Enrollment`'s `:advance_due` action, resolved by
        `Samen.Sequences.SendWorker` to exactly one of `:delivered | :blocked |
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
            "One email of a sequence to one contact, and what became of it. The framework writes it; an admin may only delete it, and reads need the viewer role in the actor's own organization."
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
            description: "Position in the sequence of the email, counted from 0; for an email of a workflow, the position of its step there."
          )

          # `:handed_to_provider`: a worker took it, and the provider's answer is not stored yet. The name is on purpose one that a release
          # without the claim does not know: it cannot load the row, and so it does not send the email a second time after a rollback.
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

          # An email of a workflow run instead of an enrollment: the run, the number of the move that led to its step, and the contact.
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

          # Internal-only: created by Enrollment's :advance_due action.
          create :queue do
            accept([:org_id, :enrollment_id, :step_index])
            validate(present(:enrollment_id))
            change(set_attribute(:status, :queued))
            change(fn changeset, _ctx -> Ash.Changeset.force_change_attribute(changeset, :queued_at, DateTime.utc_now() |> DateTime.truncate(:second)) end)
          end

          # Internal-only: the email of a step a workflow run has moved to (`Samen.Automation.EmailWorker`).
          create :queue_of_run do
            accept([:org_id, :run_id, :visit, :person_id, :step_index])
            validate(present([:run_id, :visit, :person_id]))
            change(set_attribute(:status, :queued))
            change(fn changeset, _ctx -> Ash.Changeset.force_change_attribute(changeset, :queued_at, DateTime.utc_now() |> DateTime.truncate(:second)) end)
          end

          # Internal-only: the scan queues an email that waits, under its own id. What a worker does to a row it writes through
          # `Samen.Delivery.Claim`.
          update :requeue do
            accept([])
            require_atomic?(false)
            change(set_attribute(:status, :queued))
            change(set_attribute(:reason, nil))

            change(fn changeset, _ctx ->
              Ash.Changeset.force_change_attribute(
                changeset,
                :queued_at,
                DateTime.utc_now() |> DateTime.truncate(:second)
              )
            end)
          end
        end

        policies do
          # Internal-only: `Samen.Sequences` and `Samen.Sequences.SendWorker` run these as `authorize?: false` calls.
          # No actor may queue or requeue a send (the `ApiKey.mark_used` / `File.promote` precedent).
          policy action([:queue, :queue_of_run, :requeue]) do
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
