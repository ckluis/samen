defmodule Samen.Web.Billing.PlatformMirrorsTest do
  @moduledoc """
  The dunning cases and the usage of the operator's book over real resources: `Samen.Billing.PlatformDunningMirror` behind stored deliveries of the
  payment provider, and `Samen.Billing.PlatformUsageMirror` behind the worker that reports usage.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  import ExUnit.CaptureLog

  alias Samen.Billing.{Meter, PlatformDunningMirror, PlatformMirror, PlatformUsageMirror, UsageReporter, UsageReportWorker, UsageTally}
  alias Samen.Scopes.Billing.DunningCase
  alias Samen.Webhook.{Event, IngestWorker}
  alias Samen.WebTest.Operator

  @operator "0f000000-0000-4000-8000-0000000000bd"
  @platform %{namespace: Operator, repo: Samen.WebTest.Repo, operator_org_id: @operator}
  @period_end ~U[2031-02-01 00:00:00Z]
  @retry ~U[2031-01-05 00:00:00Z]
  @first ~U[2031-01-02 10:00:00.000000Z]
  @later ~U[2031-01-03 10:00:00.000000Z]

  defmodule Provider do
    @moduledoc "Answers with what the test set, and tells the test what was reported."
    def configured?(_), do: true
    def fetch_object(kind, id, %{test: pid}), do: :persistent_term.get({__MODULE__, pid, kind, id}, {:error, :not_found})
    def set(kind, id, snapshot), do: :persistent_term.put({__MODULE__, self(), kind, id}, {:ok, snapshot})

    def report_usage(batch, %{test: pid} = config) do
      if Enum.any?(batch, &is_nil(&1.customer_ref)) do
        {:error, :missing_customer_ref}
      else
        send(pid, {:reported, batch})
        config[:answer] || {:ok, %{reported: length(batch)}}
      end
    end
  end

  setup do
    domains = Application.fetch_env!(:samen_core, :host_domains)

    slots = [
      host_domains: domains ++ [Samen.Scopes.Billing],
      billing_provider: {Provider, %{test: self()}},
      billing_mirror: {PlatformMirror, @platform},
      billing_dunning_mirror: {PlatformDunningMirror, @platform},
      billing_usage_mirror: {PlatformUsageMirror, @platform},
      webhook_dispatch: Samen.Billing.WebhookDispatch
    ]

    before = for {key, value} <- slots, do: {key, Application.fetch_env(:samen_core, key)} |> tap(fn _ -> Application.put_env(:samen_core, key, value) end)

    on_exit(fn ->
      for {key, old} <- before, do: with({:ok, value} <- old, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key)))
    end)

    prefixes = Samen.Suite.Names.prefixes(Samen.Scopes.Billing)
    for sql <- Samen.Schema.V15.create_sql(:dunning_case_of_provider), do: Repo.query!(Samen.Schema.SuiteMove.render(sql, prefixes))
    for index <- Samen.Schema.V15.indexes(:dunning_case_of_provider), do: Repo.query!(index |> Samen.Schema.SuiteMove.render_index(prefixes) |> Samen.Schema.SuiteMove.index_sql(""))

    plan = seed!(Plan, %{org_id: @operator, name: "team"})
    customer = seed!(Customer, %{org_id: @operator, status: :active, provider_customer_ref: "cus_1"})
    {:ok, subscription: subscription!(customer, plan, "sub_1"), customer: customer, plan: plan}
  end

  defp seed!(name, attrs), do: Operator |> Module.concat(name) |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()

  defp subscription!(customer, plan, ref) do
    seed!(Subscription, %{org_id: @operator, customer_id: customer.id, plan_id: plan.id, status: :active, provider_subscription_ref: ref})
  end

  defp deliver(kind, payload, at, event_id \\ "evt_#{System.unique_integer([:positive])}") do
    {:ok, _, row} =
      Event.insert_received(Samen.WebTest.Repo, %{provider: "fake", event_id: event_id, kind: kind, domain: "billing", occurred_at: at, payload: payload})

    IngestWorker.perform(%Oban.Job{args: %{"event_id" => row.id, "repo" => "Elixir.Samen.WebTest.Repo"}, attempt: 1, max_attempts: 20})
  end

  @kept [:id, :org_id, :provider_invoice_ref, :provider_subscription_ref, :status, :attempt_count, :next_payment_attempt, :grace_until, :last_event_ref, :last_event_at]
  defp cases, do: DunningCase |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false) |> Enum.map(&Map.take(&1, @kept))
  defp invoice(more), do: Map.merge(%{provider_invoice_id: "in_1", provider_subscription_id: "sub_1", period_end: @period_end, attempt_count: 1, next_payment_attempt: @retry}, more)
  defp fail!(at, more \\ %{}), do: Provider.set(:invoice, "in_1", invoice(more)) && deliver("invoice_payment_failed", %{"id" => "in_1", "subscription" => "sub_1"}, at)

  describe "PlatformDunningMirror" do
    test "a failed payment opens one case with the provider's schedule, another attempt moves it on, and a payment closes it" do
      assert :ok = fail!(@first)
      assert [%{org_id: @operator, provider_invoice_ref: "in_1", provider_subscription_ref: "sub_1", status: :open, attempt_count: 1, next_payment_attempt: @retry, grace_until: @period_end}] = cases()
      assert DateTime.compare(@period_end, DateTime.add(@first, 14 * 86_400)) == :gt

      assert :ok = fail!(@later, %{attempt_count: 2, next_payment_attempt: nil})
      assert [%{status: :open, attempt_count: 2, next_payment_attempt: nil}] = cases()

      assert {:ok, %{status: :recovered}} = PlatformDunningMirror.write_case(@platform, %{provider_invoice_id: "in_1", status: :recovered, occurred_at: DateTime.add(@later, 60), last_event_id: "evt_paid"})
      assert [%{status: :recovered, attempt_count: 2, last_event_ref: "evt_paid"}] = cases()
    end

    # the features of the subscription and until when
    defp feature!(ctx), do: seed!(Entitlement, %{org_id: @operator, subscription_id: ctx.subscription.id, plan_id: ctx.plan.id, feature: :api_access, granted: true})
    defp until(row), do: Ash.get!(Operator.Entitlement, row.id, authorize?: false).expires_at
    defp pay!(at), do: Provider.set(:invoice, "in_1", invoice(%{status: :paid})) && deliver("invoice_paid", %{"id" => "in_1", "subscription" => "sub_1"}, at)
    defp team!(ctx), do: ctx.plan |> Ash.Changeset.for_update(:update, %{features: %{"api_access" => true}}, authorize?: false) |> Ash.update!()

    test "the payment closes the case and the features have no end again, also in an app that keeps no invoices", ctx do
      team!(ctx)
      feature = feature!(ctx)
      assert :ok = fail!(@first)
      assert DateTime.compare(until(feature), @period_end) == :eq
      assert :ok = pay!(@later)
      assert [%{status: :recovered}] = cases()
      assert until(feature) == nil
    end

    test "a failure that arrives after the payment opens nothing; CONTROL: of an unpaid invoice it does", ctx do
      team!(ctx)
      feature = feature!(ctx)
      assert :ok = pay!(@later)
      assert :ok = fail!(@first, %{status: :paid})
      assert cases() == []
      assert until(feature) == nil
      assert :ok = fail!(@first, %{status: :open})
      assert [%{status: :open}] = cases()
      # and one that says at the provider that it is paid closes the open case
      assert :ok = fail!(@later, %{status: :paid})
      assert [%{status: :recovered}] = cases()
      assert until(feature) == nil
    end

    test "a payment does not give a subscription that ended its features back; the end stays", ctx do
      team!(ctx)
      feature = feature!(ctx)
      set = &(Operator.Subscription |> Ash.get!(ctx.subscription.id, authorize?: false) |> Ash.Changeset.for_update(:update, &1, authorize?: false) |> Ash.update!())
      ended = ~U[2031-01-01 00:00:00Z]
      set.(%{status: :cancelled, current_period_end: ended})
      assert :ok = fail!(@first)
      assert DateTime.compare(until(feature), ended) == :eq
      assert :ok = pay!(@later)
      assert DateTime.compare(until(feature), ended) == :eq

      leaving = ~U[2031-01-20 00:00:00Z]
      set.(%{status: :active, cancel_at: leaving})
      assert {:ok, _} = PlatformMirror.apply_entitlement(@platform, "sub_1", :active)
      assert DateTime.compare(until(feature), leaving) == :eq
    end

    # the subscription as the provider tells it, by an event of its own
    defp told!(more, at, kind \\ "subscription_updated") do
      Provider.set(:subscription, "sub_1", Map.merge(%{provider_customer_id: "cus_1", status: :active, current_period_start: @first, current_period_end: @period_end, plan_ref: nil, currency: "eur"}, more))
      deliver(kind, %{"id" => "sub_1"}, at)
    end

    test "while an invoice is owed, an event of the subscription does not give the features back, and one that says it stopped ends them", ctx do
      team!(ctx)
      feature = feature!(ctx)
      paid_until = ~U[2031-01-02 00:00:00Z]
      grace = @first |> DateTime.add(14 * 86_400) |> DateTime.truncate(:second)
      assert :ok = fail!(@first, %{period_end: paid_until})
      assert DateTime.compare(until(feature), grace) == :eq
      assert :ok = told!(%{status: :active}, @later)
      assert DateTime.compare(until(feature), grace) == :eq
      assert :ok = told!(%{status: :cancelled, cancelled_at: @later}, DateTime.add(@later, 60), "subscription_deleted")
      assert DateTime.compare(until(feature), paid_until) == :eq
    end

    test "a voided invoice closes the case with the features back, one that is given up without; another invoice that is owed holds them", ctx do
      team!(ctx)
      feature = feature!(ctx)
      close = fn kind, id, at -> deliver(kind, %{"id" => id, "subscription" => "sub_1"}, at) end
      Provider.set(:invoice, "in_2", invoice(%{provider_invoice_id: "in_2"}))
      assert :ok = fail!(@first)
      assert :ok = deliver("invoice_payment_failed", %{"id" => "in_2", "subscription" => "sub_1"}, @first)
      assert :ok = close.("invoice_voided", "in_1", @later)
      assert DateTime.compare(until(feature), @period_end) == :eq
      assert :ok = close.("invoice_uncollectible", "in_2", @later)
      assert Enum.sort(for case <- cases(), do: {case.provider_invoice_ref, case.status}) == [{"in_1", :void}, {"in_2", :uncollectible}]
      assert DateTime.compare(until(feature), @period_end) == :eq
      # the next invoice of the subscription is paid
      assert :ok = close.("invoice_paid", "in_3", DateTime.add(@later, 60))
      assert until(feature) == nil
      assert :ok = told!(%{status: :active}, DateTime.add(@later, 120))
      assert until(feature) == nil
    end

    test "a feature that comes with another plan while an invoice is owed ends with the others", ctx do
      team!(ctx)
      feature = feature!(ctx)
      assert :ok = fail!(@first)
      ctx.plan |> Ash.Changeset.for_update(:update, %{features: %{"api_access" => true, "sso" => true}}, authorize?: false) |> Ash.update!()
      assert :ok = told!(%{status: :past_due}, @later)
      ends = for row <- Ash.read!(Operator.Entitlement, authorize?: false), do: row.expires_at
      assert ends == [until(feature), until(feature)] and until(feature) != nil
    end

    test "the cases of another subscription and of another organization hold nothing" do
      assert :ok = fail!(@first)
      assert {:ok, [%{provider_invoice_id: "in_1", status: :open}]} = PlatformDunningMirror.holding(@platform, "sub_1")
      assert {:ok, []} = PlatformDunningMirror.holding(@platform, "sub_2")
      assert {:ok, []} = PlatformDunningMirror.holding(%{@platform | operator_org_id: Ecto.UUID.generate()}, "sub_1")
    end

    test "an event before the last one changes nothing, neither in the engine nor at the write" do
      assert :ok = fail!(@later, %{attempt_count: 2})
      [case] = cases()
      assert :ok = fail!(@first, %{attempt_count: 1})
      assert cases() == [case]
      # CONTROL: the same write with a later time is taken
      write = &PlatformDunningMirror.write_case(@platform, %{provider_invoice_id: "in_1", status: :open, attempt_count: 9, occurred_at: &1, last_event_id: "evt_x"})
      assert {:ok, _} = write.(@first)
      assert cases() == [case]
      assert {:ok, _} = write.(DateTime.add(@later, 1))
      assert [%{attempt_count: 9}] = cases()
    end

    test "the state the engine asks for is what was written; an unknown invoice has none" do
      assert {:ok, %{exists: false, watermark: nil}} = PlatformDunningMirror.read_state(@platform, "in_1")
      assert :ok = fail!(@first)
      assert {:ok, %{exists: true, status: :open, provider_subscription_id: "sub_1", watermark: @first}} = PlatformDunningMirror.read_state(@platform, "in_1")
    end

    test "nobody writes a case with an actor; an organization reads its own only" do
      assert :ok = fail!(@first)
      actor = &%Samen.Scope{actor: %{id: Ecto.UUID.generate(), org_id: &1, role: :owner, kind: :tenant, plane: :tenant}}
      assert [_] = Ash.read!(DunningCase, scope: actor.(@operator))
      assert [] = Ash.read!(DunningCase, scope: actor.(Ecto.UUID.generate()))
      attrs = %{org_id: @operator, provider_invoice_ref: "in_2"}
      assert {:error, %Ash.Error.Forbidden{}} = DunningCase |> Ash.Changeset.for_create(:mirror, attrs, scope: actor.(@operator)) |> Ash.create()
      assert {:ok, _} = DunningCase |> Ash.Changeset.for_create(:mirror, attrs, authorize?: false) |> Ash.create()
    end
  end

  describe "PlatformUsageMirror" do
    @period_start ~U[2031-01-01 00:00:00Z]

    setup ctx do
      items = %{"si_seats" => %{"price" => "price_team", "metric" => nil}, "si_calls" => %{"price" => "price_calls", "metric" => "api_calls"}}
      Provider.set(:subscription, "sub_1", %{provider_customer_id: "cus_1", status: :active, current_period_start: @period_start, current_period_end: @period_end, plan_ref: nil, currency: "eur", subscription_items: items})
      assert :ok = deliver("subscription_updated", %{"id" => "sub_1"}, @first)
      {:ok, items: items, subscription: Ash.get!(Operator.Subscription, ctx.subscription.id, authorize?: false)}
    end

    # the total is derived from the events, never written: one event more, and the total of the period anew
    defp use!(subscription, metric, quantity, {from, to} \\ {@period_start, @period_end}) do
      event = %{metric: metric, quantity: quantity, source_ref: "call:#{System.unique_integer([:positive])}", subscription_id: subscription.id, occurred_at: from}
      {:ok, :recorded} = Meter.record(@operator, event, resource: Operator.UsageEvent)
      {:ok, _} = UsageTally.rebuild(@operator, subscription.id, from, to, usage: Operator.Usage, usage_event: Operator.UsageEvent)
      Operator.Usage |> Ash.Query.filter(subscription_id == ^subscription.id and metric == ^metric and period_start == ^from) |> Ash.read_one!(authorize?: false)
    end

    defp total(row), do: Ash.get!(Operator.Usage, row.id, authorize?: false)

    test "the items of the subscription are kept as the provider told, and an answer without them changes nothing", ctx do
      assert ctx.subscription.subscription_items == ctx.items
      Provider.set(:subscription, "sub_1", %{provider_customer_id: "cus_1", status: :past_due, current_period_end: @period_end, plan_ref: nil, currency: "eur"})
      assert :ok = deliver("subscription_updated", %{"id" => "sub_1"}, @later)
      assert %{status: :past_due, subscription_items: items} = Ash.get!(Operator.Subscription, ctx.subscription.id, authorize?: false)
      assert items == ctx.items
    end

    test "a total goes out for the customer, once; when it grows it goes out whole", ctx do
      row = use!(ctx.subscription, :api_calls, 10)
      assert :ok = UsageReportWorker.perform(%Oban.Job{})
      assert_received {:reported, [%{customer_ref: "cus_1", total: 10, metric: :api_calls}]}
      assert %{reported_quantity: 10, reported_at: %DateTime{}} = total(row)

      assert :ok = UsageReportWorker.perform(%Oban.Job{})
      refute_received {:reported, _}

      use!(ctx.subscription, :api_calls, 5)
      assert :ok = UsageReportWorker.perform(%Oban.Job{})
      assert_received {:reported, [%{total: 15}]}
      assert %{reported_quantity: 15} = total(row)
    end

    test "a metric that no item counts is not reported and is named in the log; the others go", ctx do
      seats = use!(ctx.subscription, :seats, 3)
      calls = use!(ctx.subscription, :api_calls, 1)
      log = capture_log(fn -> assert :ok = UsageReportWorker.perform(%Oban.Job{}) end)
      assert log =~ "1 usage total(s) are not reported"
      assert_received {:reported, [%{metric: :api_calls}]}
      assert %{reported_quantity: 0, reported_at: nil} = total(seats)
      assert %{reported_quantity: 1} = total(calls)
    end

    defp pending, do: with({:ok, rows} <- PlatformUsageMirror.read_pending(@platform, 100), do: Enum.sort(for row <- rows, do: {row.quantity, row.period_start}))

    test "a total stands for the moment it was counted: the same until it grows, and later then", ctx do
      row = use!(ctx.subscription, :api_calls, 1)
      past = ~U[2026-01-01 00:00:00Z]
      Repo.query!("UPDATE wpu_usage SET wpu_updated_at = $1 WHERE wpu_id = $2", [DateTime.to_naive(past), Ecto.UUID.dump!(row.id)])
      assert {:ok, [%{counted_at: ^past, quantity: 1}]} = PlatformUsageMirror.read_pending(@platform, 10)
      use!(ctx.subscription, :api_calls, 1)
      assert {:ok, [%{counted_at: later, quantity: 2}]} = PlatformUsageMirror.read_pending(@platform, 10)
      assert DateTime.compare(later, past) == :gt
    end

    test "only a total of the billing period that runs or of the one before is reported; the provider takes the last of a period, so a part of it is not", ctx do
      use!(ctx.subscription, :api_calls, 1)
      use!(ctx.subscription, :api_calls, 2, {~U[2030-12-01 00:00:00Z], @period_start})
      use!(ctx.subscription, :api_calls, 3, {~U[2030-12-31 00:00:00Z], ~U[2031-01-01 12:00:00Z]})
      use!(ctx.subscription, :api_calls, 4, {~U[2030-12-31 12:00:00Z], @period_start})
      use!(ctx.subscription, :api_calls, 5, {~U[2030-11-01 00:00:00Z], ~U[2030-12-01 00:00:00Z]})
      log = capture_log(fn -> assert pending() == [{1, @period_start}, {2, ~U[2030-12-01 00:00:00Z]}] end)
      assert log =~ "3 usage total(s) are not reported: the period is not the billing period"
    end

    test "more totals than a page holds that stay do not hide one that goes", ctx do
      for hour <- 1..201, do: use!(ctx.subscription, :api_calls, 1, {DateTime.add(@period_start, hour, :hour), DateTime.add(@period_start, hour + 1, :hour)})
      use!(ctx.subscription, :api_calls, 1)
      assert capture_log(fn -> assert pending() == [{202, @period_start}] end) =~ "201 usage total(s)"
    end

    test "a customer with two subscriptions that count the metric is not reported, since one total would replace the other; CONTROL: when one ended before", ctx do
      use!(ctx.subscription, :api_calls, 1)
      other = subscription!(ctx.customer, ctx.plan, "sub_2")
      assert [_] = pending()
      set = &(other |> Ash.Changeset.for_update(:update, &1, authorize?: false) |> Ash.update!())
      set.(%{subscription_items: ctx.items})
      assert capture_log(fn -> assert pending() == [] end) =~ "another subscription of the customer counts the metric"
      set.(%{subscription_items: ctx.items, status: :cancelled, cancelled_at: @period_start})
      assert [_] = pending()
      set.(%{cancelled_at: @first})
      assert capture_log(fn -> assert pending() == [] end) =~ "another subscription"
    end

    test "a customer without a reference at the provider is not reported, and a cancellation goes along with the total", ctx do
      use!(ctx.subscription, :api_calls, 1)
      set = fn row, attrs -> row |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!() end
      set.(ctx.subscription, %{status: :cancelled, cancelled_at: @first})
      assert {:ok, [%{closed_at: closed, customer_ref: "cus_1"}]} = PlatformUsageMirror.read_pending(@platform, 10)
      assert DateTime.compare(closed, @first) == :eq
      set.(ctx.customer, %{provider_customer_ref: nil})
      assert capture_log(fn -> assert pending() == [] end) =~ "the customer has no reference"
    end

    test "nothing is marked when the provider refuses; CONTROL: the next run reports it", ctx do
      row = use!(ctx.subscription, :api_calls, 4)
      run = &UsageReporter.report_pending(provider: Provider, provider_config: %{test: self(), answer: &1}, usage_mirror: PlatformUsageMirror, usage_mirror_ref: @platform)
      assert {:error, :timeout} = run.({:error, :timeout})
      assert %{reported_quantity: 0} = total(row)
      assert {:ok, %{reported: 1}} = run.(nil)
      assert %{reported_quantity: 4} = total(row)
    end

    test "a mark never goes back, and a total of another organization is neither read nor marked", ctx do
      row = use!(ctx.subscription, :api_calls, 9)
      assert {:ok, 1} = PlatformUsageMirror.mark_reported(@platform, [{row.id, 9}], DateTime.utc_now())
      assert {:ok, 1} = PlatformUsageMirror.mark_reported(@platform, [{row.id, 2}], DateTime.utc_now())
      assert %{reported_quantity: 9} = total(row)

      other = %{@platform | operator_org_id: Ecto.UUID.generate()}
      use!(ctx.subscription, :api_calls, 3)
      assert {:ok, []} = PlatformUsageMirror.read_pending(other, 10)
      assert {:ok, 0} = PlatformUsageMirror.mark_reported(other, [{row.id, 12}], DateTime.utc_now())
      assert {:ok, [%{quantity: 12, reported_quantity: 9}]} = PlatformUsageMirror.read_pending(@platform, 10)
    end
  end
end
