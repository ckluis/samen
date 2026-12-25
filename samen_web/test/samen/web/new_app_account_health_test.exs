defmodule Samen.Web.NewAppAccountHealthTest do
  @moduledoc """
  The health panel of a CRM page in an app that has no Billing or Support module of its own (ADR-058): it lists the framework's
  domains, and the panel reads the organisation's rows there. The tables are made inside the test's own transaction.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Schema.{SuiteMove, V04, V05}
  alias Samen.Scopes.{Billing, Support}
  alias Samen.Web.{AccountHealth, Mount, Plane}
  alias Samen.WebTest.Repo

  setup do
    before = Application.get_env(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)

    for {step, group, suite} <- [{V04, :billing, Billing}, {V05, :support, Support}], sql <- step.create_sql(group),
        do: Repo.query!(SuiteMove.render(sql, suite.__samen_suite__().prefixes))

    crm = Mount.new(:crm, NewAppOfThisTest.Crm, Repo, plane: Plane.tenant())
    %{org: Ash.UUID.generate(), crm: crm, listed: before}
  end

  test "reads the organisation's own rows of the domains the app lists; CONTROL: an app that lists neither has no figures", %{org: org, crm: crm, listed: listed} do
    for org <- [org, Ash.UUID.generate()], do: Ash.Seed.seed!(Support.Ticket, %{org_id: org, subject: "Late", status: :open})
    scope = Mount.scope(crm, org)

    assert %{billing_available?: false, mrr_cents: nil, support_available?: false, open_tickets: nil} = AccountHealth.snapshot(crm, scope)

    Application.put_env(:samen_core, :host_domains, listed ++ [Billing, Support])
    assert %{billing_available?: true, mrr_cents: 0, active_subs: 0, support_available?: true, open_tickets: 1} = AccountHealth.snapshot(crm, scope)
  end
end
