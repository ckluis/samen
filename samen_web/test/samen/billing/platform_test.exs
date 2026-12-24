defmodule Samen.Web.Billing.PlatformTest do
  @moduledoc """
  `Samen.Billing.Platform` and `Samen.Billing.PlatformMirror` over real resources: the operator organisation sells plans to
  the organisations of the app. Events go the whole way of a delivery: stored envelope, worker, dispatch, mirror.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Billing.{Platform, PlatformMirror}
  alias Samen.Webhook.{Event, IngestWorker}
  alias Samen.WebTest.Operator

  @operator "0f000000-0000-4000-8000-0000000000bb"
  @platform %{namespace: Operator, repo: Samen.WebTest.Repo, operator_org_id: @operator}
  @period_end ~U[2031-02-01 00:00:00Z]

  defmodule Provider do
    @moduledoc "Answers `fetch_object/3` with the snapshot the test set: the provider's present state."
    def configured?(_), do: true
    def fetch_object(:subscription, id, %{test: pid}), do: :persistent_term.get({__MODULE__, pid, id}, {:error, :not_found})
    def set(id, snapshot), do: :persistent_term.put({__MODULE__, self(), id}, {:ok, snapshot})
  end

  setup do
    slots = [
      billing_provider: {Provider, %{test: self()}},
      billing_checkout_mirror: {PlatformMirror, @platform},
      billing_mirror: {PlatformMirror, @platform},
      webhook_dispatch: Samen.Billing.WebhookDispatch
    ]

    before = for {key, value} <- slots, do: {key, Application.fetch_env(:samen_core, key)} |> tap(fn _ -> Application.put_env(:samen_core, key, value) end)

    on_exit(fn ->
      for {key, old} <- before do
        case old do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    {:ok, tenant: Ash.UUID.generate(), other: Ash.UUID.generate()}
  end

  defp specs(overrides \\ %{}) do
    [
      Map.merge(%{key: "starter", label: "Starter", amount: 1900, features: [:basic], price_ref: "price_starter"}, overrides),
      %{key: "team", label: "Team", amount: 4900, features: [:basic, :api_access], price_ref: "price_team"}
    ]
  end

  defp sync!(specs \\ specs()) do
    assert {:ok, counts} = Platform.sync_plans(@platform, specs)
    counts
  end

  defp plan!(key) do
    {:ok, plans} = Platform.plans(@platform)
    Enum.find(plans, &(&1.plan.name == key)).plan
  end

  defp snapshot(overrides \\ %{}) do
    Map.merge(
      %{
        provider_customer_id: "cus_1",
        status: :active,
        current_period_start: ~U[2031-01-01 00:00:00Z],
        current_period_end: @period_end,
        cancel_at: nil,
        cancelled_at: nil,
        trial_end: nil,
        plan_ref: "price_starter",
        currency: "eur"
      },
      overrides
    )
  end

  # One delivery, as the ingress stores it and the worker processes it.
  defp deliver(kind, payload, at \\ DateTime.utc_now()) do
    {:ok, :inserted, row} =
      Event.insert_received(Samen.WebTest.Repo, %{
        provider: "fake",
        event_id: "evt_#{System.unique_integer([:positive])}",
        kind: kind,
        domain: "billing",
        occurred_at: at,
        payload: payload
      })

    process(row)
  end

  defp process(row), do: IngestWorker.perform(%Oban.Job{args: %{"event_id" => row.id, "repo" => "Elixir.Samen.WebTest.Repo"}, attempt: 1, max_attempts: 20})

  defp buy!(tenant, sub, plan_id, snapshot \\ snapshot()) do
    Provider.set(sub, snapshot)
    deliver("checkout_completed", %{"id" => "cs_1", "subscription" => sub, "customer" => snapshot.provider_customer_id, "metadata" => %{"org_id" => tenant, "plan_id" => plan_id}})
  end

  # The time a row was made has a resolution of one second: every row there is becomes `seconds` older.
  defp age!(resource, seconds) do
    {table, column} = {AshPostgres.DataLayer.Info.table(resource), resource |> Ash.Resource.Info.attribute(:inserted_at) |> Map.fetch!(:source)}
    Samen.WebTest.Repo.query!(~s|UPDATE "#{table}" SET "#{column}" = "#{column}" - make_interval(secs => $1)|, [seconds / 1])
  end

  defp rows(name) do
    operator = @operator
    Operator |> Module.concat(name) |> Ash.Query.filter(org_id == ^operator) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false)
  end

  describe "sync_plans/2" do
    test "writes plans and prices to the operator's book; a second run changes nothing; a changed amount is a new price" do
      assert sync!() == %{created: 2, updated: 0, unchanged: 0}
      assert sync!() == %{created: 0, updated: 0, unchanged: 2}

      assert {:ok, [%{plan: %{name: "starter"}, price: price}, %{plan: %{name: "team"}}]} = Platform.plans(@platform)
      assert Samen.Type.Money.cents(price.unit_amount) == 1900
      assert price.provider_price_ref == "price_starter"

      assert sync!(specs(%{amount: 2900, price_ref: "price_starter_2"})) == %{created: 0, updated: 1, unchanged: 1}
      assert {:ok, [%{price: %{provider_price_ref: "price_starter_2"}}, _]} = Platform.plans(@platform)
      # two active prices of one plan: the newest is the one on sale
      for {ref, n} <- [{"price_a", 1}, {"price_b", 2}] do
        age!(Operator.Price, 10)

        {:ok, _} =
          Operator.Price
          |> Ash.Changeset.for_create(:create, %{org_id: @operator, plan_id: plan!("starter").id, unit_amount: Samen.Type.Money.from_cents(100 * n), interval: :monthly, active: true, provider_price_ref: ref}, authorize?: false)
          |> Ash.create()

        assert {:ok, plans} = Platform.plans(@platform)
        assert Enum.find(plans, &(&1.plan.name == "starter")).price.provider_price_ref == ref
      end

      assert [%{active: false}] = Enum.filter(rows(Price), &(&1.provider_price_ref == "price_starter"))
    end

    test "a price id that is not given is kept; a plan the specs do not name stays; a disabled one is not listed" do
      sync!()
      assert sync!([%{key: "starter", label: "Starter", amount: 1900, features: [:basic], price_ref: nil}]) == %{created: 0, updated: 0, unchanged: 1}
      assert {:ok, [%{price: %{provider_price_ref: "price_starter"}} = starter, _team]} = Platform.plans(@platform)
      assert Platform.for_sale?(starter)

      sync!(specs(%{enabled: false}))
      assert {:ok, [%{plan: %{name: "team"}}]} = Platform.plans(@platform)
    end

    test "RED: a malformed spec writes nothing; CONTROL: the same list without the fault is written" do
      for {fault, problem} <- [
            {%{features: [:no_such_feature]}, {:unknown_feature, :no_such_feature}},
            {%{amount: 19.0}, :amount_is_not_minor_units},
            {%{label: ""}, :label_missing}
          ] do
        assert Platform.sync_plans(@platform, Enum.reverse(specs(fault))) == {:error, {:plan, "starter", problem}}
      end

      assert {:error, {:plan, "team", :key_used_twice}} = Platform.sync_plans(@platform, specs(%{key: "team"}))
      assert rows(Plan) == []
      assert sync!().created == 2
    end

    test "as a command it says what it wrote and which plan has no price at the provider, naming the variable" do
      env = "SAMEN_TEST_PRICE_#{System.unique_integer([:positive])}"
      on_exit(fn -> System.delete_env(env) end)
      specs = [%{key: "starter", label: "Starter", amount: 1900, price_env: env}]
      say = &send(self(), {:said, &1})

      System.put_env(env, "  ")
      assert Platform.sync_command(@platform, specs, say) == 0
      assert_received {:said, "Plans: 1 created, 0 updated, 0 unchanged."}
      assert_received {:said, "starter: shown, not on sale" <> rest}
      assert rest =~ env

      System.put_env(env, " price_from_env ")
      assert Platform.sync_command(@platform, specs, say) == 0
      assert_received {:said, "Plans: 0 created, 1 updated, 0 unchanged."}
      refute_received {:said, _}
      assert {:ok, [%{price: %{provider_price_ref: "price_from_env"}}]} = Platform.plans(@platform)

      assert Platform.sync_command(@platform, specs(%{label: ""}), say) == 1
      assert_received {:said, "error: no plan was written: plan \"starter\": :label_missing"}
    end

    test "RED: without an operator organisation nothing is written or read" do
      platform = Map.delete(@platform, :operator_org_id)
      assert Platform.sync_plans(platform, specs()) == {:error, :no_operator_org}
      assert Platform.plans(platform) == {:error, :no_operator_org}
      refute Platform.entitled?(platform, Ash.UUID.generate(), :basic)
    end
  end

  describe "a completed checkout" do
    test "GREEN: the buyer has the subscription and the plan's features; RED: another organisation has neither", %{tenant: tenant, other: other} do
      sync!()
      refute Platform.entitled?(@platform, tenant, :basic)
      assert buy!(tenant, "sub_1", plan!("team").id, snapshot(%{plan_ref: "price_team"})) == :ok

      assert {:ok, %{live?: true, plan: %{name: "team"}, customer_ref: "cus_1", subscription: %{status: :active}}} = Platform.subscription(@platform, tenant)
      assert Platform.entitled?(@platform, tenant, :basic) and Platform.entitled?(@platform, tenant, :api_access)
      refute Platform.entitled?(@platform, tenant, :sso)

      assert Platform.subscription(@platform, other) == {:ok, nil}
      assert Platform.customer_ref(@platform, other) == {:ok, nil}
      refute Platform.entitled?(@platform, other, :basic)
    end

    test "the rows are the operator's, the customer names the buyer and holds no personal value", %{tenant: tenant} do
      sync!()
      buy!(tenant, "sub_1", plan!("starter").id)

      assert [customer] = Customer |> rows() |> Ash.load!([:billing_name, :billing_email], authorize?: false)
      assert customer.custom == %{"tenant_org_id" => tenant}
      assert customer.currency == "EUR"
      assert {customer.billing_name, customer.billing_email} == {nil, nil}
      assert [_] = rows(Subscription)
      assert [%{feature: :basic, granted: true, expires_at: nil}] = rows(Entitlement)
    end

    test "delivered twice it makes one subscription", %{tenant: tenant} do
      sync!()
      for _ <- 1..2, do: assert(buy!(tenant, "sub_1", plan!("starter").id) == :ok)
      assert length(rows(Subscription)) == 1 and length(rows(Entitlement)) == 1

      assert PlatformMirror.activate(@platform, %{org_id: tenant, plan_id: plan!("starter").id, snapshot: Map.put(snapshot(), :provider_subscription_id, "sub_1")}) == {:ok, :duplicate}
    end

    test "RED: a plan of another organisation is refused and nothing is written; CONTROL: the operator's own is taken", %{tenant: tenant} do
      sync!()

      foreign =
        Operator.Plan |> Ash.Changeset.for_create(:create, %{org_id: tenant, name: "own", label: "Own", interval: :monthly, features: %{"sso" => true}}, authorize?: false) |> Ash.create!()

      assert buy!(tenant, "sub_1", foreign.id, snapshot(%{plan_ref: "price_nobody_knows"})) == {:error, :plan_not_found}
      assert rows(Customer) == [] and rows(Subscription) == []
      refute Platform.entitled?(@platform, tenant, :sso)

      assert buy!(tenant, "sub_1", plan!("starter").id, snapshot(%{plan_ref: "price_nobody_knows"})) == :ok
      assert Platform.entitled?(@platform, tenant, :basic)
    end

    test "RED: a provider customer that stands for another organisation is refused; CONTROL: the same organisation buys again", %{tenant: tenant, other: other} do
      sync!()
      buy!(tenant, "sub_1", plan!("starter").id)
      assert buy!(other, "sub_2", plan!("starter").id) == {:error, :customer_of_another_organisation}
      refute Platform.entitled?(@platform, other, :basic)

      age!(Operator.Subscription, 10)
      assert buy!(tenant, "sub_3", plan!("starter").id) == :ok
      assert length(rows(Customer)) == 1

      # of two, the one that runs is the organisation's, whichever came last
      assert {:ok, %{subscription: %{provider_subscription_ref: "sub_3"}}} = Platform.subscription(@platform, tenant)
      Provider.set("sub_3", snapshot(%{status: :cancelled, current_period_end: ~U[2020-01-01 00:00:00Z]}))
      assert deliver("subscription_deleted", %{"id" => "sub_3"}) == :ok
      assert {:ok, %{subscription: %{provider_subscription_ref: "sub_1"}, live?: true}} = Platform.subscription(@platform, tenant)
      assert Platform.entitled?(@platform, tenant, :basic)
    end
  end

  describe "the life of a subscription" do
    setup %{tenant: tenant} do
      sync!()
      buy!(tenant, "sub_1", plan!("starter").id)
      :ok
    end

    defp event(kind, snapshot, at \\ DateTime.utc_now()) do
      Provider.set("sub_1", snapshot)
      deliver(kind, %{"id" => "sub_1"}, at)
    end

    test "a change of plan at the provider changes the plan and the features", %{tenant: tenant} do
      assert event("subscription_updated", snapshot(%{plan_ref: "price_team"})) == :ok
      assert {:ok, %{plan: %{name: "team"}}} = Platform.subscription(@platform, tenant)
      assert Platform.entitled?(@platform, tenant, :api_access)

      assert event("subscription_updated", snapshot()) == :ok
      refute Platform.entitled?(@platform, tenant, :api_access)
      assert Platform.entitled?(@platform, tenant, :basic)
    end

    test "a cancellation keeps the features to the end of the paid period; resumed, they have no end again", %{tenant: tenant} do
      assert event("subscription_updated", snapshot(%{cancel_at: @period_end})) == :ok
      assert Platform.entitled?(@platform, tenant, :basic)
      assert [%{expires_at: @period_end}] = rows(Entitlement)

      assert event("subscription_updated", snapshot()) == :ok
      assert [%{expires_at: nil}] = rows(Entitlement)
    end

    test "RED: a period that is over, and an end the provider does not name, give no access; CONTROL: they did before", %{tenant: tenant} do
      for ended <- [~U[2020-01-01 00:00:00Z], nil] do
        assert event("subscription_updated", snapshot()) == :ok
        assert Platform.entitled?(@platform, tenant, :basic)

        assert event("subscription_deleted", snapshot(%{status: :cancelled, current_period_end: ended})) == :ok
        refute Platform.entitled?(@platform, tenant, :basic)
        assert {:ok, %{live?: false}} = Platform.subscription(@platform, tenant)
      end
    end

    test "RED: an unpaid subscription gives no access; CONTROL: a past due one still does, and a paid one again", %{tenant: tenant} do
      for {status, access?} <- [past_due: true, unpaid: false, active: true, inactive: false] do
        assert event("subscription_updated", snapshot(%{status: status})) == :ok
        assert Platform.entitled?(@platform, tenant, :basic) == access?, "#{status}"
      end
    end

    test "RED: an older event that comes late changes nothing; CONTROL: the newer one did", %{tenant: tenant} do
      now = DateTime.utc_now()
      assert event("subscription_updated", snapshot(%{plan_ref: "price_team"}), now) == :ok
      assert {:ok, %{exists: true, watermark: %DateTime{}, last_event_id: "evt_" <> _}} = PlatformMirror.read_state(@platform, "sub_1")

      assert event("subscription_updated", snapshot(), DateTime.add(now, -3600)) == :ok
      assert {:ok, %{plan: %{name: "team"}}} = Platform.subscription(@platform, tenant)
    end

    test "RED: a subscription the book does not hold is an error and no row; CONTROL: once its checkout is in, the same event is taken", %{other: other} do
      Provider.set("sub_9", snapshot(%{provider_customer_id: "cus_9"}))
      assert deliver("subscription_updated", %{"id" => "sub_9"}) == {:error, :unknown_subscription}
      assert length(rows(Subscription)) == 1

      buy!(other, "sub_9", plan!("starter").id, snapshot(%{provider_customer_id: "cus_9"}))
      assert deliver("subscription_updated", %{"id" => "sub_9"}) == :ok
    end
  end
end
