defmodule Samen.Web.Operator.AccountStats do
  @moduledoc false
  # The numbers over the whole book of accounts, in one SQL statement.
  #
  # An account's health depends on its customer, its subscription, its unpaid invoices, its desk tickets, its contacts and its
  # last activity. `groups!/4` joins them in the database, and groups the accounts whose inputs give the same score
  # (`Samen.Web.Operator.HealthScore.limits/0`), so what is transferred is a few rows of counts, and the health rule stays in one place.
  #
  # Every part but two is read with the policies of the caller's scope. The two are read without them, on purpose, as in
  # `Samen.Web.Operator.Reads`: the account rows, which the caller's query limits to the operator's book, and the times of the
  # activity events of those accounts. Neither has PII, and no vaulted field is read here.

  import Ecto.Query

  alias Samen.Billing.Platform
  alias Samen.Web.Billing.Reads, as: Billing
  alias Samen.Web.Mount
  alias Samen.Web.Operator.HealthScore
  alias Samen.Web.Reads.Grouped

  require Ash.Query

  @uuid "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"

  # whole days from `at` to `now`, never negative; NULL without `at`
  defmacrop days(now, at) do
    quote do: fragment("greatest(floor(extract(epoch from (? - ?)) / 86400), 0)", type(^unquote(now), :utc_datetime_usec), unquote(at))
  end

  @typedoc "What `Samen.Web.Operator.HealthScore.score/1` takes, up to its limits, with the number of accounts and their MRR."
  @type group :: %{required(:accounts) => pos_integer(), required(:mrr_cents) => non_neg_integer(), optional(atom()) => term()}

  @doc """
  The accounts of `account_query` (a query of the operator's account rows), grouped by the inputs of their health score. The joins are
  those of `Samen.Web.Operator.Reads.accounts/3`: the newest customer that stands for the tenant and its newest subscription; the past-due
  invoices of all its customers; the open and breaching tickets it filed; the contacts who are members; its newest event.
  """
  @spec groups!(Ash.Query.t(), Mount.t(), term(), DateTime.t()) :: [group()]
  def groups!(account_query, mount, scope, now) do
    limits = HealthScore.limits()
    {repo, accounts} = unscoped(account_query, [:id, :org_id, :slug])
    customers = customers(mount, scope)
    newest_customer = from(c in subquery(customers), distinct: c.ref, order_by: [asc: c.ref, desc: c.inserted_at, desc: c.id])

    inputs =
      from(a in subquery(refs(accounts)),
        as: :account,
        left_join: c in subquery(newest_customer),
        on: c.ref == a.ref,
        left_join: s in subquery(newest_subscription(mount, scope)),
        on: s.customer_id == c.id,
        left_join: p in subquery(monthly(mount, scope)),
        on: p.plan_id == s.plan_id and s.status == ^:active,
        left_join: d in subquery(past_due(mount, scope, customers, now)),
        on: d.ref == a.ref,
        left_join: t in subquery(tickets(mount, scope)),
        on: t.ref == a.ref,
        left_join: u in subquery(contacts(mount, scope)),
        on: u.ref == a.ref,
        left_join: e in subquery(last_events(accounts)),
        on: e.ref == a.ref,
        select: %{
          status: s.status,
          cents: p.cents,
          past_due: fragment("least(coalesce(?, 0), ?)::int", d.count, ^limits.past_due),
          days_overdue: fragment("least(coalesce(?, 0), ?)::int", days(now, d.oldest), ^limits.days_overdue),
          open: fragment("least(coalesce(?, 0), ?)::int", t.open, ^limits.open),
          breaching: fragment("least(coalesce(?, 0), ?)::int", t.breaching, ^limits.breaching),
          seats: fragment("least(coalesce(?, 0), ?)::int", u.count, ^limits.seats),
          # the band a day count is in, as the last day of the band; past the last band, as its last day and one
          activity:
            fragment("(SELECT coalesce(min(d), max(m) + 1) FROM (SELECT CASE WHEN m >= ? THEN m END AS d, m FROM unnest(?::int[]) m) b WHERE ? IS NOT NULL)", days(now, e.at), ^limits.activity, e.at)
        }
      )

    from(r in subquery(inputs),
      group_by: [r.status, r.past_due, r.days_overdue, r.open, r.breaching, r.seats, r.activity],
      select: %{
        status: r.status,
        past_due: r.past_due,
        days_overdue: r.days_overdue,
        open: r.open,
        breaching: r.breaching,
        seats: r.seats,
        activity: r.activity,
        accounts: count(),
        cents: sum(r.cents)
      }
    )
    |> repo.all()
    |> Enum.map(&score_input/1)
  end

  defp score_input(group) do
    %{
      accounts: group.accounts,
      mrr_cents: Grouped.cents(group.cents),
      __subscription__: group.status && %{status: group.status},
      __past_due__: %{count: group.past_due, amount_cents: 0, max_days_overdue: group.days_overdue},
      __open_tickets__: group.open,
      __breaching_tickets__: group.breaching,
      __seats__: group.seats,
      __activity_days__: group.activity
    }
  end

  @doc """
  tenant id → the time of its newest activity event, for these tenants; one without an event is not in the map. Empty when the app
  has no such events (`Samen.Analytics.product_event_resource/0`). Each is one lookup in the index on (organisation, time).
  """
  @spec last_events!([String.t()]) :: %{String.t() => DateTime.t()}
  def last_events!([]), do: %{}

  def last_events!(refs) do
    case events() do
      nil ->
        %{}

      {repo, events} ->
        from(o in fragment("SELECT unnest(?::uuid[]) AS id", type(^refs, {:array, Ecto.UUID})), as: :org)
        |> newest_event(events)
        |> select([o, e], {type(o.id, Ecto.UUID), e.occurred_at})
        |> repo.all()
        |> Map.new()
    end
  end

  # -- the parts --------------------------------------------------------------------------------------------------------------

  # `Samen.Identity.AccountRef.of/1` for every account
  defp refs(accounts) do
    from(o in subquery(accounts),
      select: %{
        ref:
          fragment("CASE WHEN ? IS NOT NULL AND lower(btrim(?)) ~ ? THEN lower(btrim(?)) ELSE ?::text END", o.org_id, o.slug, @uuid, o.slug, o.id)
      }
    )
  end

  defp customers(mount, scope) do
    customer = Mount.resource(mount, Customer)
    rows = authorized(customer, [:id, :inserted_at, Platform.link_field(customer)], scope)
    ref = Platform.tenant_text(customer)
    from(c in subquery(rows), select: ^%{id: dynamic([c], c.id), inserted_at: dynamic([c], c.inserted_at), ref: ref})
  end

  defp newest_subscription(mount, scope) do
    rows = mount |> Mount.resource(Subscription) |> authorized([:id, :customer_id, :plan_id, :status, :inserted_at], scope)
    from(s in subquery(rows), distinct: s.customer_id, order_by: [asc: s.customer_id, desc: s.inserted_at, desc: s.id])
  end

  # what a plan costs a month: `Samen.Web.Billing.Reads.monthly_cents_by_plan/3` for every plan
  defp monthly(mount, scope) do
    rows = mount |> Billing.monthly_prices() |> authorized([:plan_id, :unit_amount], scope)
    from(p in subquery(rows), group_by: p.plan_id, select: %{plan_id: p.plan_id, cents: sum(fragment("((?).amount)::numeric", p.unit_amount))})
  end

  defp past_due(mount, scope, customers, now) do
    rows = mount |> Mount.resource(Invoice) |> Ash.Query.filter(status in [:open, :draft] and due_date < ^now) |> authorized([:customer_id, :due_date], scope)

    from(i in subquery(rows),
      join: c in subquery(customers),
      on: c.id == i.customer_id,
      where: not is_nil(c.ref),
      group_by: c.ref,
      select: %{ref: c.ref, count: count(), oldest: min(i.due_date)}
    )
  end

  defp tickets(mount, scope) do
    rows =
      mount
      |> Mount.resource(Ticket)
      |> Ash.Query.filter(status in [:open, :pending] or breached == true)
      |> authorized([:status, :breached, :custom], scope)

    refs =
      from(t in subquery(rows),
        select: %{
          ref: fragment("lower(btrim(?->>'requester_org_id'))", t.custom),
          open: t.status in ^[:open, :pending],
          breaching: t.breached == true
        }
      )

    from(t in subquery(refs),
      where: not is_nil(t.ref),
      group_by: t.ref,
      select: %{ref: t.ref, open: fragment("count(*) FILTER (WHERE ?)", t.open), breaching: fragment("count(*) FILTER (WHERE ?)", t.breaching)}
    )
  end

  # the people whose handle names an account and who are members
  defp contacts(mount, scope) do
    users = mount |> Mount.resource(User) |> Ash.Query.filter(fragment("? LIKE 'acct:%'", handle)) |> authorized([:id, :handle], scope)
    members = mount |> Mount.resource(Membership) |> Ash.Query.filter(is_nil(status) or status != "removed") |> authorized([:user_id], scope)

    refs =
      from(u in subquery(users),
        where: u.id in subquery(from(m in subquery(members), where: not is_nil(m.user_id), select: m.user_id)),
        select: %{ref: fragment("lower(btrim(substr(?, 6)))", u.handle)}
      )

    from(u in subquery(refs), group_by: u.ref, select: %{ref: u.ref, count: count()})
  end

  # the newest event of every account
  defp last_events(accounts) do
    case events() do
      nil ->
        from(a in subquery(refs(accounts)), where: false, select: %{ref: a.ref, at: type(fragment("NULL::timestamp"), :utc_datetime_usec)})

      {_repo, events} ->
        ids = from(a in subquery(refs(accounts)), distinct: true, select: %{id: type(fragment("?::uuid", a.ref), Ecto.UUID)})

        from(o in subquery(ids), as: :org)
        |> newest_event(events)
        |> select([o, e], %{ref: fragment("?::text", o.id), at: e.occurred_at})
    end
  end

  # joins the newest event of each `:org`
  defp newest_event(orgs, events) do
    newest = from(e in subquery(events), where: e.org_id == parent_as(:org).id, order_by: [desc: e.occurred_at], limit: 1)
    from(o in orgs, inner_lateral_join: e in subquery(newest), on: true)
  end

  # authz-scope: the operator's book across organisations, by design: the reader's own accounts name them, and a row is an org id and a time
  defp events do
    resource = Samen.Suites.on?(:analytics) && Samen.Analytics.product_event_resource()
    if resource, do: resource |> Ash.Query.filter(not is_nil(occurred_at)) |> unscoped([:org_id, :occurred_at])
  end

  defp authorized(query, fields, scope), do: query |> Ash.Query.new() |> Grouped.authorized(fields, scope: scope) |> elem(1)

  # authz-scope: the operator's account rows and the times of their events; the caller's query says which, and no field has PII
  defp unscoped(query, fields) do
    %{query: rows} = query |> Ash.Query.unset([:sort, :load]) |> Ash.Query.select(fields) |> Ash.data_layer_query!(authorize?: false)
    {AshPostgres.DataLayer.Info.repo(query.resource, :read), exclude(rows, :order_by)}
  end
end
