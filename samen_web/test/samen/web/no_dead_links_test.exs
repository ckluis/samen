defmodule Samen.Web.NoDeadLinksTest do
  @moduledoc """
  A sidebar names only pages that exist, and the search box is there only when search is mounted
  (`Samen.UI.mounted_surfaces/1`, the `:surfaces` label of the host's `@current_org_labels`):

    1. CRAWL: signed in, starting from the landing, every internal link and form action of every page reached answers
       neither 404 nor 500, over a router that mounts everything (the control: a crawl that finds nothing proves nothing,
       so a floor on the number of links found is asserted) and over a router that mounts a SUBSET, labelled as a
       generated app's router labels it;
    2. the subset's billing page names no CRM, support, marketing or automation page and has no search box, and the
       same page on the full router has all of them (the positive control);
    3. a dead link IS detected: the CRM page the subset never mounted answers 404, and the crawl's check refuses it.

  A form action that is a POST is checked against the router (it exists, for that verb) rather than posted: posting
  `/logout` would end the very session the crawl is walking with.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest, except: [dispatch: 4, dispatch: 5]

  alias Samen.Identity.Register
  alias Samen.Web.Mount
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.SecurityHost

  @password "correct horse battery staple"
  # N: what the crawls found when this test was written (31 distinct internal links over the full router, 7 over the
  # subset); the floors sit just under, so a page that stops rendering its nav fails the test and growth does not.
  @full_links_floor 28
  @subset_links_floor 6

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

  defp route?(router, verb, path) do
    uri = URI.parse(path)
    Phoenix.Router.route_info(router, verb, uri.path || "/", "localhost") != :error
  end

  # Walk the pages reachable from `start`: GET every internal link (a redirect is followed once, to a page of the same
  # host), check every form action against the router. Returns `{pages, links, failures}`.
  defp crawl(conn, endpoint, router, start) do
    walk(conn, endpoint, router, [start], MapSet.new(), MapSet.new(), [], 0)
  end

  defp walk(_c, _e, _r, [], seen, found, failures, _n), do: {seen, found, failures}
  defp walk(_c, _e, _r, _queue, seen, found, failures, n) when n >= 150, do: {seen, found, failures}

  defp walk(conn, endpoint, router, [path | rest], seen, found, failures, n) do
    if MapSet.member?(seen, path) do
      walk(conn, endpoint, router, rest, seen, found, failures, n)
    else
      seen = MapSet.put(seen, path)

      case status_of(conn, endpoint, path) do
        200 ->
          r = live_page(conn, endpoint, path)
          {hrefs, forms} = links(r.resp_body)

          form_failures =
            for {method, action} <- forms, not route?(router, String.upcase(method), action), do: "form #{method} #{action} on #{path}: no route"

          found = Enum.reduce(hrefs ++ Enum.map(forms, &elem(&1, 1)), found, &MapSet.put(&2, &1))
          walk(conn, endpoint, router, rest ++ hrefs, seen, found, failures ++ form_failures, n + 1)

        status when status in [301, 302, 303] ->
          walk(conn, endpoint, router, rest, seen, MapSet.put(found, path), failures, n + 1)

        status ->
          walk(conn, endpoint, router, rest, seen, found, failures ++ ["GET #{path} -> #{inspect(status)}"], n + 1)
      end
    end
  end

  # `Phoenix.ConnTest.get/post` need the module attribute `@endpoint`; the two endpoints are chosen per call here.
  defp dispatch(conn, endpoint, verb, path, params \\ nil) do
    Phoenix.ConnTest.dispatch(conn, endpoint, verb, path, params)
  end

  # -- 1. the crawl --------------------------------------------------------------------

  describe "the crawl" do
    test "every link and form action reached from the landing, over a router that mounts everything, answers" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterEndpoint
      conn = signed_in(endpoint, account)

      {pages, found, failures} = crawl(conn, endpoint, Samen.WebTest.AccountFooterRouter, "/billing?org=#{account.org.id}")

      assert failures == [], Enum.join(failures, "\n")
      assert MapSet.size(found) >= @full_links_floor, "the crawl found only #{MapSet.size(found)} links in #{MapSet.size(pages)} pages"
      assert MapSet.size(pages) >= 25
    end

    test "every link and form action reached over a router that mounts a subset, labelled as a generated app's is, answers" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterSubsetEndpoint
      conn = signed_in(endpoint, account)

      {pages, found, failures} = crawl(conn, endpoint, Samen.WebTest.AccountFooterSubsetRouter, "/billing?org=#{account.org.id}")

      assert failures == [], Enum.join(failures, "\n")
      assert MapSet.size(found) >= @subset_links_floor, "the crawl found only #{MapSet.size(found)} links in #{MapSet.size(pages)} pages"
      assert MapSet.size(pages) >= 5
    end

    test "the crawl's check refuses a dead link (the control for the two crawls above)" do
      account = onboarded!()
      endpoint = Samen.WebTest.AccountFooterSubsetEndpoint
      conn = signed_in(endpoint, account)

      # a CRM page the subset never mounted
      assert status_of(conn, endpoint, "/crm/companies?org=#{account.org.id}") == 404

      {_, _, failures} = crawl(conn, endpoint, Samen.WebTest.AccountFooterSubsetRouter, "/crm/companies?org=#{account.org.id}")
      assert [failure] = failures
      assert failure =~ "/crm/companies" and failure =~ "404"
    end
  end

  # -- 2. the subset's sidebar names only what is mounted --------------------------------

  describe "a sidebar of an app that mounts a subset" do
    test "names no page that is not mounted and has no search box; the full router's names them all" do
      account = onboarded!()

      subset = Samen.WebTest.AccountFooterSubsetEndpoint
      sub_html = signed_in(subset, account) |> live_page(subset, "/billing?org=#{account.org.id}") |> Map.fetch!(:resp_body)

      full = Samen.WebTest.AccountFooterEndpoint
      full_html = signed_in(full, account) |> live_page(full, "/billing?org=#{account.org.id}") |> Map.fetch!(:resp_body)

      for group <- ["CRM", "Support", "Marketing"] do
        refute sub_html =~ ~s(<div class="grp">#{group}</div>), "the subset's sidebar names the #{group} group"
        assert full_html =~ ~s(<div class="grp">#{group}</div>), "the full sidebar lost its #{group} group"
      end

      assert full_html =~ ~s(href="/automation?org=#{account.org.id}")

      for path <- ["/crm/", "/support", "/marketing", "/automation", "/search"] do
        refute sub_html =~ ~s(href="#{path}), "the subset's sidebar links #{path}"
      end

      # mounted: still there
      assert sub_html =~ ~s(href="/billing/invoices?org=#{account.org.id}")
      assert sub_html =~ ~s(href="/notifications?org=#{account.org.id}")

      # the search box: only where search is mounted
      refute sub_html =~ ~s(role="search")
      assert full_html =~ ~s(role="search")
    end
  end
end
