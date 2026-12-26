defmodule Samen.Web.BillingManualEntryTest do
  @moduledoc """
  Invoices, subscriptions, payments, entitlements and their ledgers are written by the billing engines. What an admin enters by hand on
  a billing page goes through `Samen.Billing.ManualEntry`: the admin role, the own organization, the tenant's own plane, and an audit
  event in the same transaction. Every RED step pairs with a CONTROL.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Billing.ManualEntry
  alias Samen.Web.Billing.Reads
  alias Samen.WebTest.Billing.{Entitlement, Invoice, Payment, Subscription, SubscriptionEvent}
  alias Samen.WebTest.Repo

  setup do
    %{org_id: org, billing: billing} = Seeds.seed_all()
    {:ok, org: org, billing: billing}
  end

  defp scope(org, attrs \\ %{}), do: %Samen.Scope{actor: Map.merge(%{id: Ash.UUID.generate(), org_id: org, role: :admin, kind: :tenant, plane: :tenant}, attrs)}
  defp invoice(billing), do: %{customer_id: billing.customer.id, amount_due_cents: 500, status: :open, currency: "USD"}
  defp count(resource, org), do: resource |> Ash.Query.filter(org_id == ^org) |> Ash.count!(authorize?: false)

  test "RED: no actor writes the billing records through the resource, an owner included; CONTROL: the engines do", %{org: org, billing: billing} do
    owner = scope(org, %{role: :owner})

    for {resource, action} <- [{Invoice, :create}, {Subscription, :create}, {Payment, :create}, {Entitlement, :create}, {SubscriptionEvent, :append}] do
      floors = resource |> Samen.Policy.Rights.table() |> Enum.filter(fn {_name, type, _} -> type in [:create, :update, :destroy] end)
      assert {action, :create, :nobody} in floors
      for {name, _type, floor} <- floors, do: assert(floor == :nobody, "#{inspect(resource)}.#{name}: #{floor}")
    end

    attrs = Map.put(invoice(billing), :org_id, org)
    assert {:error, %Ash.Error.Forbidden{}} = Invoice |> Ash.Changeset.for_create(:create, attrs, scope: owner) |> Ash.create()
    assert {:ok, _} = Invoice |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create()
  end

  test "an admin enters and deletes an invoice, each with an audit event that names the person and the row", %{org: org, billing: billing} do
    admin = scope(org)
    assert {:ok, row} = ManualEntry.create_invoice(Invoice, invoice(billing), admin)
    assert org_of(row) == org
    assert :ok = ManualEntry.delete_invoice(Invoice, row.id, admin)
    refute Ash.get!(Invoice, row.id, authorize?: false, not_found_error?: false)

    written = audit(row.id)
    assert Enum.map(written, & &1.actor_id) == [admin.actor.id, admin.actor.id]
    assert Enum.map(written, & &1.detail) == for(action <- ~w(create destroy), do: "resource=Samen.WebTest.Billing.Invoice action=#{action}")
  end

  test "RED: a member, a person without a role, an operator and nobody enter nothing", %{org: org, billing: billing} do
    before = count(Invoice, org)

    for refused <- [scope(org, %{role: :member}), scope(org, %{role: nil}), scope(org, %{plane: :operator}), scope(nil), nil] do
      assert {:error, :forbidden} = ManualEntry.create_invoice(Invoice, invoice(billing), refused)
      assert {:error, :forbidden} = ManualEntry.delete_invoice(Invoice, billing.invoice.id, refused)
      assert {:error, :forbidden} = ManualEntry.delete_subscription(Subscription, billing.subscription.id, refused)
      assert {:error, :forbidden} = ManualEntry.set_entitlement(Entitlement, %{subscription_id: billing.subscription.id, feature: :sso, granted: true}, refused)
    end

    assert count(Invoice, org) == before
    assert {:ok, _} = ManualEntry.create_invoice(Invoice, invoice(billing), scope(org, %{role: :owner}))
  end

  test "RED: an entry stays in the person's own organization, whatever the input says", %{org: org, billing: billing} do
    stranger = scope(Ash.UUID.generate())
    assert {:error, :not_found} = ManualEntry.delete_invoice(Invoice, billing.invoice.id, stranger)
    assert {:error, :not_found} = ManualEntry.delete_subscription(Subscription, billing.subscription.id, stranger)
    # the customer belongs to the other organization, and org_id of the input is not read
    assert {:error, %Ash.Error.Invalid{}} = ManualEntry.create_invoice(Invoice, Map.put(invoice(billing), :org_id, org), stranger)
    assert {:ok, row} = ManualEntry.create_invoice(Invoice, Map.put(invoice(billing), :org_id, stranger.actor.org_id), scope(org))
    assert org_of(row) == org
  end

  test "an entitlement is one row per subscription and feature, and a second entry changes it", %{org: org, billing: billing} do
    attrs = %{subscription_id: billing.subscription.id, feature: :sso, granted: true}
    before = count(Entitlement, org)
    assert {:ok, %{granted: true} = row} = ManualEntry.set_entitlement(Entitlement, attrs, scope(org))
    assert {:ok, %{granted: false, id: id}} = ManualEntry.set_entitlement(Entitlement, %{attrs | granted: false}, scope(org))
    assert id == row.id
    assert count(Entitlement, org) == before + 1
    assert Enum.map(audit(row.id), & &1.detail) == for(action <- ~w(create update), do: "resource=Samen.WebTest.Billing.Entitlement action=#{action}")
  end

  test "an entitlement for another feature of the subscription is another row, and leaves the first as it is", %{org: org, billing: billing} do
    set = fn feature, granted -> ManualEntry.set_entitlement(Entitlement, %{subscription_id: billing.subscription.id, feature: feature, granted: granted}, scope(org)) end
    before = count(Entitlement, org)
    assert {:ok, %{granted: false} = first} = set.(:sso, false)
    assert {:ok, %{granted: true} = second} = set.(:audit_log, true)
    assert first.id != second.id
    assert count(Entitlement, org) == before + 2
    refute Ash.get!(Entitlement, first.id, authorize?: false).granted
  end

  test "RED: an entry that cannot be recorded does not take place; CONTROL: it does once the record can be written", %{org: org, billing: billing} do
    before = count(Invoice, org)
    Repo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_away")
    assert {:error, _} = ManualEntry.create_invoice(Invoice, invoice(billing), scope(org))
    Repo.query!("ALTER TABLE aud_chain_away RENAME TO aud_chain")
    assert count(Invoice, org) == before
    assert {:ok, _} = ManualEntry.create_invoice(Invoice, invoice(billing), scope(org))
  end

  test "the pages enter through it: an invoice, its deletion, a subscription's deletion", %{org: org, billing: billing} do
    mount = build_mount(:billing)
    admin = scope(org)
    params = %{"customer_id" => billing.customer.id, "amount_due_cents" => "700", "status" => "open", "currency" => "USD", "org_id" => Ash.UUID.generate()}
    assert {:ok, row} = Reads.create_invoice(mount, admin, params)
    assert org_of(row) == org
    assert :ok = Reads.delete_invoice(mount, admin, row.id)
    assert length(audit(row.id)) == 2
    assert {:error, :forbidden} = Reads.create_invoice(mount, scope(org, %{role: :member}), params)

    {:ok, sub} =
      Subscription
      |> Ash.Changeset.for_create(:create, %{org_id: org, customer_id: billing.customer.id, plan_id: billing.subscription.plan_id, status: :active}, authorize?: false)
      |> Ash.create()

    assert :ok = Reads.delete_subscription(mount, admin, sub.id)
    assert [%{detail: "resource=Samen.WebTest.Billing.Subscription action=destroy"}] = audit(sub.id)
  end

  defp org_of(row), do: Ash.load!(row, [:org_id], authorize?: false).org_id

  defp audit(subject), do: Repo |> Samen.AuditEvent.for_subject(subject) |> Enum.filter(&(&1.event_type == "billing_manual_entry")) |> Enum.sort_by(& &1.occurred_at, DateTime)
end
