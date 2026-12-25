defmodule Samen.Web.Billing.PlatformRowsTest do
  @moduledoc """
  `Samen.Billing.PlatformRows` over real resources: what an organisation pays the app's own company stands in the organisation's
  book, put there by `Samen.Billing.AshCheckoutMirror`, and moves to the operator's.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Billing.{AshCheckoutMirror, Entitlements, Platform, PlatformMirror, PlatformRows, Quota}
  alias Samen.WebTest.{Billing, Operator, Repo}

  @operator "0f000000-0000-4000-8000-0000000000bb"
  @platform %{namespace: Operator, repo: Repo, operator_org_id: @operator}
  @later ~U[2099-01-01 00:00:00Z]
  @sooner ~U[2098-01-01 00:00:00Z]
  @wiring %{
    subscription: Billing.Subscription,
    entitlement: Billing.Entitlement,
    plan: Billing.Plan,
    customer: Billing.Customer,
    subscription_ref_attr: :provider_subscription_ref,
    customer_ref_attr: :provider_customer_ref
  }

  setup do
    {:ok, _} =
      Platform.sync_plans(@platform, [
        %{key: "starter", label: "Starter", amount: 1900, features: [:basic], price_ref: "price_starter"},
        %{key: "team", label: "Team", amount: 4900, features: [:basic, :api_access, :sso], price_ref: "price_team"}
      ])

    {:ok, tenant: Ash.UUID.generate(), other: Ash.UUID.generate()}
  end

  defp make!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
  defp change!(row, attrs), do: row |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!()
  defp rows(resource, org), do: resource |> Ash.Query.filter(org_id == ^org) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false)
  defp audited(subscription), do: for(event <- Samen.AuditEvent.for_subject(Repo, subscription.id), event.event_type == "billing_platform_row", do: event.detail)

  defp snapshot(ref, overrides) do
    Map.merge(
      %{provider_subscription_id: ref, provider_customer_id: "cus_#{ref}", status: :active, current_period_start: ~U[2020-01-01 00:00:00Z], current_period_end: @later},
      overrides
    )
  end

  # a checkout stored among the organisation's own rows; `price` is the provider's price on its own plan
  defp bought!(org, ref, price \\ "price_team", features \\ [:basic, :api_access], overrides \\ %{}) do
    plan = make!(Billing.Plan, %{org_id: org, name: "plan-#{ref}", label: "Bought", interval: :monthly, features: Map.new(features, &{to_string(&1), true})})
    if price, do: make!(Billing.Price, %{org_id: org, plan_id: plan.id, unit_amount: Samen.Type.Money.from_cents(4900), interval: :monthly, active: true, provider_price_ref: price})
    {:ok, %{subscription: subscription}} = AshCheckoutMirror.activate(@wiring, %{org_id: org, plan_id: plan.id, snapshot: snapshot(ref, overrides)})
    subscription
  end

  defp list!, do: with({:ok, rows} <- PlatformRows.list(@platform, Billing), do: rows)

  defp run(argv) do
    test = self()
    code = PlatformRows.command(@platform, Billing, argv, &send(test, {:said, &1}))
    {code, said()}
  end

  defp said do
    receive do
      {:said, line} -> [line | said()]
    after
      0 -> []
    end
  end

  defp everything(orgs) do
    for org <- [@operator | orgs], book <- [Billing, Operator], name <- [Customer, Subscription, Entitlement], row <- rows(Module.concat(book, name), org) do
      {row.__struct__, row.id, Map.take(row, [:org_id, :status, :provider_subscription_ref, :granted, :expires_at, :feature, :metric, :limit])}
    end
    |> Enum.sort()
  end

  test "a dry run names what would move and changes nothing; --apply with that number moves it", %{tenant: tenant} do
    mine = bought!(tenant, "sub_1")
    before = everything([tenant])

    assert {0, [line, "1 to move; nothing was changed. To move them, add --apply --count 1"]} = run([])
    assert line == "subscription #{mine.id} of organisation #{tenant} (active, the organisation's only; may use api_access, basic)"
    assert everything([tenant]) == before

    for argv <- [["--apply"], ["--apply", "--count", "2"]] do
      assert {1, [_, "nothing was changed: --count must be the number of rows to move, 1"]} = run(argv)
      assert everything([tenant]) == before
    end

    assert {1, ["usage: " <> _]} = run(["--aply"])
    assert {0, [_, "1 of 1 moved"]} = run(["--apply", "--count", "1"])
    assert {0, ["no subscription to move"]} = run(["--apply", "--count", "0"])
  end

  test "the operator's row is the only one, and the organisation may use what it could before, no more and no less", %{tenant: tenant, other: other} do
    mine = bought!(tenant, "sub_1", "price_team", [:basic, :api_access], %{status: :past_due, trial_end: @sooner})
    Repo.query!("INSERT INTO wbu_usage (wbu_org_id, wbu_subscription_id, wbu_metric, wbu_quantity, wbu_inserted_at, wbu_updated_at) VALUES ($1, $2, 'api_calls', 3, now(), now())", Enum.map([tenant, mine.id], &Ecto.UUID.dump!/1))
    refute Platform.entitled?(@platform, tenant, :basic)

    assert [%{kind: :tenant_only, problem: nil} = row] = list!()
    assert PlatformRows.move(@platform, Billing, row) == :ok

    assert {:ok, %{subscription: ours, plan: %{name: "team"}, customer_ref: "cus_sub_1", live?: true}} = Platform.subscription(@platform, tenant)
    assert %{provider_subscription_ref: "sub_1", status: :past_due, current_period_end: @later, trial_end: @sooner} = ours
    assert Platform.entitled?(@platform, tenant, :basic) and Platform.entitled?(@platform, tenant, :api_access)
    # the operator's plan has a third feature, which this organisation did not have
    refute Platform.entitled?(@platform, tenant, :sso)
    assert Platform.subscription(@platform, other) == {:ok, nil}

    assert [%{id: id, provider_subscription_ref: nil, status: :inactive}] = rows(Billing.Subscription, tenant)
    assert id == mine.id
    assert Entitlements.entitled_direct?(tenant, :basic, "wbe_entitlement", Repo) == {:ok, false}
    assert [%{quantity: 3}] = rows(Billing.Usage, tenant)

    assert audited(mine) == ["by=server_command kind=tenant_only status=past_due"]
    assert list!() == []

    # from now on the provider's events change the operator's row
    assert {:ok, _} = PlatformMirror.write_snapshot(@platform, snapshot("sub_1", %{plan_ref: "price_starter"}), :active)
    assert Platform.entitled?(@platform, tenant, :basic)
    refute Platform.entitled?(@platform, tenant, :api_access)
  end

  test "in both books: the operator's state stays, and a permission is never shorter than either said", %{tenant: tenant} do
    mine = bought!(tenant, "sub_1", "price_team", [:basic, :api_access, :sso])
    [basic, api, sso] = for feature <- [:basic, :api_access, :sso], do: Enum.find(rows(Billing.Entitlement, tenant), &(&1.feature == feature))
    change!(basic, %{expires_at: @sooner})
    change!(sso, %{granted: false})

    {:ok, _} = PlatformMirror.activate(@platform, %{org_id: tenant, snapshot: snapshot("sub_1", %{plan_ref: "price_team", status: :trialing, cancel_at: @later})})
    for %{feature: :api_access} = row <- rows(Operator.Entitlement, @operator), do: change!(row, %{granted: false})

    assert [%{kind: :both, problem: nil} = row] = list!()
    assert PlatformRows.move(@platform, Billing, row) == :ok

    assert [%{status: :trialing}] = rows(Operator.Subscription, @operator)
    ends = for row <- rows(Operator.Entitlement, @operator), row.granted, into: %{}, do: {row.feature, row.expires_at}
    assert ends == %{basic: @later, api_access: api.expires_at, sso: @later}
    assert [%{provider_subscription_ref: nil}] = rows(Billing.Subscription, tenant)
    assert ["by=server_command kind=both status=active"] = audited(mine)
  end

  test "a permission that ended before does not come back", %{tenant: tenant} do
    bought!(tenant, "sub_1", "price_team", [:basic], %{status: :cancelled, cancel_at: ~U[2020-01-01 00:00:00Z]})
    for row <- rows(Billing.Entitlement, tenant), do: change!(row, %{expires_at: ~U[2020-01-01 00:00:00Z]})

    assert {0, [line, "1 of 1 moved"]} = run(["--apply", "--count", "1"])
    assert line =~ "no access"
    refute Platform.entitled?(@platform, tenant, :basic)
  end

  test "RED: what an organisation sells its own customers stays; CONTROL: named with a plan of the operator, it moves", %{tenant: tenant} do
    own = bought!(tenant, "sub_own", "price_of_its_own")
    make!(Billing.Subscription, %{org_id: tenant, customer_id: own.customer_id, status: :active})
    before = everything([tenant])

    assert {0, [line, "no subscription to move"]} = run(["--apply", "--count", "1"])
    assert line =~ "not known: subscription #{own.id}" and line =~ "--subscription #{own.id}=<plan of the operator>"

    for value <- ["#{own.id}=nothing", own.id] do
      assert {0, ["cannot move: " <> _, "no subscription to move"]} = run(["--subscription", value, "--apply", "--count", "1"])
    end

    stranger = Ash.UUID.generate()
    {0, lines} = run(["--subscription", stranger <> "=team"])
    assert "not found: no subscription #{stranger} with a provider reference" in lines
    assert everything([tenant]) == before

    assert {0, [_, "1 of 1 moved"]} = run(["--subscription", "#{own.id}=team", "--apply", "--count", "1"])
    assert Platform.entitled?(@platform, tenant, :api_access)
  end

  test "RED: the provider's customer stands for another organisation, or has no reference: refused; CONTROL: the others move", %{tenant: tenant, other: other} do
    {:ok, _} = PlatformMirror.activate(@platform, %{org_id: other, snapshot: snapshot("sub_other", %{plan_ref: "price_team", provider_customer_id: "cus_sub_1"})})
    bought!(tenant, "sub_1")
    nameless = bought!(tenant, "sub_2")
    Billing.Customer |> Ash.get!(nameless.customer_id, authorize?: false) |> change!(%{provider_customer_ref: nil})
    bought!(tenant, "sub_3")
    before = everything([tenant, other])

    assert [%{problem: :customer_of_another_organisation} = first, %{problem: :no_customer_reference} = second, %{problem: nil}] = Enum.sort_by(list!(), & &1.ref)
    assert PlatformRows.move(@platform, Billing, first) == {:error, :customer_of_another_organisation}
    assert PlatformRows.move(@platform, Billing, second) == {:error, :no_customer_reference}
    assert everything([tenant, other]) == before

    {0, lines} = run(["--apply", "--count", "1"])
    assert Enum.any?(lines, &(&1 =~ "cannot move" and &1 =~ "for another organisation"))
    assert List.last(lines) == "1 of 1 moved"
  end

  test "a row that changed since it was listed is not moved, and nothing of it is written", %{tenant: tenant} do
    mine = bought!(tenant, "sub_1")
    [row] = list!()
    change!(mine, %{provider_subscription_ref: "sub_changed"})
    before = everything([tenant])
    assert PlatformRows.move(@platform, Billing, row) == {:error, :moved_meanwhile}
    assert everything([tenant]) == before
    assert audited(mine) == []
  end

  test "a limit goes along: the quota reads it in the operator's book and counts the organisation's own usage", %{tenant: tenant, other: other} do
    bought!(tenant, "sub_1", "price_team", [:basic])
    [basic] = rows(Billing.Entitlement, tenant)
    change!(basic, %{metric: :api_calls, limit: 5})
    ask = fn org, quantity, opts -> Quota.within_limit?(org, :api_calls, quantity, [usage_event: Billing.UsageEvent] ++ opts) end
    own = [entitlement: Billing.Entitlement, subscription: Billing.Subscription]
    assert ask.(tenant, 5, own) == {:ok, true}

    assert {0, _} = run(["--apply", "--count", "1"])

    for {org, key} <- [{tenant, "a"}, {other, "b"}] do
      {:ok, :recorded} = Samen.Billing.Meter.record(org, %{metric: :api_calls, quantity: 2, source_ref: key}, resource: Billing.UsageEvent)
    end

    assert ask.(tenant, 3, platform: @platform) == {:ok, true}
    assert ask.(tenant, 4, platform: @platform) == {:ok, false}
    # neither the organisation's former rows nor another organisation's subscription answer
    assert ask.(tenant, 1, own) == {:error, :no_limit}
    assert ask.(other, 1, platform: @platform) == {:error, :no_limit}
    assert ask.(tenant, 1, platform: Map.delete(@platform, :operator_org_id)) == {:error, :no_operator_org}
  end

  test "usage of the running period goes along; that of an earlier period and of another organisation stays as it was", %{tenant: tenant, other: other} do
    mine = bought!(tenant, "sub_1", "price_team", [:basic], %{current_period_start: ~U[2026-02-01 00:00:00Z]})
    change!(hd(rows(Billing.Entitlement, tenant)), %{metric: :api_calls, limit: 10})
    others = bought!(other, "sub_2")

    used = fn org, subscription, quantity, at ->
      {:ok, :recorded} =
        Samen.Billing.Meter.record(org, %{metric: :api_calls, quantity: quantity, source_ref: "#{quantity}", subscription_id: subscription, occurred_at: at}, resource: Billing.UsageEvent)
    end

    used.(tenant, mine.id, 1, ~U[2026-01-31 23:59:59.999999Z])
    used.(tenant, mine.id, 2, ~U[2026-02-01 00:00:00.000000Z])
    used.(tenant, mine.id, 3, ~U[2026-02-10 00:00:00.000000Z])
    used.(tenant, nil, 4, ~U[2026-02-10 00:00:00.000000Z])
    used.(other, others.id, 5, ~U[2026-02-10 00:00:00.000000Z])

    row = Enum.find(list!(), &(&1.id == mine.id))
    assert PlatformRows.move(@platform, Billing, row) == :ok

    {:ok, %{subscription: ours}} = Platform.subscription(@platform, tenant)
    of = fn org -> for event <- rows(Billing.UsageEvent, org), into: %{}, do: {event.quantity, event.subscription_id} end
    assert of.(tenant) == %{1 => mine.id, 2 => ours.id, 3 => ours.id, 4 => nil}
    assert of.(other) == %{5 => others.id}
    assert audited(mine) == ["by=server_command kind=tenant_only status=active usage_events=2"]
  end

  test "without an operator organisation nothing is listed", %{tenant: tenant} do
    bought!(tenant, "sub_1")
    assert PlatformRows.list(Map.delete(@platform, :operator_org_id), Billing) == {:error, :no_operator_org}
    assert PlatformRows.command(Map.delete(@platform, :operator_org_id), Billing, [], &send(self(), &1)) == 1
    assert_received "nothing was changed: the configuration names no operator organisation" <> _
  end
end
