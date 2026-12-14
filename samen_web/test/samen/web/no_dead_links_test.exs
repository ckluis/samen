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

  alias Samen.Identity.Register
  alias Samen.Web.Mount
  alias Samen.WebTest.Operator, as: Op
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

    mods = %{org: Op.Org, credential: Op.Credential, user: Op.User, membership: Op.Membership, auth_token: Op.AuthToken, repo: Samen.WebTest.Repo}
    {:ok, result} = Register.register(attrs, mods)
    Samen.WebTest.SpineAccounts.confirm!(result)

    scope = %Samen.Scope{
      actor: %{id: result.user.id, org_id: result.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    {:ok, _org} = Samen.Web.Onboarding.complete!(Mount.new(:settings, Op, Samen.WebTest.Repo), scope, result.org.id)
    Map.put(result, :email, attrs.email)
  end

  defp signed_in(endpoint, account) do
    conn =
      build_conn()
      |> dispatch(endpoint, :post, "/login", %{"login" => %{"email" => account.email, "password" => @password}})

    assert redirected_to(conn) == "/home"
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

  # What a fetched link answered: a 200 page, a redirect whose target answers (followed once), or a failure.
  defp fetch(conn, endpoint, r, path) do
    cond do
      r.status == 200 ->
        {:page, r.resp_body}

      r.status in [301, 302, 303] ->
        target = hd(Plug.Conn.get_resp_header(r, "location"))

        cond do
          String.starts_with?(target, "/login") -> {:failure, "GET #{path} -> redirect to the sign-in page (#{target})"}
          not String.starts_with?(target, "/") -> {:failure, "GET #{path} -> redirect off site (#{target})"}
          true ->
            t = dispatch(conn, endpoint, :get, target)
            if t.status in [200, 301, 302, 303], do: :redirect_ok, else: {:failure, "GET #{path} -> redirect to #{target} -> #{t.status}"}
        end

      true ->
        {:failure, "GET #{path} -> #{r.status}"}
    end
  end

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
end
