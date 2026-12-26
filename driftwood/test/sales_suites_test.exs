defmodule Driftwood.SalesSuitesTest do
  @moduledoc """
  Crm, SalesOps and Marketing are the framework's (ADR-058), on the tables driftwood had: what the app wrote before, and a page or a link
  that says the app's former domain, find them.
  """
  use Driftwood.DataCase, async: false

  alias Driftwood.Repo
  alias Samen.Scopes.{Crm, Marketing, SalesOps}
  alias Samen.Web.{AccountHealth, Mount}
  alias Samen.Web.ObjectRef.Catalog

  @tables %{
    Crm.Company => "fcm_company",
    Crm.Person => "fpr_person",
    Crm.Opportunity => "fop_opportunity",
    SalesOps.Lead => "dls_lead",
    Marketing.Campaign => "fmc_campaign",
    Marketing.Send => "fmn_send"
  }

  test "each resource uses the table it had, and the catalog names the framework's module" do
    for {module, table} <- @tables do
      assert Samen.Catalog.table_name(module) == table
      assert Repo.query!("SELECT tam_resource FROM tam_table WHERE tam_table_name = $1", [table]).rows == [[inspect(module)]]
    end
  end

  test "a page mounted under the name of before, and a reference kept in a row, find the framework's resource" do
    mount = Mount.new(:crm, Driftwood.Crm, Repo)
    assert Mount.resource(mount, Person) == Crm.Person
    assert Catalog.resource_for(mount, "crm.person") == {:ok, Crm.Person}
    assert Samen.ObjectKey.key_for(Crm.Company) == "crm.company"
    # CONTROL: a domain the app does not have
    refute match?({:ok, _}, Catalog.resource_for(mount, "outreach.sequence"))
  end

  test "a company starts workflows, and the freight resources refer to it and to the load" do
    assert Samen.Automation.EventSources.sends?(Crm.Company, "updated")
    refute Samen.Automation.EventSources.sends?(Crm.Person, "updated")
    assert Ash.Resource.Info.relationship(Driftwood.Freight.Settlement, :carrier).destination == Crm.Company
    assert Ash.Resource.Info.relationship(Driftwood.Freight.Settlement, :load).destination == Crm.Opportunity
  end

  test "the page of a company finds the app's own Billing and Support, under either name of the CRM" do
    org = Ash.UUID.generate()

    for namespace <- [Crm, Driftwood.Crm] do
      mount = Mount.new(:crm, namespace, Repo)
      assert %{billing_available?: true, support_available?: true} = AccountHealth.snapshot(mount, Mount.scope(mount, org))
    end
  end
end
