defmodule Samen.Billing.PlatformRows do
  @moduledoc """
  What an organisation pays the app's own company belongs in the operator's book (`Samen.Billing.Platform`). An app whose checkout
  was wired to `Samen.Billing.AshCheckoutMirror` has such a subscription among the organisation's OWN billing rows, or in both
  places. `list/2` finds them and `move/3` makes the operator's row the only one that stands for the provider's subscription.

      platform = %{namespace: MyApp.Operator, repo: MyApp.Repo, otp_app: :my_app}
      Samen.Billing.PlatformRows.list(platform, MyApp.Billing)

  ## Which subscriptions

  An organisation bills its own customers in the same tables, with the same provider. A subscription is the app's own sale when the
  operator's book has its provider reference, the provider's customer, or the provider's price or plan. One that has a reference and
  none of these is `:unknown`: it is listed, and moves only when somebody says which plan of the operator it is.

  ## What a move does, in one transaction

    * The operator's book has the subscription, with the state and the period the organisation's row had. A book that has it already
      keeps its own: the provider's events went there.
    * What the organisation could use it still can: each permission that stands is in the operator's book, with its end and its limit,
      never a shorter one. An unpaid or inactive subscription gives no access there, whatever its permissions say.
    * The organisation's row loses the provider's reference and becomes inactive, and its permissions stop. It is not deleted: usage
      and invoices refer to it, and they stay the organisation's. What it used in the running period counts toward the limit in the
      operator's book from then on.
    * One audit event for each, `billing_platform_row`.

  Afterwards the app asks `Samen.Billing.Platform.entitled?/3`, and `Samen.Billing.Quota` with `platform:`. Run it while the app is
  stopped: the release before asks the organisation's rows, the next one the operator's.
  """

  require Ash.Query

  alias Samen.Billing.{Platform, PlatformMirror}

  @type row :: %{
          id: String.t(),
          org_id: String.t(),
          ref: String.t(),
          status: atom(),
          kind: :both | :tenant_only | :unknown,
          features: [atom()],
          plan: struct() | nil,
          problem: nil | atom()
        }

  @doc """
  The subscriptions of organisations, in the billing namespace `billing`, that carry a reference of the provider, oldest first. `kind`
  says what ties one to the operator's book, `features` what the organisation may use now because of it, and `problem` why it cannot move.
  """
  @spec list(Platform.platform(), module()) :: {:ok, [row()]} | {:error, term()}
  def list(platform, billing) do
    tenant = %{platform | namespace: billing}

    with {:ok, operator} <- Platform.operator_org_id(platform), {:ok, rows} <- referenced(tenant, operator), {:ok, book} <- book(platform, operator) do
      {:ok, Enum.map(rows, &describe(&1, book, tenant))}
    end
  end

  defp referenced(tenant, operator) do
    tenant
    |> Platform.resource(Subscription)
    |> Ash.Query.filter(org_id != ^operator and not is_nil(provider_subscription_ref) and provider_subscription_ref != "")
    |> Ash.Query.ensure_selected([:org_id, :inserted_at])
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.read(authorize?: false)
  end

  # what the operator's book knows of the provider: its subscriptions, customers, prices and plans
  defp book(platform, operator) do
    read = fn name, fields -> platform |> Platform.resource(name) |> Ash.Query.filter(org_id == ^operator) |> Ash.Query.select(fields) |> Ash.read(authorize?: false) end

    with {:ok, subscriptions} <- read.(Subscription, [:id, :provider_subscription_ref, :customer_id]),
         {:ok, customers} <- read.(Customer, [:id, :provider_customer_ref, platform |> Platform.resource(Customer) |> Platform.link_field()]),
         {:ok, prices} <- read.(Price, [:id, :provider_price_ref, :plan_id]),
         {:ok, plans} <- read.(Plan, [:id, :name, :provider_plan_ref, :features]) do
      by_id = Map.new(plans, &{&1.id, &1})

      {:ok,
       %{
         subscriptions: by_ref(subscriptions, :provider_subscription_ref),
         customers: by_ref(customers, :provider_customer_ref),
         customer_of: Map.new(customers, &{&1.id, &1}),
         plans: plans |> by_ref(:provider_plan_ref) |> Map.merge(Map.new(by_ref(prices, :provider_price_ref), fn {ref, price} -> {ref, by_id[price.plan_id]} end))
       }}
    end
  end

  defp by_ref(rows, field), do: for(row <- rows, ref = Map.get(row, field), ref != "", into: %{}, do: {ref, row})

  defp describe(row, book, tenant) do
    customer = one(tenant, Customer, row.org_id, row.customer_id)
    plan = Enum.find_value(plan_refs(tenant, row), &book.plans[&1])
    known = customer && book.customers[customer.provider_customer_ref]
    held = book.subscriptions[row.provider_subscription_ref]

    kind =
      cond do
        held -> :both
        known || plan -> :tenant_only
        true -> :unknown
      end

    holder = if held, do: book.customer_of[held.customer_id], else: known

    problem =
      cond do
        holder && Platform.tenant_of(holder) != row.org_id -> :customer_of_another_organisation
        held -> nil
        customer == nil or customer.provider_customer_ref in [nil, ""] -> :no_customer_reference
        plan == nil -> :no_plan
        true -> nil
      end

    %{
      id: row.id,
      org_id: row.org_id,
      ref: row.provider_subscription_ref,
      status: row.status,
      kind: kind,
      features: tenant |> standing(row) |> Enum.map(& &1.feature) |> Enum.uniq() |> Enum.sort(),
      plan: plan,
      problem: problem
    }
  end

  defp one(_tenant, _name, _org_id, nil), do: nil

  defp one(tenant, name, org_id, id) do
    tenant |> Platform.resource(name) |> Ash.Query.filter(org_id == ^org_id and id == ^id) |> Ash.read_one!(authorize?: false)
  end

  # the provider's names for what the organisation bought
  defp plan_refs(tenant, row) do
    case one(tenant, Plan, row.org_id, row.plan_id) do
      nil ->
        []

      plan ->
        prices = tenant |> Platform.resource(Price) |> Ash.Query.filter(org_id == ^row.org_id and plan_id == ^plan.id) |> Ash.read!(authorize?: false)
        Enum.reject([plan.provider_plan_ref | Enum.map(prices, & &1.provider_price_ref)], &(&1 in [nil, ""]))
    end
  end

  # the permissions of a subscription that stand now
  defp standing(book, %{id: id, org_id: org_id}) do
    now = DateTime.utc_now()

    book
    |> Platform.resource(Entitlement)
    |> Ash.Query.filter(org_id == ^org_id and subscription_id == ^id and granted == true and (is_nil(expires_at) or expires_at > ^now))
    |> Ash.read!(authorize?: false)
  end

  @doc "Move one row of `list/2`; `{:error, problem}`, with nothing changed, when it has one."
  @spec move(Platform.platform(), module(), row()) :: :ok | {:error, term()}
  def move(_platform, _billing, %{problem: problem}) when problem != nil, do: {:error, problem}

  def move(platform, billing, row) do
    tenant = %{platform | namespace: billing}

    result =
      platform.repo.transaction(fn ->
        with {:ok, operator} <- Platform.operator_org_id(platform),
             {:ok, theirs} <- still_there(tenant, row),
             had = standing(tenant, theirs),
             # first of all: in an app with one set of tables no two rows may have the provider's reference
             :ok <- let_go(tenant, theirs),
             {:ok, ours} <- in_the_book(platform, operator, tenant, theirs, row, had),
             :ok <- carry(platform, ours, had),
             used = usage_of_the_period(platform.repo, tenant, theirs, ours),
             {:ok, _} <- audit(platform.repo, row, ours, used) do
          :ok
        else
          {:error, reason} -> platform.repo.rollback(reason)
        end
      end)

    with {:ok, :ok} <- result, do: :ok
  end

  defp still_there(tenant, row) do
    found =
      tenant
      |> Platform.resource(Subscription)
      |> Ash.Query.filter(org_id == ^row.org_id and id == ^row.id and provider_subscription_ref == ^row.ref)
      |> Ash.Query.ensure_selected([:org_id])
      |> Ash.Query.lock(:for_update)
      |> Ash.read_one(authorize?: false)

    with {:ok, nil} <- found, do: {:error, :moved_meanwhile}
  end

  defp in_the_book(platform, operator, tenant, theirs, row, had) do
    customer = one(tenant, Customer, theirs.org_id, theirs.customer_id)

    snapshot =
      theirs
      |> Map.take([:status, :current_period_start, :current_period_end, :trial_end, :cancel_at, :cancelled_at])
      |> Map.merge(%{provider_subscription_id: row.ref, provider_customer_id: customer && customer.provider_customer_ref, currency: customer && customer.currency})

    made = if row.kind == :both, do: {:ok, :duplicate}, else: PlatformMirror.activate(platform, %{org_id: row.org_id, plan_id: row.plan && row.plan.id, snapshot: snapshot})

    with {:ok, made} <- made,
         {:ok, %{} = ours} <- of_ref(platform, operator, row.ref),
         :ok <- only_theirs(platform, ours, made, had) do
      {:ok, ours}
    else
      {:ok, nil} -> {:error, :moved_meanwhile}
      {:error, reason} -> {:error, reason}
    end
  end

  # a checkout gives every feature of the plan; what moves here is what the organisation had, which can be less
  defp only_theirs(_platform, _ours, :duplicate, _had), do: :ok

  defp only_theirs(platform, ours, _made, had) do
    features = Enum.map(had, & &1.feature)
    platform |> standing(ours) |> Enum.reject(&(&1.feature in features)) |> each(&update(&1, %{granted: false}))
  end

  defp of_ref(platform, operator, ref) do
    platform
    |> Platform.resource(Subscription)
    |> Ash.Query.filter(org_id == ^operator and provider_subscription_ref == ^ref)
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.read_one(authorize?: false)
  end

  defp carry(platform, ours, had) do
    each(had, fn permission ->
      wanted = %{granted: true, expires_at: permission.expires_at, metric: permission.metric, limit: permission.limit}

      # the row of the plan's feature has no metric yet; a second limit on the same feature is a row of its own
      held = platform |> of_subscription(ours) |> Enum.filter(&(&1.feature == permission.feature and &1.metric in [nil, permission.metric]))

      case Enum.find(held, &(&1.metric == permission.metric)) || List.first(held) do
        nil ->
          platform
          |> Platform.resource(Entitlement)
          |> Ash.Changeset.for_create(:create, Map.merge(wanted, %{org_id: ours.org_id, subscription_id: ours.id, plan_id: ours.plan_id, feature: permission.feature}), authorize?: false)
          |> Ash.create()

        row ->
          update(row, if(row.granted, do: %{wanted | expires_at: later(row.expires_at, permission.expires_at)}, else: wanted))
      end
    end)
  end

  defp of_subscription(platform, %{id: id, org_id: org_id}) do
    platform |> Platform.resource(Entitlement) |> Ash.Query.filter(org_id == ^org_id and subscription_id == ^id) |> Ash.read!(authorize?: false)
  end

  # no end is the latest end
  defp later(nil, _), do: nil
  defp later(_, nil), do: nil
  defp later(one, other), do: if(DateTime.compare(one, other) == :gt, do: one, else: other)

  defp let_go(tenant, theirs) do
    with :ok <- tenant |> of_subscription(theirs) |> Enum.filter(& &1.granted) |> each(&update(&1, %{granted: false})),
         {:ok, _} <- update(theirs, %{provider_subscription_ref: nil, status: :inactive}),
         do: :ok
  end

  # The quota counts the use of a period under the operator's subscription (`Samen.Billing.Quota`), so what the organisation used in the
  # running one goes with it. Nothing else of the ledger changes, and what was used before stays under the organisation's row.
  defp usage_of_the_period(_repo, _tenant, _theirs, %{current_period_start: nil}), do: 0

  defp usage_of_the_period(repo, tenant, theirs, ours) do
    ledger = Platform.resource(tenant, UsageEvent)
    {table, prefix} = {Samen.Catalog.table_name(ledger), Samen.Info.abbrev(ledger)}

    repo.query!(
      "UPDATE #{table} SET #{prefix}_subscription_id = $1::text::uuid WHERE #{prefix}_org_id = $2::text::uuid AND #{prefix}_subscription_id = $3::text::uuid AND #{prefix}_occurred_at >= $4",
      [ours.id, theirs.org_id, theirs.id, DateTime.to_naive(ours.current_period_start)]
    ).num_rows
  end

  defp update(row, attrs), do: row |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update()

  defp each(rows, fun) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fun.(row) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp audit(repo, row, ours, used) do
    Samen.AuditChain.Writer.write(repo, %{
      event_type: "billing_platform_row",
      org_id: row.org_id,
      subject_id: row.id,
      actor_id: nil,
      correlation_id: ours.id,
      occurred_at: DateTime.utc_now(),
      detail: "by=server_command kind=#{row.kind} status=#{row.status}#{if used > 0, do: " usage_events=#{used}"}"
    })
  end

  # ---------------------------------------------------------------------------
  # The command

  @doc """
  `mix samen.billing.platform_rows`, and the same from a release:

      Samen.Billing.PlatformRows.command(platform, MyApp.Billing, [])
      Samen.Billing.PlatformRows.command(platform, MyApp.Billing, ["--apply", "--count", "2"])

  Without `--apply` it lists and changes nothing. `--count` is the number of rows it said it would move: another number changes
  nothing. `--subscription <id>=<plan>`, once for each, says which plan of the operator a subscription is that nothing ties to one. One line for each subscription, with the ids and never a name.
  Answers the exit code.
  """
  @spec command(Platform.platform(), module(), [String.t()], (String.t() -> term())) :: 0 | 1
  def command(platform, billing, argv, say \\ &IO.puts/1) do
    with {parsed, [], []} <- OptionParser.parse(argv, strict: [apply: :boolean, count: :integer, subscription: :keep]),
         {:ok, rows} <- list(platform, billing) do
      named = for value <- Keyword.get_values(parsed, :subscription), into: %{}, do: value |> String.split("=", parts: 2) |> named()
      plans = plan_names(platform)
      rows = for row <- rows, do: with_plan(row, named[row.id], plans)
      {moving, other} = Enum.split_with(rows, &(&1.problem == nil))
      {unknown, stuck} = Enum.split_with(other, &(&1.kind == :unknown and not is_map_key(named, &1.id)))

      for row <- moving, do: say.(line(row))
      for row <- stuck, do: say.("cannot move: #{line(row)}: #{explain(row.problem)}")
      for row <- unknown, do: say.("not known: #{line(row)}: nothing in the operator's book has its references. If the app sold it, add --subscription #{row.id}=<plan of the operator>")
      for {id, _} <- named, not Enum.any?(rows, &(&1.id == id)), do: say.("not found: no subscription #{id} with a provider reference")

      finish(platform, billing, moving, parsed, say)
    else
      {:error, reason} -> refused(say, "nothing was changed: #{explain(reason)}")
      _ -> refused(say, "usage: samen.billing.platform_rows [--subscription ID=PLAN]... [--apply --count N]")
    end
  end

  defp named([id, plan]), do: {id, plan}
  defp named([id]), do: {id, nil}

  defp plan_names(platform) do
    {:ok, operator} = Platform.operator_org_id(platform)
    plans = platform |> Platform.resource(Plan) |> Ash.Query.filter(org_id == ^operator) |> Ash.read!(authorize?: false)
    Map.new(plans, &{&1.name, &1})
  end

  # only what was missing is filled in: a plan the provider's references name stays
  defp with_plan(%{problem: :no_plan} = row, name, plans) when is_map_key(plans, name), do: %{row | plan: plans[name], problem: nil}
  defp with_plan(row, _name, _plans), do: row

  defp finish(_platform, _billing, [], _parsed, say) do
    say.("no subscription to move")
    0
  end

  defp finish(platform, billing, moving, parsed, say) do
    count = length(moving)

    cond do
      !parsed[:apply] ->
        say.("#{count} to move; nothing was changed. To move them, add --apply --count #{count}")
        0

      parsed[:count] != count ->
        refused(say, "nothing was changed: --count must be the number of rows to move, #{count}")

      true ->
        results = for row <- moving, do: {row, move(platform, billing, row)}
        for {row, {:error, reason}} <- results, do: say.("not moved: #{line(row)}: #{explain(reason)}")
        moved = Enum.count(results, &(elem(&1, 1) == :ok))
        say.("#{moved} of #{count} moved")
        if moved == count, do: 0, else: 1
    end
  end

  defp refused(say, message) do
    say.(message)
    1
  end

  defp line(row) do
    where = %{both: "in both books", tenant_only: "the organisation's only", unknown: "the organisation's"}[row.kind]
    features = if row.features == [], do: "no access", else: "may use " <> Enum.join(row.features, ", ")
    "subscription #{row.id} of organisation #{row.org_id} (#{row.status}, #{where}; #{features})"
  end

  defp explain(:customer_of_another_organisation), do: "the operator's book has the provider's customer for another organisation"
  defp explain(:no_customer_reference), do: "its customer has no reference of the provider"
  defp explain(:no_plan), do: "no price or plan of the operator has the provider's reference of what was bought; write the operator's plans first (Samen.Billing.Platform.sync_plans/2), or name one with --subscription <id>=<plan>"
  defp explain(:moved_meanwhile), do: "it changed while the command ran; run it again"
  defp explain(:no_operator_org), do: "the configuration names no operator organisation (:operator_org_id)"
  defp explain(reason), do: reason |> Samen.Observability.Failure.causes() |> Enum.join(", ")
end
