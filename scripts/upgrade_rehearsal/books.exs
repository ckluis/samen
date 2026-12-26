# What a book of billing and a desk hold in a running app: which organisation has rows of which resource, and the one subscription that
# stands in both books. Works in an app of v0.1.0 and in a later one: a field is taken by the name it has there.
defmodule Rehearsal.Books do
  require Ash.Query

  @identity ~w(Org User Membership Role ApiKey Invitation Credential AuthToken Session UserIdentity LoginFailure)

  # what an organisation sells is in Billing, what the app's own company sells and its desk in Operator: each has rows in its own set only
  def not_its_book(app) do
    app = inspect(app)

    fn resource, tag ->
      case Module.split(resource) do
        [^app, "Billing", _] -> tag == "op"
        [^app, "Operator", name] -> name not in @identity and tag != "op"
        _ -> false
      end
    end
  end

  # `org` pays the app's own company: the provider's references are the same in both books, and the operator's customer names it
  def sell(app, op, org) do
    for {space, owner} <- [{Billing, org}, {Operator, op}] do
      put(app, space, Customer, owner, [{[:stripe_customer_id, :provider_customer_ref], "cus_platform"}, {[:status], :active}])
      put(app, space, Plan, owner, [{[:stripe_plan_id, :provider_plan_ref], "prod_platform"}])
      put(app, space, Price, owner, [{[:stripe_price_id, :provider_price_ref], "price_platform"}, {[:active], true}, {[:unit_amount_cents], 4900}])
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      period = [{[:current_period_start], DateTime.add(now, -10, :day)}, {[:current_period_end], DateTime.add(now, 20, :day)}]
      put(app, space, Subscription, owner, [{[:stripe_subscription_id, :provider_subscription_ref], "sub_platform"}, {[:status], :active} | period])
    end

    put(app, Operator, Customer, op, [{[:custom], %{"tenant_org_id" => org}}])
    doomed = Samen.Factory.create!(Module.concat([app, Operator, Customer]), %{org_id: op, billing_name: "Moved Customer", billing_email: "moved@example.test"}, authorize?: false)
    IO.puts("BOOKS " <> Jason.encode!(%{doomed: doomed.id, doomed_name: "Moved Customer", ours: name(app, Operator, op), theirs: name(app, Billing, org), key: nil}))
  end

  defp one(app, space, name, owner), do: Module.concat([app, space, name]) |> Ash.Query.filter(org_id == ^owner) |> Ash.Query.sort(:inserted_at) |> Ash.Query.limit(1) |> Ash.read_one!(authorize?: false)

  defp name(app, space, owner) do
    row = app |> one(space, Customer, owner) |> Ash.load!(:billing_name, authorize?: false)
    {:ok, name} = Samen.Vault.reveal(row.billing_name, Module.concat(app, Repo))
    name
  end

  defp put(app, space, name, owner, values) do
    row = %resource{} = one(app, space, name, owner)
    Ash.Seed.update!(row, for({fields, value} <- values, field <- fields, Ash.Resource.Info.attribute(resource, field), into: %{}, do: {field, value}))
  end
end
