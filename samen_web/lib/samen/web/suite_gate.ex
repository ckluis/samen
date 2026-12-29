defmodule Samen.Web.SuiteGate do
  @moduledoc """
  A page of a suite that is off (`Samen.Suites`) does not exist: the answer is 404, signed in or not.

  The pages of the framework need nothing from the app: the gates in front of them (`Samen.Web.TenantAuthz` and
  `Samen.Web.Operator.Authz`) ask here first. A page of the app that works with a suite asks itself. A LiveView names the suite in its
  `on_mount`, before every other hook:

      live_session :field_book, on_mount: [{Samen.Web.SuiteGate, :crm}, {Samen.Web.TenantAuthz, :require_tenant}] do
        live "/field-book", MyAppWeb.FieldBookLive
      end

  and a controller, or a pipeline of the router, uses the plug:

      plug Samen.Web.SuiteGate, :crm

  A template that links to such a page asks `Samen.Suites.on?/1`.

  The console of the operator is of no suite: it goes on with the operator organisation's own book and desk while Billing and Support are
  off for everybody else. Its pages about Analytics and Automation are of those suites.
  """
  @behaviour Plug

  alias Samen.Suites
  alias Samen.Web.{AI, Automation, Billing, Chat, CRM, Marketing, Mount, Operator, Records, Support, Tenant, Work}

  defmodule Off do
    @moduledoc "The page belongs to a suite that is off. Phoenix answers it with 404."
    defexception [:suite, plug_status: 404]

    @impl true
    # text: an exception, for the log
    def message(%{suite: suite}), do: "this page belongs to #{inspect(suite)}, which is switched off (Samen.Suites)"
  end

  # The suites a page cannot do without. Every other page of the framework is of no suite, and
  # `samen_web/test/samen/web/suite_gate_test.exs` names each of those.
  @pages %{
    CRM.CompaniesLive => [:crm],
    CRM.CompanyLive => [:crm],
    CRM.ContactsLive => [:crm],
    CRM.ContactLive => [:crm],
    CRM.ContactsGalleryLive => [:crm],
    CRM.PipelineLive => [:crm],
    # the calendar of the opportunities, not of the suite Calendar
    CRM.CalendarLive => [:crm],
    CRM.DashboardLive => [:crm],
    CRM.MailboxLive => [:mailbox],
    CRM.SequencesLive => [:outreach],
    Billing.OverviewLive => [:billing],
    Billing.InvoicesLive => [:billing],
    Billing.DunningLive => [:billing],
    Billing.PlansLive => [:billing],
    Billing.UsageLive => [:billing],
    Billing.SettingsLive => [:billing],
    Support.TicketsLive => [:support],
    Support.TicketLive => [:support],
    Support.KbLive => [:cms],
    Support.PortalKbLive => [:cms],
    Work.TasksLive => [:work],
    Work.TaskLive => [:work],
    Work.ProjectsLive => [:work],
    Work.TimelineLive => [:work],
    Work.TaskTreeLive => [:work],
    Marketing.CampaignsLive => [:marketing],
    Marketing.CampaignLive => [:marketing],
    Marketing.SegmentsLive => [:marketing],
    # a list of CRM contacts by their stage
    Marketing.LeadsLive => [:marketing, :crm],
    Chat.ThreadsLive => [:chat],
    Chat.ThreadLive => [:chat],
    Automation.BuilderLive => [:automation],
    Automation.EditorLive => [:automation],
    Automation.RunsLive => [:automation],
    Automation.RunLive => [:automation],
    Automation.DecisionsLive => [:automation],
    Operator.AutomationHealthLive => [:automation],
    Tenant.AnalyticsLive => [:analytics],
    Operator.AnalyticsLive => [:analytics],
    AI.CrmLive => [:crm],
    AI.SupportDraftLive => [:support]
  }

  @doc false
  # The suites the page (a LiveView) cannot do without; `[]` for a page of no suite and for a page of the app.
  @spec suites(module() | nil) :: [Suites.id()]
  def suites(page), do: Map.get(@pages, page, [])

  @doc "Whether the page is there: every suite it needs is on. What links to a page asks this."
  @spec on?(module() | nil) :: boolean()
  def on?(page), do: page |> suites() |> Enum.all?(&Suites.on?/1)

  @doc false
  # Raises `Samen.Web.SuiteGate.Off` for a page of a suite that is off. `mount` is the page's: a record screen is of the suite of its resource.
  @spec page!(module() | nil, Mount.t() | nil) :: :ok
  def page!(page, mount \\ nil) do
    Enum.each(suites(page), &gate!/1)
    if page == Records.IndexLive, do: records!(mount), else: :ok
  end

  @doc false
  def records!(mount) do
    case mount && Mount.label(mount, :records_resource, nil) do
      nil -> :ok
      resource -> gate!(resource)
    end
  end

  @doc "Raises `Samen.Web.SuiteGate.Off` while the suite, or the suite of the resource, is off."
  @spec gate!(Suites.id() | module()) :: :ok
  def gate!(id_or_resource) do
    if Suites.on?(id_or_resource), do: :ok, else: raise(Off, suite: if(id_or_resource in Suites.ids(), do: id_or_resource, else: Suites.id_of(id_or_resource)))
  end

  @doc "The `on_mount` hook of a page of the app: `{Samen.Web.SuiteGate, :crm}`."
  def on_mount(id, _params, _session, socket) do
    gate!(known!(id))
    {:cont, socket}
  end

  @impl Plug
  def init(id), do: known!(id)

  @impl Plug
  def call(conn, id) do
    gate!(id)
    conn
  end

  defp known!(id) do
    if id in Suites.ids(), do: id, else: raise(ArgumentError, "there is no suite #{inspect(id)} that can be off: #{inspect(Suites.ids())}")
  end
end
