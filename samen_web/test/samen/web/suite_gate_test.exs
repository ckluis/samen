defmodule Samen.Web.SuiteGateTest do
  @moduledoc """
  The pages of a suite that is off (ADR-059 §8, `Samen.Web.SuiteGate`), over the real router that mounts every module
  (`Samen.WebTest.AccountFooterRouter`), with the sign-in armed: they answer 404 signed in and signed out, every other page answers as
  before, and nothing links to one that is gone.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.Suites
  alias Samen.Web.{Mount, SuiteGate}
  alias Samen.WebTest.SecurityHost
  alias Samen.WebTest.SpineAccounts, as: Accounts

  @endpoint Samen.WebTest.AccountFooterEndpoint
  @router Samen.WebTest.AccountFooterRouter

  # The pages of the framework that are of no suite: they are there whatever is off.
  @of_no_suite [
    Samen.Web.AI.AgentLive,
    Samen.Web.AI.AnalyticsLive,
    Samen.Web.AI.SearchLive,
    Samen.Web.AI.VerbsLive,
    Samen.Web.Auth.ConfirmCodeLive,
    Samen.Web.Auth.ConfirmLive,
    Samen.Web.Auth.EmailChangeLive,
    Samen.Web.Auth.InviteAcceptLive,
    Samen.Web.Auth.LoginLive,
    Samen.Web.Auth.RegistrationLive,
    Samen.Web.Auth.ResetLive,
    Samen.Web.Auth.ResetRequestLive,
    Samen.Web.Auth.TotpChallengeLive,
    Samen.Web.Auth.TotpEnrollLive,
    # what the organisation pays the app's company
    Samen.Web.Billing.PlanLive,
    # the resource in the address decides (`Samen.Web.Csv.resolve_resource/2`)
    Samen.Web.Csv.ImportLive,
    Samen.Web.Files.PreviewLive,
    Samen.Web.Files.UploadLive,
    Samen.Web.Flags.SettingsLive,
    Samen.Web.Home.HomeLive,
    Samen.Web.Notifications.InboxLive,
    Samen.Web.Notifications.PreferencesLive,
    Samen.Web.Onboarding.WizardLive,
    Samen.Web.Operator.AccountActionsLive,
    Samen.Web.Operator.AccountDetailLive,
    Samen.Web.Operator.AccountsLive,
    Samen.Web.Operator.ActivityLive,
    Samen.Web.Operator.AgentHealthLive,
    Samen.Web.Operator.AggregateLive,
    Samen.Web.Operator.DataMapLive,
    Samen.Web.Operator.FeedbackLive,
    Samen.Web.Operator.DeliverabilityLive,
    # the operator organisation's own desk and book
    Samen.Web.Operator.DeskDetailLive,
    Samen.Web.Operator.DeskLive,
    Samen.Web.Operator.FlagAdminLive,
    Samen.Web.Operator.FleetDetailLive,
    Samen.Web.Operator.FleetDirectivesLive,
    Samen.Web.Operator.FleetLive,
    Samen.Web.Operator.FleetRegisterLive,
    Samen.Web.Operator.FleetResolveLive,
    Samen.Web.Operator.PlatformBillingLive,
    Samen.Web.Operator.RecordsLive,
    Samen.Web.Operator.RevenueLive,
    Samen.Web.Operator.WebhookDlqLive,
    # the resource of the mount decides (`Samen.Web.SuiteGate.page!/2`)
    Samen.Web.Records.IndexLive,
    Samen.Web.Replay.IndexLive,
    Samen.Web.Replay.PlayerLive,
    Samen.Web.Search.SearchLive,
    Samen.Web.Settings.AccountDeletedLive,
    Samen.Web.Settings.ApiKeysLive,
    Samen.Web.Settings.DataMapLive,
    Samen.Web.Settings.FeedbackLive,
    Samen.Web.Settings.DeleteAccountLive,
    Samen.Web.Settings.EmailLive,
    Samen.Web.Settings.InvitationsLive,
    Samen.Web.Settings.MembersLive,
    Samen.Web.Settings.PasswordLive,
    Samen.Web.Settings.PrivacyErasuresLive,
    Samen.Web.Settings.PrivacyLive,
    Samen.Web.Settings.PrivacyRecordLive,
    Samen.Web.Settings.ProfileLive,
    Samen.Web.Settings.RevealApprovalsLive,
    Samen.Web.Settings.SecurityLive,
    # the survey link of the operator's own desk goes on; the token decides (`Samen.Scopes.Support.CsatSurvey`)
    Samen.Web.Support.CsatRespondLive,
    Samen.Web.UIKitLive
  ]

  setup do
    armed = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    delivery = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      on!()
      restore(SecurityHost.otp_app(), :auth_required?, armed)
      restore(:samen_core, :delivery_env, delivery)
    end)
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)
  defp off!(ids), do: Application.put_env(:samen_core, Suites, off: ids)
  defp on!, do: Application.delete_env(:samen_core, Suites)

  defp signed_in do
    account = Accounts.register!()
    scope = %Samen.Scope{actor: %{id: account.user.id, org_id: account.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
    {:ok, _org} = Samen.Web.Onboarding.complete!(Mount.new(:settings, Samen.WebTest.Operator, Samen.WebTest.Repo), scope, account.org.id)
    conn = build_conn() |> get("/login")
    [_, token] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, conn.resp_body) || Regex.run(~r/name="csrf-token" content="([^"]+)"/, conn.resp_body)
    conn = conn |> recycle() |> post("/login", %{"_csrf_token" => token, "login" => %{"email" => account.email, "password" => Accounts.password()}})
    assert redirected_to(conn)
    {recycle(conn), account.org.id}
  end

  # every page of the router, with an id that names nothing in the place of a parameter
  defp pages do
    for %{verb: :get, path: path, metadata: %{phoenix_live_view: {view, _, _, _}}} <- Phoenix.Router.routes(@router), do: {String.replace(path, ~r/:\w+/, Ash.UUID.generate()), view}
  end

  defp status(conn, path) do
    get(conn, path).status
  rescue
    e -> Plug.Exception.status(e)
  end

  test "every page of the framework is of the suites named for it, or of none" do
    {:ok, modules} = :application.get_key(:samen_web, :modules)
    pages = for module <- modules, String.starts_with?(inspect(module), "Samen.Web."), Code.ensure_loaded?(module), function_exported?(module, :__live__, 0), do: module
    {gated, others} = Enum.split_with(pages, &(SuiteGate.suites(&1) != []))
    assert Enum.sort(others) == Enum.sort(@of_no_suite)
    assert length(gated) > 35
    assert gated |> Enum.flat_map(&SuiteGate.suites/1) |> Enum.uniq() |> Kernel.--(Suites.ids()) == []
  end

  test "RED: the pages of a suite that is off answer 404, signed in and signed out; CONTROL: on, they are pages and a redirect to the sign-in" do
    {conn, org} = signed_in()
    of = Enum.group_by(for({path, view} <- pages(), id <- SuiteGate.suites(view), do: {id, path}), &elem(&1, 0), &elem(&1, 1))
    assert Enum.sort(Map.keys(of)) == ~w(analytics automation billing chat cms crm mailbox marketing outreach support work)a

    for {_id, paths} <- of, path <- paths do
      assert status(conn, "#{path}?org=#{org}") == 200, "#{path} is no page while everything is on"
      assert status(build_conn(), "#{path}?org=#{org}") == 302
    end

    for {id, paths} <- of do
      off!([id])

      for path <- paths do
        assert status(conn, "#{path}?org=#{org}") == 404, "#{path} is there while #{id} is off"
        assert status(build_conn(), "#{path}?org=#{org}") == 404, "#{path} tells somebody who is not signed in that it exists"
      end
    end
  end

  test "with every suite off the other pages are there, and none links to a page that is gone" do
    {conn, org} = signed_in()
    gone = fn path -> match?(%{phoenix_live_view: {view, _, _, _}} when view != nil, Phoenix.Router.route_info(@router, "GET", path, "")) end
    {of_a_suite, others} = Enum.split_with(pages(), fn {_path, view} -> SuiteGate.suites(view) != [] end)
    before = Map.new(others, fn {path, _view} -> {path, status(conn, "#{path}?org=#{org}")} end)
    linked = fn path -> conn |> get("#{path}?org=#{org}") |> Map.fetch!(:resp_body) |> then(&Regex.scan(~r/href="(\/[^"?#]*)/, &1, capture: :all_but_first)) |> List.flatten() |> Enum.uniq() end
    views = fn paths -> for path <- paths, gone.(path), %{phoenix_live_view: {view, _, _, _}} = Phoenix.Router.route_info(@router, "GET", path, ""), do: view end

    # CONTROL: the home page links to them while they are on
    assert Enum.count(views.(linked.("/home")), &(SuiteGate.suites(&1) != [])) > 5
    off!(Suites.ids())

    for {path, 200} <- before do
      assert status(conn, "#{path}?org=#{org}") == 200, "#{path} is gone, and it is of no suite"
      assert Enum.reject(views.(linked.(path)), &SuiteGate.on?/1) == [], "#{path} links to a page that is off"
    end

    for {path, _view} <- of_a_suite, do: assert(status(conn, path) == 404)
  end

  # One suite off at a time: a page that shows something of its neighbour says nothing of it, and reads it without an error.
  # A part of other pages, or a feed: a suite that no page of its own shows, and that people use all the same.
  @inside_other_pages %{calendar: Samen.Web.Ics, tags: Samen.Web.Tags, views: Samen.Web.SavedViews}

  test "a suite is experimental exactly when no page of the framework shows it" do
    for {_id, module} <- @inside_other_pages, do: assert(Code.ensure_loaded?(module), inspect(module))
    shown = Enum.uniq(Enum.flat_map(pages(), fn {_path, view} -> SuiteGate.suites(view) end)) ++ Map.keys(@inside_other_pages)
    assert Enum.filter(Suites.ids(), &Suites.experimental?/1) == Suites.ids() -- shown
    assert Suites.experimental?(:docs) and not Suites.experimental?(:crm) and not Suites.experimental?(:identity)
  end

  # every page once for each suite: about 30 seconds on an idle machine
  @tag timeout: 240_000
  test "with any one suite off, every page of the others is there with its records, and no read of it fails" do
    {conn, org} = signed_in()
    made = fn resource, attrs -> resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), authorize?: false) |> Ash.create!(authorize?: false) end
    company = made.(Samen.Scopes.Crm.Company, %{name: "Quillon Works"})
    person = made.(Samen.Scopes.Crm.Person, %{company_id: company.id, full_name: %{first: "Ada", last: "Quillon"}, emails: [%{address: "ada@example.test", label: "work"}]})
    task = made.(Samen.Scopes.Work.Task, %{title: "Call Ada"})
    ids = %{Samen.Web.CRM.CompanyLive => company.id, Samen.Web.CRM.ContactLive => person.id, Samen.Web.Work.TaskLive => task.id}

    pages =
      for %{verb: :get, path: path, metadata: %{phoenix_live_view: {view, _, _, _}}} <- Phoenix.Router.routes(@router),
          tab <- if(view in [Samen.Web.CRM.CompanyLive, Samen.Web.CRM.ContactLive], do: ["", "&tab=activity", "&tab=deals"], else: [""]),
          do: {String.replace(path, ~r/:\w+/, ids[view] || Ash.UUID.generate()) <> "?org=#{org}" <> tab, view}

    # what a page answers, the errors it shows, and the reads of it that failed
    visit = fn path ->
      {answer, log} =
        ExUnit.CaptureLog.with_log(fn ->
          page = get(conn, path)
          {page.status, length(String.split(page.resp_body, ~s(role="alert")))}
        end)

      {answer, ~r/read failed read=(\S+)/ |> Regex.scan(log, capture: :all_but_first) |> List.flatten() |> Enum.uniq()}
    end

    before = Map.new(pages, fn {path, _view} -> {path, visit.(path)} end)
    # the contact has a part that is of Work, and it goes with Work
    [contact] = for {path, Samen.Web.CRM.ContactLive} <- pages, String.ends_with?(path, "tab=activity"), do: path
    assert get(conn, contact).resp_body =~ "log-activity-form"
    off!([:work])
    refute get(conn, contact).resp_body =~ "log-activity-form"
    on!()

    # CONTROL: the pages of the records show them
    for {view, words} <- [{Samen.Web.CRM.CompanyLive, "Quillon Works"}, {Samen.Web.CRM.ContactLive, "Ada Quillon"}, {Samen.Web.Work.TaskLive, "Call Ada"}], {path, ^view} <- pages, do: assert(get(conn, path).resp_body =~ words)

    wrong =
      for %{present: true, always_on: false, id: id, needed_by: needed_by} <- Suites.status(), off!([id | needed_by]) == :ok, {path, view} <- pages, SuiteGate.on?(view), now = visit.(path), now != before[path] do
        {id, path, now}
      end

    assert wrong == []
  end

  test "the menu shows a page of another suite under its group, and no group that is empty, also when the app names the groups" do
    menu = fn -> render_component(&Samen.UI.module_nav/1, org_id: "o", surfaces: [:crm, :billing, :support, :marketing, :settings, :automation]) end
    on = menu.()
    for word <- ~w(Companies Mailbox Sequences Invoices Tickets Leads Automation), do: assert(on =~ word)

    off!([:crm, :outreach, :sales_ops])
    crm = menu.()
    assert crm =~ "/crm/mailbox"
    for path <- ~w(/crm/companies /crm/sequences /marketing/leads), do: refute(crm =~ path)
    assert crm =~ "/marketing/campaigns"

    off!([:support])
    assert menu.() =~ "/support/kb"
    refute menu.() =~ "/support?org"

    off!(Suites.ids())
    html = menu.()
    assert Regex.scan(~r/class="grp">([^<]+)/, html, capture: :all_but_first) == [["Workspace"]]
    assert html =~ "/settings"
    on!()
    assert menu.() == on
  end

  test "a page of the app asks with the hook or the plug; an unknown suite is refused when it is written" do
    socket = %Phoenix.LiveView.Socket{}
    assert SuiteGate.on_mount(:crm, %{}, %{}, socket) == {:cont, socket}
    assert SuiteGate.call(:conn, SuiteGate.init(:crm)) == :conn
    off!([:crm])
    assert %{plug_status: 404} = error = assert_raise(SuiteGate.Off, fn -> SuiteGate.on_mount(:crm, %{}, %{}, socket) end)
    assert Exception.message(error) =~ ":crm, which is switched off"
    assert_raise SuiteGate.Off, fn -> SuiteGate.call(:conn, :crm) end
    assert SuiteGate.call(:conn, :billing) == :conn

    for id <- [:crn, :identity], do: assert_raise(ArgumentError, ~r/no suite #{inspect(id)} that can be off/, fn -> SuiteGate.init(id) end)
  end

  # What the framework does to other rows after an action (`samen_core/priv/suites/unauthorized_calls.tsv`, the lines `closed`) does not happen,
  # because the action itself is refused. `driftwood/test/suites_off_test.exs` has the suites this app lacks, with rows.
  test "RED: every action of every suite of this app is refused to an owner while the suite is off; CONTROL: on, the owner has some of each" do
    owner = %{id: Ash.UUID.generate(), org_id: Ash.UUID.generate(), role: :owner, kind: :tenant, plane: :tenant}
    allowed = fn id -> for domain <- Samen.HostDomains.registry(), Suites.id_of(domain) == id, resource <- Ash.Domain.Info.resources(domain), action <- Ash.Resource.Info.actions(resource), Ash.can?({resource, action.name}, owner, run_queries?: false, maybe_is: true), do: {resource, action.name} end
    here = for %{present: true, always_on: false, id: id} <- Suites.status(), do: id
    for id <- ~w(outreach mailbox crm marketing work)a, do: assert(id in here)

    for id <- here do
      on!()
      assert allowed.(id) != [], "an owner may do nothing with #{id}"
      off!([id | if(id == :crm, do: [:outreach], else: [])])
      assert allowed.(id) == []
    end
  end

  test "RED: the calendar feed is 404 while Calendar is off, whoever asks; CONTROL: on, it answers for itself" do
    mount = Mount.new(:ics, Samen.Scopes.Calendar, Samen.WebTest.Repo)
    feed = fn -> build_conn() |> Plug.Test.init_test_session(%{}) |> Plug.Conn.assign(:samen_mount, mount) |> Samen.Web.Ics.ExportController.export(%{}) end
    assert %{status: status} = feed.()
    assert is_integer(status)
    off!([:calendar])
    assert_raise SuiteGate.Off, feed
  end

  test "the console links to nothing of Analytics or Automation while they are off" do
    links = fn -> render_component(&Samen.Web.Operator.Live.operator_sidebar/1, mount: Mount.new(:operator, Samen.WebTest.Operator, Samen.WebTest.Repo), active: :accounts) end
    assert links.() =~ "/operator/analytics"
    off!([:analytics])
    refute links.() =~ "/operator/analytics"
    assert links.() =~ "/operator/revenue"
  end

  test "the AI pages of a suite that is off are not in the tabs; the text verbs and the search are" do
    tabs = fn -> render_component(&Samen.Web.AI.Components.ai_tabs/1, active: :verbs) end
    assert tabs.() =~ "/ai/crm"
    off!([:crm, :support, :outreach, :sales_ops])
    refute tabs.() =~ ~r{/ai/(crm|support)"}
    assert tabs.() =~ "/ai/search"
  end

  defmodule Routes do
    use Phoenix.Router, helpers: false
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    scope "/" do
      live("/bare", Samen.Web.CRM.CompaniesLive)
      live("/signup", Samen.Web.Auth.RegistrationLive)

      live_session :other_hook, on_mount: [{Samen.Web.Auth, :fetch}] do
        live("/other", Samen.Web.Work.TasksLive)
      end

      live_session :named, on_mount: [{Samen.Web.SuiteGate, :work}] do
        live("/named", Samen.Web.Work.TaskLive)
      end

      live_session :wrong, on_mount: [{Samen.Web.SuiteGate, :crn}] do
        live("/wrong", Samen.Web.Auth.LoginLive)
      end

      samen_module_routes(:crm, Samen.WebTest.Crm, repo: Samen.WebTest.Repo)
    end
  end

  test "RED: mix samen.verify.suite_gates names a page of a suite that nothing asks for, and a gate that names no suite; CONTROL: this app has none" do
    assert {count, [bare, other, wrong]} = Samen.Lint.SuiteGates.pages([Routes])
    assert count > 5
    assert bare =~ "/bare (Samen.Web.CRM.CompaniesLive" and bare =~ "is of :crm" and bare =~ "{Samen.Web.SuiteGate, :crm}"
    assert other =~ "/other (Samen.Web.Work.TasksLive"
    assert wrong =~ "/wrong" and wrong =~ "for :crn, which is no suite"

    assert {count, []} = Samen.Lint.SuiteGates.pages([@router])
    assert count > 30
  end
end
