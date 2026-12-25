defmodule SamenPostmark.DeliverContentTest do
  @moduledoc """
  `SamenPostmark.Provider.deliver/2` mails what the send carries, or nothing: the rendered subject, text body and
  HTML body reach the request as sent; a send without a subject or a text body is `{:error, :no_content}` and builds
  no request; an error answer or a failing transport is returned as an allowlist (status and error code, or a reason atom), with
  neither the recipient, nor the server token, nor a body (so not the sign-up code or link) in the term, and nothing is
  logged.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Delivery.Message
  alias SamenPostmark.Provider

  @recipient "registered-person@example.test"
  @token "server-token-do-not-log"
  @code "482913"
  @link "https://app.example.test/verify/LINKTOKEN123"
  @text "Your code is #{@code}\n#{@link}"
  @html "<p>Your code is <b>#{@code}</b></p><a href=\"#{@link}\">Confirm</a>"

  defp message, do: %Message{send_id: "s1", org_id: "o1", to_subscriber_id: "sub1", template_id: "email_verify"}

  defp config(extra \\ %{}) do
    send_to = self()

    Map.merge(
      %{
        server_token: @token,
        from: "sender@example.test",
        subject: "Verify your email address",
        text_body: @text,
        html_body: @html,
        resolve_recipient: fn _ -> {:ok, @recipient} end,
        transport: fn request ->
          send(send_to, {:request, request})
          {:ok, %{status: 200, body: %{"ErrorCode" => 0, "MessageID" => "pm-1"}}}
        end
      },
      extra
    )
  end

  setup do
    prev = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: prev) end)
  end

  test "the sender and the headers of the send reach the request; without headers the field is left out" do
    headers = [{"List-Unsubscribe", "<https://app.example.test/unsubscribe/T>"}, {"List-Unsubscribe-Post", "List-Unsubscribe=One-Click"}]
    assert {:ok, _} = Provider.deliver(message(), config(%{headers: headers, from: ~s("Acme" <news@acme.example>)}))
    assert_received {:request, %{body: body}}
    assert body["From"] == ~s("Acme" <news@acme.example>)

    assert body["Headers"] == [
             %{"Name" => "List-Unsubscribe", "Value" => "<https://app.example.test/unsubscribe/T>"},
             %{"Name" => "List-Unsubscribe-Post", "Value" => "List-Unsubscribe=One-Click"}
           ]

    assert {:ok, _} = Provider.deliver(message(), config())
    assert_received {:request, %{body: body}}
    refute Map.has_key?(body, "Headers")
  end

  test "the request carries the rendered subject, text body, HTML body and the resolved recipient" do
    assert {:ok, %{provider_message_id: "pm-1"}} = Provider.deliver(message(), config())

    assert_received {:request, %{server_token: @token, body: body}}
    assert body["To"] == @recipient
    assert body["From"] == "sender@example.test"
    assert body["Subject"] == "Verify your email address"
    assert body["TextBody"] == @text
    assert body["HtmlBody"] == @html
  end

  test "a send without an HTML body sends no HtmlBody and no placeholder" do
    assert {:ok, _} = Provider.deliver(message(), config() |> Map.delete(:html_body))

    assert_received {:request, %{body: body}}
    refute Map.has_key?(body, "HtmlBody")
    refute inspect(body) =~ "rendering pending"
  end

  for {name, drop} <- [{"no subject", :subject}, {"no text body", :text_body}, {"neither", :both}] do
    test "a send with #{name} is {:error, :no_content}, resolves no recipient and builds no request" do
      send_to = self()

      base =
        case unquote(drop) do
          :both -> config() |> Map.drop([:subject, :text_body])
          key -> config() |> Map.delete(key)
        end

      cfg =
        Map.put(base, :resolve_recipient, fn _ ->
          send(send_to, :resolved)
          {:ok, @recipient}
        end)

      assert {:error, :no_content} = Provider.deliver(message(), cfg)
      refute_received :resolved
      refute_received {:request, _}
    end
  end

  test "an empty subject or text body is no content" do
    assert {:error, :no_content} = Provider.deliver(message(), config(%{subject: ""}))
    assert {:error, :no_content} = Provider.deliver(message(), config(%{text_body: ""}))
  end

  test "an unconfigured provider and a missing resolver keep their own answers" do
    assert {:error, :not_configured} = Provider.deliver(message(), %{})
    assert {:error, :not_implemented} = Provider.deliver(message(), config() |> Map.delete(:resolve_recipient))
  end

  describe "error answers are an allowlist and the logs hold no recipient, token or body" do
    defp assert_clean(result, log) do
      text = inspect(result) <> log

      for secret <- [@recipient, @token, @code, "LINKTOKEN123", @text, @html, "Found inactive addresses", "upstream"] do
        refute text =~ secret, "#{inspect(secret)} leaked into #{text}"
      end
    end

    test "a 422 answer that echoes the recipient and the request is its status and error code only" do
      transport = fn request ->
        {:ok,
         %{
           status: 422,
           body: %{
             "ErrorCode" => 406,
             "Message" => "You tried to send to a recipient that has been marked as inactive. Found inactive addresses: #{@recipient}.",
             "Echo" => request.body
           }
         }}
      end

      {result, log} = with_log(fn -> Provider.deliver(message(), config(%{transport: transport})) end)

      assert result == {:error, {:postmark_error, 422, 406}}
      assert_clean(result, log)
    end

    test "a 500 answer with an unexpected body is its status only" do
      transport = fn request ->
        {:ok, %{status: 500, body: %{"upstream" => "failed for #{request.body["To"]} with #{request.server_token}"}}}
      end

      {result, log} = with_log(fn -> Provider.deliver(message(), config(%{transport: transport})) end)

      assert result == {:error, {:unexpected_response, 500}}
      assert_clean(result, log)
    end

    test "a failing transport whose error carries the request is its reason's atom only" do
      transport = fn request -> {:error, %{reason: :timeout, request: request}} end

      {result, log} = with_log(fn -> Provider.deliver(message(), config(%{transport: transport})) end)

      assert result == {:error, {:transport, :timeout}}
      assert_clean(result, log)
    end

    test "a transport error of another shape is unknown, a bare atom is itself" do
      assert {:error, {:transport, :unknown}} = Provider.deliver(message(), config(%{transport: fn _ -> {:error, {:weird, @recipient}} end}))
      assert {:error, {:transport, :timeout}} = Provider.deliver(message(), config(%{transport: fn _ -> {:error, :timeout} end}))
    end

    test "a recipient resolver's unexpected answer carries no value" do
      result = Provider.deliver(message(), config(%{resolve_recipient: fn _ -> {:ok, 42} end}))
      assert result == {:error, :invalid_resolve_recipient_result}

      result = Provider.deliver(message(), config(%{resolve_recipient: fn _ -> {:error, "text with #{@recipient}"} end}))
      assert result == {:error, :invalid_resolve_recipient_result}

      assert {:error, :recipient_unresolved} = Provider.deliver(message(), config(%{resolve_recipient: fn _ -> {:error, :recipient_unresolved} end}))
    end

    test "a successful send logs nothing" do
      {result, log} = with_log(fn -> Provider.deliver(message(), config()) end)

      assert {:ok, _} = result
      assert log == ""
    end

    test "a throttle answer is a throttle" do
      transport = fn _ -> {:ok, %{status: 429, body: %{"ErrorCode" => 429, "Message" => "slow down"}, headers: %{}}} end

      assert {:error, {:throttled, seconds}} = Provider.deliver(message(), config(%{transport: transport}))
      assert is_integer(seconds)
    end
  end
end
