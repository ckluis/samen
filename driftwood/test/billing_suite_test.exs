defmodule Driftwood.BillingSuiteTest do
  @moduledoc """
  Driftwood uses the framework's Billing on the tables `Driftwood.Billing` made, and the operator's own book is in them as the rows of the
  operator organisation (ADR-058, `Samen.Schema.V04`). The router goes on naming `Driftwood.Billing` and `Driftwood.Operator`; what each of the
  two reads is a question of whose rows they are.
  """
  use Driftwood.DataCase, async: false

  alias Samen.Billing.Platform
  alias Samen.Scopes.Billing
  alias Samen.Web.{AccountHealth, Mount, Plane}
  alias Samen.Web.Billing.Reads
  alias Driftwood.Repo

  @operator Application.compile_env!(:driftwood, :operator_org_id)
  @former ~w(dpc_customer dps_subscription dpp_plan dpr_price dpi_invoice dpy_payment dpu_usage dpe_entitlement dpv_subscription_event dpx_usage_event)

  setup do
    org = Ash.UUID.generate()
    make = fn changeset -> Ash.create!(changeset, authorize?: false) end

    own = Billing.Customer |> Ash.Changeset.for_create(:create, %{org_id: org, billing_name: "Its Own Customer", billing_email: "own@example.test"}, authorize?: false) |> make.()
    account = Billing.Customer |> Platform.stand_for(org, %{org_id: @operator, billing_name: "The Account", billing_email: "account@example.test"}) |> make.()
    {:ok, org: org, own: own, account: account}
  end

  defp mount(namespace, plane \\ Plane.tenant()), do: Mount.new(:billing, namespace, Repo, plane: plane)

  defp customers(mount, org) do
    {:ok, rows} = Mount.resource(mount, Customer) |> Ash.Query.ensure_selected([:billing_name]) |> Ash.read(scope: Mount.scope(mount, org))
    Enum.map(rows, & &1.id)
  end

  test "both former names mean the one resource, and the operator's tables are gone" do
    for name <- [Customer, Subscription, Plan, Price, Invoice, Payment, Usage, Entitlement, SubscriptionEvent, UsageEvent], namespace <- [Driftwood.Billing, Driftwood.Operator] do
      assert Mount.resource(mount(namespace), name) == Module.concat(Billing, name)
    end

    assert Samen.Catalog.table_name(Billing.Customer) == "fbc_customer"
    for table <- @former, do: assert(Repo.query!("SELECT to_regclass($1)::text", [table]).rows == [[nil]])
    assert Repo.query!("SELECT to_regclass('fbc_customer')::text").rows == [["fbc_customer"]]
  end

  test "RED: an organisation does not read the operator's book in the same table, nor the operator the organisation's; CONTROL: each reads its own", context do
    %{org: org, own: own, account: account} = context

    for namespace <- [Driftwood.Billing, Driftwood.Operator] do
      assert customers(mount(namespace), org) == [own.id]
      assert account.id in customers(mount(namespace), @operator)
      refute own.id in customers(mount(namespace), @operator)
    end
  end

  test "the operator's plane without a grant sees an organisation's customer masked; the organisation sees it clear", %{org: org} do
    clear = Reads.customers(mount(Driftwood.Billing), Mount.scope(mount(Driftwood.Billing), org))
    assert [%{billing_name: "Its Own Customer"}] = clear

    operator = mount(Driftwood.Billing, Plane.operator("op-billing-suite", org, "session"))
    masked = Reads.customers(operator, Mount.scope(operator, org))
    assert [%{billing_name: name, billing_email: email}] = masked
    Samen.MaskingCase.assert_plane_masked!(name, "Its Own Customer")
    Samen.MaskingCase.assert_plane_masked!(email, "own@example.test")
  end

  test "the operator's list of accounts finds the customer that stands for the organisation", %{org: org, account: account} do
    Samen.Scopes.Identity.Org
    |> Ash.Changeset.for_create(:create, %{name: "Account of the suite test"}, authorize?: false)
    |> Ash.Changeset.force_change_attributes(%{id: org, org_id: @operator})
    |> Ash.create!(authorize?: false)

    console = Mount.new(:operator, Driftwood.Operator, Repo, plane: Plane.tenant())
    rows = Samen.Web.Operator.Reads.accounts(console, Mount.scope(console, @operator), @operator)
    assert [%{__customer__: %{id: id, billing_name: "The Account"}}] = Enum.filter(rows, &(&1.tenant_org_id == org))
    assert id == account.id
  end

  test "the health of a CRM page reads the organisation's own billing", %{org: org} do
    crm = Mount.new(:crm, Driftwood.Crm, Repo, plane: Plane.tenant())
    assert %{billing_available?: true, active_subs: 0} = AccountHealth.snapshot(crm, Mount.scope(crm, org))
  end
end
