defmodule SamenSes.TransportTest do
  @moduledoc "What the vendor is sent for one email: the text, the HTML, the headers and the sender of the send, and no empty field."
  use ExUnit.Case, async: true

  alias Samen.Delivery.Message
  alias SamenSes.{Provider, Transport}

  @headers [{"List-Unsubscribe", "<https://app.example.test/unsubscribe/T>"}, {"List-Unsubscribe-Post", "List-Unsubscribe=One-Click"}]

  # The body made from the very request the provider hands to its transport.
  defp sent(content) do
    test = self()

    config =
      Map.merge(
        %{
          access_key_id: "a",
          secret_access_key: "s",
          region: "eu-west-1",
          from: "mail@host.example",
          resolve_recipient: fn _ -> {:ok, "p@example.test"} end,
          transport: fn request ->
            send(test, {:body, Transport.body(request)})
            {:ok, %{status: 200, body: %{"MessageId" => "m-1"}, headers: %{}}}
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
             "FromEmailAddress" => ~s("Acme" <news@acme.example>),
             "Destination" => %{"ToAddresses" => ["p@example.test"]},
             "Content" => %{
               "Simple" => %{
                 "Subject" => %{"Data" => "News"},
                 "Body" => %{"Text" => %{"Data" => "Hello"}, "Html" => %{"Data" => "<p>Hello</p>"}},
                 "Headers" => for({name, value} <- @headers, do: %{"Name" => name, "Value" => value})
               }
             }
           }
  end

  test "a send without a subject or a text body is {:error, :no_content}: no recipient is resolved and no request is built" do
    test = self()

    config = %{
      access_key_id: "a",
      secret_access_key: "s",
      region: "eu-west-1",
      from: "mail@host.example",
      resolve_recipient: fn _ ->
        send(test, :resolved)
        {:ok, "p@example.test"}
      end,
      transport: fn _request ->
        send(test, :called)
        {:error, :closed}
      end
    }

    message = %Message{send_id: "s1", org_id: "o1", to_subscriber_id: "sub1", template_id: "t1"}
    content = %{subject: "News", text_body: "Hello"}

    for wrong <- [%{}, Map.delete(content, :subject), Map.delete(content, :text_body), %{content | subject: ""}, %{content | text_body: ""}] do
      assert {wrong, Provider.deliver(message, Map.merge(config, wrong))} == {wrong, {:error, :no_content}}
    end

    refute_received :resolved
    refute_received :called

    # CONTROL
    assert Provider.deliver(message, Map.merge(config, content)) == {:error, :closed}
    assert_received :resolved
    assert_received :called
  end

  test "an email without HTML and headers has neither field" do
    assert %{"Content" => %{"Simple" => simple}} = sent(%{subject: "News", text_body: "Hello"})
    assert simple == %{"Subject" => %{"Data" => "News"}, "Body" => %{"Text" => %{"Data" => "Hello"}}}
  end

  test "an empty HTML part and an empty list of headers are left out" do
    for none <- [%{html_body: nil, headers: []}, %{html_body: ""}] do
      assert %{"Content" => %{"Simple" => simple}} = sent(Map.merge(%{subject: "News", text_body: "Hello"}, none))
      assert simple == %{"Subject" => %{"Data" => "News"}, "Body" => %{"Text" => %{"Data" => "Hello"}}}
    end
  end

  test "HTML does not stand in for a text that is missing" do
    message = %Message{send_id: "s1", org_id: "o1", to_subscriber_id: "sub1", template_id: "t1"}

    config = %{
      access_key_id: "k",
      secret_access_key: "s",
      region: "eu-west-1",
      from: "news@acme.example",
      resolve_recipient: fn _id -> {:ok, "p@example.test"} end,
      transport: fn _request -> {:error, :closed} end
    }

    html = %{subject: "News", html_body: "<p>Hello</p>"}
    assert Provider.deliver(message, Map.merge(config, html)) == {:error, :no_content}
    # CONTROL: with a text it goes as far as the provider
    refute Provider.deliver(message, Map.merge(config, Map.put(html, :text_body, "Hello"))) == {:error, :no_content}
  end

  test "a sender's name beyond ASCII is sent as encoded words that give the name back" do
    for name <- [~s(Bäckerei "Süd"), String.duplicate("ü", 60)] do
      from = ~s("#{String.replace(name, ~S("), ~S(\"))}" <news@acme.example>)
      sender = sent(%{subject: "s", text_body: "t", from: from})["FromEmailAddress"]
      assert sender =~ ~r/\A[\x20-\x7E]+ <news@acme\.example>\z/
      words = Regex.scan(~r/=\?UTF-8\?B\?([^?]+)\?=/, sender)
      # RFC 2047: a word is at most 75 characters long and holds whole characters
      for [word, text] <- words, do: assert(byte_size(word) <= 75 and String.valid?(Base.decode64!(text)))
      assert Enum.map_join(words, fn [_, text] -> Base.decode64!(text) end) == name
    end
  end
end
