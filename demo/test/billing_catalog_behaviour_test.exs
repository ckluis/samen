defmodule Demo.BillingCatalogBehaviourTest do
  @moduledoc """
  Catalog text of the billing scope, pinned to behaviour.

  Each test reads a sentence about access, a limit or the life of a row from demo's live catalog
  (`Samen.AI.Catalog.schema/0`) and, next to it, runs the real action through the real policy stack on demo's
  mounted resources. If the code stops doing what a sentence says, the behaviour assertion fails; if the sentence is
  edited away from the behaviour, the wording assertion fails. Every RED step pairs with a CONTROL.
  """
  use Demo.DataCase, async: false

  require Ash.Query

  alias Demo.BillingScope.{Customer, Entitlement, Invoice, Payment, Plan, Price, Subscription, SubscriptionEvent, Usage, UsageEvent}
  alias Samen.AI.Catalog
  alias Samen.Billing.{Meter, Quota, UsageTally}

  @start ~U[2026-07-01 00:00:00Z]
  @stop ~U[2026-08-01 00:00:00Z]

  defp table(resource) do
    name = AshPostgres.DataLayer.Info.table(resource)
    Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == name))
  end

  defp field(resource, name), do: Enum.find(table(resource)["fields"], &(&1["logical_name"] == name))
  defp described(resource, name), do: field(resource, name)["description"]
  defp related(resource, name), do: Enum.find(table(resource)["relationships"], &(&1["name"] == name))["description"]
  defp resource_text(resource), do: table(resource)["description"]

  defp org, do: Ash.UUID.generate()
  defp actor(org_id, role), do: %{id: Ash.UUID.generate(), org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}

  defp create(resource, attrs, actor, action \\ :create),
    do: resource |> Ash.Changeset.for_create(action, attrs, actor: actor) |> Ash.create(actor: actor)

  defp upd(record, attrs, actor, action \\ :update),
    do: record |> Ash.Changeset.for_update(action, attrs, actor: actor) |> Ash.update(actor: actor)

  # rows of the billing engines, which write past the policies
  @engines [Subscription, Invoice, Payment, Entitlement]

  defp mk!(resource, org_id, attrs) do
    attrs = Map.put(attrs, :org_id, org_id)
    assert {:ok, row} = if(resource in @engines, do: engine(resource, attrs), else: create(resource, attrs, actor(org_id, :admin)))
    row
  end

  defp engine(record_or_resource, attrs, action \\ :create)
  defp engine(resource, attrs, action) when is_atom(resource), do: resource |> Ash.Changeset.for_create(action, attrs, authorize?: false) |> Ash.create()
  defp engine(record, attrs, action), do: record |> Ash.Changeset.for_update(action, attrs, authorize?: false) |> Ash.update()

  defp plan!(org_id, name, cents) do
    plan = mk!(Plan, org_id, %{name: name})
    mk!(Price, org_id, %{plan_id: plan.id, unit_amount: Samen.Type.Money.from_cents(cents, :USD)})
    plan
  end

  defp subscription!(org_id, plan, attrs \\ %{}) do
    customer = mk!(Customer, org_id, %{})
    mk!(Subscription, org_id, Map.merge(%{customer_id: customer.id, plan_id: plan.id}, attrs))
  end

  defp capture(org_id, sub_id, ref, attrs) do
    event = %{metric: :api_calls, quantity: 1, source_ref: ref, subscription_id: sub_id, occurred_at: ~U[2026-07-15 12:00:00Z]}
    Meter.record(org_id, Map.merge(event, attrs), resource: UsageEvent)
  end

  test "every table, field and relationship of the billing scope says what it holds" do
    for resource <- [Customer, Subscription, Plan, Price, Invoice, Payment, Usage, SubscriptionEvent, UsageEvent, Entitlement] do
      assert is_binary(resource_text(resource)), "#{inspect(resource)} has no text"

      own = Enum.reject(table(resource)["fields"], &(&1["logical_name"] in ~w(id org_id custom inserted_at updated_at archived_at archived_by_id)))
      refs = for r <- Ash.Resource.Info.relationships(resource), do: to_string(r.source_attribute)
      assert own != []
      for f <- own, f["logical_name"] not in refs, do: assert(is_binary(f["description"]), "#{inspect(resource)}.#{f["logical_name"]} has no text")
      for r <- table(resource)["relationships"], do: assert(is_binary(r["description"]), "#{inspect(resource)}.#{r["name"]} has no text")
    end
  end

  test "Writes need the role each table names, or are the billing engines' alone, and stay in the organization" do
    a = org()
    b = org()
    plan = plan!(a, "team", 5_000)
    foreign_plan = plan!(b, "team", 5_000)
    sub = subscription!(a, plan)
    foreign_customer = mk!(Customer, b, %{})
    customer = mk!(Customer, a, %{})

    for {resource, attrs} <- [{Plan, %{name: "solo"}}, {Price, %{plan_id: plan.id, unit_amount: Samen.Type.Money.from_cents(1, :USD)}}] do
      assert resource_text(resource) =~ "Writes need the admin role; reads are limited to the actor's own organization"
      attrs = Map.put(attrs, :org_id, a)
      assert {:error, %Ash.Error.Forbidden{}} = create(resource, attrs, actor(a, :member))
      assert {:error, _} = create(resource, attrs, actor(b, :admin))
      assert {:ok, row} = create(resource, attrs, actor(a, :admin))
      assert row.id in Enum.map(Ash.read!(resource, actor: actor(a, :viewer)), & &1.id)
      refute row.id in Enum.map(Ash.read!(resource, actor: actor(b, :admin)), & &1.id)
    end

    # RED: an owner writes none of these; CONTROL: the engine does
    for {resource, attrs} <- [
          {Subscription, %{customer_id: customer.id, plan_id: plan.id}},
          {Invoice, %{customer_id: customer.id}},
          {Payment, %{customer_id: customer.id, amount_cents: 1}},
          {Entitlement, %{subscription_id: sub.id, feature: :api_access}}
        ] do
      said = if resource == Payment, do: "No actor writes these rows", else: "Written by the billing engines, and by an admin on the billing pages"
      assert resource_text(resource) =~ said <> "; reads are limited to the actor's own organization"
      attrs = Map.put(attrs, :org_id, a)
      assert {:error, %Ash.Error.Forbidden{}} = create(resource, attrs, actor(a, :owner))
      assert {:ok, row} = engine(resource, attrs)
      assert row.id in Enum.map(Ash.read!(resource, actor: actor(a, :viewer)), & &1.id)
      refute row.id in Enum.map(Ash.read!(resource, actor: actor(b, :admin)), & &1.id)
    end

    # RED: a row of another organization is refused as customer or plan; CONTROL: the rows above are the own ones
    assert related(Subscription, "plan") =~ "a write is refused unless the plan is in the same organization"
    assert related(Subscription, "customer") =~ "a write is refused unless the customer is in the same organization"
    assert {:error, %Ash.Error.Invalid{}} = engine(Subscription, %{org_id: a, customer_id: customer.id, plan_id: foreign_plan.id})
    assert {:error, %Ash.Error.Invalid{}} = engine(Subscription, %{org_id: a, customer_id: foreign_customer.id, plan_id: plan.id})
  end

  test "SubscriptionEvent: every create and update of a subscription appends one movement, which nobody changes" do
    assert resource_text(Subscription) =~ "Every create and update is also recorded as a subscription movement"
    assert resource_text(SubscriptionEvent) =~ "No actor writes, changes or deletes a row"
    assert described(Subscription, "status") =~ "Active, trialing and past_due count towards recurring revenue; the other states count as none"
    assert described(SubscriptionEvent, "mrr_delta_cents") =~ "negative when it fell; 0 for a noop"
    assert field(SubscriptionEvent, "mrr_delta_cents")["units"] == "minor units of the currency"

    a = org()
    sub = subscription!(a, plan!(a, "team", 5_000))
    moves = fn -> SubscriptionEvent |> Ash.Query.filter(subscription_id == ^sub.id) |> Ash.Query.sort(:occurred_at) |> Ash.read!(authorize?: false) end

    assert [%{from_status: nil, to_status: :active, mrr_before_cents: 0, mrr_after_cents: 5_000, mrr_delta_cents: 5_000}] = moves.()

    # past_due still counts, so nothing moves; cancelled counts as none
    {:ok, sub} = engine(sub, %{status: :past_due}, :update)
    assert [_, %{kind: :noop, mrr_delta_cents: 0, reason: :price_change}] = moves.()
    {:ok, _} = engine(sub, %{status: :cancelled}, :update)
    assert [_, _, %{mrr_after_cents: 0, mrr_delta_cents: -5_000, reason: :status_change}] = moves.()

    assert [:create, :read] = SubscriptionEvent |> Ash.Resource.Info.actions() |> Enum.map(& &1.type) |> Enum.uniq() |> Enum.sort()
    direct = %{org_id: a, subscription_id: sub.id, kind: :noop, to_status: :cancelled, occurred_at: DateTime.utc_now()}
    assert {:error, %Ash.Error.Forbidden{}} = create(SubscriptionEvent, direct, actor(a, :owner), :append)
    assert {:ok, _} = engine(SubscriptionEvent, direct, :append)
  end

  test "UsageEvent and Usage: only the meter writes an event, a repeat is one row, and the total is computed again" do
    assert resource_text(UsageEvent) =~ "written only by Samen.Billing.Meter and never changed or deleted. The same event captured twice is one row"
    assert resource_text(Usage) =~ "Nobody writes a total directly"
    assert described(Usage, "quantity") =~ "A rebuild replaces it by the sum computed again and never adds to it"
    assert described(Usage, "reported_quantity") =~ "It only moves forward, never past the quantity"
    assert described(Usage, "period_start") =~ "an event at this very moment belongs to it"
    assert described(Usage, "period_end") =~ "an event at this very moment belongs to the next one"

    a = org()
    sub = subscription!(a, plan!(a, "metered", 100))
    assert {:ok, :recorded} = capture(a, sub.id, "req-1", %{quantity: 3, occurred_at: @start})
    assert {:ok, :duplicate} = capture(a, sub.id, "req-1", %{quantity: 3, occurred_at: @start})
    assert {:ok, :recorded} = capture(a, sub.id, "req-2", %{quantity: 4})
    assert {:ok, :recorded} = capture(a, sub.id, "req-3", %{quantity: 100, occurred_at: @stop})

    # RED: a direct event or total is refused, an admin's included
    direct = %{org_id: a, metric: :api_calls, quantity: 1, subscription_id: sub.id}
    assert {:error, %Ash.Error.Forbidden{}} = create(UsageEvent, Map.merge(direct, %{idempotency_key: Ash.UUID.generate(), occurred_at: DateTime.utc_now()}), actor(a, :admin), :record)
    assert {:error, %Ash.Error.Forbidden{}} = create(Usage, Map.merge(direct, %{period_start: @start, period_end: @stop}), actor(a, :admin), :rebuild_tally)

    rebuild = fn -> UsageTally.rebuild(a, sub.id, @start, @stop, usage: Usage, usage_event: UsageEvent) end
    assert {:ok, %{api_calls: 7}} = rebuild.()
    assert {:ok, %{api_calls: 7}} = rebuild.()
    assert [%{quantity: 7, reported_quantity: 0} = total] = Ash.read!(Usage, actor: actor(a, :viewer))

    # reported: forward and within the quantity, or refused
    assert {:error, %Ash.Error.Forbidden{}} = upd(total, %{reported_quantity: 5}, actor(a, :admin), :mark_reported)
    stamp = fn row, n -> row |> Ash.Changeset.for_update(:mark_reported, %{reported_quantity: n}) |> Ash.update(authorize?: false) end
    assert {:ok, total} = stamp.(total, 5)
    assert {:error, _} = stamp.(total, 4)
    assert {:error, _} = stamp.(total, 8)
    assert {:ok, %{reported_quantity: 7}} = stamp.(total, 7)
  end

  test "Entitlement: a limit counts the current period, an empty one is unlimited, and a row that is not granted gives nothing" do
    assert described(Entitlement, "limit") =~ "With a metric, empty means unlimited; Samen.Billing.Quota answers from it and never stops a capture"
    assert described(Entitlement, "granted") =~ "A row that is not granted gives no access"
    assert described(Entitlement, "expires_at") =~ "empty means that it has no end"
    assert described(Subscription, "current_period_end") =~ "A usage quota gives no answer once it has passed"

    a = org()
    sub = subscription!(a, plan!(a, "metered", 100), %{current_period_start: @start, current_period_end: @stop})
    row = mk!(Entitlement, a, %{subscription_id: sub.id, feature: :api_access, metric: :api_calls, limit: 5})
    ask = fn n, at -> Quota.within_limit?(a, :api_calls, n, at: at, entitlement: Entitlement, subscription: Subscription, usage_event: UsageEvent) end
    during = ~U[2026-07-20 12:00:00Z]

    assert {:ok, :recorded} = capture(a, sub.id, "one", %{quantity: 4})
    assert {:ok, true} = ask.(1, during)
    assert {:ok, false} = ask.(2, during)
    assert {:error, _} = ask.(1, DateTime.add(@stop, 60))

    # the limit never stops a capture
    assert {:ok, :recorded} = capture(a, sub.id, "two", %{quantity: 50})
    assert {:ok, false} = ask.(1, during)

    {:ok, row} = engine(row, %{limit: nil}, :update)
    assert {:ok, true} = ask.(1_000, during)
    {:ok, _} = engine(row, %{granted: false}, :update)
    refute match?({:ok, true}, ask.(1, during))
  end
end
