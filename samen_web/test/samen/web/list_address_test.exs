defmodule Samen.Web.ListAddressTest do
  @moduledoc """
  A list keeps its filter, its order and its archive switch in the address of its page (`Samen.Web.ListLive`): driven through the endpoint, as a
  browser does it. The page comes by a request, its channel is opened with the tokens of that page, and the patches it sends are read.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  require Phoenix.ChannelTest

  alias Phoenix.Socket.{Message, Reply}
  alias Samen.WebTest.{Crowd, SecurityHost, Seeds}

  @endpoint Samen.WebTest.SecurityEndpoint

  setup do
    was = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    on_exit(fn -> if is_nil(was), do: Application.delete_env(SecurityHost.otp_app(), :auth_required?), else: Application.put_env(SecurityHost.otp_app(), :auth_required?, was) end)
    SecurityHost.disarm!()
    org = Seeds.seed_all().org_id
    for name <- ~w(Alder Birch Cedar), do: company!(org, name)
    %{org: org, path: "/crm/companies?org=#{org}"}
  end

  defp company!(org, name), do: Samen.Scopes.Crm.Company |> Ash.Changeset.for_create(:create, %{org_id: org, name: name}, authorize?: false) |> Ash.create!()

  defp html(path), do: build_conn() |> get(path) |> html_response(200)

  # the names of the three in the order the page has them
  defp names(html), do: ~r/Alder|Birch|Cedar/ |> Regex.scan(html) |> List.flatten() |> Enum.uniq()

  # the open page: its channel, as the browser joins it
  defp join(path), do: join(path, html(path))

  defp join(path, html) do
    [_, id] = Regex.run(~r/id="(phx-[^"]+)"/, html)
    [token, static] = for name <- ["session", "static"], do: Regex.run(~r/data-phx-#{name}="([^"]+)"/, html) |> Enum.at(1)
    params = %{"session" => token, "static" => static, "url" => "http://localhost" <> path, "params" => %{"_mounts" => 0}}
    {:ok, socket} = Phoenix.ChannelTest.connect(Phoenix.LiveView.Socket, %{}, connect_info: %{session: %{}})
    topic = "lv:" <> id
    message = %Message{event: "phx_join", topic: topic, payload: params, ref: "1", join_ref: "1"}
    {:ok, supervisor} = start_supervised({DynamicSupervisor, []}, id: make_ref())
    starter = fn _socket, _from, spec -> DynamicSupervisor.start_child(supervisor, %{spec | restart: :temporary}) end
    {:ok, %{rendered: rendered}, pid} = Phoenix.Channel.Server.join(%{socket | transport_pid: self()}, Phoenix.LiveView.Channel, message, starter: starter)
    %{pid: pid, topic: topic, rendered: inspect(rendered, limit: :infinity, printable_limit: :infinity)}
  end

  defp click(page, event, value), do: send!(page, "event", %{"type" => "click", "event" => event, "value" => value})
  defp typed(page, text), do: send!(page, "event", %{"type" => "form", "event" => "filter", "value" => URI.encode_query(filter: text)})

  # what the page answers, and where it sends the address, if it does
  defp send!(page, event, payload) do
    ref = to_string(System.unique_integer([:positive]))
    send(page.pid, %Message{event: event, topic: page.topic, payload: payload, ref: ref, join_ref: "1"})
    assert_receive %Reply{ref: ^ref, status: :ok, payload: answer}, 5_000
    socket = :sys.get_state(page.pid).socket

    patch =
      receive do
        %Message{event: "live_patch", payload: payload} -> payload
      after
        0 -> answer[:live_patch]
      end

    %{patch: patch, socket: socket, names: Enum.map(socket.assigns.page.items, &Map.get(&1, :name)) |> Enum.filter(&(&1 in ~w(Alder Birch Cedar)))}
  end

  defp query(%{patch: %{to: to}}), do: URI.decode_query(URI.parse(to).query)

  test "the page starts as its address says, and as its view says without one", %{path: path} do
    assert names(html(path)) == ~w(Alder Birch Cedar)
    assert names(html(path <> "&sort=name&dir=desc")) == ~w(Cedar Birch Alder)
    filtered = html(path <> "&filter=Birch")
    assert names(filtered) == ~w(Birch)
    assert filtered =~ ~r/name="filter"[^>]*value="Birch"|value="Birch"[^>]*name="filter"/
  end

  test "what the address may not ask for is ignored", %{path: path} do
    for asked <- ["sort=org_id&dir=desc", "sort=no_such_field", "sort[]=name", "filter[a]=Birch", "dir=desc", "archived=yes"],
        do: assert(names(html(path <> "&" <> asked)) == ~w(Alder Birch Cedar), asked)
  end

  test "a filter, an order and the archive switch go to the address, in place of the one before, with the rest of it", %{org: org, path: path} do
    page = join(path <> "&other=1")
    birch = typed(page, "Birch")
    assert birch.names == ~w(Birch)
    assert birch.patch.kind == :replace or birch.patch.kind == "replace"
    assert query(birch) == %{"org" => org, "other" => "1", "filter" => "Birch"}

    assert query(click(page, "sort", %{"field" => "name"})) == %{"org" => org, "other" => "1", "filter" => "Birch", "sort" => "name", "dir" => "desc"}
    assert %{"archived" => "1"} = query(click(page, "toggle_archived", %{}))

    # back to what the page starts with, and nothing of it is left in the address
    click(page, "toggle_archived", %{})
    click(page, "sort", %{"field" => "name"})
    plain = typed(page, "")
    assert plain.names == ~w(Alder Birch Cedar)
    assert query(plain) == %{"org" => org, "other" => "1"}
  end

  test "the list is read once for a change, not again for its new address", %{path: path} do
    page = join(path)
    {changed, statements} = Crowd.statements(fn -> typed(page, "Cedar") end)
    assert changed.names == ~w(Cedar)
    assert Enum.count(statements, &(&1 =~ "cmp_company" or &1 =~ ~r/FROM "[^"]*compan/)) == 1, inspect(statements)
    # where "Check again" goes is the new address
    assert changed.socket.assigns.acting_uri =~ "filter=Cedar"
  end

  test "a long text filters and stays out of the address; choosing a row changes no address", %{path: path} do
    page = join(path)
    assert %{names: [], patch: nil} = typed(page, String.duplicate("x", 201))
    typed(page, "")
    assert %{patch: nil} = click(page, "select", %{"id" => Ash.UUID.generate()})
  end

  test "another address of the open page is followed, and a record that was made leaves the list as it was", %{org: org, path: path} do
    page = join(path <> "&filter=Birch")
    there = send!(page, "live_patch", %{"url" => "http://localhost" <> path <> "&filter=Cedar"})
    assert there.names == ~w(Cedar)

    company!(org, "Cedar")
    click(page, "new_company", %{})
    saved = send!(page, "event", %{"type" => "form", "event" => "save_new", "value" => URI.encode_query(%{"form[name]" => "Dogwood"})})
    assert saved.names == ~w(Cedar Cedar)
    assert saved.socket.assigns.list_state.filter == "Cedar"
  end

  test "what one address read for its request is not shown to the connection of another", %{path: path} do
    # the same browser: the page it got for the one address opens its connection at the other
    page = join(path <> "&filter=Birch", html(path <> "&filter=Alder"))
    assert page.rendered =~ "Birch"
    refute page.rendered =~ "Alder"
  end

  test "a choice is in the address too", %{org: org} do
    page = join("/support?org=#{org}")
    chosen = click(page, "choose", %{"only" => %{"status" => "closed"}})
    assert query(chosen) == %{"org" => org, "only_status" => "closed"}
    assert html("/support?org=#{org}&only_status=closed") =~ ~r/<option value="closed" selected/
    assert query(click(page, "clear_filters", %{})) == %{"org" => org}
  end

  test "the term of a search goes to the address, in place of the one before, and an empty one leaves it", %{org: org} do
    search = fn socket, q -> Samen.Web.Search.SearchLive.handle_event("search", %{"q" => q}, socket) |> elem(1) end
    page = fn uri -> %Phoenix.LiveView.Socket{router: Samen.WebTest.SecurityRouter} |> Phoenix.Component.assign(samen_mount: build_mount(:search), org_id: org, q: "old", acting_uri: uri) end

    assert {:live, :patch, %{to: to, kind: :replace}} = search.(page.("http://localhost/search?org=#{org}&q=old"), "a & b").redirected
    assert URI.decode_query(URI.parse(to).query) == %{"org" => org, "q" => "a & b"}
    assert {:live, :patch, %{to: "/search"}} = search.(page.("http://localhost/search?q=old"), "").redirected

    # inside another page there is no address: it searches where it is
    inside = search.(%{page.(nil) | router: nil}, "nothing like it")
    assert {inside.redirected, inside.assigns.q} == {nil, "nothing like it"}
  end
end
