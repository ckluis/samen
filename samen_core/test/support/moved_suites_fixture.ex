defmodule SamenCore.Support.MovedSuites do
  @moduledoc """
  Kernel test fixture: Approvals, Primitives, Identity, Work, Tags, the sales scopes, Automation, Chat and Cms in an app that was deployed with its own mounts of them (ADR-058).

  The framework's domains are compiled here with a new app's names, and a second map would need a second build. So these
  suites stand in for them: the same blueprints, compiled under the map in `config/config.exs`, on the table names a deployed app
  has. `Samen.SchemaScratch` builds those tables from `test/fixtures/old_app_migrations` and `old_app_identity`, the migrations the generator wrote
  at the time of ADR-048, and from `old_app_records`, `old_app_sales` and `old_app_workflows`, the ones of driftwood, of samen_web's test host and of
  demo.
  """

  @doc "List `domains` in this app, beside its own, until the test ends. A second call in one test replaces the first."
  def run!(domains) do
    before = Process.get(__MODULE__) || Application.fetch_env!(:samen_core, :host_domains)
    Process.put(__MODULE__, before)
    Application.put_env(:samen_core, :host_domains, before ++ domains)
    ExUnit.Callbacks.on_exit({__MODULE__, :run}, fn -> Application.put_env(:samen_core, :host_domains, before) end)
  end

  @doc "The schema version an app that lists `suites` needs, when `version` made their tables: a later step that adds to one of them (V10) is needed too."
  def needed(version, suites) do
    step = Enum.find_index(Samen.Schema.steps(), &(&1 == Samen.Schema.V10)) + 1
    if Enum.any?(suites, &(&1 in Keyword.values(Samen.Schema.V10.adds_to()))), do: step, else: version
  end
end

defmodule SamenCore.Support.MovedSuites.Approvals do
  @moduledoc "Stands in for `Samen.Scopes.Approvals` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, blueprint: Samen.Approvals.Blueprint, resources: [approval: "daa"]
end

defmodule SamenCore.Support.MovedSuites.Primitives do
  @moduledoc "Stands in for `Samen.Scopes.Primitives` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Primitives.Blueprint,
    resources: [notification: "pnt", notification_preference: "npr", file: "pfl", search_index: "psh", webhook: "pwh", feature_flag: "pff"]
end

defmodule SamenCore.Support.MovedSuites.Identity do
  @moduledoc "Stands in for `Samen.Scopes.Identity` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Identity.Blueprint,
    resources: [
      org: "ido", user: "usr", membership: "mbs", role: "iro", api_key: "key", invitation: "inv",
      credential: "crd", auth_token: "atk", session: "ses", user_identity: "uid", login_failure: "dil"
    ]
end

defmodule SamenCore.Support.MovedSuites.Work do
  @moduledoc "Stands in for `Samen.Scopes.Work` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, blueprint: Samen.Scopes.Work.Blueprint, resources: [project: "wpj", task: "wtk"]
end

defmodule SamenCore.Support.MovedSuites.Tags do
  @moduledoc "Stands in for `Samen.Scopes.Tags` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, blueprint: Samen.Scopes.Tags.Blueprint, resources: [tag: "qad", tagging: "qae"]
end

defmodule SamenCore.Support.MovedSuites.Crm do
  @moduledoc "Stands in for `Samen.Scopes.Crm` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Crm.Blueprint,
    resources: [company: "cmp", person: "per", pipeline: "pip", opportunity: "opp", attachment: "att"]
end

defmodule SamenCore.Support.MovedSuites.SalesOps do
  @moduledoc "Stands in for `Samen.Scopes.SalesOps` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.SalesOps.Blueprint,
    resources: [vendor: "qah", lead: "qai"],
    linked: [crm: SamenCore.Support.MovedSuites.Crm]
end

defmodule SamenCore.Support.MovedSuites.Marketing do
  @moduledoc "Stands in for `Samen.Scopes.Marketing` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Marketing.Blueprint,
    resources: [campaign: "mca", segment: "msg", subscriber: "msu", template: "mtp", send: "msn", email_event: "mee", suppression: "msp", consent_event: "mce"]
end

defmodule SamenCore.Support.MovedSuites.Outreach do
  @moduledoc "Stands in for `Samen.Scopes.Outreach` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Outreach.Blueprint,
    resources: [sequence: "qaj", enrollment: "qak", step_send: "qal"],
    linked: [crm: SamenCore.Support.MovedSuites.Crm]
