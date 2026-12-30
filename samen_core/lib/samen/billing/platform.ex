defmodule Samen.Billing.Platform do
  @moduledoc """
  What an organisation pays the app's own company: the plans on sale, one organisation's subscription, and which features it
  gets. The rows are the operator organisation's (its `Customer`, `Subscription`, `Plan`, `Price` and `Entitlement` in the
  operator namespace); a customer names the organisation it stands for (`tenant_of/1`), the link the operator console reads. An organisation's own billing of ITS customers is another thing (the Billing suite, `/billing`).

      platform = %{namespace: MyApp.Operator, repo: MyApp.Repo, otp_app: :my_app}

      Samen.Billing.Platform.plans(platform)
      Samen.Billing.Platform.subscription(platform, org_id)
      Samen.Billing.Platform.entitled?(platform, org_id, :sso)

  A `platform` is plain data, so it can stand in `config/config.exs`. The operator organisation is `:operator_org_id` of the
  map, else `config otp_app, :operator_org_id`; without one every function answers `{:error, :no_operator_org}`.

  Every read is bounded to the operator organisation AND, where it concerns one organisation, to that organisation's
  customers, and selects no personal field. `Samen.Billing.PlatformMirror` writes the rows from the provider's events.
  """

  require Ash.Query
  require Ecto.Query

  alias Samen.Observability.Failure
  alias Samen.RowSecurity

  @type platform :: %{required(:namespace) => module(), required(:repo) => module(), optional(atom()) => term()}
  @type plan_spec :: %{
          required(:key) => String.t(),
          required(:label) => String.t(),
          required(:amount) => non_neg_integer(),
          optional(:description) => String.t(),
          optional(:currency) => String.t(),
          optional(:interval) => atom(),
          optional(:features) => [atom()],
          optional(:enabled) => boolean(),
          optional(:price_ref) => String.t() | nil,
          optional(:price_env) => String.t()
        }

  # Subscriptions that give access. `:cancelled` does until its entitlements' end date; `:past_due` while the provider still
  # tries to collect. `:unpaid` and `:inactive` do not, whatever the entitlement rows say.
  @access_statuses [:active, :trialing, :past_due, :cancelled]
  @live_statuses [:active, :trialing, :past_due, :unpaid]

  @doc "The custom field that names the organisation an operator's customer stands for, in an app that mounts Billing in a module of its own."
  @spec tenant_field() :: String.t()
  def tenant_field, do: "tenant_org_id"

  @doc "The organisation an operator's customer stands for, or `nil`. The only place that reads the link."
  @spec tenant_of(map() | nil) :: String.t() | nil
  def tenant_of(%{account_org_id: id}), do: id
  def tenant_of(%{custom: %{} = custom}), do: custom[tenant_field()]
  def tenant_of(_customer), do: nil

  @doc """
  The changeset that creates `customer` with `attrs`, an operator's customer that stands for the organisation `tenant_org_id`. The
  framework's Billing has a column for it that no action takes from a caller; a mount in the app's own module has a custom field.
  """
  @spec stand_for(module(), String.t(), map()) :: Ash.Changeset.t()
  def stand_for(customer, tenant_org_id, attrs) do
    if linked?(customer) do
      customer |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.Changeset.force_change_attribute(:account_org_id, tenant_org_id)
    else
      custom = Map.put(attrs[:custom] || %{}, tenant_field(), tenant_org_id)
      Ash.Changeset.for_create(customer, :create, Map.put(attrs, :custom, custom), authorize?: false)
    end
  end

  @doc "The field `tenant_of/1` reads, for a query that selects its fields."
  @spec link_field(module()) :: :account_org_id | :custom
  def link_field(customer), do: if(linked?(customer), do: :account_org_id, else: :custom)

  @doc "The customers in `query` that stand for one of the organisations `tenant_org_ids` (UUIDs in lower case): `tenant_of/1` as a filter."
  @spec of_tenants(Ash.Query.t(), [String.t()]) :: Ash.Query.t()
  def of_tenants(%Ash.Query{resource: customer} = query, tenant_org_ids) do
    if linked?(customer),
      do: Ash.Query.filter(query, ^Ash.Expr.ref(:account_org_id) in ^tenant_org_ids),
      else: Ash.Query.filter(query, fragment("lower(btrim(?->>?)) = ANY(?)", ^Ash.Expr.ref(:custom), ^tenant_field(), ^tenant_org_ids))
  end

  @doc "`tenant_of/1` as text in lower case, in an Ecto query whose first source has the customer's `link_field/1`."
  @spec tenant_text(module()) :: Ecto.Query.dynamic_expr()
  def tenant_text(customer) do
    if linked?(customer),
      do: Ecto.Query.dynamic([c], fragment("?::text", field(c, :account_org_id))),
      else: Ecto.Query.dynamic([c], fragment("lower(btrim(?->>?))", field(c, :custom), type(^tenant_field(), :string)))
  end

  # the customer of the framework's Billing (`Samen.Schema.AccountLink`)
  defp linked?(customer), do: Ash.Resource.Info.attribute(customer, :account_org_id) != nil

  @doc "The operator organisation's id, or `{:error, :no_operator_org}`."
  @spec operator_org_id(platform()) :: {:ok, String.t()} | {:error, :no_operator_org}
  def operator_org_id(platform) do
    case Map.get(platform, :operator_org_id) || configured_org(Map.get(platform, :otp_app)) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, :no_operator_org}
    end
  end

  defp configured_org(nil), do: nil
  defp configured_org(otp_app), do: Application.get_env(otp_app, :operator_org_id)

  @doc false
  def resource(%{namespace: namespace}, name), do: Samen.Suite.Names.resource(namespace, name)

  # --- reads -----------------------------------------------------------------------------------------------------

  @doc """
  The enabled plans with their active price, cheapest first: `{:ok, [%{plan: plan, price: price | nil}]}`. A plan is on sale
  only when its price has the provider's id (`for_sale?/1`).
  """
  @spec plans(platform()) :: {:ok, [%{plan: struct(), price: struct() | nil}]} | {:error, term()}
  def plans(platform) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      with {:ok, operator} <- operator_org_id(platform),
           {:ok, plans} <-
             platform |> resource(Plan) |> Ash.Query.filter(org_id == ^operator and enabled == true) |> Ash.read(authorize?: false),
           {:ok, prices} <- active_prices(platform, operator) do
        by_plan = Enum.group_by(prices, & &1.plan_id)

        {:ok,
         plans
         |> Enum.map(&%{plan: &1, price: by_plan |> Map.get(&1.id, []) |> newest()})
         |> Enum.sort_by(&{cents(&1.price), &1.plan.name})}
      end
    end)
  end

  defp active_prices(platform, operator) do
    platform
    |> resource(Price)
    |> Ash.Query.filter(org_id == ^operator and active == true)
    |> Ash.Query.ensure_selected([:inserted_at])
    |> Ash.read(authorize?: false)
  end

  defp newest([]), do: nil
  defp newest(rows), do: Enum.max_by(rows, &{&1.inserted_at, &1.id}, &later?/2)

  defp later?({a, a_id}, {b, b_id}) do
    case DateTime.compare(a, b) do
      :eq -> a_id >= b_id
      order -> order == :gt
    end
  end

  defp cents(nil), do: 0
  defp cents(price), do: Samen.Type.Money.cents(price.unit_amount)

  @doc "Whether an entry of `plans/1` can be bought: its price has the provider's id."
  @spec for_sale?(%{plan: struct(), price: struct() | nil}) :: boolean()
  def for_sale?(%{price: %{provider_price_ref: ref}}) when is_binary(ref) and ref != "", do: true
  def for_sale?(_), do: false

  @doc """
  The subscription of the organisation `tenant_org_id`: `{:ok, nil}` when it never had one, else
  `{:ok, %{subscription: _, plan: _ | nil, customer_ref: _ | nil, live?: _}}`. A live one goes before one that ended, and a
  newer one before an older.
  """
  @spec subscription(platform(), String.t()) :: {:ok, map() | nil} | {:error, term()}
  def subscription(platform, tenant_org_id) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      with {:ok, operator} <- operator_org_id(platform),
           {:ok, customers} <- customers(platform, operator, tenant_org_id),
           {:ok, subscriptions} <- subscriptions(platform, operator, Enum.map(customers, & &1.id)) do
        case subscriptions do
          [] ->
            {:ok, nil}

          rows ->
            row = Enum.max_by(rows, &{live?(&1), &1.inserted_at, &1.id}, &before?/2)

            with {:ok, plan} <- plan(platform, operator, row.plan_id) do
              customer = Enum.find(customers, &(&1.id == row.customer_id))
              {:ok, %{subscription: row, plan: plan, customer_ref: customer.provider_customer_ref, live?: live?(row)}}
            end
        end
      end
    end)
  end

  defp before?({live, at, id}, {live, other_at, other_id}), do: later?({at, id}, {other_at, other_id})
  defp before?({live, _, _}, _other), do: live

  defp live?(subscription), do: subscription.status in @live_statuses

  @doc "The provider's customer id of the organisation `tenant_org_id`, or `nil`: a second checkout is made for the same customer."
  @spec customer_ref(platform(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def customer_ref(platform, tenant_org_id) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      with {:ok, operator} <- operator_org_id(platform), {:ok, customers} <- customers(platform, operator, tenant_org_id) do
        {:ok, Enum.find_value(customers, & &1.provider_customer_ref)}
      end
    end)
  end

  @doc """
  Whether the organisation `tenant_org_id` may use `feature` now. `false` for an organisation without a subscription, an
  entitlement that ended, a subscription that is unpaid, and a read that failed (which is reported).
  """
  @spec entitled?(platform(), String.t(), atom()) :: boolean()
  def entitled?(platform, tenant_org_id, feature) when is_atom(feature) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      with {:ok, operator, ids} <- subscription_ids(platform, tenant_org_id),
           {:ok, granted?} <- granted?(platform, operator, ids, feature) do
        granted?
      else
        {:error, reason} ->
          Failure.report(:platform_entitlement, tenant_org_id, reason)
          false
      end
    end)
  end

  defp granted?(_platform, _operator, [], _feature), do: {:ok, false}

  defp granted?(platform, operator, ids, feature) do
    now = DateTime.utc_now()

    platform
    |> resource(Entitlement)
    |> Ash.Query.filter(
      org_id == ^operator and subscription_id in ^ids and feature == ^feature and granted == true and
        (is_nil(expires_at) or expires_at > ^now)
    )
    |> Ash.exists(authorize?: false)
  end

  @doc false
  # the operator organisation, and its subscriptions that stand for one organisation
  def subscription_ids(platform, tenant_org_id) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      with {:ok, operator} <- operator_org_id(platform),
           {:ok, customers} <- customers(platform, operator, tenant_org_id),
           {:ok, subscriptions} <- subscriptions(platform, operator, Enum.map(customers, & &1.id)),
           do: {:ok, operator, for(row <- subscriptions, row.status in @access_statuses, do: row.id)}
    end)
  end

  @doc false
  # The operator's customers that stand for one organisation, oldest first. No personal field is selected.
  def customers(platform, operator, tenant_org_id) when is_binary(tenant_org_id) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      customer = resource(platform, Customer)

      query =
        if linked?(customer),
          do: Ash.Query.filter(customer, account_org_id == ^tenant_org_id),
          else: Ash.Query.filter(customer, get_path(custom, [^tenant_field()]) == ^tenant_org_id)

      query
      |> Ash.Query.filter(org_id == ^operator)
      |> Ash.Query.select([:id, :org_id, :provider_customer_ref, link_field(customer), :inserted_at])
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)
      |> Ash.read(authorize?: false)
    end)
  end

  def customers(_platform, _operator, _tenant_org_id), do: {:error, :no_tenant_org}

  defp subscriptions(_platform, _operator, []), do: {:ok, []}

  defp subscriptions(platform, operator, customer_ids) do
    platform
    |> resource(Subscription)
    |> Ash.Query.filter(org_id == ^operator and customer_id in ^customer_ids)
    |> Ash.Query.ensure_selected([:inserted_at])
    |> Ash.read(authorize?: false)
  end

  @doc false
  def plan(_platform, _operator, nil), do: {:ok, nil}

  def plan(platform, operator, plan_id) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      platform |> resource(Plan) |> Ash.Query.filter(org_id == ^operator and id == ^plan_id) |> Ash.read_one(authorize?: false)
    end)
  end

  # --- the plans of the app, written to the operator's book --------------------------------------------------------

  @doc """
  Writes `specs` to the operator's plans and answers `{:ok, %{created: n, updated: n, unchanged: n}}`. Run it again after any
  change: it writes only what differs, all or nothing.

    * a plan is found by its `:key`; its label, description, interval, features and `:enabled` follow the spec;
    * an amount that changed is a new price; the earlier one is kept, not active, because subscriptions made at it still are;
    * the provider's price id is `:price_ref`, or what the environment variable `:price_env` names holds; it is written when
      there is one, and kept when not;
    * a plan the specs do not name is left as it is: to stop selling one, give it `enabled: false`.

  A malformed spec writes nothing and answers `{:error, {:plan, key, problem}}`.
  """
  @spec sync_plans(platform(), [plan_spec()]) ::
          {:ok, %{created: non_neg_integer(), updated: non_neg_integer(), unchanged: non_neg_integer()}} | {:error, term()}
  def sync_plans(platform, specs) do
    RowSecurity.across("the plan of an organization is a row of the organization that runs the app", fn ->
      with {:ok, operator} <- operator_org_id(platform), :ok <- check_specs(platform, specs) do
        platform.repo.transaction(fn ->
          declare_tenant_field(platform, operator)
          done = for spec <- specs, do: platform |> sync_plan(operator, spec) |> written!(platform.repo)
          Map.merge(%{created: 0, updated: 0, unchanged: 0}, Enum.frequencies(done))
        end)
      end
    end)
  end

  @doc """
  `sync_plans/2` as a server command: it says what it wrote and which enabled plans cannot be sold yet, naming the variable
  that is missing, and answers the exit code (0, or 1 when nothing was written).
  """
  @spec sync_command(platform(), [plan_spec()], (String.t() -> term())) :: 0 | 1
  def sync_command(platform, specs, say \\ &IO.puts/1) do
    with {:ok, done} <- sync_plans(platform, specs), {:ok, plans} <- plans(platform) do
      say.("Plans: #{done.created} created, #{done.updated} updated, #{done.unchanged} unchanged.")

      for %{plan: plan} = entry <- plans, not for_sale?(entry) do
        env = Enum.find_value(specs, &(&1.key == plan.name && &1[:price_env]))
        say.("#{plan.name}: shown, not on sale: it has no price at the payment provider#{if env, do: " (set #{env} and run this again)"}.")
      end

      0
    else
      {:error, reason} ->
        say.("error: no plan was written: #{problem(reason)}")
        1
    end
  end

  defp problem({:plan, key, problem}), do: "plan #{inspect(key)}: #{inspect(problem)}"
  defp problem(:no_operator_org), do: "the configuration names no operator organisation (:operator_org_id)"
  defp problem(reason), do: reason |> Failure.causes() |> Enum.join(", ")

  defp written!({:ok, outcome}, _repo), do: outcome
  defp written!({:error, reason}, repo), do: repo.rollback(reason)

  # Customers of a mount in the app's own module carry the organisation they stand for in a declared custom field.
  defp declare_tenant_field(platform, operator) do
    customer = resource(platform, Customer)

    unless linked?(customer) do
      table = AshPostgres.DataLayer.Info.table(customer)
      {:ok, _} = Samen.CustomFields.define_field(%{org_id: operator, table_name: table, field_name: tenant_field(), type: :string}, platform.repo)
    end
  end

  defp check_specs(platform, specs) do
    known = platform |> resource(Entitlement) |> Ash.Resource.Info.attribute(:feature) |> then(& &1.constraints[:one_of])
    keys = Enum.map(specs, & &1[:key])

    Enum.find_value(specs, :ok, fn spec ->
      problem =
        cond do
          not (is_binary(spec[:key]) and spec[:key] != "") -> :key_missing
          Enum.count(keys, &(&1 == spec[:key])) > 1 -> :key_used_twice
          not (is_binary(spec[:label]) and spec[:label] != "") -> :label_missing
          not (is_integer(spec[:amount]) and spec[:amount] >= 0) -> :amount_is_not_minor_units
          unknown = Enum.find(spec[:features] || [], &(&1 not in known)) -> {:unknown_feature, unknown}
          true -> nil
        end

      if problem, do: {:error, {:plan, spec[:key], problem}}
    end)
  end

  defp sync_plan(platform, operator, spec) do
    wanted = %{
      label: spec.label,
      description: spec[:description],
      interval: spec[:interval] || :monthly,
      features: Map.new(spec[:features] || [], &{to_string(&1), true}),
      enabled: Map.get(spec, :enabled, true)
    }

    with {:ok, existing} <- plan_by_name(platform, operator, spec.key),
         {:ok, plan, plan_outcome} <- put(resource(platform, Plan), existing, wanted, %{org_id: operator, name: spec.key}),
         {:ok, price_outcome} <- sync_price(platform, operator, plan, spec) do
      {:ok, outcome(plan_outcome, price_outcome)}
    end
  end

  defp outcome(:created, _price), do: :created
  defp outcome(:unchanged, :unchanged), do: :unchanged
  defp outcome(_plan, _price), do: :updated

  defp plan_by_name(platform, operator, name) do
    platform
    |> resource(Plan)
    |> Ash.Query.filter(org_id == ^operator and name == ^name)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
  end

  defp sync_price(platform, operator, plan, spec) do
    interval = spec[:interval] || :monthly
    amount = Samen.Type.Money.from_cents(spec.amount, String.to_existing_atom(spec[:currency] || "USD"))
    ref = if id = price_ref(spec), do: %{provider_price_ref: id}, else: %{}

    with {:ok, prices} <- active_prices(platform, operator) do
      {same, other} = prices |> Enum.filter(&(&1.plan_id == plan.id)) |> Enum.split_with(&(Money.equal?(&1.unit_amount, amount) and &1.interval == interval))

      with {:ok, _, outcome} <- put(resource(platform, Price), newest(same), ref, %{org_id: operator, plan_id: plan.id, unit_amount: amount, interval: interval, active: true}),
           :ok <- retire(other) do
        {:ok, if(other == [], do: outcome, else: :updated)}
      end
    end
  end

  defp price_ref(spec), do: present(spec[:price_ref]) || (spec[:price_env] && present(System.get_env(spec[:price_env])))

  defp present(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))
  defp present(_), do: nil

  defp retire(prices) do
    Enum.reduce_while(prices, :ok, fn price, :ok ->
      case price |> Ash.Changeset.for_update(:update, %{active: false}, authorize?: false) |> Ash.update() do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Create, update only what differs, or nothing.
  defp put(resource, nil, wanted, identity) do
    with {:ok, row} <- resource |> Ash.Changeset.for_create(:create, Map.merge(wanted, identity), authorize?: false) |> Ash.create(),
         do: {:ok, row, :created}
  end

  defp put(_resource, existing, wanted, _identity) do
    case Map.reject(wanted, fn {field, value} -> Map.get(existing, field) == value end) do
      changed when changed == %{} ->
        {:ok, existing, :unchanged}

      changed ->
        with {:ok, row} <- existing |> Ash.Changeset.for_update(:update, changed, authorize?: false) |> Ash.update(), do: {:ok, row, :updated}
    end
  end
end
