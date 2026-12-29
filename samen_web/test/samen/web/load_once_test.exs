defmodule Samen.Web.LoadOnceTest do
  @moduledoc """
  `Samen.Web.LoadOnce`: a page reads once to be opened, although LiveView mounts it for the request and again for the connection, and calls
  `handle_params/3` after each; a later navigation reads again.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  require Phoenix.ChannelTest

  alias Samen.Web.{Billing, CRM, LoadOnce, Support}
  alias Samen.Web.LoadOnce.Kept
  alias Samen.WebTest.{Crowd, SecurityHost, Seeds}

  @endpoint Samen.WebTest.SecurityEndpoint

  setup do
    # the pages of this endpoint are open to anybody here; another test may have left them behind the sign-in
    was = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    on_exit(fn -> if is_nil(was), do: Application.delete_env(SecurityHost.otp_app(), :auth_required?), else: Application.put_env(SecurityHost.otp_app(), :auth_required?, was) end)
    SecurityHost.disarm!()
    seeded = Seeds.seed_all()
    %{seeded: seeded, org: seeded.org_id, company: seeded.crm.company, contact: seeded.crm.person}
  end

  defp opened(path) do
    {conn, statements} = Crowd.statements(fn -> get(build_conn(), path) end)
    assert html = html_response(conn, 200)
    {html, statements}
  end

  # the reads that ran more than once
  defp twice(statements), do: (statements -- Enum.uniq(statements)) |> Enum.filter(&(&1 =~ ~r/^SELECT/))

  test "the dashboard and a company read each thing once for one request", %{org: org, company: company} do
    for {path, text} <- [{"/crm/dashboard?org=#{org}", "Pipeline value by stage"}, {"/crm/companies/#{company.id}?org=#{org}", company.name}] do
      {html, statements} = opened(path)
      assert html =~ text
      assert length(statements) > 5
      assert twice(statements) == [], path
    end
  end

  describe "the connection of a page that was just read for the request" do
    # LiveView's two mounts of a routed page: the request's, and the connection's (`transport_pid`).
    defp open_page(module, session, params, connected?) do
      socket = %Phoenix.LiveView.Socket{
        router: Samen.WebTest.SecurityRouter,
        endpoint: @endpoint,
        view: module,
        transport_pid: if(connected?, do: self()),
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
      }

      Crowd.statements(fn ->
        {:ok, socket} = module.mount(params, session, socket)
        {:noreply, socket} = module.handle_params(params, "http://localhost/page", socket)
        socket
      end)
    end

    defp session(kind, more \\ %{}), do: Map.merge(mount_session(build_mount(kind)), more)
    defp request(module, session, params), do: open_page(module, session, params, false)
    defp connection(module, session, params), do: open_page(module, session, params, true)

    test "asks the database for nothing the request read, on five pages, and shows the same", %{org: org, company: company, contact: contact} do
      pages = [
        {CRM.DashboardLive, :crm, %{"org" => org}},
        {CRM.CompanyLive, :crm, %{"org" => org, "id" => company.id}},
        {CRM.ContactLive, :crm, %{"org" => org, "id" => contact.id}},
        {Billing.OverviewLive, :billing, %{"org" => org}},
        {Support.TicketsLive, :support, %{"org" => org}}
      ]

      for {module, kind, params} <- pages do
        {asked, first} = request(module, session(kind), params)
        {answered, second} = connection(module, session(kind), params)
        assert {module, length(first) > 4, length(second) <= 2} == {module, true, true}, inspect({length(first), second})
        assert render_html(module, answered.assigns) == render_html(module, asked.assigns)

        # the page acts, and is guarded, as one that read by itself
        assert answered.assigns.acting_scope == asked.assigns.acting_scope
        assert answered.private.lifecycle.handle_event != []

        # CONTROL: it was handed out once
        {_socket, third} = connection(module, session(kind), params)
        assert {module, length(third)} == {module, length(first)}
      end
    end

    # through the endpoint: the page of a request, then the channel its browser opens with the tokens of that page
    test "holds for a real connection, whose session is the one of the request", %{org: org, company: company} do
      path = "/crm/companies/#{company.id}?org=#{org}"
      {html, first} = opened(path)
      [_, id] = Regex.run(~r/id="(phx-[^"]+)"/, html)
      [token, static] = for name <- ["session", "static"], do: Regex.run(~r/data-phx-#{name}="([^"]+)"/, html) |> Enum.at(1)
      params = %{"session" => token, "static" => static, "url" => "http://localhost" <> path, "params" => %{"_mounts" => 0}}

      join = fn ->
        {:ok, socket} = Phoenix.ChannelTest.connect(Phoenix.LiveView.Socket, %{}, connect_info: %{session: %{}})
        message = %Phoenix.Socket.Message{event: "phx_join", topic: "lv:" <> id, payload: params, ref: "1", join_ref: "1"}
        {:ok, supervisor} = start_supervised({DynamicSupervisor, []}, id: make_ref())
        starter = fn _socket, _from, spec -> DynamicSupervisor.start_child(supervisor, %{spec | restart: :temporary}) end
        assert {:ok, %{rendered: _}, _page} = Phoenix.Channel.Server.join(socket, Phoenix.LiveView.Channel, message, starter: starter)
      end

      {_, second} = Crowd.statements(join)
      assert {length(first) > 5, length(second) <= 2} == {true, true}, inspect(second)
      {_, third} = Crowd.statements(join)
      assert length(third) >= length(first) - 1
    end

    test "reads for itself in another browser, for another question and on another plane", %{org: org, company: company} do
      params = %{"org" => org, "id" => company.id}
      other = Seeds.seed_all()
      browser = session(:crm, %{"_csrf_token" => "one"})

      for {session, params} <- [
            {session(:crm, %{"_csrf_token" => "another"}), params},
            {browser, %{"org" => other.org_id, "id" => other.crm.company.id}},
            {mount_session(build_mount(:crm, plane: :operator, target_org_id: org)) |> Map.put("_csrf_token", "one"), params}
          ] do
        {_socket, first} = request(CRM.CompanyLive, browser, %{"org" => org, "id" => company.id})
        {_socket, second} = connection(CRM.CompanyLive, session, params)
        assert length(second) > 4
        # CONTROL: the one it was read for still gets it
        {_socket, own} = connection(CRM.CompanyLive, browser, %{"org" => org, "id" => company.id})
        assert length(own) < length(first)
      end
    end

    # what a grant or an impersonation session lets an operator read is asked again
    test "reads for itself on the operator plane, and nothing of that page is kept", %{org: org, contact: contact} do
      params = %{"org" => org, "id" => contact.id}
      operator = mount_session(build_mount(:crm, plane: :operator, target_org_id: org))
      kept = fn -> :sys.get_state(Kept).kept |> Map.keys() |> MapSet.new() end
      before = kept.()
      {_socket, first} = request(CRM.ContactLive, operator, params)
      assert MapSet.subset?(kept.(), before)
      {_socket, second} = connection(CRM.ContactLive, operator, params)
      assert {length(first) > 4, length(second)} == {true, length(first)}
      # CONTROL: the same page for the organization itself
      {_socket, first} = request(CRM.ContactLive, session(:crm), params)
      refute MapSet.subset?(kept.(), before)
      {_socket, second} = connection(CRM.ContactLive, session(:crm), params)
      assert length(second) < length(first)
    end

    test "a navigation on the connected page asks the database", %{org: org} do
      request(CRM.DashboardLive, session(:crm), %{"org" => org})
      {socket, _} = connection(CRM.DashboardLive, session(:crm), %{"org" => org})
      {_, statements} = Crowd.statements(fn -> CRM.DashboardLive.handle_params(%{"org" => org}, "http://localhost/page", socket) end)
      assert length(statements) > 4
    end
  end

  describe "the pages of the framework" do
    # Every page that uses it, as its module without `Samen.Web.` and `Live`, by the mount it stands on; a page of one record names it.
    @pages [
      ai: ~w(AI.Agent),
      automation: ~w(Automation.Builder Automation.Decisions Automation.Editor Automation.Run Automation.Runs),
      billing: ~w(Billing.Dunning Billing.Invoices Billing.Overview Billing.Plans Billing.Settings Billing.Usage),
      chat: ~w(Chat.Threads),
      crm: ~w(CRM.Calendar CRM.Companies CRM.Company CRM.Contact CRM.Contacts CRM.ContactsGallery CRM.Dashboard CRM.Mailbox CRM.Pipeline CRM.Sequences),
      csv: ~w(Csv.Import),
      files: ~w(Files.Upload),
      flags: ~w(Flags.Settings),
      marketing: ~w(Marketing.Campaign Marketing.Campaigns Marketing.Leads Marketing.Segments),
      notifications: ~w(Notifications.Inbox Notifications.Preferences),
      operator: ~w(Operator.AccountActions Operator.AccountDetail Operator.Activity Operator.AgentHealth Operator.AutomationHealth Operator.Deliverability Operator.Feedback),
      search: ~w(Search.Search),
      settings: ~w(Onboarding.Wizard Settings.ApiKeys Settings.Feedback Settings.Invitations Settings.Members Settings.Profile Settings.RevealApprovals Settings.Security Tenant.Analytics Records.Index),
      support: ~w(Support.Kb Support.PortalKb Support.Ticket Support.Tickets),
      work: ~w(Work.Projects Work.Task Work.TaskTree Work.Tasks Work.Timeline)
    ]

    # the pages here that ask nothing of the database for this organization: only the source is looked at (below)
    @asks_nothing ~w(Automation.Editor Automation.Run Billing.Settings Csv.Import Notifications.Preferences Operator.AccountActions Operator.AccountDetail Operator.Feedback
                     Records.Index Settings.Feedback Settings.Profile Support.PortalKb Work.Task)

    # these read outside the reads that are handed on, or say `reuse: false`
    @reads_again ~w(Notifications.Inbox Operator.Activity Operator.AgentHealth Operator.AutomationHealth Operator.Deliverability)

    test "load once for the request, and the connection shows the same", %{org: org, company: company, contact: contact, seeded: seeded} do
      ids = %{"CRM.Company" => company.id, "CRM.Contact" => contact.id, "Support.Ticket" => seeded.support.ticket.id, "Marketing.Campaign" => seeded.marketing.campaign.id}

      for {kind, names} <- @pages, name <- names, name not in @asks_nothing do
        module = Module.concat(["Samen.Web", name <> "Live"])
        params = %{"org" => org, "org_id" => org, "q" => "a"} |> Map.merge(if(id = ids[name], do: %{"id" => id}, else: %{}))
        session = if kind == :operator, do: mount_session(build_operator_mount(org)), else: session(kind)

        # `mount/3` of a page that has no router only loads: what one load asks
        nested = %Phoenix.LiveView.Socket{endpoint: @endpoint, view: module, private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}}
        {_, one_load} = Crowd.statements(fn -> module.mount(params, session, nested) end)
        assert {name, one_load != []} == {name, true}

        {asked, first} = request(module, session, params)
        assert {name, length(first)} == {name, length(one_load)}

        {answered, second} = connection(module, session, params)
        if name in @reads_again, do: assert({name, length(second)} == {name, length(one_load)}), else: assert({name, length(second) < length(one_load)} == {name, true}, inspect(second))
        assert {name, shown(module, answered) == shown(module, asked)} == {name, true}
      end
    end

    # an upload field has a new name each time
    defp shown(module, socket), do: module |> render_html(socket.assigns) |> String.replace(~r/phx-[\w-]{16,}/, "")

    test "every page that uses it is asked here" do
      uses = for {module, source} <- sources(), uses_it?(source), do: module |> String.replace_prefix("Samen.Web.", "") |> String.replace_suffix("Live", "")
      assert Enum.sort(uses) == @pages |> Enum.flat_map(&elem(&1, 1)) |> Enum.sort()
    end

    test "another question in the address of the first `handle_params/3` is loaded", %{org: org} do
      socket = %Phoenix.LiveView.Socket{router: Samen.WebTest.SecurityRouter, endpoint: @endpoint, private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}}

      for {module, kind, more} <- [
            {CRM.CalendarLive, :crm, %{"month" => "2020-02"}},
            {Samen.Web.Search.SearchLive, :search, %{"q" => "another"}},
            {Samen.Web.Work.TimelineLive, :work, %{"from" => "2020-02-03"}},
            {Samen.Web.Settings.MembersLive, :settings, %{"after" => "x"}}
          ] do
        params = %{"org" => org}
        {:ok, mounted} = module.mount(params, session(kind), %{socket | view: module})
        {_, same} = Crowd.statements(fn -> module.handle_params(params, "http://localhost/page", mounted) end)
        {_, other} = Crowd.statements(fn -> module.handle_params(Map.merge(params, more), "http://localhost/page", mounted) end)
        assert {module, same == [], other != []} == {module, true, true}
      end
    end

    # ---- the pages by their source -------------------------------------------------------------------------------

    @lib Path.expand("../../../lib", __DIR__)

    defp sources do
      for path <- Path.wildcard(@lib <> "/**/*.ex"), source = File.read!(path), {module, body} <- modules(source), do: {module, body}
    end

    defp modules(source) do
      {_, found} =
        Macro.prewalk(Code.string_to_quoted!(source), [], fn
          {:defmodule, _, [{:__aliases__, _, name}, [do: body]]} = node, found -> {node, [{Enum.map_join(name, ".", &to_string/1), body} | found]}
          node, found -> {node, found}
        end)

      found
    end

    # {name, arity} => bodies of the functions a module defines
    defp functions({:__block__, _, nodes}), do: Enum.reduce(nodes, %{}, &add_function/2)
    defp functions(node), do: add_function(node, %{})

    defp add_function({kind, _, [head, [{:do, _} | _] = body]}, found) when kind in [:def, :defp] do
      {name, _, args} = with {:when, _, [head | _]} <- head, do: head
      Map.update(found, name, [body], &[body | &1]) |> Map.put({name, length(List.wrap(args))}, body)
    end

    defp add_function(_node, found), do: found

    # The names of what is called in `node`, and of the module's own functions reached from there.
    defp reached(node, functions, seen \\ MapSet.new()) do
      {_, calls} =
        Macro.prewalk(node, [], fn
          {{:., _, [{:__aliases__, _, module}, name]}, _, args} = node, calls when is_list(args) -> {node, [{List.last(module), name} | calls]}
          {name, _, args} = node, calls when is_atom(name) and is_list(args) -> {node, [name | calls]}
          node, calls -> {node, calls}
        end)

      Enum.reduce(calls, seen, fn call, seen ->
        cond do
          call in seen -> seen
          is_map_key(functions, call) -> reached(functions[call], functions, MapSet.put(seen, call))
          true -> MapSet.put(seen, call)
        end
      end)
    end

    defp reads?({:TenantActor, :assign_actor}), do: true
    defp reads?({:Impersonation, :gate_socket}), do: true
    defp reads?({:LoadOnce, _}), do: false
    # who the page is for, asked by every page before it knows what to load
    defp reads?({:Reads, name}), do: name not in [:principal_ref, :assign_principal, :current_user_id, :reresolve_user]
    defp reads?({module, name}), do: module |> to_string() |> String.ends_with?("Reads") or name in [:read, :read!, :get, :get!] and module == :Ash
    defp reads?(name), do: name |> to_string() |> String.starts_with?("load")

    defp loads_twice?(body) do
      functions = functions(body)

      with true <- is_map_key(functions, {:mount, 3}) and is_map_key(functions, {:handle_params, 3}) do
        [mount, params] = for name <- [:mount, :handle_params], do: functions[name] |> reached(functions) |> Enum.filter(&reads?/1)
        mount != [] and params != []
      end
    end

    defp uses_it?(body) do
      functions = functions(body)
      Enum.all?([mount: :mounted, handle_params: :params], fn {name, step} -> is_map_key(functions, name) and {:LoadOnce, step} in reached(functions[name], functions) end)
    end

    defp unnamed(sources) do
      for({module, body} <- sources, loads_twice?(body), not uses_it?(body), do: module) |> Enum.sort()
    end

    test "a page that loads in both callbacks uses it, or stands with its reason in the list of its documentation" do
      listed = for {page, _reason} <- LoadOnce.left_alone(), do: page

      unnamed = unnamed(sources())

      assert unnamed == Enum.sort(listed), """
      Not on the list: #{inspect(unnamed -- listed)}. On it without need: #{inspect(listed -- unnamed)}.
      A page of the first kind loads in `mount/3` and in `handle_params/3`: use `Samen.Web.LoadOnce`, or add the page with its reason to `@left_alone` there;
      take a page of the second kind off the list.
      """

      assert Enum.all?(LoadOnce.left_alone(), fn {_page, reason} -> String.length(reason) > 20 end)

      # CONTROL: the rule sees the pages that use it, and a new one
      assert Enum.count(sources(), fn {_, body} -> loads_twice?(body) end) > 45

      for load <- ["load(socket, params)", "TenantActor.assign_actor(socket, params)", "assign(socket, rows: Reads.rows(params))", "socket |> filled(params)"] do
        made_up = """
        defmodule Made.Up do
          def mount(params, _session, socket), do: {:ok, #{load}}
          def handle_params(params, _uri, socket), do: {:noreply, #{load}}
          defp filled(socket, params), do: assign(socket, rows: Ash.read!(params))
        end
        """

        assert unnamed(modules(made_up)) == ["Made.Up"], load
        assert made_up |> String.replace(~r/def handle_params.*/, "def handle_params(_, _, socket), do: {:noreply, socket}") |> modules() |> unnamed() == []
      end
    end
  end

  describe "the reads handed on" do
    @scope %{actor: 1}

    defp load(reads), do: fn socket -> Phoenix.Component.assign(socket, :answers, for({name, scope, fun} <- reads, do: Samen.Web.Reads.Guard.run(name, scope, fun))) end
    defp page(connected?), do: %Phoenix.LiveView.Socket{router: __MODULE__, view: __MODULE__, transport_pid: if(connected?, do: self())}
    defp answers(connected?, reads), do: LoadOnce.mounted(page(connected?), %{}, :question, load(reads)).assigns.answers
    defp says(name, value, scope \\ @scope), do: {name, scope, fn -> value end}

    test "are those of the same name and acting person, in the same order, up to the first that differs" do
      first = [says(:a, 1), says(:b, 2), says(:a, 3)]

      for {asked, expected} <- [
            {[says(:a, :new), says(:b, :new), says(:a, :new)], [1, 2, 3]},
            {[says(:a, :new), says(:c, :new), says(:a, :new)], [1, :new, :new]},
            {[says(:a, :new), says(:c, :new), says(:b, :new)], [1, :new, :new]},
            {[says(:a, :new), says(:b, :new, %{actor: 2}), says(:a, :new)], [1, :new, :new]},
            {[says(:a, :new), says(:b, :new), says(:a, :new), says(:a, :new)], [1, 2, 3, :new]}
          ] do
        answers(false, first)
        assert answers(true, asked) == Enum.map(expected, &{:ok, &1})
      end
    end

    test "are none when one of them is asked by an operator, whatever the page is mounted on" do
      operator = %Samen.Scope{actor: %{id: "operator:1", org_id: "org", plane: :operator}}
      tenant = %Samen.Scope{actor: %{id: "1", org_id: "org", plane: :tenant}}

      for {scope, expected} <- [{operator, [:new, :new]}, {tenant, [1, 2]}] do
        answers(false, [says(:a, 1), says(:b, 2, scope)])
        assert answers(true, [says(:a, :new), says(:b, :new, scope)]) == Enum.map(expected, &{:ok, &1})
      end
    end

    test "are none on a page that is mounted for an operator, whoever its reads name" do
      reads = fn value -> [says(:a, value)] end
      on = fn connected?, plane -> page(connected?) |> Phoenix.Component.assign(:samen_mount, build_mount(:crm, plane: plane, target_org_id: "org")) end

      for {plane, expected} <- [operator: 2, tenant: 1] do
        LoadOnce.mounted(on.(false, plane), %{}, :question, load(reads.(1)))
        assert LoadOnce.mounted(on.(true, plane), %{}, :question, load(reads.(2))).assigns.answers == [{:ok, expected}]
      end
    end

    test "a membership is read again for the connection" do
      membership = :settings_current_membership
      answers(false, [says(:a, 1), says(membership, :owner), says(:b, 2)])
      assert answers(true, [says(:a, :new), says(membership, :viewer), says(:b, :new)]) == [{:ok, 1}, {:ok, :viewer}, {:ok, 2}]
    end

    test "a read inside a read is part of it" do
      outer = {:outer, @scope, fn -> Samen.Web.Reads.Guard.run(:inner, @scope, fn -> 1 end) end}
      answers(false, [outer, says(:inner, 2)])
      assert answers(true, [says(:outer, :new), says(:inner, :new)]) == [{:ok, {:ok, 1}}, {:ok, 2}]
    end

    test "nothing of a load in which a read failed is handed on, and the connection reads again" do
      failing = {:b, @scope, fn -> raise "down" end}
      ExUnit.CaptureLog.capture_log(fn -> assert answers(false, [says(:a, 1), failing, says(:c, 3)]) == [{:ok, 1}, {:error, :unavailable}, {:ok, 3}] end)
      assert answers(true, [says(:a, :new), says(:b, :new), says(:c, :new)]) == [{:ok, :new}, {:ok, :new}, {:ok, :new}]

      # one that shows something else in place of what it could not read
      quiet =
        {:b, @scope,
         fn ->
           :ok = LoadOnce.failed()
           :unknown
         end}

      assert answers(false, [says(:a, 1), quiet, says(:c, 3)]) == [{:ok, 1}, {:ok, :unknown}, {:ok, 3}]
      assert answers(true, [says(:a, :new), says(:b, :new)]) == [{:ok, :new}, {:ok, :new}]
    end

    test "outside of a mount every read asks" do
      answers(false, [says(:a, 1)])
      answers(true, [says(:a, :new)])
      assert Samen.Web.Reads.Guard.run(:a, @scope, fn -> :new end) == {:ok, :new}
    end

    test "are forgotten after a while, and never without the process that keeps them" do
      server = start_supervised!({Kept, name: :kept_for_a_moment, for_ms: 1})
      Kept.put("key", [1], server)
      wait_until(fn -> :sys.get_state(server).kept == %{} end)
      assert Kept.take("key", server) == []

      long = start_supervised!({Kept, name: :kept_for_longer, for_ms: 60_000}, id: :longer)
      Kept.put("key", [1], long)
      assert {Kept.take("key", long), Kept.take("key", long)} == {[1], []}
      assert Kept.take("key", :no_such_process) == []
    end

    test "leave the memory of the process when they are taken or forgotten" do
      page = fn -> [Enum.map(1..15_000, &{&1, &1})] end
      memory = fn server -> server |> Process.info(:memory) |> elem(1) end

      server = start_supervised!({Kept, name: :kept_and_gone, for_ms: 60_000})
      for n <- 1..12, do: Kept.put("key#{n}", page.(), server)
      # CONTROL: they are there
      _ = :sys.get_state(server)
      assert memory.(server) > 5_000_000
      for n <- 1..12, do: assert([[_ | _]] = Kept.take("key#{n}", server))
      wait_until(fn -> memory.(server) < 1_000_000 end, 100)

      forgets = start_supervised!({Kept, name: :kept_and_forgotten, for_ms: 100}, id: :forgets)
      Kept.put("key", page.(), forgets)
      wait_until(fn -> :sys.get_state(forgets).kept == %{} end)
      wait_until(fn -> memory.(forgets) < 1_000_000 end, 100)
    end

    test "are at most a megabyte for one page, texts outside of a process included, and at most so much for all" do
      server = start_supervised!({Kept, name: :kept_by_size, for_ms: 60_000})
      text = fn bytes -> String.duplicate("a", bytes) end
      large = [Enum.map(1..30_000, &{&1, &1})]

      for {reads, kept?} <- [{[text.(1_100_000)], false}, {large, false}, {[text.(900_000)], true}] do
        Kept.put("key", reads, server)
        assert Kept.take("key", server) == if(kept?, do: reads, else: [])
      end

      server = start_supervised!({Kept, name: :kept_by_size_together, for_ms: 60_000, all_bytes: 1_000_000}, id: :together)
      for key <- ["one", "two", "three"], do: Kept.put(key, [text.(400_000)], server)
      # a page that is asked for again counts once
      Kept.put("one", [text.(450_000)], server)
      assert Kept.take("three", server) == []
      assert {[_], [_]} = {Kept.take("one", server), Kept.take("two", server)}
      # and there is room again
      Kept.put("three", [text.(400_000)], server)
      assert [_] = Kept.take("three", server)
    end

    test "are at most five hundred pages, and in no report of the process" do
      server = start_supervised!({Kept, name: :kept_full, for_ms: 60_000})
      for n <- 1..501, do: Kept.put("key#{n}", ["ada@example.test"], server)
      assert {Kept.take("key500", server), Kept.take("key501", server)} == {["ada@example.test"], []}
      refute inspect(:sys.get_status(server)) =~ "example"
    end

    defp wait_until(fun, times \\ :infinity) do
      unless fun.() do
        if times == 0, do: flunk("it did not come to be")
        Process.sleep(5)
        wait_until(fun, if(is_integer(times), do: times - 1, else: times))
      end
    end
  end

  describe "the first call after the load of mount" do
    setup do
      load = fn socket -> Phoenix.Component.update(socket, :loads, &(&1 + 1)) end
      %{load: load, socket: Phoenix.Component.assign(%Phoenix.LiveView.Socket{router: __MODULE__}, :loads, 0)}
    end

    test "loads nothing for the same question, and every call after it loads", %{load: load, socket: socket} do
      socket = LoadOnce.mounted(socket, %{}, {"org", nil}, load)
      socket = LoadOnce.params(socket, {"org", nil}, load)
      assert socket.assigns.loads == 1
      assert LoadOnce.params(socket, {"org", nil}, load).assigns.loads == 2
    end

    test "loads for another question", %{load: load, socket: socket} do
      socket = LoadOnce.mounted(socket, %{}, {"org", nil}, load)
      socket = LoadOnce.params(socket, {"org", "id"}, load)
      assert socket.assigns.loads == 2
      assert LoadOnce.params(socket, {"org", nil}, load).assigns.loads == 3
    end
  end
end
