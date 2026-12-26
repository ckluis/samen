defmodule SamenCore.Support.AutomationFixture.Subject do
  @moduledoc """
  A stand-in for "any catalog resource" that a workflow triggers on (ADR-039 §4.1) —
  the T39 automation engine's trigger source in `samen_core` tests. Carries:

    * `priority` / `status` — bounded enums, **condition-eligible** (project through
      `Samen.Cdc.Projection` as `:enum`);
    * `email` — 🔒 vault-routed PII (`pii_asj_email`), **condition-INELIGIBLE**
      (projects as `:token`). This is what the c2 red-path proves un-referenceable.

  The test config lists it in `event_resources`, so it has `Samen.Automation.EventCapture` and a write fires the in-txn
  dispatch when an active workflow matches (the transactional-capture proof). `Target` names the change itself.
  """
  use Samen.Resource,
    otp_app: :samen_core,
    domain: SamenCore.Support.AutomationFixture,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "asj"

  postgres do
    table("asj_subject")
    repo(SamenCore.TestRepo)
  end

  attributes do
    attribute(:title, :string, public?: true, allow_nil?: false)

    attribute(:priority, :atom,
      public?: true,
      default: :normal,
      constraints: [one_of: [:low, :normal, :high, :urgent]]
    )

    attribute(:status, :atom,
      public?: true,
      default: :open,
      constraints: [one_of: [:open, :pending, :closed]]
    )
  end

  pii do
    vault(:pii_email)
    pii_attribute(:email, :string, vault: :pii_email)
    reveal(:reveal_subject)
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])

    action :reveal_subject, :map do
      argument(:subject_id, :string, allow_nil?: false)

      run({Samen.Reveal.GrantProbe, label: :email})
    end
  end

  policies do
    # Read tiers by priority, so a run's role is observable on a read: :urgent records need an admin, :high and
    # :normal ones a member; :low ones are open to every role. Only the READ is tiered.
    policy [action_type(:read), expr(priority == :urgent)] do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
      authorize_if(always())
    end

    policy [action_type(:read), expr(priority in [:high, :normal])] do
      forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
      authorize_if(always())
    end

    policy action_type([:read, :create, :update, :destroy]) do
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action(:reveal_subject) do
      authorize_if(actor_present())
    end
  end
end

defmodule SamenCore.Support.AutomationFixture.Target do
  @moduledoc """
  A second trigger-source fixture, added for T40's E2 action library (ADR-039
  §5.2). Distinct from `Subject` (T39's minimal `notify` proof) because the
  record-mutation family needs surfaces `Subject` doesn't have:

    * `owner_id` — the `assign_owner` action's default target attribute;
    * `tags` — the `add_tag` action's designed seam (the Ticket precedent,
      §5.4 — `Target` stands in for "a resource with a `tags` array" here so
      the seam is exercised without reaching into the Support scope);
    * `priority` — condition-eligible (projects `:enum`), used by `mutate_record`/
      `webhook`'s `include` to prove the eligible path;
    * `email` — 🔒 vault-routed PII (`pii_sat_email`), condition-INELIGIBLE —
      the webhook snapshot assert's negative control (never appears in a
      payload even when named).

  `Samen.Automation.EventCapture` is attached so create/update fires the
  in-txn dispatch, exactly like `Subject`.
  """
  use Samen.Resource,
    otp_app: :samen_core,
    domain: SamenCore.Support.AutomationFixture,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "sat"

  postgres do
    table("sat_target")
    repo(SamenCore.TestRepo)
  end

  attributes do
    attribute(:title, :string, public?: true, allow_nil?: false)

    attribute(:priority, :atom,
      public?: true,
      default: :normal,
      constraints: [one_of: [:low, :normal, :high, :urgent]]
    )

    attribute(:owner_id, :uuid, public?: true)
    attribute(:tags, {:array, :string}, public?: true, default: [])
  end

  pii do
    vault(:pii_email)
    pii_attribute(:email, :string, vault: :pii_email)
    reveal(:reveal_target)
  end

  changes do
    change(Samen.Automation.EventCapture, on: [:create, :update, :destroy])
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])

    # A host action whose after_action writes a SECOND captured record, handing it the scope it was given: the shape
    # that must carry a run's loop provenance into the nested write (ADR-039 §4.7).
    create :create_nested do
      accept([:title, :priority, :org_id])
      change(SamenCore.Support.AutomationFixture.NestedSubject)
    end

    action :reveal_target, :map do
      argument(:subject_id, :string, allow_nil?: false)

      run({Samen.Reveal.GrantProbe, label: :email})
    end
  end

  policies do
    # A viewer cannot write: a viewer owner's workflow cannot write (ADR-039 §4.5). Any other role, and no role,
    # is left to the org scope below, as the agent write tests rely on.
    policy action_type([:create, :update, :destroy]) do
      forbid_if(expr(^actor(:role) == :viewer))
      authorize_if(always())
    end

    policy action_type([:read, :create, :update, :destroy]) do
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action(:reveal_target) do
      authorize_if(actor_present())
    end
  end
end

defmodule SamenCore.Support.AutomationFixture.NestedSubject do
  @moduledoc """
  Test change: after the write, create a `Subject` (a second captured resource) through the scope Ash hands the
  change, exactly as a host's nested write would (`Ash.Scope.to_opts/1` carries only the `shared` context).
  """
  use Ash.Resource.Change

  alias SamenCore.Support.AutomationFixture.Subject

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn changeset, record ->
      org_id = Ash.Changeset.get_attribute(changeset, :org_id)
      opts = context |> Ash.Scope.to_opts() |> Keyword.put(:authorize?, false)
      Ash.create!(Subject, %{org_id: org_id, title: "nested", email: "n@example.com"}, opts)
      {:ok, record}
    end)
  end
end

defmodule SamenCore.Support.AutomationFixture do
  @moduledoc """
  Kernel fixture for the E1 automation engine (T39; ADR-039) + the T40 E2 action
  library. Mounts the Automation scope (`Workflow`/`Reminder`/`Escalation` under
  abbrevs `awf`/`arm`/`aes`) plus two trigger sources — `Subject` (`asj`, T39's
  minimal proof) and `Target` (`sat`, T40's record-mutation-family surfaces) —
  so the whole pipeline — capture → dispatch → run → condition gate → the 8
  E2 actions — can be exercised against a REAL Postgres DB in `samen_core`,
  without touching the demo/vertical hosts (substrate-first, INV-5).

  Deliberately NOT in `:ash_domains` (kept out of the CI verifier/catalog sweeps, like
  `NotificationFixture`); its vault-routed `pii_asj_email`/`pii_sat_email` columns are
  allow-listed for `vault_declared_parity` in `config/test.exs`.
  """
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(SamenCore.Support.AutomationFixture.Subject)
    resource(SamenCore.Support.AutomationFixture.Target)
  end

  use Samen.Scopes.Automation,
    otp_app: :samen_core,
    repo: SamenCore.TestRepo,
    namespace: SamenCore.Support.AutomationFixture

  @doc "Stands in for the suite, so that a test can switch it off (`Samen.Suites`)."
  def __samen_suite_id__, do: :automation
end
