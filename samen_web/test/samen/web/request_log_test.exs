defmodule Samen.Web.RequestLogTest do
  @moduledoc "A request whose path carries the secret of a mailed link gets no line in the log; every other request does."
  use ExUnit.Case, async: true

  import Plug.Test

  alias Samen.Web.RequestLog

  defp secret, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  test "RED: the links of a mail are not logged, at whatever path they stand; CONTROL: other requests are" do
    for {_method, path} <- Samen.Web.Addresses.all(), String.contains?(path, ":token"), prefix <- ["", "/an/app"] do
      assert RequestLog.level(conn(:get, prefix <> String.replace(path, ":token", secret()))) == false
    end

    for path <- ["/", "/login", "/reset", "/crm/people/" <> Ash.UUID.generate(), "/webhooks/stripe", "/auth/oidc/google/callback"] do
      assert RequestLog.level(conn(:get, path)) == :info
    end
  end

  test "a secret of an auth mail is long enough to be seen as one, and an id is not" do
    assert byte_size(secret()) >= 40
    assert byte_size(Ash.UUID.generate()) < 40
  end

  test "RED: the generated endpoint and those of the sample apps ask it" do
    root = Path.expand("../../../..", __DIR__)

    for file <- ["samen_core/priv/templates/endpoint_ex.eex", "driftwood/lib/driftwood_web/endpoint.ex", "pawchart/lib/pawchart_web/endpoint.ex"] do
      assert File.read!(Path.join(root, file)) =~ "log: {Samen.Web.RequestLog, :level, []}", file
    end
  end
end
