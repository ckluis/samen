defmodule Samen.Web.OperatorBookTest do
  @moduledoc """
  The operator's pages over a book of many accounts: a number in a header is the number of `accounts/3`, account by account, and comes from
  one statement; a page reads what its own rows show, however many others the book has; a list that leaves some out says so.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Web.{ListState, Operator}
  alias Samen.Web.Operator.{AccountStats, HealthScore, PlatformBillingLive, Reads}
  alias Samen.WebTest.Crowd
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.Operator.Seeds, as: OpSeeds

  @crowd 60

  setup do
    Application.put_env(:samen_core, Samen.Analytics, product_event_resource: Samen.Scopes.Analytics.ProductEvent)
    on_exit(fn -> Application.delete_env(:samen_core, Samen.Analytics) end)
    book = OpSeeds.seed_all(tenants: 3)
    mount = build_operator_mount(book.operator_org_id)
    %{book: book, mount: mount, scope: Operator.scope(mount), first: hd(book.accounts)}
  end

  defp days_ago(days), do: DateTime.utc_now() |> DateTime.add(-days * 86_400 - 3_600)
  defp nth(list, g), do: Enum.at(list, rem(g, length(list)))

  # Accounts of every kind: with and without a customer, a subscription, unpaid invoices, tickets, contacts and events; some references are
  # written in upper case or with a space.
  defp crowd!(%{first: first}) do
    refs = for _ <- 1..@crowd, do: Ash.UUID.generate()
    written = fn ref, g -> nth([ref, String.upcase(ref), " " <> ref], g) end
    orgs = Crowd.copies!(first.account_org, @crowd, %{name: {:each, for(g <- 1..@crowd, do: "Zed #{g}")}, slug: {:each, for({ref, g} <- Enum.with_index(refs), do: written.(ref, g))}})

    # ten accounts have none, ten have a second, newer one
    links = refs |> Enum.drop(10) |> Enum.with_index() |> Enum.map(fn {ref, g} -> %{"tenant_org_id" => written.(ref, g)} end)
    customers = Crowd.copies!(first.customer, length(links), %{custom: {:each, links}})
    newer = Crowd.copies!(first.customer, 10, %{custom: {:each, Enum.slice(links, 20, 10)}}, newer: true)

    subscribed = Enum.drop(customers, 5) ++ Enum.take(newer, 3)
    states = for {_id, g} <- Enum.with_index(subscribed), do: nth([:active, :past_due, :active, :cancelled, :trialing, :active, :unpaid], g)
    Crowd.copies!(first.subscription, length(subscribed), %{customer_id: {:each, subscribed}, status: {:each, states}})
    Crowd.copies!(first.subscription, 5, %{customer_id: {:each, Enum.take(subscribed, 5)}, status: :cancelled}, newer: true)

    owing = for g <- 0..119, do: if(rem(g, 5) == 3, do: Enum.at(customers, 20), else: nth(Enum.drop(customers, 12), g))

    Crowd.copies!(first.past_due_invoice, 120, %{
      customer_id: {:each, owing},
      status: {:each, for(g <- 0..119, do: nth([:open, :draft, :paid, :open], g))},
      due_date: {:each, for(g <- 0..119, do: days_ago(nth([1, 20, 95, 300, -5], g)))}
    })

    Crowd.copies!(hd(first.tickets), 150, %{
      custom: {:each, for(g <- 0..149, do: %{"requester_org_id" => written.(if(rem(g, 3) == 0, do: Enum.at(refs, 30), else: nth(refs, g)), g)})},
      status: {:each, for(g <- 0..149, do: nth([:open, :pending, :resolved, :open], g))},
      breached: {:each, for(g <- 0..149, do: rem(g, 4) == 0)}
    })

    contacts = Crowd.copies!(first.admin, 80, %{handle: {:each, for(g <- 0..79, do: "acct:" <> written.(if(rem(g, 4) == 0, do: Enum.at(refs, 40), else: nth(refs, g)), g))}})
    member = Ash.read!(Samen.Scopes.Identity.Membership, authorize?: false) |> Enum.find(&(&1.user_id == first.admin.id))
    Crowd.copies!(member, 80, %{user_id: {:each, contacts}, status: {:each, for(g <- 0..79, do: nth(["active", nil, "removed", "active", "active"], g))}})

    event =
      Samen.Scopes.Analytics.ProductEvent
      |> Ash.Changeset.for_create(:append, %{org_id: hd(refs), event_name: :"record.created", event_kind: :record, occurred_at: days_ago(3)}, authorize?: false)
      |> Ash.create!()

    Crowd.copies!(event, 100, %{org_id: {:each, for(g <- 0..99, do: nth(Enum.take(refs, 45), g))}, occurred_at: {:each, for(g <- 0..99, do: days_ago(if(g < 45, do: nth([200, 7, 8, 30, 31, 90, 91, 3], g), else: 400)))}})
    orgs
  end

  describe "the header of the accounts" do
    test "is what the accounts add up to, one by one, whatever they have and lack", ctx do
      crowd!(ctx)
      accounts = Reads.accounts(ctx.mount, ctx.scope, ctx.book.operator_org_id)
      bands = Enum.map(accounts, & &1.__health__.band)

      # CONTROL: the book has accounts of every kind, some past the limits of the score
      assert length(accounts) == @crowd + 3
      for band <- HealthScore.bands(), do: assert(band in bands, "no account is #{band}")
      for {field, over} <- [__open_tickets__: 10, __breaching_tickets__: 5, __seats__: 5], do: assert(Enum.any?(accounts, &(Map.fetch!(&1, field) > over)), "#{field}")
      assert Enum.any?(accounts, &(&1.__past_due__.count > 6 and &1.__past_due__.max_days_overdue > 90))
      assert Enum.any?(accounts, &is_nil(&1.__customer__)) and Enum.any?(accounts, &(&1.__customer__ && is_nil(&1.__subscription__)))

      assert {:ok, metrics} = Reads.account_metrics_result(ctx.mount, ctx.scope, ctx.book.operator_org_id)

      assert metrics == %{
               accounts: length(accounts),
               active: Enum.count(bands, &(&1 == :healthy)),
               at_risk: Enum.count(bands, &(&1 in [:at_risk, :critical])),
               mrr_cents: accounts |> Enum.map(& &1.__mrr_cents__) |> Enum.sum()
             }

      assert metrics.mrr_cents > 0

      # and so are the contacts, up to the limit of the score: a band alone hides a contact too many
      seats = fn rows, count -> Enum.reduce(rows, %{}, fn row, sum -> Map.update(sum, min(row.__seats__, HealthScore.limits().seats), count.(row), &(&1 + count.(row))) end) end
      groups = Samen.Scopes.Identity.Org |> Ash.Query.filter(id in ^Enum.map(accounts, & &1.id)) |> AccountStats.groups!(ctx.mount, ctx.scope, DateTime.utc_now())
      assert seats.(groups, & &1.accounts) == seats.(accounts, fn _account -> 1 end)
    end

    test "puts an account whose last event is a whole number of days old in the band of that day", ctx do
      ids = crowd!(ctx)
      limits = HealthScore.limits().activity
      band = fn days -> days && (Enum.find(limits, &(days <= &1)) || List.last(limits) + 1) end
      accounts = ctx.mount |> Reads.accounts(ctx.scope, ctx.book.operator_org_id) |> Enum.filter(&(&1.id in ids))
      expected = Enum.frequencies_by(accounts, &band.(&1.__activity_days__))
      # CONTROL: the last day of a band and the first of the next are there
      days = MapSet.new(accounts, & &1.__activity_days__)
      for day <- [7, 8, 30, 31, 90, 91, nil], do: assert(day in days, "no account with #{inspect(day)}")

      groups = Samen.Scopes.Identity.Org |> Ash.Query.filter(id in ^ids) |> AccountStats.groups!(ctx.mount, ctx.scope, DateTime.utc_now())
      assert expected == Enum.reduce(groups, %{}, fn group, sum -> Map.update(sum, group.__activity_days__, group.accounts, &(&1 + group.accounts)) end)
    end

    test "comes from one statement", ctx do
      crowd!(ctx)
      {{:ok, %{accounts: 63}}, statements} = Crowd.statements(fn -> Reads.account_metrics_result(ctx.mount, ctx.scope, ctx.book.operator_org_id) end)
      assert length(statements) == 1
    end

    test "with no activity events in the app, no account is scored on them", ctx do
      crowd!(ctx)
      Application.put_env(:samen_core, Samen.Analytics, product_event_resource: nil)
      without_suites!([Samen.Scopes.Analytics])
      accounts = Reads.accounts(ctx.mount, ctx.scope, ctx.book.operator_org_id)
      assert Enum.all?(accounts, &is_nil(&1.__activity_days__))
      assert {:ok, %{active: active}} = Reads.account_metrics_result(ctx.mount, ctx.scope, ctx.book.operator_org_id)
      assert active == Enum.count(accounts, &(&1.__health__.band == :healthy))
    end

    test "the score does not change past the limits it names" do
      limits = HealthScore.limits()

      row = fn status, count, days, open, breaching, seats, activity ->
        %{__subscription__: status && %{status: status}, __past_due__: %{count: count, amount_cents: 0, max_days_overdue: days}, __open_tickets__: open, __breaching_tickets__: breaching, __seats__: seats, __activity_days__: activity}
      end

      band = fn activity -> activity && (Enum.find(limits.activity, &(activity <= &1)) || List.last(limits.activity) + 1) end
      score = &HealthScore.score(&1).score

      for status <- [nil, :active, :past_due, :cancelled], count <- [0, 1, 5, 6, 7, 40], days <- [0, 89, 90, 91, 900], open <- [0, 9, 10, 11, 50], breaching <- [0, 4, 5, 6, 30], seats <- [0, 4, 5, 6, 80], activity <- [nil, 0, 7, 8, 30, 31, 90, 91, 700] do
        full = row.(status, count, days, open, breaching, seats, activity)
        limited = row.(status, min(count, limits.past_due), min(days, limits.days_overdue), min(open, limits.open), min(breaching, limits.breaching), min(seats, limits.seats), band.(activity))
        assert score.(full) == score.(limited), inspect(full)
      end

      # CONTROL: below a limit an input counts
      assert score.(row.(:active, 0, 0, 0, 0, limits.seats - 1, 1)) != score.(row.(:active, 0, 0, 0, 0, limits.seats, 1))
      assert score.(row.(:active, limits.past_due - 1, 0, 0, 0, 1, 1)) != score.(row.(:active, limits.past_due, 0, 0, 0, 1, 1))
    end
  end

  describe "what a page reads" do
    # the same page, before and after the book grew: as many statements, and as many rows. A list that now has a next page also counts itself: one statement, one row.
    defp unchanged(ctx, page) do
      {before, statements} = Crowd.statements(page)
      {_, rows} = Crowd.rows(page)
      crowd!(ctx)
      {after_crowd, later} = Crowd.statements(page)
      assert before == after_crowd, "the page shows something else"
      {counts, later} = Enum.split_with(later, &(&1 =~ "count(*)" and &1 not in statements))
      assert length(counts) <= 1
      assert length(later) == length(statements)
      # one row more says that there is a next page
      {_, later_rows} = Crowd.rows(page)
      assert (later_rows - length(counts)) in rows..(rows + 1)
    end

    test "a page of the accounts reads no more in a book of 63 than in one of 3", ctx do
      unchanged(ctx, fn ->
        page = Reads.accounts_page(ctx.mount, ctx.scope, %ListState{sort: {:name, :asc}, page_size: 3})
        assert page.error == nil
        for account <- page.items, do: {account.id, account.__mrr_cents__, account.__health__, account.__open_tickets__, account.__seats__}
      end)
    end

    test "the page of an account reads that account", ctx do
      unchanged(ctx, fn ->
        {:ok, detail} = Reads.account_detail_result(ctx.mount, ctx.scope, ctx.book.operator_org_id, ctx.first.account_org.id)
        assert length(detail.tickets) == 2 and length(detail.invoices) == 2
        {detail.account.__health__, Enum.map(detail.tickets, & &1.id), Enum.map(detail.invoices, & &1.id), detail.more}
      end)
    end

    test "a page of the desk reads the people and the answers of its own tickets", ctx do
      state = %ListState{sort: {:priority, :asc}, page_size: 2}
      page = fn -> Reads.desk_page(ctx.mount, ctx.scope, state) end
      {%{items: [one, two]}, statements} = Crowd.statements(page)
      {_, rows} = Crowd.rows(page)
      crowd!(ctx)
      {%{items: items}, later} = Crowd.statements(page)
      assert length(items) == 2
      assert length(later) <= length(statements)
      {_, later_rows} = Crowd.rows(page)
      assert later_rows <= rows
      # CONTROL: the rows have what they are joined to
      for ticket <- [one, two], do: assert(ticket.__agent__ && ticket.__requester__)
    end
  end

  describe "the billing of the platform" do
    test "the header covers the whole book, and the two lists are pages", ctx do
      crowd!(ctx)
      {{:ok, totals}, rows} = Crowd.rows(fn -> Reads.platform_billing_result(ctx.mount, ctx.scope) end)
      subscriptions = Ash.read!(Op.Subscription, scope: ctx.scope)
      invoices = Ash.read!(Op.Invoice, scope: ctx.scope)
      due = Enum.filter(invoices, &(&1.status in [:open, :draft] and DateTime.before?(&1.due_date, DateTime.utc_now())))

      assert totals == %{
               subscriptions: length(subscriptions),
               active_subs: Enum.count(subscriptions, &(&1.status == :active)),
               invoices: length(invoices),
               past_due: length(due),
               past_due_cents: due |> Enum.map(& &1.amount_due_cents) |> Enum.sum(),
               mrr_cents: 49_900 * Enum.count(subscriptions, &(&1.status == :active))
             }

      assert totals.past_due > 50 and rows < 20

      page = Reads.billing_invoices_page(ctx.mount, ctx.scope, %ListState{sort: {:inserted_at, :desc}, page_size: 50})
      assert length(page.items) == 50 and page.has_more
      due_ids = MapSet.new(due, & &1.id)
      for invoice <- page.items, do: assert(invoice.__past_due__ == MapSet.member?(due_ids, invoice.id))
    end

    test "each list turns its own pages", ctx do
      crowd!(ctx)
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, samen_mount: ctx.mount, flash: %{}}} |> PlatformBillingLive.load()
      ids = fn socket, key -> Enum.map(socket.assigns[key].items, & &1.id) end
      turn = fn socket, list, dir -> PlatformBillingLive.handle_event("turn_page", %{"list" => list, "dir" => dir}, socket) |> elem(1) end

      first = ids.(socket, :invoices)
      other = ids.(socket, :subscriptions)
      next = turn.(socket, "invoices", "next")
      assert length(ids.(next, :invoices)) == 50 and ids.(next, :invoices) -- first == ids.(next, :invoices)
      assert ids.(next, :subscriptions) == other
      assert ids.(turn.(next, "invoices", "prev"), :invoices) == first

      # past an end, and with values no button sends, the page stays
      for {list, dir} <- [{"invoices", "prev"}, {"payments", "next"}, {"invoices", "sideways"}], do: assert(ids.(turn.(socket, list, dir), :invoices) == first)
    end
  end

  test "an account with more than 200 tickets shows the newest and says that there are older ones", ctx do
    path = [ctx.mount, ctx.scope, ctx.book.operator_org_id, ctx.first.account_org.id]
    assert %{more: %{tickets: false, invoices: false, movements: false}} = apply(Reads, :account_detail, path)
    Crowd.copies!(hd(ctx.first.tickets), 205, %{subject: "Old"})
    detail = apply(Reads, :account_detail, path)
    assert length(detail.tickets) == 200 and detail.more.tickets
    subjects = Enum.map(detail.tickets, & &1.subject)
    assert "Invoice PDF export failing" in subjects and List.last(subjects) != "Old"
    # the count of the health score is no list
    assert detail.account.__open_tickets__ == 207
  end
end
