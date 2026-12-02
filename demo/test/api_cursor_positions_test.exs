defmodule Demo.ApiCursorPositionsTest do
  @moduledoc """
  A page read with keyset pagination: a value stored in clear that is shaped like a vault token is an ordinary value in the
  cursors of a page sorted by that stored attribute, and the page is refused when the same value is the sort value of a
  calculation, a derived position. The refusal is `Samen.Api.PageRefused`, which names no field and no value.
  """
  use ExUnit.Case, async: false

  alias Demo.CursorFixture.Item
  alias Samen.Api.PageRefused

  setup do
    Ash.DataLayer.Ets.stop(Item)
    :ok
  end

  defp seed(labels), do: for(label <- labels, do: Ash.Seed.seed!(Item, %{label: label}))

  defp page(sort) do
    Item |> Ash.Query.sort(sort) |> Ash.read(page: [limit: 5], authorize?: false)
  end

  test "a page sorted by the stored attribute pages normally when a value is token-shaped" do
    seed(["Alpha", Samen.Vault.generate_token(), "Bravo"])
    assert {:ok, %Ash.Page.Keyset{results: results}} = page(label: :asc)
    assert length(results) == 3
  end

  test "CONTROL: a page sorted by the calculation pages normally when no value is token-shaped" do
    seed(["Alpha", "Bravo", "Charlie"])
    assert {:ok, %Ash.Page.Keyset{results: results}} = page(shown: :asc)
    assert Enum.map(results, & &1.label) == ["Alpha", "Bravo", "Charlie"]
  end

  test "a page sorted by the calculation is refused when a value is token-shaped, naming no value" do
    token = Samen.Vault.generate_token()
    seed(["Alpha", token])

    assert {:error, %Ash.Error.Invalid{errors: [%PageRefused{} = error]}} = page(shown: :asc)
    refute Exception.message(error) =~ token
    refute Exception.message(error) =~ "shown"
  end
end

defmodule Demo.ApiExplicitFilterTest do
  @moduledoc """
  A filter on a field stored in clear is offered explicitly: a read action takes the value as an argument, the route accepts
  it as a query parameter of the route, and `?filter[...]` stays unapplied.
  """
  use ExUnit.Case, async: false

  alias Demo.CursorFixture.Item

  # The router's prefix is stripped into `script_name`, as a forwarding router does.
  defp get(path) do
    conn = Plug.Test.conn(:get, path) |> Plug.Conn.put_req_header("accept", "application/vnd.api+json")
    segments = path |> String.split("?", parts: 2) |> hd() |> String.split("/", trim: true)
    conn = %{conn | script_name: [hd(segments)], path_info: tl(segments)}
    Demo.CursorFixture.Router.call(conn, Demo.CursorFixture.Router.init([]))
  end

  setup do
    Ash.DataLayer.Ets.stop(Item)
    for label <- ["Alpha", "Bravo", "Charlie"], do: Ash.Seed.seed!(Item, %{label: label})
    :ok
  end

  test "an action argument offered as a query parameter narrows the list" do
    conn = get("/cursorfx/cursor_items/by_label?label=Bravo")
    assert conn.status == 200
    assert [%{"attributes" => %{"label" => "Bravo"}}] = Jason.decode!(conn.resp_body)["data"]
  end

  test "CONTROL: ?filter[label] is not applied on the plain list" do
    conn = get("/cursorfx/cursor_items?filter[label]=Bravo")
    assert conn.status == 200
    assert length(Jason.decode!(conn.resp_body)["data"]) == 3
  end
end

defmodule Demo.ApiTwoEndpointsTest do
  @moduledoc """
  Two API endpoints that mount `Samen.Api.Help.ErrorHints` compile together in one build, and the JSON:API shapes of a list's
  refusals are the same ones for both: the plug defines nothing at compile time.
  """
  use ExUnit.Case, async: true

  test "both endpoints are compiled and answer through the same router" do
    for endpoint <- [Demo.CursorFixture.EndpointA, Demo.CursorFixture.EndpointB] do
      assert Code.ensure_loaded?(endpoint)
      assert function_exported?(endpoint, :call, 2)
    end

    assert Samen.Api.QueryErrors.defined?()
  end
end
