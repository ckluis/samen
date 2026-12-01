defmodule Demo.ApiKeysetSigningTest do
  @moduledoc """
  JSON:API keyset cursors (`page[after]`) are signed when `config :ash, :keyset_signing_secret` is set (it is, in this app's
  `config/test.exs`, like the other config of the test environment): only a cursor this server issued pages, and a cursor changed
  after it was issued, or one without a signature, is refused with the API's normal client error (4xx), never a server error.

  ## Anti-tautology posture

  The positive control pages with a server-issued cursor over a dataset larger than one page and requires the second page to be
  disjoint, so "refused" below cannot mean "the route rejects every cursor". Both refusals are paired with it.
  """
  use Demo.ApiCase, async: false

  setup do
    org = mk_org("KeysetOrg")
    contacts = for i <- 1..12, do: mk_contact(org.id, %{display_name: "K#{i}"})
    {raw, _key} = mk_api_key(org.id, plane: :tenant)
    {:ok, key: raw, contacts: contacts}
  end

  defp after_cursor(conn) do
    assert conn.status == 200
    next = json(conn)["links"]["next"]
    assert next, "a 12-row set paged 5 at a time must have a next link"
    URI.parse(next).query |> URI.decode_query() |> Map.fetch!("page[after]")
  end

  defp page(key, cursor), do: api_get("/contacts?page[limit]=5&page[after]=#{URI.encode_www_form(cursor)}", key)

  defp decode(cursor) do
    case Base.decode64(cursor) do
      {:ok, bin} -> bin
      :error -> Base.url_decode64!(cursor, padding: false)
    end
  end

  test "CONTROL: a cursor the server issued advances to a disjoint page", %{key: key} do
    first = api_get("/contacts?page[limit]=5", key)
    ids1 = Enum.map(json(first)["data"], & &1["id"])
    second = page(key, after_cursor(first))

    assert second.status == 200
    ids2 = Enum.map(json(second)["data"], & &1["id"])
    assert length(ids2) == 5 and ids1 -- ids2 == ids1
  end

  test "RED: a cursor changed after it was issued is refused with a client error", %{key: key} do
    cursor = api_get("/contacts?page[limit]=5", key) |> after_cursor()
    bin = decode(cursor)

    # change ONE byte that keeps the cursor well formed when it is unsigned (a digit becomes the neighbouring digit), so the
    # only thing that can refuse it is the signature
    at = Enum.find(2..(byte_size(bin) - 1), fn i -> :binary.at(bin, i) in ?0..?8 end)
    <<head::binary-size(^at), byte, rest::binary>> = bin
    flipped = <<head::binary, byte + 1, rest::binary>>

    conn = page(key, Base.encode64(flipped))
    assert conn.status in 400..499, "a changed cursor answered #{conn.status}: #{String.slice(conn.resp_body, 0, 200)}"
  end

  test "RED: a cursor without a signature is refused with a client error",
       %{key: key, contacts: contacts} do
    unsigned = Base.encode64(Jason.encode!([hd(contacts).id]))

    conn = page(key, unsigned)
    assert conn.status in 400..499, "a cursor without a signature answered #{conn.status}: #{String.slice(conn.resp_body, 0, 200)}"
  end
end
