defmodule Demo.ApiKeysetJsonCodecTest do
  @moduledoc """
  A production build without `config/runtime.exs` has no `:keyset_signing_secret`, so its keyset cursors use Ash's JSON codec. The
  test environment has the key, so every other test here exercises the signed codec; this module runs with the key UNSET for each of
  its tests (the application env is restored afterwards, and the module is `async: false`, so it never overlaps a test that needs
  the key) and pages the real `/api/v1/contacts` route with server-issued cursors on every sort the API allows for these fields.

  Paging forward and back must visit the same rows as one large read, and a cursor that is not one the server issued must get the
  API's normal client error (4xx), never a server error.
  """
  use Demo.ApiCase, async: false

  @total 11
  @sorts ["id", "-id", "display_name", "-display_name", "active", "-active", "display_name,-active", "-active,id"]

  setup do
    previous = Application.fetch_env(:ash, :keyset_signing_secret)
    Application.delete_env(:ash, :keyset_signing_secret)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ash, :keyset_signing_secret, value)
        :error -> Application.delete_env(:ash, :keyset_signing_secret)
      end
    end)

    org = mk_org("JsonCodecOrg")
    for i <- 1..@total, do: mk_contact(org.id, %{display_name: "J#{String.pad_leading("#{i}", 2, "0")}"})
    {raw, _key} = mk_api_key(org.id, plane: :tenant)
    {:ok, key: raw}
  end

  defp query(link), do: link |> URI.parse() |> Map.fetch!(:query)

  defp ids(conn), do: Enum.map(json(conn)["data"], & &1["id"])

  defp get_link(key, link), do: api_get("/contacts?" <> query(link), key)

  test "CONTROL: the key is unset in this test, and set again for the next one", %{key: _key} do
    assert Application.fetch_env(:ash, :keyset_signing_secret) == :error
  end

  for sort <- @sorts do
    test "paging forward and back with server-issued cursors is consistent on sort=#{sort}", %{key: key} do
      sort = unquote(sort)
      all = api_get("/contacts?page[limit]=100&sort=#{sort}", key)
      assert all.status == 200, "sort=#{sort} answered #{all.status}: #{String.slice(all.resp_body, 0, 300)}"
      everything = ids(all)
      assert length(everything) == @total

      p1 = api_get("/contacts?page[limit]=4&sort=#{sort}", key)
      assert p1.status == 200
      cursor = json(p1)["links"]["next"] |> query() |> URI.decode_query() |> Map.fetch!("page[after]")
      assert {:ok, <<"[", _::binary>>} = Base.decode64(cursor), "without a key the cursor is the JSON form"
      p2 = get_link(key, json(p1)["links"]["next"])
      assert p2.status == 200
      p3 = get_link(key, json(p2)["links"]["next"])
      assert p3.status == 200
      assert ids(p1) ++ ids(p2) ++ ids(p3) == everything

      back = json(p3)["links"]["prev"]
      assert back, "a page past the first must link back"
      back_conn = get_link(key, back)
      assert back_conn.status == 200
      assert ids(back_conn) == ids(p2), "going back from page 3 must return page 2"
    end
  end

  test "a cursor that is not one the server issued gets a client error, not a server error", %{key: key} do
    for bad <- ["not-a-cursor", Base.encode64("{"), Base.encode64(~s({"a":1})), Base.encode64(~s(["not-a-uuid"])), "", "%"] do
      conn = api_get("/contacts?page[limit]=4&page[after]=#{URI.encode_www_form(bad)}", key)
      assert conn.status in 400..499, "cursor #{inspect(bad)} answered #{conn.status}: #{String.slice(conn.resp_body, 0, 200)}"
    end
  end
end
