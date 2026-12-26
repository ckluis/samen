defmodule Driftwood.UnsubscribeRouteTest do
  @moduledoc "The link in a marketing email leads to the page this app mounts, through its real endpoint: the config and the route name one path."
  use Driftwood.DataCase, async: false

  import Plug.Test, only: [conn: 2, conn: 3]

  alias Samen.Marketing.Unsubscribe

  setup do
    start_supervised!(DriftwoodWeb.Endpoint)
    before = Application.fetch_env!(:samen_core, Samen.Delivery.AuthMailer)
    on_exit(fn -> Application.put_env(:samen_core, Samen.Delivery.AuthMailer, before) end)
    Application.put_env(:samen_core, Samen.Delivery.AuthMailer, Keyword.put(before, :base_url, "https://app.example.test"))
  end

  test "opening it asks, and a mail program's POST without a session is taken" do
    claims = %{org_id: Ash.UUID.generate(), kind: :subscriber, person_id: Ash.UUID.generate(), send_id: Ash.UUID.generate()}
    assert {:ok, "https://app.example.test" <> path} = Unsubscribe.link(Samen.Scopes.Marketing, claims)

    page = DriftwoodWeb.Endpoint.call(conn(:get, path), [])
    assert page.status == 200 and page.resp_body =~ "Do you want to stop getting these emails?"

    post = conn(:post, path, "List-Unsubscribe=One-Click") |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
    assert DriftwoodWeb.Endpoint.call(post, []).status == 200
    assert DriftwoodWeb.Endpoint.call(conn(:get, path <> "x"), []).status == 404
  end
end
