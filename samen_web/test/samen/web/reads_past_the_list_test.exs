defmodule Samen.Web.ReadsPastTheListTest do
  @moduledoc """
  A list shows at most 200 rows. What a screen says about the data (who is behind on payment, how much a plan earns, the
  name of the customer of an invoice) holds for all of it, also for the rows past the first 200 of a table.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Web.{AccountHealth, Mount}
  alias Samen.Web.Billing.{Dunning, DunningLive, InvoicesLive, PlansLive}
  alias Samen.Web.Billing.Reads, as: Billing
  alias Samen.Web.CRM.Reads, as: CRM
  alias Samen.Web.CRM.{ContactsLive, SequencesReads}
  alias Samen.Web.ListState
  alias Samen.Web.Marketing.CampaignLive
  alias Samen.Web.Marketing.Reads, as: Marketing
  alias Samen.Web.Support.Reads, as: Support
  alias Samen.Web.Support.TicketsLive
  alias Samen.Web.Operator
  alias Samen.Web.Operator.{Reads, RevenueReads}
  alias Samen.WebTest.{Crowd, EmailRuns}
  alias Samen.WebTest.Operator.Seeds, as: OpSeeds
  alias Samen.Revenue.Metrics

  # more than one list holds
  @many 203

  setup do
    seeded = Seeds.seed_all()
    %{org: seeded.org_id, seeded: seeded}
  end

  defp at(kind, org) do
    mount = build_mount(kind)
    {mount, Mount.scope(mount, org)}
  end

  defp create!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()

  # a row that only a job writes
  defp seed!(resource, attrs) do
    Ash.Seed.seed!(resource, attrs)
    resource |> Ash.Query.filter(org_id == ^attrs.org_id) |> Ash.read_one!(authorize?: false)
  end

  defp days_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 86_400, :second)

  describe "billing" do
    setup %{seeded: %{billing: billing}, org: org} do
      # older customers and older paid invoices than the ones the tests look at
      crowd = Crowd.copies!(billing.customer, @many)
      Crowd.copies!(billing.invoice, @many, %{status: "paid"})
      Map.put(billing, :crowd, crowd) |> Map.put(:org, org)
    end

    test "a customer behind on payment is found among many paid invoices", ctx do
      {mount, scope} = at(:billing, ctx.org)

      create!(Samen.WebTest.Billing.Invoice, %{
        org_id: ctx.org, customer_id: ctx.customer.id, status: :open, amount_due_cents: 12_00, currency: "USD", due_date: days_ago(10)
      })

      assert {:ok, %{rows: [row], metrics: metrics}} = Dunning.overview_result(mount, scope)
      assert %{past_due_count: 1, amount_cents: 12_00, max_days_overdue: 10, sub_status: :active} = row
      assert row.__customer__.billing_name == Seeds.customer_name()
      assert metrics == %{accounts: 1, overdue_cents: 12_00, invoices: 1, max_days_overdue: 10}
    end

    test "the header counts every customer behind on payment, the list shows the longest behind and says so", ctx do
      {mount, scope} = at(:billing, ctx.org)
      Crowd.copies!(ctx.invoice, @many, %{status: "open", due_date: days_ago(3), amount_due_cents: 100, customer_id: {:each, ctx.crowd}})
      # and one with no invoice past due, but an unpaid subscription
      Crowd.copies!(ctx.subscription, 1, %{status: "unpaid"})
      Crowd.copies!(ctx.invoice, 2, %{due_date: days_ago(40), customer_id: {:each, ctx.crowd}})

      assert {:ok, %{rows: rows, metrics: metrics}} = Dunning.overview_result(mount, scope)
      assert length(rows) == 200
      assert %{accounts: @many + 1, invoices: @many + 2, overdue_cents: @many * 100 + 2 * 29_900, max_days_overdue: 40} == metrics
      assert [%{past_due_count: 2, max_days_overdue: 40}, %{max_days_overdue: 40}, %{max_days_overdue: 3} | _] = rows

      html = render_live(DunningLive, mount, [ctx.org])
      assert html =~ "The 200 accounts that are behind the longest, of #{@many + 1}."
    end

    test "a customer with an unpaid subscription and no invoice past due is behind too", ctx do
      {mount, scope} = at(:billing, ctx.org)
      Crowd.copies!(ctx.subscription, @many)
      Crowd.copies!(ctx.subscription, 1, %{status: "unpaid"}, newer: true)

      assert {:ok, %{rows: [%{sub_status: :unpaid, past_due_count: 0} = row], metrics: %{accounts: 1, invoices: 0}}} = Dunning.overview_result(mount, scope)
      assert row.customer_id == ctx.customer.id
    end

    test "an invoice and a subscription name their customer and plan, however many there are", ctx do
      {mount, scope} = at(:billing, ctx.org)
      Crowd.copies!(ctx.plan, @many, %{name: "older"})
      due_first = %ListState{sort: {:due_date, :desc}, page_size: 5}

      assert %{items: invoices} = Billing.invoices_page(mount, scope, due_first)
      assert Enum.all?(invoices, &(&1.__customer__.billing_name == Seeds.customer_name()))

      assert %{items: [subscription]} = Billing.subscriptions_page(mount, scope, %ListState{sort: {:status, :asc}})
      assert subscription.__customer__.billing_name == Seeds.customer_name()
      assert subscription.__plan__.label == "Growth"
      assert subscription.__mrr_cents__ == 29_900
    end

    test "a plan shows its price and counts in the monthly amount, however many other prices there are", ctx do
      {mount, scope} = at(:billing, ctx.org)
      [other] = Crowd.copies!(ctx.plan, 1, %{name: "other"})
      [price] = Samen.WebTest.Billing.Price |> Ash.Query.filter(org_id == ^ctx.org) |> Ash.read!(authorize?: false)
      Crowd.copies!(price, @many, %{plan_id: other, unit_amount: "(USD,1.00)"})

      assert %{items: plans} = Billing.plans_page(mount, scope, %ListState{sort: {:name, :asc}})
      assert [%{unit_amount: amount}] = plans |> Enum.find(&(&1.id == ctx.plan.id)) |> Billing.plan_prices()
      assert Samen.Type.Money.cents(amount) == 29_900

      assert Billing.metrics(mount, scope).mrr_cents == 29_900
      assert AccountHealth.customer_billing_snapshot(mount, scope, ctx.customer.id).mrr_cents == 29_900
    end

    test "every active subscription of a customer counts in the monthly amount", ctx do
      {mount, scope} = at(:billing, ctx.org)
      Crowd.copies!(ctx.subscription, @many)
      assert AccountHealth.customer_billing_snapshot(mount, scope, ctx.customer.id).mrr_cents == (@many + 1) * 29_900
    end

    test "a granted entitlement is listed among many that were taken back, and named", ctx do
      {mount, scope} = at(:billing, ctx.org)
      Crowd.copies!(ctx.subscription, @many, %{}, newer: true)
      attrs = %{org_id: ctx.org, subscription_id: ctx.subscription.id, plan_id: ctx.plan.id}
      revoked = create!(Samen.WebTest.Billing.Entitlement, Map.merge(attrs, %{feature: :sso, granted: false}))
      Crowd.copies!(revoked, @many)
      create!(Samen.WebTest.Billing.Entitlement, Map.merge(attrs, %{feature: :audit_log, granted: true}))

      assert {:ok, {[entitlement], false}} = Billing.granted_entitlements_result(mount, scope)
      assert entitlement.feature == :audit_log
      assert entitlement.__subscription__.__plan__.label == "Growth"
    end

    test "a form that offers the newest 200 says that there are more", ctx do
      {mount, scope} = at(:billing, ctx.org)
      assert {:ok, {customers, true}} = Billing.customer_choices_result(mount, scope)
      assert length(customers) == 200
      # the newest are offered: the one the crowd is older than
      assert hd(customers).id == ctx.customer.id

      assert {:ok, {[_], false}} = Billing.subscription_choices_result(mount, scope)
      Crowd.copies!(ctx.subscription, @many)
      assert {:ok, {subscriptions, true}} = Billing.subscription_choices_result(mount, scope)
      assert length(subscriptions) == 200

      assert open(InvoicesLive, mount, ctx.org, show_new: true) =~ "The 200 newest customers are listed; there are more."
      assert open(PlansLive, mount, ctx.org, show_ents: true) =~ "The 200 newest; there are more."
    end
  end

  # The page as an admin sees it with one of its windows open.
  defp open(module, mount, org, assigns) do
    socket =
      %Phoenix.LiveView.Socket{}
      |> Phoenix.Component.assign(:samen_mount, mount)
      |> Phoenix.Component.assign(:samen_acting_as, false)
      |> module.load(org)
      |> Phoenix.Component.assign([can_admin: true, can_write: true] ++ assigns)

    render_html(module, socket.assigns)
  end

  describe "customers" do
    test "a contact names its company, however many companies come first", %{org: org, seeded: %{crm: crm}} do
      {mount, scope} = at(:crm, org)
      Crowd.copies!(crm.company, @many, %{name: "Aardvark"})

      assert %{items: [contact]} = CRM.contacts_page(mount, scope, %ListState{sort: {:display_name, :asc}})
      assert CRM.company_name(contact) == "Northwind Freight Co"
      assert render_live(ContactsLive, mount, [org]) =~ "Northwind Freight Co"
      assert open(ContactsLive, mount, org, show_new: true) =~ "The first 200 companies by name are listed; there are more."
    end

    test "a deal of a company names its stage, however many stages there are", %{org: org, seeded: %{crm: crm}} do
      {mount, scope} = at(:crm, org)
      Crowd.copies!(crm.stage, @many)
      assert [%{__stage__: %{label: "Quoted"}}] = CRM.opportunities_for_company(mount, scope, crm.company.id)
    end

    test "an enrollment shows its emails and its sequence, however many there are", %{org: org, seeded: %{crm: crm}} do
      {mount, scope} = at(:crm, org)
      sequence = EmailRuns.sequence!(org)
      enrollment = EmailRuns.enroll!(org, sequence, crm.person)

      send = seed!(Samen.Scopes.Outreach.StepSend, %{org_id: org, enrollment_id: enrollment.id, step_index: 7, status: :blocked})

      others = Crowd.copies!(enrollment, 1)
      Crowd.copies!(send, @many, %{enrollment_id: hd(others), step_index: {:each, Enum.to_list(100..(99 + @many))}})
      Crowd.copies!(send, 1, %{enrollment_id: hd(others), step_index: 1})
      Crowd.copies!(sequence, @many, %{}, newer: true)

      sends = SequencesReads.step_sends_by_enrollment(mount, scope, [enrollment.id, hd(others)])
      assert [%{step_index: 7}] = sends[enrollment.id]
      assert length(sends[hd(others)]) == @many + 1
      assert hd(sends[hd(others)]).step_index == 1

      refute Enum.any?(SequencesReads.sequences(mount, scope), &(&1.id == sequence.id))
      assert {:ok, %{} = named} = SequencesReads.sequences_by_id_result(mount, scope, [enrollment.sequence_id])
      assert named[sequence.id].name == "Onboarding drip"
    end
  end

  describe "campaigns" do
    test "the events of a campaign are counted over all of its emails, and of no other campaign", %{org: org, seeded: %{marketing: m}} do
      {mount, scope} = at(:marketing, org)
      send = seed!(Samen.Scopes.Marketing.Send, %{org_id: org, campaign_id: m.campaign.id, subscriber_id: m.active_subscriber.id, status: :delivered})
      # one email per subscriber and campaign
      subscribers = Crowd.copies!(m.active_subscriber, @many)
      sends = Crowd.copies!(send, @many, %{subscriber_id: {:each, subscribers}})

      event =
        create!(Samen.Scopes.Marketing.EmailEvent, %{
          org_id: org, send_id: send.id, subscriber_id: m.active_subscriber.id, event_type: :delivered, occurred_at: DateTime.utc_now()
        })

      Crowd.copies!(event, @many, %{send_id: {:each, sends}})
      Crowd.copies!(event, 2, %{event_type: "opened", occurred_at: days_ago(1)})
      other = create!(Samen.Scopes.Marketing.Campaign, %{org_id: org, name: "Other", description: "Other"})
      [foreign] = Crowd.copies!(send, 1, %{campaign_id: other.id})
      Crowd.copies!(event, 1, %{send_id: foreign})

      assert Marketing.event_counts(mount, scope, m.campaign.id) == %{delivered: @many + 1, opened: 2}
      assert Marketing.event_counts(mount, scope, other.id) == %{delivered: 1}
      assert length(Marketing.email_events(mount, scope, m.campaign.id)) == 200
    end

    test "the recipients of a campaign are all counted, and the list says that it is cut", %{org: org, seeded: %{marketing: m}} do
      Crowd.copies!(m.active_subscriber, @many)
      # the segment takes active subscribers: the two of the seed and the crowd
      html = render_live(CampaignLive, build_mount(:marketing), [org, m.campaign.id])
      assert html =~ "The 200 newest of #{@many + 2} are listed."
    end
  end

  describe "tickets" do
    test "a ticket names the agent who answered it first, and no agent when none did", %{org: org, seeded: %{support: s}} do
      {mount, scope} = at(:support, org)
      [unanswered] = Crowd.copies!(s.ticket, 1, %{subject: "Nobody answered"})
      # older agents than the one who answers, and a later answer of one of them
      agents = Crowd.copies!(s.agent, @many, %{handle: "older"})
      Crowd.copies!(s.message, 1, %{agent_id: hd(agents)}, newer: true)

      assert %{items: tickets} = Support.tickets_page(mount, scope, %ListState{sort: {:subject, :asc}})
      by_id = Map.new(tickets, &{&1.id, Support.answered_by(&1)})
      assert by_id[s.ticket.id].handle == "bclear"
      assert by_id[unanswered] == nil

      html = render_live(TicketsLive, mount, [org])
      assert html |> String.split("tk-agent-handle") |> length() == 2

      messages = Support.messages_for_conversation(mount, scope, s.conversation.id)
      assert Enum.map(messages, & &1.__agent__.handle) == ["bclear", "older"]
    end
  end

  describe "the operator" do
    setup do
      book = OpSeeds.seed_all(tenants: 2)
      mount = build_operator_mount(book.operator_org_id)
      %{book: book, mount: mount, scope: Operator.scope(mount)}
    end

    test "an account has its last activity, however many other organisations are active", %{book: book, mount: mount, scope: scope} do
      Application.put_env(:samen_core, Samen.Analytics, product_event_resource: Samen.Scopes.Analytics.ProductEvent)
      on_exit(fn -> Application.delete_env(:samen_core, Samen.Analytics) end)
      [account, quiet] = Enum.map(book.accounts, & &1.tenant_org_id)

      event =
        Samen.Scopes.Analytics.ProductEvent
        |> Ash.Changeset.for_create(:append, %{org_id: account, event_name: :"record.created", event_kind: :record, occurred_at: days_ago(3)}, authorize?: false)
        |> Ash.create!()

      # organisations that sort before and after every account
      others = for g <- 1..@many, prefix = if(rem(g, 2) == 0, do: "00000000", else: "ffffffff"), do: prefix <> String.slice(Ash.UUID.generate(), 8..-1//1)
      Crowd.copies!(event, @many, %{org_id: {:each, others}, occurred_at: days_ago(1)})

      days = mount |> Reads.accounts(scope, book.operator_org_id) |> Map.new(&{&1.tenant_org_id, &1.__activity_days__})
      assert days == %{account => 3, quiet => nil}
    end

    test "a ticket of the desk shows its tags, however many other records are tagged", %{book: book, mount: mount, scope: scope} do
      org = book.operator_org_id
      key = Samen.Web.ObjectRef.Catalog.key_for(Mount.resource(mount, Ticket))
      [%{id: ticket_id}, %{id: tagged_id} | _] = Reads.desk(mount, scope)
      other = create!(Samen.Scopes.Tags.Tag, %{org_id: org, name: "other"})
      urgent = create!(Samen.Scopes.Tags.Tag, %{org_id: org, name: "urgent"})
      tagging = create!(Samen.Scopes.Tags.Tagging, %{org_id: org, tag_id: other.id, subject_key: key, subject_id: tagged_id})
      Crowd.copies!(tagging, @many, %{subject_id: {:each, for(_ <- 1..@many, do: Ash.UUID.generate())}})
      create!(Samen.Scopes.Tags.Tagging, %{org_id: org, tag_id: urgent.id, subject_key: key, subject_id: ticket_id})

      assert %{tags: ["urgent"]} = mount |> Reads.desk(scope) |> Enum.find(&(&1.id == ticket_id))
      assert %{items: items} = Reads.desk_page(mount, scope, %ListState{sort: {:subject, :asc}})
      assert %{tags: ["urgent"]} = Enum.find(items, &(&1.id == ticket_id))
    end

    test "the cohort grid takes in every movement of the ledger", %{book: book, mount: mount, scope: scope} do
      append = fn customer, kind, delta, at ->
        Samen.WebTest.Operator.SubscriptionEvent
        |> Ash.Changeset.for_create(
          :append,
          %{org_id: book.operator_org_id, subscription_id: Ash.UUID.generate(), customer_id: customer, kind: kind, mrr_delta_cents: delta, mrr_before_cents: 0, mrr_after_cents: delta, occurred_at: at},
          authorize?: false
        )
        |> Ash.create!()
      end

      # one customer whose amount went down to nothing in January, a little at a time, and one that came in February and left in March
      first = append.(Ash.UUID.generate(), :new, 1_000, ~U[2026-01-10 12:00:00Z])
      Crowd.copies!(first, @many, %{kind: "contraction", mrr_delta_cents: -5, occurred_at: ~U[2026-01-20 12:00:00Z]})
      second = Ash.UUID.generate()
      append.(second, :new, 500, ~U[2026-02-28 23:59:59Z])
      append.(second, :churn, -500, ~U[2026-03-01 00:00:00Z])

      ledger = Samen.WebTest.Operator.SubscriptionEvent |> Ash.Query.filter(org_id == ^book.operator_org_id) |> Ash.read!(authorize?: false)
      assert length(ledger) >= @many + 3
      assert {%{cohorts: grid}, []} = RevenueReads.revenue_status(mount, scope)
      assert grid == Metrics.cohort_retention(ledger)
      assert [~D[2026-01-01], ~D[2026-02-01] | _] = Enum.map(grid.cohorts, & &1.cohort_month)
    end
  end
end
