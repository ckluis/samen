defmodule Samen.Web.NoDeadLinksTest do
  @moduledoc """
  A sidebar and the home page name only pages the router serves, and every one the router serves is named. The router
  is the one source (`Samen.UI.mounted_surfaces/1` asks it); there is no list to keep in step:

    1. CRAWL: signed in, starting from the landing (`/home`) and `/onboarding` and nothing seeded by hand, every internal
       link is fetched: a redirect is followed once (a redirect to the sign-in page FAILS; the target must answer
       neither 404 nor 500), a GET form (the search box) is fetched, a POST form action is checked against the router
       (it has a route for that verb: posting `/logout` would end the crawl's own session). Only pages that answered
       200 count toward the page floor; reaching the page cap FAILS ("crawl truncated"). Over a router that mounts
       everything and over one that mounts a subset;
    2. BOTH DIRECTIONS on the subset: its sidebar and its home page link every surface the router mounts and no surface
       it does not, and have no search box; the full router's pages link all of them and have the box;
    3. a dead link IS detected: the CRM page the subset never mounted answers 404 and the crawl's check refuses it.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest, except: [dispatch: 4, dispatch: 5]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.Identity.Register
  alias Samen.Web.Mount
  alias Samen.WebTest.Operator, as: Op
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @password "correct horse battery staple"
  # N: what the crawls measured when this test was written, over 200-answering pages: the full router 32 pages and 33
  # distinct links, the subset 8 pages and 8 links; the floors sit just under.
  @full_links_floor 30
  @full_pages_floor 29
  @subset_links_floor 7
  @subset_pages_floor 7
  @page_cap 150

  setup do
    prev = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    prev_delivery = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(SecurityHost.otp_app(), :auth_required?)
        v -> Application.put_env(SecurityHost.otp_app(), :auth_required?, v)
      end

      case prev_delivery do
        nil -> Application.delete_env(:samen_core, :delivery_env)
        v -> Application.put_env(:samen_core, :delivery_env, v)
      end
    end)

    :ok
  end

  # -- harness ---------------------------------------------------------------------

  defp onboarded! do
    n = System.unique_integer([:positive])

    attrs = %{
      org_name: "Links Co #{n}",
      first_name: "Ada",
      last_name: "Lovelace",
      email: "links-#{n}@example.test",
      password: @password
    }

    mods = %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Samen.WebTest.Repo}
    {:ok, result} = Register.register(attrs, mods)
    Samen.WebTest.SpineAccounts.confirm!(result)

    scope = %Samen.Scope{
      actor: %{id: result.user.id, org_id: result.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    {:ok, _org} = Samen.Web.Onboarding.complete!(Mount.new(:settings, Op, Samen.WebTest.Repo), scope, result.org.id)
    Map.put(result, :email, attrs.email)
  end

  defp signed_in(endpoint, account, prefix \\ "") do
    conn =
      build_conn()
      |> dispatch(endpoint, :post, prefix <> "/login", %{"login" => %{"email" => account.email, "password" => @password}})

    assert redirected_to(conn) == prefix <> "/home"
    recycle(conn)
  end

  defp live_page(conn, endpoint, path), do: dispatch(conn, endpoint, :get, path)

  defp links(html) do
    hrefs = for [_, h] <- Regex.scan(~r/<a\b[^>]*\bhref="([^"]*)"/, html), do: unescape(h)

    forms =
      for [tag] <- Regex.scan(~r/<form\b[^>]*>/, html),
          [action] <- [Regex.run(~r/\baction="([^"]*)"/, tag, capture: :all_but_first) || []],
          do: {method_of(tag), unescape(action)}

    {hrefs |> Enum.filter(&internal?/1) |> Enum.map(&strip_fragment/1) |> Enum.uniq(), Enum.filter(forms, fn {_, a} -> internal?(a) end)}
  end

  defp method_of(tag) do
    case Regex.run(~r/\bmethod="([^"]*)"/, tag, capture: :all_but_first) do
      [m] -> String.downcase(m)
      _ -> "get"
    end
  end

  defp unescape(s), do: s |> String.replace("&amp;", "&") |> String.replace("&#39;", "'") |> String.replace("&quot;", "\"")
  defp internal?(h), do: String.starts_with?(h, "/") and not String.starts_with?(h, "//") and not String.starts_with?(h, "/assets")
  defp strip_fragment(h), do: h |> String.split("#") |> hd()

  # The status a link answers; a route that was never mounted is a 404.
  defp status_of(conn, endpoint, path), do: dispatch(conn, endpoint, :get, path).status

  defp starts(account), do: ["/home", "/onboarding?org=#{account.org.id}"]

  defp route?(router, verb, path) do
    uri = URI.parse(path)
    Phoenix.Router.route_info(router, verb, uri.path || "/", "localhost") != :error
  end

  # Walk the pages reachable from `starts`: GET every internal link (a redirect is followed ONCE; a redirect to the
  # sign-in page is a failure), GET the GET forms, check the POST form actions against the router. Returns
  # `{pages_answered_200, links_found, failures}`; reaching the cap is a failure.
  defp crawl(conn, endpoint, router, starts) do
    walk(conn, endpoint, router, starts, MapSet.new(), MapSet.new(), [], 0)
  end

  defp walk(_c, _e, _r, [], pages, found, failures, _n), do: {pages, found, failures}

  defp walk(_c, _e, _r, _queue, pages, found, failures, n) when n >= @page_cap,
    do: {pages, found, failures ++ ["crawl truncated: the page cap #{@page_cap} was reached with links left"]}

  defp walk(conn, endpoint, router, [path | rest], pages, found, failures, n) do
    if MapSet.member?(found, {:seen, path}) do
      walk(conn, endpoint, router, rest, pages, found, failures, n)
    else
      found = MapSet.put(found, {:seen, path})
      r = dispatch(conn, endpoint, :get, path)

      case fetch(conn, endpoint, r, path) do
        {:page, body} ->
          {hrefs, forms} = links(body)

          {get_forms, post_forms} = Enum.split_with(forms, fn {method, _} -> method == "get" end)

          form_failures =
            for {method, action} <- post_forms, not route?(router, String.upcase(method), action),
                do: "form #{method} #{action} on #{path}: no route"

          queue = hrefs ++ Enum.map(get_forms, &elem(&1, 1))
          found = Enum.reduce(hrefs ++ Enum.map(forms, &elem(&1, 1)), found, &MapSet.put(&2, &1))
          walk(conn, endpoint, router, rest ++ queue, MapSet.put(pages, path), found, failures ++ form_failures, n + 1)

        :redirect_ok ->
          walk(conn, endpoint, router, rest, pages, found, failures, n + 1)

        {:failure, text} ->
          walk(conn, endpoint, router, rest, pages, found, failures ++ [text], n + 1)
      end
    end
  end

  # What a fetched link answered: a 200 page, a redirect chain whose every hop is checked (up to `@max_hops`), or a failure.
  @max_hops 3

  defp fetch(conn, endpoint, r, path), do: follow(fn target -> dispatch(conn, endpoint, :get, target) end, r, path, 0)

  defp follow(_get, %{status: 200} = r, _path, 0), do: {:page, r.resp_body}
  defp follow(_get, %{status: 200}, _path, _hops), do: :redirect_ok

  defp follow(get, %{status: status} = r, path, hops) when status in [301, 302, 303] do
    target = r.resp_headers |> List.keyfind("location", 0) |> elem(1)

    cond do
      hops >= @max_hops -> {:failure, "GET #{path} -> redirect loop (more than #{@max_hops} hops, last to #{target})"}
      String.ends_with?(URI.parse(target).path || "", "/login") -> {:failure, "GET #{path} -> redirect to the sign-in page (#{target})"}
      not String.starts_with?(target, "/") -> {:failure, "GET #{path} -> redirect off site (#{target})"}
      true -> follow(get, get.(target), path, hops + 1)
    end
  end

  defp follow(_get, r, path, hops), do: {:failure, "GET #{path} -> #{r.status}#{if hops > 0, do: " (after #{hops} redirect hop(s))"}"}

  # `Phoenix.ConnTest.get/post` need the module attribute `@endpoint`; the two endpoints are chosen per call here.
  defp dispatch(conn, endpoint, verb, path, params \\ nil) do
    Phoenix.ConnTest.dispatch(conn, endpoint, verb, path, params)
  end

  # -- 1. the crawl --------------------------------------------------------------------

  describe "the crawl" do
    test "from the landing, over a router that mounts everything, every link and form action answers" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterEndpoint
      conn = signed_in(endpoint, account)

      {pages, found, failures} = crawl(conn, endpoint, Samen.WebTest.AccountFooterRouter, starts(account))

      assert failures == [], Enum.join(failures, "\n")
      links = for l <- found, is_binary(l), do: l
      assert length(links) >= @full_links_floor, "the crawl found only #{length(links)} links in #{MapSet.size(pages)} pages"
      assert MapSet.size(pages) >= @full_pages_floor, "only #{MapSet.size(pages)} pages answered 200"
    end

    test "from the landing, over a router that mounts a subset, every link and form action answers" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterSubsetEndpoint
      conn = signed_in(endpoint, account)

      {pages, found, failures} = crawl(conn, endpoint, Samen.WebTest.AccountFooterSubsetRouter, starts(account))

      assert failures == [], Enum.join(failures, "\n")
      links = for l <- found, is_binary(l), do: l
      assert length(links) >= @subset_links_floor, "the crawl found only #{length(links)} links in #{MapSet.size(pages)} pages"
      assert MapSet.size(pages) >= @subset_pages_floor, "only #{MapSet.size(pages)} pages answered 200"
    end

    test "the crawl's checks refuse a dead link, a redirect to sign-in and a truncated walk (the controls for the crawls above)" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterSubsetEndpoint
      conn = signed_in(endpoint, account)
      router = Samen.WebTest.AccountFooterSubsetRouter

      # a CRM page the subset never mounted
      assert status_of(conn, endpoint, "/crm/companies?org=#{account.org.id}") == 404
      {_, _, failures} = crawl(conn, endpoint, router, ["/crm/companies?org=#{account.org.id}"])
      assert [failure] = failures
      assert failure =~ "/crm/companies" and failure =~ "404"

      # a signed-out browser is sent to sign-in: the crawl calls that a failure, not a page
      {_, _, failures} = crawl(build_conn(), endpoint, router, ["/home"])
      assert [failure] = failures
      assert failure =~ "sign-in page"

      # a walk that cannot finish within the cap says so (the cap is forced by a queue longer than it)
      many = for i <- 1..(@page_cap + 5), do: "/home?x=#{i}"
      {_, _, failures} = crawl(conn, endpoint, router, many)
      assert Enum.any?(failures, &(&1 =~ "crawl truncated"))
    end
  end

  # -- 2. both directions ------------------------------------------------------------------

  describe "what a page names, and what the router serves" do
    @surface_hrefs %{
      inbox: "/notifications",
      crm: "/crm/companies",
      billing: "/billing",
      support: "/support",
      marketing: "/marketing/campaigns",
      settings: "/settings",
      automation: "/automation",
      search: "/search"
    }

    defp hrefs_of(html), do: html |> links() |> elem(0) |> Enum.map(&(&1 |> String.split("?") |> hd())) |> MapSet.new()

    test "the subset names no page that is not mounted and has no search box: every mounted surface is linked, on a sidebar page and on the home page" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterSubsetEndpoint
      router = Samen.WebTest.AccountFooterSubsetRouter
      conn = signed_in(endpoint, account)

      # what the router serves, from the router itself (not from the code under test)
      served = for {s, path} <- @surface_hrefs, route?(router, "GET", path), into: MapSet.new(), do: s
      assert MapSet.equal?(served, MapSet.new([:inbox, :billing]))

      for path <- ["/billing?org=#{account.org.id}", "/home?org=#{account.org.id}"] do
        html = live_page(conn, endpoint, path) |> Map.fetch!(:resp_body)
        hrefs = hrefs_of(html)

        for {surface, href} <- @surface_hrefs do
          if surface in served,
            do: assert(href in hrefs, "#{path}: the mounted #{surface} (#{href}) is not linked"),
            else: refute(href in hrefs, "#{path}: links #{href}, which the router does not serve")
        end

        refute html =~ ~s(role="search")
      end
    end

    test "the full router: every surface is linked on a sidebar page and on the home page, with the search box" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterEndpoint
      conn = signed_in(endpoint, account)

      for path <- ["/billing?org=#{account.org.id}", "/home?org=#{account.org.id}"] do
        html = live_page(conn, endpoint, path) |> Map.fetch!(:resp_body)
        hrefs = hrefs_of(html)

        for {surface, href} <- @surface_hrefs, path =~ "/home" or surface != :search,
            do: assert(href in hrefs, "#{path}: #{surface} (#{href}) is not linked")
      end

      assert live_page(conn, endpoint, "/billing?org=#{account.org.id}").resp_body =~ ~s(role="search")
    end
  end

  # -- 3. the route table ---------------------------------------------------------------

  @bare Samen.WebTest.BareRouter

  describe "a redirect chain in the crawl" do
    defp redirect_to(target), do: %{status: 302, resp_headers: [{"location", target}]}
    defp page_200, do: %{status: 200, resp_body: "<html></html>", resp_headers: []}

    test "is followed hop by hop: every hop is checked, a sign-in hop, a dead hop and a loop fail" do
      # two hops to a page: fine
      chain = fn
        "/b" -> redirect_to("/c")
        "/c" -> page_200()
      end

      assert :redirect_ok = follow(chain, redirect_to("/b"), "/a", 0)

      # a hop that lands on sign-in
      assert {:failure, msg} = follow(fn "/b" -> redirect_to("/login?x=1") end, redirect_to("/b"), "/a", 0)
      assert msg =~ "sign-in page"

      # a hop that is dead
      assert {:failure, msg} = follow(fn "/b" -> %{status: 404, resp_headers: []} end, redirect_to("/b"), "/a", 0)
      assert msg =~ "404" and msg =~ "hop"

      # more than three hops
      forever = fn _ -> redirect_to("/b") end
      assert {:failure, msg} = follow(forever, redirect_to("/b"), "/a", 0)
      assert msg =~ "redirect loop"
    end
  end

  describe "the route table (Samen.UI.Routes)" do
    test "an app that mounts its surfaces under /app/... is linked where it really is, the crawl reaches it, the form posts to its sign-out route" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterPrefixEndpoint
      router = Samen.WebTest.AccountFooterPrefixRouter
      conn = signed_in(endpoint, account, "/app")

      assert Samen.UI.Routes.path(Samen.UI.Routes.for(router), :billing) == "/app/billing"
      assert Samen.UI.Routes.for(router).logout == "/app/out"

      home = live_page(conn, endpoint, "/app/home") |> Map.fetch!(:resp_body)
      hrefs = hrefs_of(home)
      assert "/app/billing" in hrefs and "/app/inbox" in hrefs
      refute "/billing" in hrefs or "/notifications" in hrefs

      page = live_page(conn, endpoint, "/app/billing?org=#{account.org.id}") |> Map.fetch!(:resp_body)
      hrefs = hrefs_of(page)
      assert "/app/billing/invoices" in hrefs and "/app/inbox" in hrefs
      refute Enum.any?(hrefs, &(&1 in ["/billing/invoices", "/notifications"]))
      assert page =~ ~s(action="/app/out")

      {pages, _found, failures} = crawl(conn, endpoint, router, ["/app/home", "/app/onboarding?org=#{account.org.id}"])
      assert failures == [], Enum.join(failures, "\n")
      assert Enum.any?(pages, &String.starts_with?(&1, "/app/billing/invoices?"))
    end

    test "a router with no session delete route gives no sign-out form (the footer still says who is signed in)" do
      mount = Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo, labels: %{__principal__: "someone", __router__: @bare})

      assert Samen.UI.Nav.logout_path(mount) == nil
      assert Samen.UI.Nav.surface_links(mount, "org") == []
      html = render_component(&Samen.UI.account_footer/1, mount: mount, org_id: "org")
      assert html =~ "Signed in"
      refute html =~ "sign-out-form"
      refute html =~ "<form"
    end

    test "a render with no router at all fails closed: no groups, no search box, no links, no form" do
      mount = Mount.new(:billing, Samen.WebTest.Billing, Samen.WebTest.Repo, labels: %{__principal__: "someone"})

      assert Samen.UI.Nav.mounted_surfaces(mount) == []
      assert Samen.UI.Nav.surface_links(mount, "org") == []
      assert Samen.UI.Nav.logout_path(mount) == nil
      assert Samen.UI.Nav.logout_path(nil) == nil

      nav = render_component(&Samen.UI.module_nav/1, mount: mount, org_id: "org")
      refute nav =~ ~s(class="grp")
      refute nav =~ "href="

      refute render_component(&Samen.UI.sign_out_form/1, mount: mount) =~ "<form"
      refute render_component(&Samen.UI.account_footer/1, mount: mount, org_id: "org") =~ "<form"
    end

    test "the table is built once per router, however many renders ask, and rebuilt when the router's code changed" do
      router = Samen.WebTest.AccountFooterSubsetRouter
      key = {Samen.UI.Routes, router}
      :persistent_term.erase(key)

      {builds, _} =
        builds(fn ->
          for _ <- 1..3 do
            Samen.UI.Nav.logout_path(router)
            Samen.UI.Nav.surface_links(router, "o")
            Samen.UI.Nav.mounted_surfaces(router)
          end
        end)

      assert builds == 1

      # a table kept for other code of the same router module is rebuilt
      {_md5, table} = :persistent_term.get(key)
      :persistent_term.put(key, {"another-build", table})
      {rebuilds, _} = builds(fn -> Samen.UI.Routes.for(router) end)
      assert rebuilds == 1
      assert {_, ^table} = :persistent_term.get(key)
    end
  end

  defp builds(fun) do
    id = {:routes_build, make_ref()}
    me = self()
    :telemetry.attach(id, [:samen, :ui, :routes, :build], fn _e, _m, _meta, _ -> send(me, :routes_build) end, nil)

    try do
      result = fun.()
      {count_builds(0), result}
    after
      :telemetry.detach(id)
    end
  end

  defp count_builds(n) do
    receive do
      :routes_build -> count_builds(n + 1)
    after
      0 -> n
    end
  end
end
