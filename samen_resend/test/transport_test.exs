defmodule SamenResend.TransportTest do
  @moduledoc "What the vendor is sent for one email: the text, the HTML, the headers and the sender of the send, and no empty field."
  use ExUnit.Case, async: true

  alias Samen.Delivery.Message
  alias SamenResend.{Provider, Transport}

  @headers [{"List-Unsubscribe", "<https://app.example.test/unsubscribe/T>"}, {"List-Unsubscribe-Post", "List-Unsubscribe=One-Click"}]

  # The body made from the very request the provider hands to its transport.
  defp sent(content) do
    test = self()

    config =
      Map.merge(
        %{
          api_key: "k",
          from: "mail@host.example",
          resolve_recipient: fn _ -> {:ok, "p@example.test"} end,
          transport: fn request ->
            send(test, {:body, Transport.body(request)})
            {:ok, %{status: 200, body: %{"id" => "m-1"}, headers: %{}}}
          end
        },
        content
      )

    message = %Message{send_id: "s1", org_id: "o1", to_subscriber_id: "sub1", template_id: "t1"}
    assert {:ok, %{provider_message_id: "m-1"}} = Provider.deliver(message, config)
    assert_received {:body, body}
    body
  end

  test "text, HTML, headers and sender are the send's" do
    assert sent(%{subject: "News", text_body: "Hello", html_body: "<p>Hello</p>", headers: @headers, from: ~s("Acme" <news@acme.example>)}) == %{
             "from" => ~s("Acme" <news@acme.example>),
             "to" => ["p@example.test"],
             "subject" => "News",
             "text" => "Hello",
             "html" => "<p>Hello</p>",
             "headers" => Map.new(@headers)
           }
  end

  test "an email without HTML and headers has neither field" do
    assert sent(%{subject: "News", text_body: "Hello"}) == %{"from" => "mail@host.example", "to" => ["p@example.test"], "subject" => "News", "text" => "Hello"}
  end
end
