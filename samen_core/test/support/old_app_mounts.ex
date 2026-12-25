defmodule PawChart.Billing do
  @moduledoc """
  Kernel test fixture: Billing and Support as a deployed app mounted them, once for its organisations and once for its operator, on the
  abbrevs the registry holds for that app. `SamenCore.Support.MovedSuites` has the suites that take the two sets over.
  """
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Scopes.Billing,
    otp_app: :samen_core,
    repo: SamenCore.TestRepo,
    namespace: PawChart.Billing,
    abbrevs: %{
      customer: "pbc", subscription: "pbs", plan: "pbl", price: "ppc", invoice: "pbi",
      payment: "pby", usage: "pbu", entitlement: "pbe", subscription_event: "pbv", usage_event: "pbx"
    }
end

defmodule PawChart.Support do
  @moduledoc "The Support of the organisations in the deployed app of `PawChart.Billing`."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Scopes.Support,
    otp_app: :samen_core,
    repo: SamenCore.TestRepo,
    namespace: PawChart.Support,
    abbrevs: %{ticket: "vsa", conversation: "vsb", message: "vsc", agent: "vsd", sla: "vse", macro: "vsf", csat: "vsg", csat_survey_token: "psc"}
end

defmodule PawChart.Operator do
  @moduledoc "The operator's own Billing and Support, in one domain, in the deployed app of `PawChart.Billing`."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Scopes.Billing,
    otp_app: :samen_core,
    repo: SamenCore.TestRepo,
    namespace: PawChart.Operator,
    abbrevs: %{
      customer: "pmc", subscription: "pms", plan: "pmp", price: "pmr", invoice: "pmi",
      payment: "pmy", usage: "pmu", entitlement: "pme", subscription_event: "pmv", usage_event: "pmx"
    }

  use Samen.Scopes.Support,
    otp_app: :samen_core,
    repo: SamenCore.TestRepo,
    namespace: PawChart.Operator,
    abbrevs: %{ticket: "pqk", conversation: "pqc", message: "pqm", agent: "pqg", sla: "pql", macro: "pqn", csat: "pqs", csat_survey_token: "pqo"}
end
