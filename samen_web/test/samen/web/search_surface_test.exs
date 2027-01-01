defmodule Samen.Web.SearchSurfaceTest.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  scope "/app" do
    samen_files_routes(:files, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo)
    samen_search_routes(:search, Samen.WebTest.Primitives, repo: Samen.WebTest.Repo)
  end
end

defmodule Samen.Web.SearchSurfaceTest do
  @moduledoc """
  WS-E E4.3 — the ⌘K SEARCH surface (`Samen.Web.Search.SearchLive` +
  `Samen.UI.command_palette`; ADR-027; AC-G9-1). Proves the framework page renders the
  KERNEL engine's ranked, org-scoped results through the palette — with ZERO authored
  search LiveViews (the vertical mounts one macro). Rendered via the established
  Endpoint-less harness (`render_live/3`), the SAME code path the mounted route runs.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Files
  alias Samen.Web.Mount
  alias Samen.Web.Plane

  alias Samen.Scopes.Primitives.{File, SearchIndex}

  defp search_mount do
    Mount.new(:search, Samen.WebTest.Primitives, Samen.WebTest.Repo,
      plane: Plane.tenant(),
      labels: %{title: "Test Org"}
    )
  end

  defp register!(org_id, field \\ "filename") do
    SearchIndex
    |> Ash.Changeset.for_create(:create, %{
      resource_name: inspect(File),
      field_name: field,
      vector_column: "wnf_search_vector",
      enabled: true,
      ts_config: "english",
      org_id: org_id
    })
    |> Ash.create!(authorize?: false)
  end

  defp upload!(org_id, filename) do
    root = Path.join(System.tmp_dir!(), "search_surface_#{System.unique_integer([:positive])}")
    on_exit(fn -> Elixir.File.rm_rf!(root) end)

    {:ok, _} =
      Files.upload(
        %{org_id: org_id, actor_id: Ash.UUID.generate()},
        %{filename: filename, content_type: "application/pdf", binary: "x"},
        file_module: File,
        repo: Samen.WebTest.Repo,
        storage_config: %{root: root},
        allowed_content_types: ~w(application/pdf)
      )
  end

  test "the search page renders ranked, org-scoped results through the palette" do
    org = Ash.UUID.generate()
    register!(org)
    upload!(org, "quarterly invoice report.pdf")
    upload!(org, "unrelated meeting notes.pdf")

    html = render_live(Samen.Web.Search.SearchLive, search_mount(), [org, "invoice"])

    # The matching file's display value renders; the non-match does not.
    assert html =~ "quarterly invoice report.pdf"
    refute html =~ "unrelated meeting notes.pdf"
    # The palette shell is present.
    assert html =~ "cmdk"
  end

  describe "where a hit leads" do
    setup do
      org = Ash.UUID.generate()
      register!(org)
      upload!(org, "quarterly invoice report.pdf")
      [hit] = loaded(search_mount(), org).assigns.results
      %{org: org, hit: hit}
    end

    defp loaded(mount, org) do
      Samen.Web.Search.SearchLive.load(Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, samen_mount: mount, samen_acting_as: nil), org, "invoice")
    end

    defp page(mount, org, router) do
      mount = %{mount | labels: Map.put(mount.labels, :__router__, router)}
      render_html(Samen.Web.Search.SearchLive, Map.put(loaded(search_mount(), org).assigns, :samen_mount, mount))
    end

    test "HITLEADS to the page of the record, where the app's router has it, in the same organization", %{org: org, hit: hit} do
      page = page(search_mount(), org, Samen.Web.SearchSurfaceTest.Router)
      assert page =~ ~s(<a href="/app/files/#{hit.id}?org=#{org}" class="cmdk-link">)
      assert page =~ "quarterly invoice report.pdf"
    end

    test "HITPLAIN a hit is text where no page for it is known, and for support, whose pages are others", %{org: org} do
      support = %{search_mount() | plane: Plane.operator(Ash.UUID.generate(), org)}

      for page <- [page(search_mount(), org, nil), page(support, org, Samen.Web.SearchSurfaceTest.Router)] do
        assert page =~ "quarterly invoice report.pdf"
        refute page =~ "cmdk-link"
      end
    end

    test "HITOTHER a page of another namespace is not the page of this record", %{hit: hit} do
      routes = Samen.UI.Routes.for(Samen.Web.SearchSurfaceTest.Router)
      assert Samen.UI.Routes.record_path(routes, hit.resource, "a/b") == "/app/files/a%2Fb"
      assert Samen.UI.Routes.record_path(routes, Samen.Scopes.Chat.ChatThread, hit.id) == nil
    end
  end

  test "the org switcher's return_to is the search page's own path (taken from the URI, not the params map)" do
    org = Ash.UUID.generate()
    mount = search_mount()
    params = %{"org" => org, "q" => "invoice"}

    {:ok, socket} =
      Samen.Web.Search.SearchLive.mount(params, mount_session(mount), %Phoenix.LiveView.Socket{})

    {:noreply, socket} =
      Samen.Web.Search.SearchLive.handle_params(
        params,
        "http://localhost/search?org=#{org}&q=invoice",
        socket
      )

    # It used to be derived from the params MAP by a function that only reads a URI, so
    # it was always nil and switching org from this page lost the way back (issue #73).
    assert socket.assigns.return_to == "/search"
  end

  test "a search from org A never renders org B rows (org-scoped surface)" do
    org_a = Ash.UUID.generate()
    org_b = Ash.UUID.generate()
    register!(org_a)
    register!(org_b)
    upload!(org_a, "shared keyword alpha.pdf")
    upload!(org_b, "shared keyword beta.pdf")

    html = render_live(Samen.Web.Search.SearchLive, search_mount(), [org_a, "shared"])

    assert html =~ "shared keyword alpha.pdf"
    refute html =~ "shared keyword beta.pdf"
  end

  test "an empty term renders the palette with no result rows (fail-closed surface)" do
    org = Ash.UUID.generate()
    register!(org)
    upload!(org, "anything here.pdf")

    html = render_live(Samen.Web.Search.SearchLive, search_mount(), [org, ""])

    assert html =~ "cmdk"
    refute html =~ "anything here.pdf"
  end
end
