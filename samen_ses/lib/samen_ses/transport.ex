defmodule SamenSes.Transport do
  @moduledoc """
  Default (real) HTTP transport for `SamenSes.Provider.deliver/2` — a SigV4-
  signed `Req` POST to the SESv2 `SendEmail` REST endpoint
  (`POST /v2/email/outbound-emails`).

  `SamenSes.Provider.deliver/2` accepts an injectable `config[:transport]` (an
  arity-1 function `request_map -> {:ok, response_map} | {:error, term()}`)
  that, when present, REPLACES this module — the fixture/conformance harness
  (and any other hermetic test) supplies a fake transport there so `mix test`
  NEVER touches the network (ADR-038 §7.1 lane 0). This module is exercised
  for real only by the operator-gated `SAMEN_ESP_LIVE=1` live-smoke lane
  (`mix samen.smoke.ses`, ADR-038 §7.1 lane 2).
  """

  @doc """
  `request` is `%{access_key_id:, secret_access_key:, region:, from:,
  to_email:, subject:, text_body:, html_body:, headers:, session_token: (optional)}`. Returns
  `{:ok, %{status: integer(), body: map() | binary(), headers: map()}}` or
  `{:error, reason}` on a transport-level failure.

  `:headers` is carried (T170) so `SamenSes.Provider` can read `Retry-After` off a
  throttle response and turn it into a `{:throttled, seconds}` snooze instead of a
  burned Oban attempt. A fake transport that omits `:headers` still works — the
  provider defaults it to `%{}`.
  """
  @spec live(map()) :: {:ok, map()} | {:error, term()}
  def live(%{
        access_key_id: access_key_id,
        secret_access_key: secret_access_key,
        region: region,
        from: _,
        to_email: _
      } = request) do
    host = "email.#{region}.amazonaws.com"
    url = "https://#{host}/v2/email/outbound-emails"

    body = request |> body() |> Jason.encode!()

    base_headers = [{"content-type", "application/json"}, {"host", host}]

    headers =
      base_headers
      |> maybe_add_session_token(Map.get(request, :session_token))

    signed_headers =
      :aws_signature.sign_v4(
        access_key_id,
        secret_access_key,
        region,
        "ses",
        :calendar.universal_time(),
        "POST",
        url,
        headers,
        body
      )

    case Req.post(url, body: body, headers: signed_headers) do
      {:ok, %Req.Response{status: status, body: resp_body, headers: resp_headers}} ->
        {:ok, %{status: status, body: resp_body, headers: resp_headers}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def live(_request), do: {:error, :invalid_request}

  @doc "What SES is sent for `request`, before it is JSON."
  @spec body(map()) :: map()
  def body(%{from: from, to_email: to_email} = request) do
    text = %{"Text" => %{"Data" => Map.get(request, :text_body, "(rendering pending — ADR-038 C3/T29)")}}
    html = Map.get(request, :html_body)
    headers = for {name, value} <- Map.get(request, :headers) || [], do: %{"Name" => name, "Value" => value}

    simple = %{
      "Subject" => %{"Data" => Map.get(request, :subject, "(rendering pending — template)")},
      "Body" => if(html in [nil, ""], do: text, else: Map.put(text, "Html", %{"Data" => html}))
    }

    %{
      "FromEmailAddress" => ascii_name(from),
      "Destination" => %{"ToAddresses" => [to_email]},
      "Content" => %{"Simple" => if(headers == [], do: simple, else: Map.put(simple, "Headers", headers))}
    }
  end

  # SES takes the name of a sender in ASCII only, so any other is an RFC 2047 encoded word; one word holds 45 bytes of the name.
  defp ascii_name(from) do
    with false <- String.match?(from, ~r/\A[\x00-\x7F]*\z/),
         [_, name, address] <- Regex.run(~r/\A\s*(.*?)\s*(<[^<>]+>)\s*\z/us, from) do
      name = name |> String.replace(~r/\A"(.*)"\z/su, "\\1") |> String.replace(~r/\\(["\\])/, "\\1")
      Enum.map_join(words(name), " ", &"=?UTF-8?B?#{Base.encode64(&1)}?=") <> " " <> address
    else
      _ascii_or_no_name -> from
    end
  end

  defp words(name) do
    name
    |> String.graphemes()
    |> Enum.chunk_while("", fn g, acc -> if byte_size(acc) + byte_size(g) > 45, do: {:cont, acc, g}, else: {:cont, acc <> g} end, &{:cont, &1, ""})
  end

  defp maybe_add_session_token(headers, nil), do: headers
  defp maybe_add_session_token(headers, token), do: headers ++ [{"x-amz-security-token", token}]
end
