defmodule Samen.Billing.PlatformMirror do
  @moduledoc """
  Writes the provider's billing events to the operator's book (`Samen.Billing.Platform`): what an organisation bought from the
  app's own company, and which features it gets for it. One module for both ports, wired with the same plain data:

      platform = %{namespace: MyApp.Operator, repo: MyApp.Repo, otp_app: :my_app}

      config :samen_core, :webhook_dispatch, Samen.Billing.WebhookDispatch
      config :samen_core, :billing_checkout_mirror, {Samen.Billing.PlatformMirror, platform}
      config :samen_core, :billing_mirror, {Samen.Billing.PlatformMirror, platform}

  ## Checkout (`Samen.Billing.CheckoutMirror`)

  A completed checkout names the organisation that bought (`org_id`) and the plan. The rows it makes belong to the OPERATOR
  organisation: the customer (`Samen.Billing.Platform.tenant_of/1` is the buyer), the subscription and one entitlement per feature
  of the plan. A plan that is not the operator's is refused, and so is a provider customer that stands for another organisation.
  The rows commit together, and a second delivery of the same checkout finds the subscription and writes nothing.

  ## Lifecycle (`Samen.Billing.Mirror`)

  A subscription event updates the subscription, its plan (when the provider's price is one of the operator's prices) and the
  entitlements. `:active` leaves them without an end; a cancellation ends them at the end of the paid period, and at once when
  the provider names no end. A subscription the book does not hold is an ERROR, never an invented row: the event is tried again
  (a renewal can arrive before its checkout) and ends in the dead-letter list.

  ## The last event, without a table of its own

  The webhook store (`Samen.Webhook.Event`) already holds, per event, the subscription, the time and the outcome. `read_state/2`
  reads the newest PROCESSED event of the subscription there. The store drops processed events after 30 days; an event older than
  that is then applied, which is safe because the state written is always the provider's present one, never the event's.
  Process billing events one at a time (queue `webhooks_in: 1`), so two events of one subscription cannot write in the wrong order.
  """

  @behaviour Samen.Billing.CheckoutMirror
  @behaviour Samen.Billing.Mirror

  require Ash.Query
  import Ecto.Query, only: [from: 2]

  alias Samen.Billing.Platform
  alias Samen.Webhook.Event

  @subscription_kinds ~w(subscription_created subscription_updated subscription_deleted)
  @mirrored [:subscription_items, :status, :current_period_start, :current_period_end, :trial_end, :cancel_at, :cancelled_at]

  # --- checkout --------------------------------------------------------------------------------------------------

  @impl Samen.Billing.CheckoutMirror
  def subscription_exists?(platform, ref) do
    with {:ok, operator} <- Platform.operator_org_id(platform), {:ok, row} <- find(platform, operator, ref), do: {:ok, row != nil}
  end

  @impl Samen.Billing.CheckoutMirror
  def activate(platform, %{org_id: tenant, snapshot: snapshot} = attrs) do
    ref = Map.fetch!(snapshot, :provider_subscription_id)

    with {:ok, operator} <- Platform.operator_org_id(platform) do
      locked(platform, ref, fn ->
        with {:ok, nil} <- find(platform, operator, ref),
             {:ok, plan} <- bought_plan(platform, operator, snapshot, Map.get(attrs, :plan_id)),
             {:ok, customer} <- customer(platform, operator, tenant, Map.get(snapshot, :provider_customer_id) || Map.get(attrs, :customer_ref), snapshot),
             {:ok, subscription} <- create_subscription(platform, operator, customer, plan, snapshot),
             {:ok, entitlements} <- entitle(platform, operator, subscription, plan, ends(snapshot)) do
          {:ok, %{subscription: subscription, entitlements: entitlements}}
        else
          {:ok, %{}} -> {:ok, :duplicate}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  # The provider's price says what was bought; the plan id that went out with the checkout says it when the price is unknown.
  defp bought_plan(platform, operator, snapshot, plan_id) do
    case plan_of_price(platform, operator, Map.get(snapshot, :plan_ref)) do
      {:ok, nil} -> named_plan(platform, operator, plan_id)
      found -> found
    end
  end

  defp named_plan(_platform, _operator, nil), do: {:error, :missing_plan_ref}

  defp named_plan(platform, operator, plan_id) do
    with {:ok, nil} <- Platform.plan(platform, operator, plan_id), do: {:error, :plan_not_found}
  end

  defp plan_of_price(_platform, _operator, ref) when ref in [nil, ""], do: {:ok, nil}

  defp plan_of_price(platform, operator, ref) do
    platform
    |> Platform.resource(Price)
    |> Ash.Query.filter(org_id == ^operator and provider_price_ref == ^ref)
    |> Ash.Query.sort(active: :desc, inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:ok, nil}
      {:ok, price} -> Platform.plan(platform, operator, price.plan_id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp customer(_platform, _operator, _tenant, ref, _snapshot) when ref in [nil, ""], do: {:error, :missing_customer_ref}

  defp customer(platform, operator, tenant, ref, snapshot) do
    with {:ok, holder} <- customer_of_ref(platform, operator, ref), {:ok, own} <- Platform.customers(platform, operator, tenant) do
      cond do
        holder && Enum.any?(own, &(&1.id == holder.id)) -> {:ok, holder}
        holder -> {:error, :customer_of_another_organisation}
        waiting = Enum.find(own, &is_nil(&1.provider_customer_ref)) -> update(waiting, %{provider_customer_ref: ref})
        true -> create_customer(platform, operator, tenant, ref, snapshot)
      end
    end
  end

  defp customer_of_ref(platform, operator, ref) do
    platform
    |> Platform.resource(Customer)
    |> Ash.Query.filter(org_id == ^operator and provider_customer_ref == ^ref)
    |> Ash.Query.select([:id, :org_id, :provider_customer_ref])
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
  end

  defp create_customer(platform, operator, tenant, ref, snapshot) do
    attrs = %{org_id: operator, status: :active, provider_customer_ref: ref}
    attrs = if currency = currency(snapshot), do: Map.put(attrs, :currency, currency), else: attrs
    platform |> Platform.resource(Customer) |> Platform.stand_for(tenant, attrs) |> Ash.create()
  end

  defp currency(%{currency: code}) when is_binary(code), do: String.upcase(code)
  defp currency(_), do: nil

  defp create_subscription(platform, operator, customer, plan, snapshot) do
    attrs = %{org_id: operator, customer_id: customer.id, plan_id: plan.id, provider_subscription_ref: snapshot.provider_subscription_id}
    create(platform, Subscription, Map.merge(mirrored(snapshot), attrs))
  end

  # --- lifecycle -------------------------------------------------------------------------------------------------

  @impl Samen.Billing.Mirror
  def read_state(platform, ref) do
    with {:ok, operator} <- Platform.operator_org_id(platform), {:ok, row} <- find(platform, operator, ref) do
      last = last_event(platform.repo, ref)
      {:ok, %{exists: row != nil, watermark: last && last.occurred_at, last_event_id: last && last.event_id}}
    end
  end

  defp last_event(repo, ref) do
    repo.one(
      from(e in Event,
        where:
          e.domain == "billing" and e.status == "processed" and e.kind in @subscription_kinds and
            fragment("?->>'id' = ?", e.payload, ^ref),
        order_by: [desc: e.occurred_at, desc: e.processed_at],
        limit: 1,
        select: %{occurred_at: e.occurred_at, event_id: e.event_id}
      )
    )
  end

  @impl Samen.Billing.Mirror
  def write_snapshot(platform, %{provider_subscription_id: ref} = snapshot, action) do
    with_subscription(platform, ref, fn operator, row ->
      with {:ok, plan} <- present_plan(platform, operator, snapshot, row),
           {:ok, row} <- update(row, if(plan, do: Map.put(mirrored(snapshot), :plan_id, plan.id), else: mirrored(snapshot))),
           {:ok, entitlements} <- transition(platform, operator, row, plan, action) do
        {:ok, %{subscription: row, entitlements: entitlements}}
      end
    end)
  end

  defp present_plan(platform, operator, snapshot, row) do
    with {:ok, nil} <- plan_of_price(platform, operator, Map.get(snapshot, :plan_ref)), do: Platform.plan(platform, operator, row.plan_id)
  end

  @impl Samen.Billing.Mirror
  def apply_entitlement(platform, ref, action) do
    with_subscription(platform, ref, fn operator, row ->
      with {:ok, plan} <- Platform.plan(platform, operator, row.plan_id),
           {:ok, entitlements} <- transition(platform, operator, row, plan, within(action, row)),
           do: {:ok, %{subscription: row, entitlements: entitlements}}
    end)
  end

  # A payment of an invoice does not lengthen a subscription that ended or is set to end: its features go no further than that end.
  defp within(action, row) do
    case {action, last_day(row)} do
      {_, nil} -> action
      {:active, last} -> {:grace_until, last}
      {{:grace_until, %DateTime{} = at}, last} -> {:grace_until, Enum.min([at, last], DateTime)}
      {_, last} -> {:grace_until, last}
    end
  end

  defp last_day(%{cancel_at: %DateTime{} = at}), do: at
  defp last_day(%{status: :cancelled} = row), do: row.current_period_end || DateTime.utc_now()
  defp last_day(_row), do: nil

  defp with_subscription(platform, ref, fun) do
    with {:ok, operator} <- Platform.operator_org_id(platform) do
      locked(platform, ref, fn ->
        case find(platform, operator, ref) do
          {:ok, nil} -> {:error, :unknown_subscription}
          {:ok, row} -> fun.(operator, row)
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  defp transition(platform, operator, row, plan, :none), do: entitle(platform, operator, row, plan, :keep)
  defp transition(platform, operator, row, plan, :active), do: entitle(platform, operator, row, plan, nil)
  # An end the provider did not name is now: access without an end is what `:active` means.
  defp transition(platform, operator, row, plan, {:grace_until, at}), do: entitle(platform, operator, row, plan, at || DateTime.utc_now())

  # A checkout can complete for a subscription that is already set to end.
  defp ends(%{cancel_at: %DateTime{} = at}), do: at
  defp ends(_), do: nil

  # The entitlements are the plan's features, each with the same end (`:keep` leaves an existing row's end alone). A feature
  # the plan does not have is no longer granted.
  defp entitle(_platform, _operator, _row, nil, _ends), do: {:ok, []}

  defp entitle(platform, operator, row, plan, ends) do
    features = for {feature, true} <- plan.features || %{}, do: to_string(feature)

    with {:ok, held} <-
           platform |> Platform.resource(Entitlement) |> Ash.Query.filter(org_id == ^operator and subscription_id == ^row.id) |> Ash.read(authorize?: false),
         {:ok, kept} <- each(held, &keep(&1, features, plan, ends)),
         missing = features -- Enum.map(held, &to_string(&1.feature)),
         {:ok, made} <- each(missing, &grant(platform, operator, row, plan, &1, shared_end(ends, held))) do
      {:ok, kept ++ made}
    end
  end

  # A feature that comes with another plan ends with the ones that are there.
  defp shared_end(:keep, [_ | _] = held), do: if(Enum.all?(held, & &1.expires_at), do: held |> Enum.map(& &1.expires_at) |> Enum.max(DateTime), else: :keep)
  defp shared_end(ends, _held), do: ends

  defp keep(entitlement, features, plan, ends) do
    if to_string(entitlement.feature) in features do
      update(entitlement, if(ends == :keep, do: %{granted: true, plan_id: plan.id}, else: %{granted: true, plan_id: plan.id, expires_at: ends}))
    else
      update(entitlement, %{granted: false})
    end
  end

  defp grant(platform, operator, row, plan, feature, ends) do
    attrs = %{org_id: operator, subscription_id: row.id, plan_id: plan.id, feature: feature, granted: true}
    create(platform, Entitlement, if(ends == :keep, do: attrs, else: Map.put(attrs, :expires_at, ends)))
  end

  defp each(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, done} ->
      case fun.(item) do
        {:ok, row} -> {:cont, {:ok, [row | done]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # --- rows ------------------------------------------------------------------------------------------------------

  defp find(platform, operator, ref) do
    platform
    |> Platform.resource(Subscription)
    |> Ash.Query.filter(org_id == ^operator and provider_subscription_ref == ^ref)
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
  end

  defp mirrored(snapshot), do: Map.take(snapshot, @mirrored)

  # The system writes: a provider's event has no person behind it, and every row is the operator organisation's.
  defp create(platform, name, attrs), do: platform |> Platform.resource(name) |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create()
  defp update(row, attrs), do: row |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update()

  # One writer per subscription, and all of an event's rows or none.
  defp locked(%{repo: repo}, ref, fun) do
    repo.transaction(fn ->
      repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["samen.billing:" <> ref])

      case fun.() do
        {:ok, result} -> result
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  end
end