end

defmodule SamenCore.Support.MovedSuites.Mailbox do
  @moduledoc "Stands in for `Samen.Scopes.Mailbox` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, blueprint: Samen.Scopes.Mailbox.Blueprint, resources: [connection: "qam", mail_message: "qan"]
end

defmodule SamenCore.Support.MovedSuites.Automation do
  @moduledoc "Stands in for `Samen.Scopes.Automation` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Automation.Blueprint,
    resources: [workflow: "awf", reminder: "arm", escalation: "aes", run: "sar", transition: "atr"]
end

defmodule SamenCore.Support.MovedSuites.Chat do
  @moduledoc "Stands in for `Samen.Scopes.Chat` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Chat.Blueprint,
    resources: [chat_thread: "cth", chat_participant: "chp", chat_message: "cmg", chat_disclosure_setting: "cds"]
end

defmodule SamenCore.Support.MovedSuites.Cms do
  @moduledoc "Stands in for `Samen.Scopes.Cms` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Cms.Blueprint,
    resources: [
      page: "cpg", post: "cpt", block: "cbl", media: "cmd", navigation: "cnv", seo_meta: "csm",
      page_version: "qao", post_version: "qap", block_version: "qaq"
    ]
end

defmodule SamenCore.Support.MovedSuites.Book.Blueprint do
  @moduledoc """
  Three resources of Billing's shape: the customer and the plan are Billing's own, the subscription refers to both and has the unique
  reference of a payment provider.
  """
  @doc false
  def links, do: [subscription: [:customer, :plan]]

  defmacro define_customer(module, otp_app, domain, repo, abbrev), do: billing(:define_customer, [module, otp_app, domain, repo, abbrev])
  defmacro define_plan(module, otp_app, domain, repo, abbrev), do: billing(:define_plan, [module, otp_app, domain, repo, abbrev])

  defp billing(name, args) do
    quote do
      require Samen.Scopes.Billing.Blueprint
      Samen.Scopes.Billing.Blueprint.unquote(name)(unquote_splicing(args))
    end
  end

  defmacro define_subscription(module, otp_app, domain, repo, abbrev, customer, plan) do
    quote do
      defmodule unquote(module) do
        @moduledoc "A subscription of the fixture suite."
        use Samen.Resource, otp_app: unquote(otp_app), domain: unquote(domain), data_layer: AshPostgres.DataLayer, abbrev: unquote(abbrev)

        postgres do
          table("#{unquote(abbrev)}_subscription")
          repo(unquote(repo))
        end

        attributes do
          attribute(:provider_subscription_ref, :string, public?: true)
          attribute(:custom, :map, public?: true)
        end

        relationships do
          belongs_to(:customer, unquote(customer), attribute_type: :uuid, allow_nil?: false, public?: true)
          belongs_to(:plan, unquote(plan), attribute_type: :uuid, public?: true)
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end
      end
    end
  end
end

defmodule SamenCore.Support.MovedSuites.Book do
  @moduledoc """
  A suite the app had twice: once for its organisations (`Driftwood.Billing`) and once for its operator (`Driftwood.Operator`). Its
  config names both sets, and `Samen.Schema.SuiteMerge` brings them together.
  """
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, blueprint: SamenCore.Support.MovedSuites.Book.Blueprint, resources: [customer: "fbc", plan: "fbp", subscription: "fbs"]
end

defmodule SamenCore.Support.MovedSuites.Billing do
  @moduledoc "Stands in for `Samen.Scopes.Billing` in a deployed app that had it for its organisations and for its operator."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Billing.Blueprint,
    resources: [
      customer: "bcu", plan: "bpl", price: "bpr", subscription: "bsb", invoice: "bin",
      payment: "bpy", usage: "bus", entitlement: "ben", subscription_event: "mov", usage_event: "bux"
    ]
end

defmodule SamenCore.Support.MovedSuites.Support do
  @moduledoc "Stands in for `Samen.Scopes.Support` in a deployed app that had it for its organisations and for its operator."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Support.Blueprint,
    resources: [sla: "ssl", ticket: "stk", conversation: "scv", agent: "sag", message: "smg", macro: "smc", csat: "scs", csat_survey_token: "dsc"]
end
