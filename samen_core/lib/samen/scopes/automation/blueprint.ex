defmodule Samen.Scopes.Automation.Blueprint do
  @moduledoc false
  # Resource-definition macro for the Automation scope (ADR-039 §3.1; ADR-004 blueprint).
  #
  # Object: `workflow` — the E1 rule definition. Org-scoped. NO PII by schema: every
  # column is a bounded id / enum / timestamp / name / bounded jsonb of ids+enums+names.
  # A workflow **cannot** store a subject attribute value (conditions/actions/webhook
  # includes all pass the write-time eligibility oracle, `Samen.Automation.NonPiiPredicates`)
  # and the run pipeline carries ids/names only — so automation, the surface class that
  # most easily leaks PII, is governed by construction (INV-1).
  #
  # ## Kill-switch columns (ADR-039 §8.4 — carried from day one)
  #
  # `disabled_by_operator_at` + `disabled_reason` ship in T39 even though the operator
  # UI is T42: dispatch honors them from the first run, so T42 delivers surfaces without
  # a migration. Two independent switches — tenant pause (`status: :paused`) and operator
  # kill (`disabled_by_operator_at`) — both gate dispatch (`status == :active AND
  # disabled_by_operator_at IS NULL`).
  #
  # ## Schedule scan (ADR-039 §4.1(2))
  #
  # ONE AshOban trigger on the resource itself (`:schedule_scan`, explicit
  # `scheduler_cron "* * * * *"`): the where-clause selects active schedule workflows
  # whose `next_fire_at <= now()`, runs `:dispatch_due` (enqueue + advance) per record.
  # Tenant cron is runtime data, so this single `next_fire_at` scan is the
  # plain-Oban-compatible shape (not compile-time triggers per rule).
  #
  # ## T41 additions — Reminder (E4) + Escalation (E5)
  #
  # `define_reminder/5` and `define_escalation/5` (ADR-039 §6/§7) ship the same
  # library-authored-blueprint convention: a host materializes each with one macro
  # call. `Reminder` is a plain-enum lifecycle (`scheduled -> sent | cancelled`);
  # `Escalation` is AshStateMachine-driven (`open -> escalating -> resolved |
  # exhausted | cancelled`) — ADR-037 §5.8's OTHER targeted new-resource use
  # alongside the E8 Run log. Both carry an AshOban due-scan trigger on queue
  # `:automation_timers` (distinct from Workflow's `:automation` queue — timer
  # fan-out is a different load shape than rule dispatch).

  # ---------------------------------------------------------------------------
  # Workflow — the E1 rule definition. Org-scoped. No PII by schema.
  # ---------------------------------------------------------------------------
  defmacro define_workflow(module, otp_app, domain, repo, abbrev) do
    # Stable AshOban worker/scheduler module names derived from the host resource
    # module (required so renaming the trigger never leaves dangling jobs). A queued job holds the
    # name of its worker, so an adopted suite keeps the names of the app's own mount.
    resolved = module |> Macro.expand(__CALLER__) |> Samen.Suite.Names.stored()
    scheduler_mod = Module.concat(resolved, ScheduleScanScheduler)
    worker_mod = Module.concat(resolved, ScheduleScanWorker)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        Automation.Workflow — a tenant-definable automation (ADR-039 §3.1/§4). A
        trigger (`resource_event | schedule | manual`) → condition AND-gate → ordered
        actions. Org-scoped; runs execute as `owner_id` on the tenant plane. No PII by
        schema — conditions/actions key ONLY off condition-eligible attributes
        (enforced at write by `Samen.Automation.NonPiiPredicates`).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [AshOban],
          keyset_sort: :name,
          abbrev: unquote(abbrev)

        postgres do
          table("#{unquote(abbrev)}_workflow")
          repo(unquote(repo))
        end

        resource do
          description("A workflow of the organization: what starts it, the conditions it checks and the steps it takes. Its runs act with the rights of its owner.")
        end

        attributes do
          attribute(:name, :string, public?: true, allow_nil?: false,
            description: "What the people of the organization call the workflow; required."
          )

          attribute(:status, :atom,
            public?: true,
            default: :draft,
            constraints: [one_of: [:draft, :active, :paused]],
            description: "Whether the workflow may run: a draft and a paused workflow start nothing, an active one does. The operator's stop is separate."
          )

          attribute(:trigger_kind, :atom,
            public?: true,
            default: :resource_event,
            constraints: [one_of: [:resource_event, :schedule, :manual]],
            description: "What starts the workflow: an event on a record, a time schedule, or a person by hand."
          )

          # The catalog identity (fully-qualified resource module string) of the
          # trigger source. Bounded metadata, not subject data.
          attribute(:resource_key, :string, public?: true,
            description: "The kind of record the workflow is about, as the full name of its resource module; empty when it is about none."
          )

          # resource_event only.
          attribute(:event, :atom,
            public?: true,
            constraints: [one_of: [:created, :updated, :destroyed]],
            description: "Which change of a record starts the workflow; set only when an event starts it."
          )

          # schedule only.
          attribute(:schedule_cron, :string, public?: true,
            description: "When a scheduled workflow starts, as a five-field cron expression; empty for the other triggers."
          )
          attribute(:next_fire_at, :utc_datetime, public?: true,
            description: "When a scheduled workflow starts next; moved on after each start."
          )

          # Bounded jsonb: a list of condition maps (§4.4) and a list of action config
          # maps (§5). Both are ids/enums/names only — the write-time oracle refuses a
          # vaulted/plaintext key.
          attribute(:conditions, {:array, :map}, public?: true, default: [],
            description: "What must all be true of the record before the workflow acts: field names, comparisons and plain values, never protected data."
          )
          attribute(:actions, {:array, :map}, public?: true, default: [],
            description: "The actions in the older flat form, in order. A release that does not know steps reads these; saving steps writes both."
          )

          # What the workflow does (ADR-061). `actions` above mirrors it for the release before; `Steps.Save` writes both.
          attribute(:steps, {:array, :map},
            public?: true,
            description: "The steps of the workflow, each with its outcomes and where they lead; empty while it has no step form."
          )

          attribute(:steps_from_digest, :string,
            public?: true,
            description: "The digest of the actions, conditions and resource that stood beside the steps when they were written."
          )

          # The execution principal (§4.5) — a bounded id, not a subject reference.
          attribute(:owner_id, :uuid, public?: true,
            description: "The person whose rights the runs act with. Without an active owner a run is skipped."
          )

          # Kill-switch (§8.4) — carried from day one; surfaces are T42.
          attribute(:disabled_by_operator_at, :utc_datetime, public?: true,
            description: "Since when the platform operator, or the limit on starts, keeps the workflow stopped; empty while it may run."
          )

          attribute(:disabled_reason, :atom,
            public?: true,
            constraints: [one_of: [:operator, :rate_tripped]],
            description: "Who stopped it: the operator, or the limit on how often a workflow may start."
          )

          # T40 / ADR-039 §5.3 — the webhook action's HMAC signing secret.
          # `public?: false`: never accepted from client input, never selected
          # onto any public projection; `sensitive?: true`: redacted from
          # inspect/logs (the credential-material posture — app-level column
          # sealing is a noted post-1.0 hardening candidate, §5.3). Generated
          # server-side by `Samen.Automation.WebhookSecretGenerate` below.
          attribute(:webhook_secret, :string, public?: false, sensitive?: true,
            description: "The key that signs the workflow's outgoing webhook calls. Made by the server and never shown in a list or an answer."
          )
        end

        validations do
          # INV-1 write-time refusal: conditions + action interpolations key ONLY off
          # condition-eligible (non-PII, non-vaulted) attributes of the target resource.
          validate({Samen.Automation.NonPiiPredicates, []}, on: [:create, :update])

          # ADR-039 §5.1: an action is judged by its own `validate/2` when it is saved.
          validate({Samen.Automation.SavedCheck, []}, on: [:create, :update])

          # ADR-061 §3: steps are a definition a run can follow to an end.
          validate({Samen.Automation.Steps.Validate, []}, on: [:create, :update])

          # ADR-039 §4.5: nobody saves a workflow that acts with more rights than they hold. The two actions a person
          # writes with; the scheduler's and the operator's own actions take no actor.
          validate({Samen.Automation.OwnerRule, []}, on: [:create, :update], where: [action_is([:create, :update])])
        end

        changes do
          # ADR-061 §5: a save writes the steps and the list of actions that mirrors them.
          change(Samen.Automation.Steps.Save, on: [:create, :update], where: [action_is([:create, :update])])
          change(Samen.Automation.WebhookSecretGenerate, on: [:create])
          # ADR-039 §4.1: a schedule that is saved gets its next time.
          change(Samen.Automation.ScheduleArm, on: [:create, :update], where: [action_is([:create, :update])])
          # ADR-061 §6: a workflow that is started again lets its held runs go on.
          change(Samen.Automation.ReleaseHeld, on: [:update], where: [action_is([:update, :rearm, :operator_rearm])])
        end

        actions do
          defaults([:read])

          # A workflow with open runs is not deleted (ADR-061 §6).
          destroy :destroy do
            primary?(true)
            require_atomic?(false)
            change(Samen.Automation.NoOpenRuns)
          end

          # Tenant-writable create: the operator's stop columns are not among what it accepts, as on the update below.
          create :create do
            primary?(true)

            accept([
              :org_id,
              :name,
              :status,
              :trigger_kind,
              :resource_key,
              :event,
              :schedule_cron,
              :next_fire_at,
              :conditions,
              :actions,
              :steps,
              :owner_id
            ])
          end

          # Tenant-writable update — DELIBERATELY excludes disabled_by_operator_at /
          # disabled_reason (ADR-039 §8.4 T42 addition). The kill columns are an
          # OPERATOR-plane switch; if the generic update accepted them (the old
          # `update: :*` shorthand did), any tenant member could self-un-kill through
          # the ordinary edit form, collapsing the two-switch design into one. Tenant
          # pause (`status: :paused`) stays reachable here — that switch IS
          # tenant-owned (§8.4 "Tenant pause — owner-controlled in the builder").
          # Primary, so that it accepts the operator's own fields (`Samen.OperatorFields`).
          update :update do
            primary?(true)

            accept([
              :name,
              :status,
              :trigger_kind,
              :resource_key,
              :event,
              :schedule_cron,
              :next_fire_at,
              :conditions,
              :actions,
              :steps,
              :owner_id
            ])

            # The version an editor started from; a save on another one is refused (ADR-061 §6).
            argument(:based_on, :string)
            change(Samen.Automation.UnchangedSince)
            require_atomic?(false)
          end

          # Internal cross-org system read used ONLY by the AshOban :schedule_scan
          # scheduler (bypass-authorized below). The scan is global by design — each
          # due row is dispatched under its OWN org (envelope org_id), so no cross-org
          # data crosses a plane. Not exposed on any tenant surface.
          read :scan_due do
            pagination(keyset?: true, required?: false)
            prepare({Samen.Jobs.OverdueHold, due: :next_fire_at})
          end

          # System maintenance action driven by the :schedule_scan AshOban trigger.
          # Advances next_fire_at + enqueues a schedule dispatch (Samen.Automation.ScheduleAdvance).
          update :dispatch_due do
            accept([])
            require_atomic?(false)
            change(Samen.Automation.ScheduleAdvance)
          end

          # The operator's answer to a schedule held as overdue (`Samen.Jobs.Overdue`): run the missed time now, or go on
          # with the next one. No actor runs them (forbidden below).
          update :release_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :next_fire_at, release: true})
          end

          update :drop_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :next_fire_at})
            change(Samen.Automation.ScheduleArm)
          end

          # ADR-039 §8.4 — the OPERATOR half of the two-switch kill (T42). Sets
          # `disabled_by_operator_at` + `disabled_reason` (`:operator`, human-invoked
          # from the operator health view; `:rate_tripped`, breaker-invoked, §4.7(3)).
          # FAIL-SAFE / idempotent: killing an already-killed workflow is a no-op that
          # preserves the ORIGINAL kill timestamp/reason (never re-stamps, never
          # errors) — calling kill twice has the same effect as calling it once.
          # Authorization is NOT an Ash policy here (bypassed below, like
          # `:dispatch_due`) because the real actor is cross-org by design (the SaaS
          # operator killing ANY tenant's workflow, the `Samen.OperatorPlane` shape) —
          # a plain `OrgScope` policy cannot express "any org, gated by operator RBAC
          # instead". The RBAC gate is enforced in application code BEFORE the write,
          # the same `may_*?/1`-then-`authorize?: false` idiom `Samen.OperatorPlane`
          # already uses (see `Samen.Automation.Health`).
          update :operator_kill do
            accept([])
            require_atomic?(false)

            argument(:reason, :atom,
              constraints: [one_of: [:operator, :rate_tripped]],
              default: :operator
            )

            change(fn changeset, _ctx ->
              if is_nil(Ash.Changeset.get_data(changeset, :disabled_by_operator_at)) do
                changeset
                |> Ash.Changeset.force_change_attribute(:disabled_by_operator_at, DateTime.utc_now())
                |> Ash.Changeset.force_change_attribute(
                  :disabled_reason,
                  Ash.Changeset.get_argument(changeset, :reason)
                )
              else
                # Already killed — idempotent no-op, keep the original stamp.
                changeset
              end
            end)
          end

          # ADR-039 §8.4 re-arm — explicit operator (or, for rate trips, tenant-owner
          # per §4.7(3)) action; never automatic. Idempotent: re-arming an
          # already-active workflow is a no-op.
          update :operator_rearm do
            accept([])
            require_atomic?(false)
            change(set_attribute(:disabled_by_operator_at, nil))
            change(set_attribute(:disabled_reason, nil))
          end

          # The organisation's own re-arm, of a rate trip only (ADR-039 §4.7). An admin runs it (the update policy below).
          update :rearm do
            accept([])
            require_atomic?(false)
            change(Samen.Automation.TenantRearm)
          end
        end

        oban do
          triggers do
            trigger :schedule_scan do
              action(:dispatch_due)
              queue(:automation)
              scheduler_cron("* * * * *")
              scheduler_module_name(unquote(scheduler_mod))
              worker_module_name(unquote(worker_mod))
              read_action(:scan_due)
              worker_read_action(:scan_due)
              stream_with(:full_read)
              actor_persister(:none)
              max_attempts(1)

              # Field refs via ref/1 (a literal call) rather than bare identifiers, so
              # the expr survives this blueprint's macro-quote hygiene intact.
              where(
                expr(
                  ^ref(:status) == :active and ^ref(:trigger_kind) == :schedule and
                    not is_nil(^ref(:next_fire_at)) and ^ref(:next_fire_at) <= now()
                )
              )
            end
          end
        end

        policies do
          # The schedule scan runs the system :scan_due read (every org, no org filter) and the :dispatch_due action
          # (advances next_fire_at + enqueues, streamed per-record by AshOban, never crossing orgs) with no actor, and
          # says so (`AshOban.Checks.AshObanInteraction`); an actor of any role, an owner included, is refused below.
          bypass action([:dispatch_due, :scan_due]) do
            authorize_if(AshOban.Checks.AshObanInteraction)
          end

          # ADR-039 §8.4 operator kill/re-arm: the real actor is CROSS-ORG (the SaaS operator, not a tenant member of
          # this workflow's org), which an OrgScope policy cannot express, so no actor runs them. Both callers run
          # `authorize?: false` themselves, after the application-code gate (`Samen.Automation.Health.may_manage?/1`
          # for the console's `Health.kill/4` / `Health.rearm/4`; the rate breaker internally): the
          # `Samen.OperatorPlane` idiom. Nothing reaches them through an actor-checked Ash call.
          policy action([:dispatch_due, :scan_due, :operator_kill, :operator_rearm, :release_held, :drop_held]) do
            forbid_if(always())
          end

          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            # ADR-039 §4.5: a workflow acts on the organisation's behalf, so an admin writes it.
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Reminder — the E4 first-class reminder (ADR-039 §6; T41). Distinct from
  # Notification (its own `scheduled -> sent | cancelled` lifecycle; the
  # Notification is only the delivery artifact created at fire time). `note` is
  # user-authored freeform => vault-routed (the `Notification.rendered_body`
  # precedent). A plain bounded enum drives state (NOT AshStateMachine — ADR-037
  # §5.8's targeted-adoption list is Run + Escalation only); firing uses an
  # app-level idempotent state-guard (`Ash.Changeset.filter/2`, the SlaBreachWorker
  # `breached = false` discipline) so a concurrent duplicate scan is a no-op.
  # ---------------------------------------------------------------------------
  defmacro define_reminder(module, otp_app, domain, repo, abbrev) do
    resolved = module |> Macro.expand(__CALLER__) |> Samen.Suite.Names.stored()
    scheduler_mod = Module.concat(resolved, ReminderDueScheduler)
    worker_mod = Module.concat(resolved, ReminderDueWorker)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        Automation.Reminder — a first-class "remind me about X at T" (ADR-039 §6;
        E4). Distinct from `Notification`: this row IS the future intent
        (`scheduled -> sent | cancelled`); firing emits a `Notification` as the
        delivery artifact (`event_type: "reminder_due"`), feeding digest batching
        with zero new plumbing. `note` is vault-routed (INV-1) — plaintext never
        at rest, tenant plane resolves clear, operator plane masks.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [AshOban],
          abbrev: unquote(abbrev)

        postgres do
          table("#{unquote(abbrev)}_reminder")
          repo(unquote(repo))
        end

        resource do
          description("A reminder for one person about one record at a set time. When it is due the person gets a notification.")
        end

        attributes do
          attribute(:recipient_id, :uuid, public?: true, allow_nil?: false,
            description: "The person who is reminded."
          )
          attribute(:subject_ref, :string, public?: true, allow_nil?: false,
            description: "The record the reminder is about, as its kind and id."
          )
          attribute(:remind_at, :utc_datetime, public?: true, allow_nil?: false,
            description: "When the person is to be reminded."
          )

          attribute(:source, :atom,
            public?: true,
            default: :user,
            constraints: [one_of: [:user, :automation, :system]],
            description: "Who set the reminder: a person, a workflow, or the system."
          )

          attribute(:state, :atom,
            public?: true,
            default: :scheduled,
            constraints: [one_of: [:scheduled, :sent, :cancelled]],
            description: "Whether the reminder is still to come, has gone out, or was cancelled."
          )

          attribute(:sent_at, :utc_datetime, public?: true,
            description: "When the notification went out; empty until then."
          )
        end

        pii do
          vault(:pii_note)
          pii_attribute(:note, :string, vault: :pii_note,
            description: "What the person wants to be reminded of, in free text. Vault-routed, so a plain read returns a masked vault reference and code must reveal it."
          )
          reveal(:reveal_reminder)
        end

        actions do
          defaults([:read, :destroy])

          create :schedule do
            accept([:org_id, :recipient_id, :subject_ref, :remind_at, :note, :source])
          end

          update :snooze do
            accept([:remind_at])
            require_atomic?(false)
          end

          update :cancel do
            accept([])
            require_atomic?(false)
            change(set_attribute(:state, :cancelled))
          end

          # Internal cross-org system read used ONLY by the AshOban :reminder_due
          # scheduler (bypass-authorized below) — each due row fires under its OWN
          # org (never cross-plane).
          read :due_scan do
            pagination(keyset?: true, required?: false)
            prepare({Samen.Jobs.OverdueHold, due: :remind_at})
          end

          # System maintenance action driven by the :reminder_due AshOban trigger.
          update :fire do
            accept([])
            require_atomic?(false)
            change(Samen.Automation.ReminderFire)
          end

          # The operator's answer to a reminder held as overdue (`Samen.Jobs.Overdue`). No actor runs them.
          update :release_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :remind_at, release: true})
          end

          update :drop_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :remind_at})
            change(set_attribute(:state, :cancelled))
          end

          action :reveal_reminder, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :note})
          end
        end

        oban do
          triggers do
            trigger :reminder_due do
              action(:fire)
              queue(:automation_timers)
              scheduler_cron("* * * * *")
              scheduler_module_name(unquote(scheduler_mod))
              worker_module_name(unquote(worker_mod))
              read_action(:due_scan)
              worker_read_action(:due_scan)
              stream_with(:full_read)
              actor_persister(:none)
              max_attempts(3)

              where(
                expr(
                  ^ref(:state) == :scheduled and ^ref(:remind_at) <= now()
                )
              )
            end
          end
        end

        policies do
          # The AshOban `:reminder_due` trigger (no actor): `:due_scan` is a read with no org filter. An actor of any role
          # is refused.
          bypass action([:fire, :due_scan]) do
            authorize_if(AshOban.Checks.AshObanInteraction)
          end

          policy action([:fire, :due_scan, :release_held, :drop_held]) do
            forbid_if(always())
          end

          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action(:reveal_reminder) do
            authorize_if(actor_present())
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Escalation — the E5 generic escalation primitive (ADR-039 §7; T41). Lifecycle
  # driven by AshStateMachine (ADR-037 §5.8's OTHER targeted new-resource use,
  # alongside E8 Run): `open -> escalating -> resolved | exhausted | cancelled`.
  # SLA-breach and dunning become its first CLIENTS via adoption seams (§7.4) —
  # their domain logic is untouched; only their attention path routes here.
  # ---------------------------------------------------------------------------
  defmacro define_escalation(module, otp_app, domain, repo, abbrev) do
    resolved = module |> Macro.expand(__CALLER__) |> Samen.Suite.Names.stored()
    scheduler_mod = Module.concat(resolved, EscalationDueScheduler)
    worker_mod = Module.concat(resolved, EscalationDueWorker)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        Automation.Escalation — the E5 generic escalation primitive (ADR-039 §7).
        `{org_id, kind, dedupe_key}` idempotent-by-dedupe (open advances a
        non-terminal match rather than duplicating). Owns *attention* (chain
        walking + notification emission) only — client domain truth (SLA breach
        flags, dunning cases) lives entirely OUTSIDE this resource.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [AshOban, AshStateMachine],
          abbrev: unquote(abbrev)

        postgres do
          table("#{unquote(abbrev)}_escalation")
          repo(unquote(repo))
        end

        state_machine do
          initial_states([:open])
          default_initial_state(:open)

          transitions do
            # advance_step's `to` list carries BOTH legal targets — the change
            # module (Samen.Automation.EscalationAdvance) picks the one matching
            # whether a further chain step remains, via
            # `AshStateMachine.transition_state/2` (a runtime function, not the
            # compile-time `transition_state/1` builtin).
            transition(:advance_step, from: [:open, :escalating], to: [:escalating, :exhausted])
            transition(:resolve, from: [:open, :escalating], to: :resolved)
            transition(:cancel, from: [:open, :escalating], to: :cancelled)
            transition(:drop_held, from: [:open, :escalating], to: :cancelled)
          end
        end

        resource do
          description("A matter that must be settled by a deadline. While it is open, the people of its chain are told one after another.")
        end

        attributes do
          attribute(:kind, :string, public?: true, allow_nil?: false,
            description: "What sort of matter it is, for example a support deadline or a failed payment; the part of the product that opened it chooses the word."
          )
          attribute(:dedupe_key, :string, public?: true, allow_nil?: false,
            description: "Names the matter within its kind and organization, so that opening it twice keeps one row."
          )
          attribute(:subject_ref, :string, public?: true, allow_nil?: false,
            description: "The record that needs attention, as its kind and id."
          )
          attribute(:deadline_at, :utc_datetime, public?: true, allow_nil?: false,
            description: "When the matter should have been settled; the first person is told from then on."
          )

          # Bounded jsonb: [{"after_minutes", "recipient", "channel"}, ...] — ids/
          # enums/names only (§7.2). nil/[] at create normalizes to the default
          # single-step org chain.
          attribute(:chain, {:array, :map}, public?: true, default: [], allow_nil?: true,
            description: "Who is told, in order: for each person or role, how many minutes after the deadline and by which channel. Holds no names or addresses."
          )

          attribute(:current_step, :integer, public?: true, default: 0,
            description: "The position in the chain of the next one to be told, counted from 0."
          )
          attribute(:next_action_at, :utc_datetime, public?: true,
            description: "When the next one in the chain is told; empty when nobody is left."
          )
          attribute(:resolved_at, :utc_datetime, public?: true,
            description: "When the matter was closed, whether settled or cancelled; empty while it is open."
          )

          # Pre-declare the AshStateMachine state attribute so AbbrevStorage
          # prefixes its physical column (the ADR-037 §5.8 C2 self-qualifying-
          # storage duty — the Approval precedent).
          attribute(:state, :atom,
            allow_nil?: false,
            default: :open,
            public?: true,
            writable?: false,
            constraints: [one_of: [:open, :escalating, :resolved, :exhausted, :cancelled]],
            description: "Where the matter stands: open, being escalated, settled, cancelled, or everybody in the chain was told without a result."
          )
        end

        actions do
          defaults([:read])

          create :open do
            accept([:org_id, :kind, :dedupe_key, :subject_ref, :deadline_at, :chain])

            change(fn changeset, _ctx ->
              chain =
                case Ash.Changeset.get_attribute(changeset, :chain) do
                  chain when chain in [nil, []] ->
                    [%{"after_minutes" => 0, "recipient" => "org", "channel" => "in_app"}]

                  chain ->
                    chain
                end

              deadline_at = Ash.Changeset.get_attribute(changeset, :deadline_at)

              changeset
              |> Ash.Changeset.force_change_attribute(:chain, chain)
              |> Ash.Changeset.force_change_attribute(:current_step, 0)
              |> Ash.Changeset.force_change_attribute(:next_action_at, deadline_at)
            end)
          end

          # Advances the deadline on an existing non-terminal escalation
          # (idempotent-by-dedupe re-open/advance, §7.2). Only re-mirrors
          # next_action_at when step 0 has not yet fired (current_step == 0) —
          # a chain already walking keeps its own progression.
          update :refresh do
            accept([:deadline_at])
            require_atomic?(false)

            change(fn changeset, _ctx ->
              if Ash.Changeset.get_data(changeset, :current_step) == 0 do
                case Ash.Changeset.get_attribute(changeset, :deadline_at) do
                  nil -> changeset
                  deadline_at -> Ash.Changeset.force_change_attribute(changeset, :next_action_at, deadline_at)
                end
              else
                changeset
              end
            end)
          end

          # Internal cross-org system read used ONLY by the AshOban
          # :escalation_due scheduler (bypass-authorized below).
          read :due_scan do
            pagination(keyset?: true, required?: false)
            prepare({Samen.Jobs.OverdueHold, due: :next_action_at})
          end

          # System maintenance action driven by the :escalation_due AshOban
          # trigger — walks one chain step (Samen.Automation.EscalationAdvance).
          update :advance_step do
            accept([])
            require_atomic?(false)
            change(Samen.Automation.EscalationAdvance)
          end

          # The operator's answer to an escalation held as overdue (`Samen.Jobs.Overdue`). Later steps count from the
          # deadline, so a release moves it along. No actor runs them (every write below is refused).
          update :release_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :next_action_at, release: true, shift: [:deadline_at]})
          end

          update :drop_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :next_action_at})
            change(set_attribute(:resolved_at, &DateTime.utc_now/0))
            change(transition_state(:cancelled))
          end

          update :resolve do
            accept([])
            require_atomic?(false)
            change(set_attribute(:resolved_at, &DateTime.utc_now/0))
            change(transition_state(:resolved))
          end

          update :cancel do
            accept([])
            require_atomic?(false)
            change(set_attribute(:resolved_at, &DateTime.utc_now/0))
            change(transition_state(:cancelled))
          end
        end

        oban do
          triggers do
            trigger :escalation_due do
              action(:advance_step)
              queue(:automation_timers)
              scheduler_cron("* * * * *")
              scheduler_module_name(unquote(scheduler_mod))
              worker_module_name(unquote(worker_mod))
              read_action(:due_scan)
              worker_read_action(:due_scan)
              stream_with(:full_read)
              actor_persister(:none)
              max_attempts(3)

              where(
                expr(
                  ^ref(:state) in [:open, :escalating] and not is_nil(^ref(:next_action_at)) and
                    ^ref(:next_action_at) <= now()
                )
              )
            end
          end
        end

        policies do
          # The AshOban `:escalation_due` trigger (no actor): `:due_scan` is a read with no org filter. An actor of any
          # role is refused.
          bypass action([:advance_step, :due_scan]) do
            authorize_if(AshOban.Checks.AshObanInteraction)
          end

          policy action([:advance_step, :due_scan]) do
            forbid_if(always())
          end

          # The engine's own writes (open/refresh/resolve/cancel) run
          # authorize?: false from Samen.Automation.Escalate — a trusted kernel
          # API, the Approvals/Grants precedent — so no actor may run one.
          # Tenant-surface reads stay org-scoped.
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Run — the E8 run log (ADR-039 §3.1/§8.1; T42). Records EVERY dispatch
  # outcome — `fired` (-> `succeeded | failed`) or `skipped` (a bounded reason).
  # No PII by schema: every column is a bounded id/enum/timestamp/name/number or
  # a bounded jsonb outcome list carrying per-action `{index, kind, status,
  # error_kind, duration_ms}` — ids/enums/numbers ONLY, never a subject
  # attribute value (the same discipline Workflow's `conditions`/`actions`
  # already hold). State machine (ADR-037 §5.8's OTHER targeted new-resource
  # use, alongside Escalation): `queued -> running -> succeeded | failed |
  # skipped`. Written EXCLUSIVELY by the kernel pipeline
  # (`Samen.Automation.RunRecord`, called from `Engine`/`DispatchWorker`/
  # `Breaker`) — never a tenant or operator UI write; both planes only READ it
  # (tenant: per-workflow run list, T118; operator: the health view, T42).
  # ---------------------------------------------------------------------------
  defmacro define_run(module, otp_app, domain, repo, abbrev) do
    resolved = module |> Macro.expand(__CALLER__) |> Samen.Suite.Names.stored()
    scheduler_mod = Module.concat(resolved, StepDueScheduler)
    worker_mod = Module.concat(resolved, StepDueWorker)

    quote do
      defmodule unquote(module) do
        @moduledoc """
        Automation.Run — the E8 run log (ADR-039 §8.1; T42). One row per dispatch
        outcome. No PII by schema — ids/enums/timestamps/bounded numeric jsonb
        only; passes the same "no pii_ column, ever" bar the token-blind
        aggregate plane holds (INV-1/INV-2), proven directly against
        `information_schema` (this resource is intentionally NOT
        `Samen.Aggregate.Resource` — it is a normal org-scoped OLTP resource
        that simply, by construction, carries no PII column to begin with).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [AshOban, AshStateMachine],
          keyset_sort: :inserted_at,
          abbrev: unquote(abbrev)

        postgres do
          table("#{unquote(abbrev)}_run")
          repo(unquote(repo))
        end

        state_machine do
          initial_states([:queued])
          default_initial_state(:queued)

          # AshStateMachine's positional `transition(action, ...)` arg names the
          # Ash ACTION that performs it (`AshStateMachine.Verifiers.
          # VerifyTransitionActions` requires a same-named create/update action
          # to exist) — it is not an independent transition label. `:finalize`'s
          # target is data-dependent (succeeded/failed/skipped), so THREE
          # entries share the SAME action name with different `to:` — the
          # runtime `AshStateMachine.transition_state/2` call inside
          # `Samen.Automation.RunFinalize` picks whichever entry's `from`/`to`
          # matches the actual old-state/target pair (exactly the Escalation
          # `:advance_step` precedent, generalized from one entry with a `to:`
          # list to several entries with one target each).
          transitions do
            transition(:start, from: :queued, to: :running)
            transition(:finalize, from: :running, to: :succeeded)
            transition(:finalize, from: [:running, :waiting], to: :failed)
            # A run can be recorded skipped straight from :queued (killed/loop/
            # depth_exceeded/owner_unavailable/invalid_conditions/
            # conditions_unmet — decided BEFORE any action ever fires) or, in
            # principle, from :running (kept for forward-compat; unused today).
            transition(:finalize, from: [:queued, :running], to: :skipped)
            # One move of a run through its steps (`Samen.Automation.Advance`, ADR-061 §6).
            transition(:advance, from: [:queued, :running, :waiting], to: [:running, :waiting, :succeeded, :failed, :cancelled])
          end
        end

        resource do
          description("One start of a workflow and how it went. Holds ids, names, times and numbers, never a value of the record it was about.")
        end

        attributes do
          attribute(:workflow_id, :uuid, public?: true, allow_nil?: false,
            description: "The workflow that was started."
          )

          # Tier-2 durable dedupe (ADR-039 §4.6): sha256(workflow_id <> event_id),
          # unique-indexed. A second insert for the same (workflow, event) is a
          # no-op conflict — `Samen.Automation.RunRecord.open!/2` finds the
          # existing row instead of erroring.
          attribute(:dispatch_key, :string, public?: true, allow_nil?: false,
            description: "A digest of the workflow and the event that started it, so that one event starts it only once."
          )

          attribute(:trigger_kind, :atom,
            public?: true,
            constraints: [one_of: [:resource_event, :schedule, :manual]],
            description: "What started this run: an event on a record, a time schedule, or a person by hand."
          )

          attribute(:subject_ref, :string, public?: true,
            description: "The record the run is about, as its kind and id; empty when it is about none."
          )
          attribute(:depth, :integer, public?: true, default: 0,
            description: "How many workflows led to this run one after another; 0 when none did. Past a limit the run is skipped."
          )

          # Bounded jsonb: the ordered per-action outcome list — ids/enums/
          # numbers only (ADR-039 §5.1 outcome shape), never a subject value.
          attribute(:outcome, {:array, :map}, public?: true, default: [],
            description: "What each action did, in order: its name, whether it worked, and the ids and counts it answered."
          )

          # T162 — the PINNED DEFINITION this run executed: the snapshot of the
          # rule (`actions` / `conditions` / `resource_key`) taken at ENQUEUE and
          # copied here from the job args, never re-read from the live Workflow
          # row. Two duties:
          #
          #   1. a tenant edit between enqueue and execution (or between retries)
          #      cannot change what an already-triggered run executes, and
          #   2. a historical Run row is INTERPRETABLE — it resolves to exactly
          #      the definition that ran, not to whatever the rule says today.
          #
          # `definition_digest` is that definition's content identity (sha256 over
          # a canonical encoding, `Samen.Automation.Definition.digest/1`), so the
          # row is self-verifying: `digest(definition) == definition_digest`.
          #
          # NO PII (INV-1): this is a byte-copy of three columns that are already
          # non-PII BY SCHEMA — `conditions`/`actions` pass the write-time
          # `Samen.Automation.NonPiiPredicates` refusal (a vaulted or plaintext
          # attribute is structurally unreferenceable in a workflow) and
          # `resource_key` is a catalog module identity. It carries rule
          # STRUCTURE, never a subject value — so it is NOT the "snapshot-based
          # undo" ADR-039 §13 rejects (that rejection is about persisting prior
          # SUBJECT ATTRIBUTE VALUES), and the §13/INV-1 posture is untouched.
          attribute(:definition, :map, public?: true,
            description: "The workflow as it was when the run was started. A later edit does not change it."
          )
          attribute(:definition_digest, :string, public?: true,
            description: "The digest of that copy, to prove that it was not changed."
          )

          attribute(:started_at, :utc_datetime, public?: true,
            description: "When the first action began; empty while the run is queued or was skipped."
          )
          attribute(:finished_at, :utc_datetime, public?: true,
            description: "When the run ended, in whichever way; empty while it is open."
          )
          attribute(:duration_ms, :integer, public?: true,
            description: "How long the run took from its start to its end, in milliseconds."
          )

          # Why the run was skipped or failed (ADR-039 §8.1): one of a CLOSED set, never an error text. The set and what
          # is stored for a value outside it live in `Samen.Automation.ErrorKind`.
          attribute(:error_kind, :atom, public?: true, constraints: [one_of: Samen.Automation.ErrorKind.all()],
            description: "Why the run failed or was skipped, as a word from a fixed list; never the text of an error."
          )

          # Pre-declare the AshStateMachine state attribute (the Escalation
          # precedent) so AbbrevStorage prefixes its physical column.
          attribute(:state, :atom,
            allow_nil?: false,
            default: :queued,
            public?: true,
            writable?: false,
            constraints: [one_of: Samen.Automation.Advance.states()],
            description: "Where the run stands: queued, running, waiting, or ended as succeeded, failed, skipped or cancelled."
          )

          # Where the run is among its steps, and what it waits for (ADR-061 §6). Ids, step keys, times and closed lists.
          attribute(:current_step, :string, public?: true, description: "The key of the step the run is at; empty before its first step.")
          attribute(:step_seq, :integer, public?: true, allow_nil?: false, default: 0, description: "How many moves the run has made.")
          attribute(:wake_at, :utc_datetime, public?: true, description: "When a waiting run goes on by itself.")
          attribute(:lease_until, :utc_datetime, public?: true, description: "Until when the step that is running counts as alive.")
          attribute(:held_at, :utc_datetime, public?: true, description: "Since when the run is held because its workflow is stopped.")
          attribute(:chain, {:array, :string}, public?: true, default: [], description: "The workflows whose writes led to this run, oldest first.")
          attribute(:started_by, :uuid, public?: true, description: "The person who started the run by hand.")
          attribute(:assignee_id, :uuid, public?: true, description: "The person the current step waits for.")

          attribute(:assignee_role, :atom,
            public?: true,
            constraints: [one_of: [:member, :admin, :owner]],
            description: "The role whose holders the current step waits for."
          )

          attribute(:wait_resource, :string, public?: true, description: "The kind of record whose event the current step waits for.")
          attribute(:wait_record_id, :uuid, public?: true, description: "The record whose event the current step waits for.")

          attribute(:wait_event, :atom,
            public?: true,
            constraints: [one_of: [:created, :updated, :destroyed]],
            description: "The event the current step waits for."
          )

          attribute(:open_key, :string, public?: true, description: "Set while the run is open and its workflow allows one open run for each record.")

          attribute(:parked_state, :atom,
            public?: true,
            constraints: [one_of: Samen.Automation.Advance.states()],
            description: "The state of the run before it was parked for an earlier release."
          )
        end

        actions do
          defaults([:read])

          # Opens the run row (RunRecord.open!/2) — :queued, timing not yet
          # started. accept-only, no PII-shaped attribute exists to accept.
          create :record do
            accept([
              :org_id,
              :workflow_id,
              :dispatch_key,
              :trigger_kind,
              :subject_ref,
              :depth,
              :chain,
              :started_by,
              # T162: the pin is written ONCE, at open, from the dispatch
              # envelope — never updated afterwards (`upsert_fields([])` below
              # means a duplicate dispatch lands on the existing row and its
              # original pin stands).
              :definition,
              :definition_digest
            ])

            # Tier-2 dedupe: a concurrent duplicate dispatch racing the SAME
            # (workflow_id, event_id) upserts onto the existing row instead of
            # violating the unique index (durable dedupe across the Oban
            # job-pruning horizon, ADR-039 §4.6).
            upsert?(true)
            upsert_identity(:unique_dispatch_key)
            upsert_fields([])
          end

          update :start do
            accept([])
            require_atomic?(false)
            # One job starts a run: the claim applies only while the stored row is still `:queued` (ADR-039 §4.6).
            change(Samen.Automation.RunStateGuard)
            change(set_attribute(:started_at, &DateTime.utc_now/0))
            change(transition_state(:running))
          end

          # The step a run has moved to begins (`Samen.Automation.RunRecord.begin_step/2`): one job gives it its lease.
          update :begin_step do
            accept([:lease_until])
            require_atomic?(false)
            change(Samen.Automation.RunStateGuard)
            change({Samen.Automation.RunStateGuard, unbegun: true})
          end

          # Terminal transition — target state is data-dependent (succeeded /
          # failed / skipped), so this uses the RUNTIME
          # `AshStateMachine.transition_state/2` function via
          # `Samen.Automation.RunFinalize` (the EscalationAdvance precedent),
          # not the compile-time `transition_state/1` DSL builtin.
          update :finalize do
            accept([:outcome, :error_kind])
            require_atomic?(false)

            argument(:to, :atom,
              allow_nil?: false,
              constraints: [one_of: [:succeeded, :failed, :skipped]]
            )

            change(Samen.Automation.RunFinalize)
          end

          # One move (ADR-061 §6), only from the state and the number of moves the caller saw. Called by
          # `Samen.Automation.Advance`, which writes the history row, the audit entry and the next job in the same
          # transaction.
          update :advance do
            accept([
              :current_step,
              :open_key,
              :outcome,
              :error_kind,
              :wake_at,
              :lease_until,
              :assignee_id,
              :assignee_role,
              :wait_resource,
              :wait_record_id,
              :wait_event
            ])

            require_atomic?(false)
            argument(:seq, :integer, allow_nil?: false)
            argument(:to, :atom, allow_nil?: false, constraints: [one_of: [:running, :waiting, :succeeded, :failed, :cancelled]])
            change(Samen.Automation.RunMove)
          end

          # The runs whose time has come, for the `:step_due` scan alone (bypass-authorized below).
          read :due_scan do
            pagination(keyset?: true, required?: false)
            prepare({Samen.Jobs.OverdueHold, due: :wake_at})
          end

          # What the scan runs. The engine writes in transactions of its own, so this action has none around it.
          update :wake do
            accept([])
            require_atomic?(false)
            transaction?(false)
            change(Samen.Automation.RunWake)
          end

          # A run between two steps stops where it is, goes on, or waits for a later time (ADR-061 §6).
          update :hold do
            accept([])
            require_atomic?(false)
            change({Samen.Automation.RunHold, do: :hold})
          end

          update :release do
            accept([])
            require_atomic?(false)
            change({Samen.Automation.RunHold, do: :release})
          end

          update :postpone do
            accept([:wake_at])
            require_atomic?(false)
            change({Samen.Automation.RunHold, do: :postpone})
          end

          # The event a run waits for has come; its depth and chain are those of the write that sent it as well.
          update :event_seen do
            accept([:depth, :chain])
            require_atomic?(false)
            change({Samen.Automation.RunHold, do: :event_seen})
          end

          # The operator's answer to a run that waits more than a day past its time (`Samen.Jobs.Overdue`).
          update :release_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :wake_at, release: true})
          end

          update :drop_held do
            accept([])
            require_atomic?(false)
            change({Samen.Jobs.HeldChange, due: :wake_at})
            change(Samen.Automation.RunDrop)
          end

          # The way back to the release before, and forward again (`Samen.Automation.Convert.back/1`, ADR-061 §4).
          update :park do
            accept([])
            require_atomic?(false)
            change(Samen.Automation.RunPark)
          end

          update :unpark do
            accept([])
            require_atomic?(false)
            change({Samen.Automation.RunPark, restore: true})
          end
        end

        identities do
          identity(:unique_dispatch_key, [:dispatch_key])
          identity(:unique_open_key, [:open_key])
        end

        oban do
          triggers do
            trigger :step_due do
              action(:wake)
              queue(:automation_timers)
              scheduler_cron("* * * * *")
              scheduler_module_name(unquote(scheduler_mod))
              worker_module_name(unquote(worker_mod))
              read_action(:due_scan)
              worker_read_action(:due_scan)
              stream_with(:full_read)
              actor_persister(:none)
              max_attempts(3)
              # The wake holds no lock: of two callers that saw the same run, the move lets one through.
              lock_for_update?(false)
              where(expr(^ref(:state) == :waiting and is_nil(^ref(:held_at)) and ^ref(:wake_at) <= now()))
            end
          end
        end

        policies do
          # The `:step_due` scan (no actor) reads every organisation and wakes each run by itself.
          bypass action([:wake, :due_scan]) do
            authorize_if(AshOban.Checks.AshObanInteraction)
          end

          policy action([:wake, :due_scan]) do
            forbid_if(always())
          end

          # Written EXCLUSIVELY by the kernel pipeline via authorize?: false
          # (RunRecord/Engine/DispatchWorker/Breaker) — never a public write
          # surface. Reads are org-scoped for both planes that consume this log.
          # No actor writes it (the bypass this replaces let every actor create and update run rows).
          policy action_type([:create, :update]) do
            forbid_if(always())
          end

          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end
        end
      end
    end
  end

  @doc """
  Define `Automation.Transition`, the history of the runs: one row for each move (ADR-061 §6). Ids, step keys, times and
  closed lists, and the note of a person's decision, which is vault-routed. A row is written by `Samen.Automation.Advance` and never changed: the resource has no
  update and no delete action, and `Samen.Automation.Migration.add_run_states/3` makes the database refuse an update.
  """
  defmacro define_transition(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc "Automation.Transition: one move of a workflow run (ADR-061 §6), append-only. A decision's note is in the vault; nothing else is personal data."
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        postgres do
          table("#{unquote(abbrev)}_transition")
          repo(unquote(repo))
        end

        resource do
          description("The history of the workflow runs: one row for each move of a run from step to step.")
        end

        attributes do
          attribute(:run_id, :uuid, public?: true, allow_nil?: false, description: "The run that moved.")
          attribute(:seq, :integer, public?: true, allow_nil?: false, description: "The number of the move within its run, from 1.")

          attribute(:from_state, :atom,
            public?: true,
            allow_nil?: false,
            constraints: [one_of: Samen.Automation.Advance.states()],
            description: "The state of the run before the move."
          )

          attribute(:to_state, :atom,
            public?: true,
            allow_nil?: false,
            constraints: [one_of: Samen.Automation.Advance.states()],
            description: "The state of the run after the move."
          )

          attribute(:from_step, :string, public?: true, description: "The key of the step the run left; empty for the start.")
          attribute(:to_step, :string, public?: true, description: "The key of the step the run went to; empty for the end.")
          attribute(:outcome, :string, public?: true, allow_nil?: false, description: "The outcome that led there: the key of an outcome of the step, or start.")

          attribute(:cause, :atom,
            public?: true,
            allow_nil?: false,
            constraints: [one_of: Samen.Automation.Advance.causes()],
            description: "What moved the run: a person, the time, an event on a record, or the engine."
          )

          attribute(:actor_id, :uuid, public?: true, description: "The person who moved the run, when one did.")
        end

        pii do
          vault(:pii_note)
          pii_attribute(:note, :string, vault: :pii_note,
            description: "Why the person decided as they did; empty when they gave no reason. Vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          reveal(:reveal_transition)
        end

        actions do
          defaults([:read])

          create :record do
            accept([:org_id, :run_id, :seq, :from_state, :to_state, :from_step, :to_step, :outcome, :cause, :actor_id, :note])
          end

          action :reveal_transition, :map do
            argument(:subject_id, :string, allow_nil?: false)
            run({Samen.Reveal.GrantProbe, label: :note})
          end
        end

        identities do
          identity(:unique_run_seq, [:run_id, :seq])
        end

        policies do
          # Written by `Samen.Automation.Advance` alone; no actor writes the history.
          policy action_type(:create) do
            forbid_if(always())
          end

          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action(:reveal_transition) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end
end
