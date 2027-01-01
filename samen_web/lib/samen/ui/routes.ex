defmodule Samen.UI.Routes do
  @moduledoc """
  What a router serves, as the navigation needs it: ONE table per compiled router, built from the router's own routes.

    * a SURFACE is mounted when the router has a GET route whose LiveView is that surface's page module
      (`@surfaces`); its link is THAT route's path, so a surface mounted under a prefix or another path is linked where it
      really is, on any host. When a page module is routed twice, the first route in route order is the one linked;
    * the SIGN-OUT path is the path of the POST route to `Samen.Web.Auth.SessionController`'s `:delete` action
      (`samen_auth_routes/1` declares it); a router with none answers `nil`, and the footer then renders who is signed
      in and NO form (never a form that posts to a path the router does not serve). With two such routes the first in
      route order is the one used.

    * a RECORD SCREEN (`record_screens/1`) is every route of `samen_records_routes/3`, with the mount it was declared with; a
      host may have several.

  The table is built ONCE per router module and kept in `:persistent_term`, keyed by the module and its
  `module_info(:md5)`, so a router recompiled in development is rebuilt. Each build emits the telemetry event
  `[:samen, :ui, :routes, :build]` (metadata `%{router: router}`).

  `for/1` of no router (`nil`: a component rendered outside a routed page, for example a view `live_render`ed from a
  controller, or a sidebar rendered by `render_component/2`) is `nil` too, and every caller fails CLOSED: no module links, no
  home list, no sign-out form.
  """
  use Gettext, backend: Samen.Web.Gettext

  @type surface :: %{key: atom(), label: String.t(), page: module(), path: String.t(), nav?: boolean()}
  @type record_screen :: %{path: String.t(), mount: map()}
  @type record_page :: %{page: module(), path: String.t(), mount: map()}
  @type t :: %{surfaces: [surface()], logout: String.t() | nil, records: [record_screen()], record_pages: [record_page()]}

  # The page of ONE record, by the name its resource has in a mount's namespace.
  @record_pages %{
    Samen.Web.CRM.CompanyLive => Company,
    Samen.Web.CRM.ContactLive => Person,
    Samen.Web.Support.TicketLive => Ticket,
    Samen.Web.Work.TaskLive => Task,
    Samen.Web.Marketing.CampaignLive => Campaign,
    Samen.Web.Chat.ThreadLive => ChatThread,
    Samen.Web.Files.PreviewLive => File
  }

  # `{key, label, page module, nav?}`: `nav?` marks the eight groups of `Samen.UI.module_nav/1`; the rest are listed on the
  # home page only. `csv` is not here: its only page takes a resource name in its path, so there is no page to link to.
  defp surfaces, do: [
    {:inbox, gettext("Notifications"), Samen.Web.Notifications.InboxLive, true},
    {:crm, gettext("CRM"), Samen.Web.CRM.CompaniesLive, true},
    {:billing, gettext("Billing"), Samen.Web.Billing.OverviewLive, true},
    {:support, gettext("Support"), Samen.Web.Support.TicketsLive, true},
    {:marketing, gettext("Marketing"), Samen.Web.Marketing.CampaignsLive, true},
    {:settings, gettext("Settings"), Samen.Web.Settings.ProfileLive, true},
    {:plan, gettext("Plan"), Samen.Web.Billing.PlanLive, false},
    {:automation, gettext("Automation"), Samen.Web.Automation.BuilderLive, true},
    {:search, gettext("Search"), Samen.Web.Search.SearchLive, true},
    {:files, gettext("Files"), Samen.Web.Files.UploadLive, false},
    {:records, gettext("Records"), Samen.Web.Records.IndexLive, false},
    {:work, gettext("Work"), Samen.Web.Work.TasksLive, false},
    {:flags, gettext("Feature flags"), Samen.Web.Flags.SettingsLive, false},
    {:ai, gettext("AI"), Samen.Web.AI.VerbsLive, false},
    {:chat, gettext("Chat"), Samen.Web.Chat.ThreadsLive, false},
    {:analytics, gettext("Analytics"), Samen.Web.Tenant.AnalyticsLive, false}
  ]

  @doc "The table of `router`, or `nil` when there is no router."
  @spec for(module() | nil) :: t() | nil
  def for(nil), do: nil

  def for(router) when is_atom(router) do
    md5 = router.module_info(:md5)

    case :persistent_term.get({__MODULE__, router}, nil) do
      {^md5, table} ->
        table

      _ ->
        table = build(router)
        :persistent_term.put({__MODULE__, router}, {md5, table})
        table
    end
  end

  def for(_), do: nil

  @doc "The route path of surface `key` in `table`, or `nil` when it is not mounted."
  @spec path(t() | nil, atom()) :: String.t() | nil
  def path(%{surfaces: surfaces}, key) do
    case Enum.find(surfaces, &(&1.key == key)) do
      %{path: path} -> path
      nil -> nil
    end
  end

  def path(_, _), do: nil

  @doc "The surfaces of `table` whose page is there now: those of a suite that is off are left out (`Samen.Web.SuiteGate`)."
  @spec shown(t() | nil) :: [surface()]
  def shown(%{surfaces: surfaces, records: records}) do
    Enum.filter(surfaces, fn
      %{key: :records, path: path} -> Enum.all?(records, &(&1.path != path or Samen.Suites.on?(Samen.Web.Mount.label(Samen.Web.Mount.from_session(&1.mount), :records_resource, nil))))
      %{page: page} -> Samen.Web.SuiteGate.on?(page)
    end)
  end

  def shown(_), do: []

  @doc "The record screens in `table`: each route's path and its mount in session form (`Samen.Web.Mount.from_session/1`)."
  @spec record_screens(t() | nil) :: [record_screen()]
  def record_screens(%{records: records}), do: records
  def record_screens(_), do: []

  @doc false
  # The path of the page that shows the record `id` of `resource` to the people of a tenant, or `nil` when the router has none
  # or its suite is off.
  @spec record_path(t() | nil, module(), String.t()) :: String.t() | nil
  def record_path(%{record_pages: pages}, resource, id) when is_binary(id) do
    Enum.find_value(pages, fn %{page: page, path: path, mount: raw} ->
      mount = Samen.Web.Mount.from_session(raw)

      if mount.plane.kind == :tenant and Samen.Web.Mount.resource(mount, @record_pages[page]) == resource and Samen.Web.SuiteGate.on?(page),
        do: String.replace(path, ":id", URI.encode(id, &URI.char_unreserved?/1))
    end)
  end

  def record_path(_, _, _), do: nil

  defp build(router) do
    :telemetry.execute([:samen, :ui, :routes, :build], %{count: 1}, %{router: router})
    routes = Phoenix.Router.routes(router)

    gets =
      for %{verb: :get, path: path, metadata: %{phoenix_live_view: {view, _, _, _}}} <- routes,
          not String.contains?(path, [":", "*"]),
          do: {view, path}

    surfaces =
      for {key, label, module, nav?} <- surfaces(), {^module, path} <- [List.keyfind(gets, module, 0)] do
        %{key: key, label: label, page: module, path: path, nav?: nav?}
      end

    logout =
      Enum.find_value(routes, fn
        %{verb: :post, plug: Samen.Web.Auth.SessionController, plug_opts: :delete, path: path} -> path
        _ -> nil
      end)

    records =
      for %{verb: :get, path: path, metadata: %{phoenix_live_view: {Samen.Web.Records.IndexLive, _, _, live_session}}} <- routes,
          not String.contains?(path, [":", "*"]),
          %{extra: %{session: %{"samen_mount" => mount}}} <- [live_session],
          do: %{path: path, mount: mount}

    record_pages =
      for %{verb: :get, path: path, metadata: %{phoenix_live_view: {page, _, _, live_session}}} <- routes,
          is_map_key(@record_pages, page) and String.ends_with?(path, "/:id"),
          [_, _] <- [String.split(path, ":")],
          %{extra: %{session: %{"samen_mount" => mount}}} <- [live_session],
          do: %{page: page, path: path, mount: mount}

    %{surfaces: surfaces, logout: logout, records: records, record_pages: record_pages}
  end
end
