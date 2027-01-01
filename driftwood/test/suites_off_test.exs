defmodule Driftwood.SuitesOffTest do
  @moduledoc """
  The suites of this app switched off for the whole app (`config :samen_core, Samen.Suites`, ADR-059 §4), on the real router and the real rows: the operator's
  console is the same page for page without Billing and Support, an organisation is refused its own rows, and the rows stay.
  """
  use Driftwood.DataCase, async: false

  import Phoenix.ConnTest

  alias Driftwood.Repo
  alias Samen.Scopes.{Billing, Crm, Marketing, SalesOps, Support, Work}

  @endpoint DriftwoodWeb.Endpoint

  defmodule StandIn do
    @moduledoc "Stands in for a suite with an API of its own: its scope family."
    use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

    resources do
      resource(Driftwood.SuitesOffTest.StandIn.Post)
    end

    def __samen_suite_id__, do: :cms
    def samen_api_family, do: "standin"
  end

  defmodule StandIn.Post do
    @moduledoc "Its one type."
    use Ash.Resource, domain: Driftwood.SuitesOffTest.StandIn, data_layer: Ash.DataLayer.Ets, authorizers: [Ash.Policy.Authorizer], extensions: [AshJsonApi.Resource]

    json_api do
      derive_filter?(false)
      type("standin_post")
      show_fields([:id])

      routes do
        base("/standin")
        index(:read)
      end
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end

    policies do
      policy always() do
        authorize_if(always())
      end
    end
  end

  defmodule Payments do
    @moduledoc "A payment provider that answers one paid subscription and its invoice."
    @behaviour Samen.Billing.Provider

    @period %{current_period_start: ~U[2026-07-01 00:00:00Z], current_period_end: ~U[2026-08-01 00:00:00Z]}

    @impl true
    def configured?(_config), do: true
    @impl true
    def fetch_object(:subscription, id, %{customer: customer}), do: {:ok, Map.merge(@period, %{provider_subscription_id: id, provider_customer_id: customer, status: :active})}
    def fetch_object(:invoice, id, _config), do: {:ok, %{provider_invoice_id: id, status: :paid, amount_due_cents: 4900, amount_paid_cents: 4900, currency: "usd"}}
    def fetch_object(_kind, _id, _config), do: {:error, :not_found}
    @impl true
    def create_checkout_session(_a, _c), do: {:error, :not_implemented}
    @impl true
    def create_portal_session(_a, _c), do: {:error, :not_implemented}
    @impl true
    def cancel_subscription(_i, _o, _c), do: {:error, :not_implemented}
    @impl true
    def change_subscription(_i, _ch, _c), do: {:error, :not_implemented}
    @impl true
    def report_usage(_b, _c), do: {:error, :not_implemented}
    @impl true
    def verify_and_parse_event(_r, _h, _c), do: {:error, :not_implemented}
    @impl true
    def redact_payload(payload), do: payload
  end

  @operator Application.compile_env!(:driftwood, :operator_org_id)
  @person "0f000000-0000-4000-8000-0000000000b1"

  setup do
    start_supervised!(DriftwoodWeb.Endpoint)
    roster = Application.get_env(:driftwood, :operator_roster)
    Application.put_env(:driftwood, :operator_roster, %{@person => :operator_admin})
    Driftwood.OperatorSeeds.seed()

    on_exit(fn ->
      Application.delete_env(:samen_core, Samen.Suites)
      if roster, do: Application.put_env(:driftwood, :operator_roster, roster), else: Application.delete_env(:driftwood, :operator_roster)
    end)
  end

  defp off!(ids), do: Application.put_env(:samen_core, Samen.Suites, off: ids)
  defp on!, do: Application.delete_env(:samen_core, Samen.Suites)

  # a page without what differs between two requests for it
  defp page(path) do
    conn = build_conn() |> init_test_session(%{"samen_current_user" => @person}) |> get(path)
    body = html_response(conn, 200)
    Enum.reduce([~r/(name="csrf-token" content|name="_csrf_token" value|data-phx-session|data-phx-static|id|data-phx-id)="[^"]*"/, ~r/phx-[A-Za-z0-9_-]{12,}/], body, &Regex.replace(&1, &2, ""))
  end

  defp console do
    for %{verb: :get, path: "/operator" <> _ = path, metadata: %{phoenix_live_view: _}} <- DriftwoodWeb.Router.__routes__(),
        not String.contains?(path, ":"), not String.contains?(path, "resolve"),
        do: path
  end

  defp actor(org), do: %{id: "u", org_id: org, role: :owner, kind: :tenant, plane: :tenant}

  test "every page of the operator's console is the same, revenue and accounts included" do
    account = Repo.query!("SELECT doo_id::text FROM doo_org WHERE doo_org_id = $1 AND doo_id <> $1 LIMIT 1", [Ecto.UUID.dump!(@operator)]).rows |> hd() |> hd()
    pages = console() ++ ["/operator/accounts/#{account}"]
    for needed <- ~w(/operator/billing /operator/revenue /operator/accounts /operator/desk), do: assert(needed in pages)

    before = Map.new(pages, &{&1, page(&1)})
    # CONTROL: the comparison sees money, and two requests for one page are equal
    assert before["/operator/billing"] =~ ~r/\$[1-9]/
    assert page("/operator/billing") == before["/operator/billing"]

    for ids <- [[:billing], [:support], [:billing, :support]] do
      off!(ids)
      for path <- pages, do: assert(page(path) == before[path], "#{path} is another page while #{inspect(ids)} is off")
    end
  end

  # the pages of a tenant that need no id in their address, with their view
  defp tenant_pages do
    for %{verb: :get, path: path, metadata: %{phoenix_live_view: {view, _, _, _}}} <- DriftwoodWeb.Router.__routes__(),
        not String.starts_with?(path, "/operator"), not String.contains?(path, ":"), do: {path, view}
  end

  defp status(conn, path) do
    get(conn, path).status
  rescue
    error -> Plug.Exception.status(error)
  end

  # every page, signed in and not, once per set of suites: some hundred requests, 11 s alone and over a minute on a busy machine
  @tag timeout: 300_000
  test "RED: the tenant pages of a suite that is off answer 404, signed in or not; CONTROL: every other page answers as before" do
    signed_in = fn -> init_test_session(build_conn(), %{"samen_current_user" => @person}) end
    pages = tenant_pages()
    answers = fn conn -> Map.new(pages, fn {path, _view} -> {path, status(conn.(), path)} end) end
    {before, before_out} = {answers.(signed_in), answers.(&build_conn/0)}
    refute 404 in Map.values(before)

    each = for %{present: true, always_on: false, id: id, needed_by: needed_by} <- Samen.Suites.status(), do: {[id | needed_by], %{crm: "/crm/companies", marketing: "/marketing/campaigns"}[id]}

    for {ids, some} <- [{[:billing], "/billing"}, {[:support], "/support"}, {[:billing, :support, :marketing, :chat], "/chat"} | each] do
      off!(ids)
      gone = for {path, view} <- pages, not Samen.Web.SuiteGate.on?(view), do: path
      if some, do: assert(some in gone)
      for {who, was} <- [{signed_in, before}, {&build_conn/0, before_out}], {path, answer} <- answers.(who), do: assert(answer == if(path in gone, do: 404, else: was[path]), "#{path} answers #{answer}")
    end
  end

  test "RED: a page of the operator's console about Analytics or Automation answers 404 while that suite is off; CONTROL: on, and the other one, they are there" do
    answer = fn path -> build_conn() |> init_test_session(%{"samen_current_user" => @person}) |> status(path) end
    pages = [analytics: "/operator/analytics", automation: "/operator/automation/#{Ash.UUID.generate()}"]
    for {id, path} <- pages do
      off!(Keyword.keys(pages) -- [id])
      assert answer.(path) == 200
      off!([id])
      assert answer.(path) == 404
    end
  end

  test "RED: files, references and the scopes of a new API key do not know a suite that is off; CONTROL: on, and another suite, they do" do
    mount = fn kind, namespace -> Samen.Web.Mount.new(kind, namespace, Repo) end
    csv = fn namespace, name -> Samen.Web.Csv.resolve_resource(mount.(:csv, namespace), name) end
    ref = fn resource -> Samen.Web.ObjectRef.Catalog.resource_for(mount.(:chat, Samen.Scopes.Chat), Samen.Web.ObjectRef.Catalog.key_for(resource)) end
    org = Ash.UUID.generate()
    before = Application.fetch_env!(:driftwood, :ash_domains)
    on_exit(fn -> Application.put_env(:driftwood, :ash_domains, before) end)
    Application.put_env(:driftwood, :ash_domains, [StandIn | before])

    # the scopes are checked before anything else of the key
    key = fn ->
      Samen.Web.Settings.ApiKeys.mint(mount.(:settings, Driftwood.Operator), %Samen.Scope{actor: actor(org)}, membership_id: Ash.UUID.generate(), minter_role: :viewer, scopes: %{"standin" => [:write]})
    end

    assert {:ok, Billing.Invoice} = csv.(Driftwood.Billing, "invoice")
    assert {:ok, Support.Ticket} = ref.(Support.Ticket)
    assert key.() == {:error, :no_scopes}

    off!([:billing, :support, :cms])
    assert csv.(Driftwood.Billing, "invoice") == {:error, :unknown_resource}
    assert ref.(Support.Ticket) == {:error, :unknown_key}
    assert {:error, {:invalid_scopes, _}} = key.()

    off!([:chat])
    assert {:ok, _} = csv.(Driftwood.Billing, "invoice")
    assert {:ok, _} = ref.(Support.Ticket)
    assert key.() == {:error, :no_scopes}
  end

  test "the operator's desk chat finds the organisations and shows none of them without a session, and no read of it fails" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        page = page("/operator/desk-chat")
        assert page =~ "Blue Ridge Logistics"
        assert page =~ "no active impersonation session for this tenant"
        refute page =~ "No tenant accounts yet"
      end)

    refute log =~ "read failed"
  end

  test "RED: an organisation is refused its own tickets while Support is off, the operator's desk goes on; CONTROL: on again, the ticket is as it was" do
    org = Ash.UUID.generate()
    ticket = fn who, subject -> Support.Ticket |> Ash.Changeset.for_create(:create, %{org_id: who, subject: subject}, authorize?: false) |> Ash.create!(authorize?: false) end
    %{id: id} = ticket.(org, "a tenant's")
    %{id: desk} = ticket.(@operator, "the operator's")
    read = fn who, id -> Support.Ticket |> Ash.Query.for_read(:read, %{}, actor: actor(who)) |> Ash.Query.filter_input(%{id: id}) |> Ash.read() end
    assert {:ok, [%{id: ^id}]} = read.(org, id)

    off!([:support])
    assert {:error, %Ash.Error.Forbidden{}} = read.(org, id)
    assert {:error, %Ash.Error.Forbidden{}} = Support.Ticket |> Ash.Changeset.for_create(:create, %{org_id: org, subject: "x"}, actor: actor(org)) |> Ash.create()
    assert {:ok, [%{id: ^desk}]} = read.(@operator, desk)
    # an operator who looks into the tenant has the tenant's organisation
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Support.Ticket, actor: %{actor(org) | kind: :operator, plane: :operator})

    on!()
    assert {:ok, [%{id: ^id}]} = read.(org, id)
  end

  test "RED: an organisation is refused its own billing; CONTROL: it reads it when Billing is on, and the row was never touched" do
    org = Ash.UUID.generate()
    row = Billing.Plan |> Ash.Changeset.for_create(:create, %{org_id: org, name: "Gold"}, authorize?: false) |> Ash.create!(authorize?: false)
    read = fn who -> Ash.read(Billing.Plan, actor: actor(who)) end
    assert {:ok, [%{id: id}]} = read.(org)
    assert id == row.id

    off!([:billing])
    assert {:error, %Ash.Error.Forbidden{}} = read.(org)
    assert {:error, %Ash.Error.Forbidden{}} = row |> Ash.Changeset.for_update(:update, %{name: "Silver"}, actor: actor(org)) |> Ash.update()
    assert {:ok, [_ | _]} = read.(@operator)

    on!()
    assert {:ok, [%{name: "Gold"}]} = read.(org)
  end

  test "RED: while Support is off only the operator's tickets are marked late; CONTROL: on again, the organisation's is found" do
    org = Ash.UUID.generate()
    ticket = Samen.Scopes.Support.__samen_suite__().prefixes.ticket
    late = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

    [tenant, desk] =
      for who <- [org, @operator] do
        row = Support.Ticket |> Ash.Changeset.for_create(:create, %{org_id: who, subject: "s"}, authorize?: false) |> Ash.create!(authorize?: false)
        Repo.query!("UPDATE #{ticket}_ticket SET #{ticket}_sla_breach_at = $1 WHERE #{ticket}_id = $2", [late, Ecto.UUID.dump!(row.id)])
        row
      end

    late? = fn %{id: id} -> Repo.query!("SELECT #{ticket}_breached FROM #{ticket}_ticket WHERE #{ticket}_id = $1", [Ecto.UUID.dump!(id)]).rows == [[true]] end
    run = fn -> assert :ok = Support.SlaBreachWorker.perform(%Oban.Job{args: %{"repo" => "Driftwood.Repo"}}) end

    off!([:support])
    run.()
    assert {late?.(tenant), late?.(desk)} == {false, true}
    on!()
    run.()
    assert late?.(tenant)
  end

  test "RED: a manual entry, which passes no policy, is refused to the organisation; the operator's own goes on" do
    entry = fn who -> Samen.Billing.ManualEntry.delete_invoice(Billing.Invoice, Ash.UUID.generate(), %{actor: actor(who)}) end
    org = Ash.UUID.generate()
    assert entry.(org) == {:error, :not_found}
    off!([:billing])
    assert entry.(org) == {:error, :forbidden}
    assert entry.(@operator) == {:error, :not_found}
  end

  # The provider's events as the ingress stored them, through the dispatch the app names, onto the suite's own rows.
  defp paid!(org) do
    n = System.unique_integer([:positive])
    {customer, subscription, invoice} = {"cus_#{n}", "sub_#{n}", "in_#{n}"}
    refs = %{subscription_ref_attr: :provider_subscription_ref, customer_ref_attr: :provider_customer_ref, subscription: Billing.Subscription, customer: Billing.Customer}

    wired = [
      billing_provider: {Payments, %{customer: customer}},
      billing_checkout_mirror: {Samen.Billing.AshCheckoutMirror, Map.merge(refs, %{plan: Billing.Plan, entitlement: Billing.Entitlement})},
      billing_invoice_mirror: {Samen.Billing.AshInvoiceMirror, Map.merge(refs, %{invoice: Billing.Invoice, invoice_ref_attr: :provider_invoice_ref})}
    ]

    before = for {key, _value} <- wired, do: {key, Application.fetch_env(:samen_core, key)}
    for {key, value} <- wired, do: Application.put_env(:samen_core, key, value)
    on_exit(fn -> for {key, was} <- before, do: with({:ok, value} <- was, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key))) end)

    plan = Billing.Plan |> Ash.Changeset.for_create(:create, %{org_id: org, name: "gold", label: "Gold", interval: :monthly, enabled: true, features: %{"api_access" => true}}, authorize?: false) |> Ash.create!(authorize?: false)

    for {kind, payload} <- [
          {"checkout_completed", %{"id" => "cs_#{n}", "customer" => customer, "subscription" => subscription, "metadata" => %{"org_id" => org, "plan_id" => plan.id}}},
          {"invoice_paid", %{"id" => invoice, "customer" => customer, "subscription" => subscription}}
        ] do
      event = %Samen.Webhook.Event{provider: "fake", event_id: "evt_#{kind}_#{n}", kind: kind, domain: "billing", occurred_at: ~U[2026-07-10 00:00:00Z], payload: payload}
      assert Samen.Billing.WebhookDispatch.dispatch(event, []) == :ok
    end

    rows = fn resource -> resource |> Ash.Query.filter_input(%{"org_id" => org}) |> Ash.read!(authorize?: false) end
    assert [%{provider_subscription_ref: ^subscription, status: :active}] = rows.(Billing.Subscription)
    assert [%{feature: :api_access, granted: true}] = rows.(Billing.Entitlement)
    assert [%{provider_invoice_ref: ^invoice, status: :paid, amount_paid_cents: 4900}] = rows.(Billing.Invoice)
  end

  test "a payment the provider reports while Billing is off is recorded like any other, and is there when it is on again" do
    org = Ash.UUID.generate()
    read = fn -> Ash.read(Billing.Invoice, actor: actor(org)) end
    off!([:billing])
    paid!(org)
    assert {:error, %Ash.Error.Forbidden{}} = read.()
    on!()
    assert {:ok, [%{status: :paid}]} = read.()

    # CONTROL: the same events while it is on
    paid!(Ash.UUID.generate())
  end

  # What the framework does to other rows after an action (`samen_core/priv/suites/unauthorized_calls.tsv`, the lines `closed`) meets no policy: it
  # does not happen because the action itself is refused, on every resource of the suite.
  test "RED: every action of every suite of this app is refused to an owner while the suite is off; CONTROL: on, the owner has some of each" do
    owner = actor(Ash.UUID.generate())
    allowed = fn id -> for domain <- Samen.HostDomains.registry(), Samen.Suites.id_of(domain) == id, resource <- Ash.Domain.Info.resources(domain), action <- Ash.Resource.Info.actions(resource), Ash.can?({resource, action.name}, owner, run_queries?: false, maybe_is: true), do: {resource, action.name} end
    here = for %{present: true, always_on: false, id: id} <- Samen.Suites.status(), do: id
    assert here == ~w(billing support work calendar docs tags locations analytics crm sales_ops marketing automation chat)a

    for id <- here do
      on!()
      assert allowed.(id) != [], "an owner may do nothing with #{id}"
      off!([id | if(id == :crm, do: [:sales_ops], else: [])])
      # feedback to the people who run the app stays while their Support is off (`Samen.Suites`), and it alone
      stays = if id == :support, do: for(action <- [:read, :create, :api_read, :api_create, :reveal_feedback], do: {Samen.Scopes.Support.Feedback, action}), else: []
      assert allowed.(id) == stays
    end
  end

  defp made!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!(authorize?: false)
  defp change(row, action, input, org), do: row |> Ash.Changeset.for_update(action, input, actor: actor(org)) |> Ash.update()
  defp rows(resource, org), do: resource |> Ash.Query.filter_input(%{"org_id" => org}) |> Ash.count!(authorize?: false)

  test "RED: a task is not archived with its subtasks, and not restored, while Work is off; CONTROL: on, both" do
    org = Ash.UUID.generate()
    task = made!(Work.Task, %{org_id: org, title: "Load"})
    made!(Work.Task, %{org_id: org, title: "Straps", parent_id: task.id})
    archive = fn -> task |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor(org)) |> Ash.destroy(return_destroyed?: true) end

    off!([:work])
    assert {:error, %Ash.Error.Forbidden{}} = archive.()
    assert rows(Work.Task, org) == 2
    on!()
    assert {:ok, archived} = archive.()
    assert rows(Work.Task, org) == 0
    off!([:work])
    assert {:error, %Ash.Error.Forbidden{}} = change(archived, :restore, %{}, org)
    assert rows(Work.Task, org) == 0
    on!()
    assert {:ok, _task} = change(archived, :restore, %{}, org)
    assert rows(Work.Task, org) == 2
  end

  test "RED: a lead makes no contact and no opportunity while Sales Ops is off, or CRM with it; CONTROL: on, it makes both" do
    org = Ash.UUID.generate()
    lead = made!(SalesOps.Lead, %{org_id: org, full_name: %{first: "Ada", last: "Byron"}, emails: [%{address: "ada@example.test", label: "work"}]})

    for ids <- [[:sales_ops], [:sales_ops, :crm]] do
      off!(ids)
      assert {:error, %Ash.Error.Forbidden{}} = change(lead, :convert, %{}, org)
      assert {rows(Crm.Person, org), rows(Crm.Opportunity, org)} == {0, 0}
      assert Ash.reload!(lead, authorize?: false).status == :new
    end

    on!()
    assert {:ok, %{status: :converted}} = change(lead, :convert, %{}, org)
    assert {rows(Crm.Person, org), rows(Crm.Opportunity, org)} == {1, 1}
  end

  test "RED: no campaign starts and no consent is written down while Marketing is off; CONTROL: on, both" do
    org = Ash.UUID.generate()
    subscriber = made!(Marketing.Subscriber, %{org_id: org, email: "ada@example.test", status: :active, source: "signup"})
    template = made!(Marketing.Template, %{org_id: org, name: "News", subject_line: "News", body_text: "Hello"})
    segment = made!(Marketing.Segment, %{org_id: org, name: "All"})
    campaign = made!(Marketing.Campaign, %{org_id: org, name: "News"})
    consent = fn -> change(subscriber, :update, %{consent_at: DateTime.utc_now()}, org) end
    start = fn -> change(campaign, :start_sending, %{template_id: template.id, segment_id: segment.id}, org) end

    off!([:marketing])
    assert {:error, %Ash.Error.Forbidden{}} = consent.()
    assert {:error, %Ash.Error.Forbidden{}} = start.()
    assert rows(Marketing.ConsentEvent, org) == 0
    assert %{status: :draft} = Ash.reload!(campaign, authorize?: false)
    on!()
    assert {:ok, _subscriber} = consent.()
    assert rows(Marketing.ConsentEvent, org) == 1
    # judged by the campaign itself now, and by no policy
    refute match?({:error, %Ash.Error.Forbidden{}}, start.())
  end

  test "a person's record is exported while Billing is off, and the bundle names the suite; CONTROL: on, it names none" do
    org = Ash.UUID.generate()
    customer = Billing.Customer |> Ash.Changeset.for_create(:create, %{org_id: org, billing_name: "Alice Anders"}, authorize?: false) |> Ash.create!(authorize?: false)

    export = fn ->
      {:ok, bundle} = Samen.Dsar.export_subject(customer.id, repo: Repo, plane: :tenant, org_id: org)
      assert inspect(bundle.personal_data) =~ "Alice"
      bundle.records
    end

    assert [%{suite_off: nil}] = export.()
    off!([:billing])
    assert [%{resource: "Samen.Scopes.Billing.Customer", suite_off: :billing}] = export.()
  end

  test "a person is erased while every suite is off, and no row of any other table goes" do
    org = Ash.UUID.generate()
    person = made!(Crm.Person, %{org_id: org, full_name: %{first: "Ada", last: "Byron"}, emails: [%{address: "ada@example.test", label: "work"}]})
    made!(Billing.Customer, %{org_id: org, billing_name: "Alice Anders"})
    resources = for domain <- Samen.HostDomains.registry(), resource <- Ash.Domain.Info.resources(domain), Ash.DataLayer.data_layer(resource) == AshPostgres.DataLayer, do: resource
    counts = fn -> for resource <- resources, into: %{}, do: {resource, Repo.query!("SELECT count(*) FROM #{AshPostgres.DataLayer.Info.table(resource)}").rows} end
    name = fn -> {:ok, bundle} = Samen.Dsar.export_subject(person.id, repo: Repo, plane: :tenant, org_id: org); inspect(bundle.personal_data) end

    off!(Samen.Suites.ids())
    assert name.() =~ "Byron"
    before = counts.()
    assert {:ok, _report} = Samen.Erasure.shred(person.id, repo: Repo)
    assert counts.() == before
    on!()
    assert Samen.Erasure.erased?(person.id, repo: Repo)
    refute name.() =~ "Byron"
  end

  test "the start says that the operator's own rows are refused when the app names no operator organisation" do
    started = fn -> ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _} = Samen.Schema.Status.checked({:ok, self()}, Repo) end) end
    words = ":billing is off and `config :driftwood, :operator_org_id` is not set"
    on_exit(fn -> Application.put_env(:driftwood, :operator_org_id, @operator) end)

    off!([:billing])
    refute started.() =~ words
    Application.delete_env(:driftwood, :operator_org_id)
    assert started.() =~ words
    on!()
    refute started.() =~ words
  end
end
