defmodule Samen.Scopes.Work.Blueprint do
  @moduledoc false
  # Resource-definition macros for the **Work** scope (F1; ADR-041 §3 — the canonical
  # Work-scope Task, binding design).
  #
  # Objects: `project · task` (self-referential — the Subtask tree is `task.parent_id`,
  # not a third resource, ADR-041 §3.1).
  #
  # ## PII map — EMPTY (INV-1)
  #
  # Neither `Project` nor `Task` carries a vault-routed field. `Task.title`/`.body`/
  # `.custom` are freeform user content (Activity parity, ADR-041 §3.3/§10) —
  # **default-deny-CDC-excluded, not vaulted**. `owner_id`, `subject_key`/`subject_id`,
  # `priority`, and every id/timestamp are structurally non-PII. See
  # `Samen.Scopes.Work` moduledoc for the full PII posture table and the T43 c3
  # empty-PII-map declaration test.
  #
  # ## `owner_id` is a plain uuid, not a `belongs_to` (documented deviation from the
  # ADR table's shorthand)
  #
  # ADR-041 §3.2 lists `owner (owner_id)` as `belongs_to User, :uuid`. The Work scope
  # blueprint is mounted independently of any host's Identity namespace (exactly like
  # `Samen.Automation.Run.owner_id`, `samen_core/lib/samen/scopes/automation/blueprint.ex:97`,
  # the direct precedent this mirrors) — requiring a `user_mod` at mount time would
  # couple the Work scope's mount macro to a specific Identity module shape, which
  # ADR-041 §4.1 explicitly rejects for the CRM case and the same reasoning applies
  # here: a plain `:uuid` `owner_id` (no relationship, no same-org FK check) carries
  # the same semantic (an assignable user id) without a hard cross-scope coupling. A
  # host that wants FK-level integrity may add a `SameOrgFk`-style check itself,
  # scoped to its own Identity mount — out of the Work scope's substrate concern.
  #
  # ## Subtask tree — cycle refusal (§3.4)
  #
  # `Task.parent_id` is a genuine self-referential `belongs_to`. Every create/update
  # changing `parent_id` runs `Samen.Scopes.Work.CycleGuard` (a node cannot become its
  # own transitive ancestor; the walk is depth-bounded).
  #
  # ## Soft-delete + cascade (ADR-040 §5.9, ADR-041 §3.5)
  #
  # Both resources are `archivable: true`. Project → Task is **not** a cascade (a task
  # outlives its project's archival, ADR-040 §5.4 default). Task → Subtask **is** a
  # declared cascade — archiving a parent task archives its subtree at the same instant
  # (`Samen.Scopes.Work.CascadeArchive`), and restoring it restores exactly the subtasks
  # archived at that instant (`Samen.Scopes.Work.CascadeRestore`); a subtask archived on
  # its own stays archived. Both are listeners of the task's own archival signals.
  #
  # ## Storage-name discipline
  #
  # Every column is `<abbrev>_<name>` (self-qualifying storage), matching every other
  # Samen scope.

  @doc false
  # which resources of the scope a definition refers to, after its own five arguments, and which one has archival signals (`Samen.Suite`)
  def links, do: [task: [:project]]

  @doc false
  def signals, do: [:task]

  # ---------------------------------------------------------------------------
  # Project — a container noun (name, status, owner). Org-scoped. No PII.
  # Archivable. Project archival does NOT cascade to Task (a task outlives its
  # project's archival — ADR-041 §3.5, ADR-040 §5.4 default no-cascade).
  # ---------------------------------------------------------------------------
  defmacro define_project(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Work.Project — a container noun for grouping Tasks (F1). Org-scoped. No PII
        — `name` is authored content (parity with every other authored-label field
        in the foundry, e.g. `Support.Sla.name`), not subject identity.

        Archivable (ADR-040 §5.9). Archiving a Project does NOT cascade to its Tasks
        (ADR-041 §3.5) — a task outlives its project's archival.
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
            "Work that belongs together, as a list of tasks. Archivable; its tasks stay when it is archived. Writes need the member role; reads are limited to the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_project")
          repo(unquote(repo))
        end

        attributes do
          attribute(:name, :string, public?: true, allow_nil?: false,
            description: "Name of the project; required."
          )
          attribute(:status, :atom,
            public?: true,
            default: :active,
            constraints: [one_of: [:active, :on_hold, :completed, :cancelled]],
            description: "Where the project stands, active by default. Changing it does not change its tasks."
          )
          # Plain uuid — see blueprint moduledoc "`owner_id` is a plain uuid" note.
          attribute(:owner_id, :uuid, public?: true,
            description: "Id of the user responsible for it; a write is refused unless it is the person writing or an active member of the organization."
          )
        end

        changes do
          change(Samen.Policy.OwnerInOrg)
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
  # Task — the canonical Work item (ADR-041 §3.2, field-for-field). Self-referential
  # (parent_id — the Subtask tree, cycle-refused). Org-scoped. No PII. Archivable,
  # cascading to its own subtree.
  # ---------------------------------------------------------------------------
  defmacro define_task(module, otp_app, domain, repo, abbrev, project_mod, signals_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Work.Task — the canonical Work-scope task (ADR-041 §3, absorbed field-for-field
        onto what was CRM Activity — the migration is T97's, this resource is T43's
        creation of the destination only, NO CRM contact).

        `kind` mirrors Activity's exact `type` enum; `status` is a PLAIN atom enum
        (Activity's set + `:in_progress`) — **not** an `ash_state_machine`, per
        ADR-041 §4.3 (Task absorbs already-terminal logged kinds; a bulk migration
        inserts terminal-state rows directly). `priority` uses `Samen.Type.Priority`
        (ADR-036). `subject_key`/`subject_id` is the generic CRM-agnostic object-ref
        anchor (`Samen.Web.ObjectRef`, `samen:<key>:<uuid>`) — never a CRM FK
        (ADR-041 §4.1, the T43/T97 partition enabler). `parent_id` is the
        self-referential Subtask tree (cycle-refused, `Samen.Scopes.Work.CycleGuard`).
        `project_id` links to an optional `Project`.

        Archivable (ADR-040 §5.9); archiving a Task archives its Subtask subtree at the
        same instant (`Samen.Scopes.Work.CascadeArchive`, ADR-041 §3.5), and restoring it
        restores exactly the subtasks archived at that instant
        (`Samen.Scopes.Work.CascadeRestore`). Both listen to the task's OWN
        `:archived`/`:restored` signals (`<Task>.Archival`, issue #96 D3), so each
        subtask's own signal reaches the next level of the subtree.

        No PII: `title`/`body`/`custom` are freeform user content, unvaulted
        (Activity parity, default-deny-CDC-excluded, never plaintext-mirrored).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          keyset_sort: :title,
          abbrev: unquote(abbrev),
          archivable: true,
          archival_signals: unquote(signals_mod)

        resource do
          description(
            "Something to do or something that was done, such as a call or a meeting, on its own, in a project or below another task. Archiving it archives its subtasks too. Writes need the member role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["to-do", "action item"])
        end

        postgres do
          table("#{unquote(abbrev)}_task")
          repo(unquote(repo))
        end

        attributes do
          attribute(:kind, :atom,
            public?: true,
            default: :task,
            constraints: [one_of: [:task, :call, :email, :meeting, :note]],
            description: "What the task is, task by default; the other kinds also record a contact that has taken place."
          )
          attribute(:title, :string, public?: true,
            description: "One line saying what is to be done; it may be empty."
          )
          attribute(:body, :string, public?: true,
            description: "Longer text of the task. It is plain text, not vault-routed."
          )
          attribute(:status, :atom,
            public?: true,
            default: :pending,
            constraints: [one_of: [:pending, :in_progress, :completed, :cancelled]],
            description: "Where the task stands, pending by default. A change to completed fills completed_at."
          )
          attribute(:priority, Samen.Type.Priority, public?: true, default: :normal,
            description: "How urgent the task is, normal by default."
          )
          attribute(:due_at, :utc_datetime, public?: true,
            description: "When the task is to be done by; empty for no date."
          )
          attribute(:completed_at, :utc_datetime, public?: true,
            description: "When the task was done: filled when the status becomes completed, unless the write says when, and emptied when the task is open again. The timeline shows it instead of the creation date."
          )
          # The generic object-ref anchor (ADR-041 §4.1) — CRM-agnostic by construction.
          # `Samen.Policy.SubjectInOrg` checks it on every write (the SameOrgFk-equivalent
          # for a non-belongs_to anchor, ADR-041 §6.1).
          attribute(:subject_key, :string, public?: true,
            description: "Kind of object the task is about, as its object-reference key such as crm.person; empty for a task about nothing in particular."
          )
          attribute(:subject_id, :uuid, public?: true,
            description: "Id of the object the task is about, of the kind named by subject_key. The two are set together, and a write is refused unless the object exists in the same organization and is not archived."
          )
          attribute(:custom, :map, public?: true)
          # Plain uuid — see blueprint moduledoc "`owner_id` is a plain uuid" note.
          attribute(:owner_id, :uuid, public?: true,
            description: "Id of the user responsible for it; a write is refused unless it is the person writing or an active member of the organization."
          )
        end

        relationships do
          belongs_to :parent, __MODULE__ do
            description("The task above this one, empty for a top-level task. A write that would put a task below itself is refused, as is a parent of another organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end

          belongs_to :project, unquote(project_mod) do
            description("The project the task is part of, empty for none; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end

          has_many :subtasks, __MODULE__ do
            description("The tasks directly below this one; they are archived and restored with it.")
            public?(true)
            destination_attribute(:parent_id)
          end
        end

        # ADR-041 §3.4: a legal N-level tree is accepted; a cycle is refused.
        # SameOrgFk covers the two genuine belongs_to FKs (parent/project), SubjectInOrg
        # the generic subject_key/subject_id anchor, OwnerInOrg the owner.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:parent, :project]})
          change(Samen.Scopes.Work.CycleGuard)
          change({Samen.Policy.SubjectInOrg, optional: true})
          change(Samen.Policy.OwnerInOrg)
          change({Samen.Changes.StampStatus, status: :completed, field: :completed_at})
        end

        # The Task→Subtask cascade (ADR-041 §3.5): listeners of this task's OWN
        # archival signals (issue #96 D3), one instant for the whole subtree.
        signals_in do
          from unquote(signals_mod) do
            on(:archived, :cascade_parent_archived)
            on(:restored, :cascade_parent_restored)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          action :cascade_parent_archived do
            argument(:signal, unquote(Module.concat(signals_mod, Archived)), allow_nil?: false)
            run(Samen.Scopes.Work.CascadeArchive)
          end

          action :cascade_parent_restored do
            argument(:signal, unquote(Module.concat(signals_mod, Restored)), allow_nil?: false)
            run(Samen.Scopes.Work.CascadeRestore)
          end
        end

        policies do
          # The cascade listeners run as the actor who archived/restored the parent task,
          # whose write was already authorized; each is reachable ONLY as a listener of
          # its signal, never called directly.
          bypass action(:cascade_parent_archived) do
            authorize_if(signal_in(unquote(signals_mod), :archived))
          end

          bypass action(:cascade_parent_restored) do
            authorize_if(signal_in(unquote(signals_mod), :restored))
          end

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
end
