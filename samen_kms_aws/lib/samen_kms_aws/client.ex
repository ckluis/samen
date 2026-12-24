defmodule SamenKmsAws.Client do
  @moduledoc """
  One signed request to the API of AWS KMS: `POST /` with the operation in `X-Amz-Target`, a JSON body and signature version 4
  (https://docs.aws.amazon.com/kms/latest/APIReference/). The answer is the decoded JSON, or an atom that names the cause.

  Nothing of a request or an answer is logged, and no error carries a part of one: they hold a subject's key. Finch, the HTTP
  client below Req, sends telemetry events that carry the whole request, so an app attaches nothing to `[:finch, :request, _]`
  that writes them down.

  A request Amazon did not answer, or turned away because it had too many, is sent once more. Encrypt and Decrypt change nothing
  at Amazon, so sending one twice is harmless.
  """

  alias SamenKmsAws.{Credentials, Keys}

  @connect_ms 2_000
  @answer_ms 3_000
  @retry_after_ms 200
  @again [:aws_throttled, :aws_unavailable]

  @errors %{
    "AccessDeniedException" => :aws_access_denied,
    "NotAuthorized" => :aws_access_denied,
    "OptInRequired" => :aws_access_denied,
    "ExpiredTokenException" => :aws_credentials_refused,
    "IncompleteSignature" => :aws_credentials_refused,
    "IncompleteSignatureException" => :aws_credentials_refused,
    "InvalidSignatureException" => :aws_credentials_refused,
    "InvalidClientTokenId" => :aws_credentials_refused,
    "MissingAuthenticationToken" => :aws_credentials_refused,
    "MissingAuthenticationTokenException" => :aws_credentials_refused,
    "UnrecognizedClientException" => :aws_credentials_refused,
    "NotFoundException" => :aws_key_not_found,
    "DisabledException" => :aws_key_not_usable,
    "KMSInvalidStateException" => :aws_key_not_usable,
    "InvalidKeyUsageException" => :aws_key_not_usable,
    "InvalidCiphertextException" => :decrypt_failed,
    "IncorrectKeyException" => :decrypt_failed,
    "ThrottlingException" => :aws_throttled
  }

  @doc "`operation` (`\"Encrypt\"` or `\"Decrypt\"`) at the region of `key`."
  @spec call(Keys.key(), String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def call(key, operation, params) do
    with {:ok, url} <- url(key), {:ok, credentials} <- Credentials.load() do
      send_request = fn -> request(url, key.region, credentials, operation, Jason.encode!(params)) end

      with {:error, cause} when cause in @again <- send_request.() do
        Process.sleep(@retry_after_ms)
        send_request.()
      end
    end
  end

  @doc """
  Where the requests for `key` go: Amazon's address for its region, or `config :samen_kms_aws, :endpoint`, for a private endpoint
  or a stand-in. An address without TLS is `:aws_endpoint_insecure`, except this machine's own outside production.
  """
  @spec url(Keys.key(), keyword()) :: {:ok, String.t()} | {:error, :aws_endpoint_insecure}
  def url(key, opts \\ []) do
    url = Application.get_env(:samen_kms_aws, :endpoint) || "https://#{key.host}"

    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> {:ok, url}
      %URI{scheme: "http", host: "127.0.0.1"} -> if Samen.Kms.prod?(Keyword.get(opts, :env_reader, &Mix.env/0)), do: {:error, :aws_endpoint_insecure}, else: {:ok, url}
      _ -> {:error, :aws_endpoint_insecure}
    end
  end

  defp request(url, region, credentials, operation, body) do
    started()
    options = [body: body, headers: headers(url, region, credentials, operation, body)] ++ options()

    case Req.post(url, options) do
      {:ok, %Req.Response{status: 200, body: answer}} -> decoded(answer)
      {:ok, %Req.Response{status: status} = response} -> {:error, cause(status, response)}
      {:error, _exception} -> {:error, :aws_unavailable}
    end
  rescue
    # an exception of the client can quote the request
    _ -> {:error, :aws_unavailable}
  end

  # The body is read here and nowhere else, and a redirect is not followed: the key would go with it.
  defp options, do: [retry: false, redirect: false, decode_body: false, compressed: false, receive_timeout: @answer_ms, connect_options: [timeout: @connect_ms]]

  # a release command (`bin/app eval`) runs without the started applications
  defp started, do: Process.whereis(Req.Finch) || Application.ensure_all_started(:req)

  defp headers(url, region, credentials, operation, body) do
    {id, secret, token} = Credentials.reveal(credentials)
    uri = URI.parse(url)
    host = if uri.port in [nil, URI.default_port(uri.scheme)], do: uri.host, else: "#{uri.host}:#{uri.port}"

    headers =
      [{"host", host}, {"content-type", "application/x-amz-json-1.1"}, {"x-amz-target", "TrentService." <> operation}] ++
        if(token, do: [{"x-amz-security-token", token}], else: [])

    :aws_signature.sign_v4(id, secret, region, "kms", :calendar.universal_time(), "POST", url, headers, body)
  end

  defp decoded(answer) do
    case Jason.decode(answer) do
      {:ok, %{} = fields} -> {:ok, fields}
      _ -> {:error, :aws_unexpected_answer}
    end
  end

  # The name of the error stands in the body (`__type`, with or without a namespace in front) or in a header.
  defp cause(status, response) do
    @errors[error_name(response)] || by_status(status)
  end

  defp error_name(response) do
    with {:ok, %{"__type" => type}} when is_binary(type) <- Jason.decode(response.body) do
      type |> String.split("#") |> List.last()
    else
      _ -> response |> Req.Response.get_header("x-amzn-errortype") |> List.first("") |> String.split(":") |> hd()
    end
  end

  defp by_status(429), do: :aws_throttled
  defp by_status(408), do: :aws_unavailable
  defp by_status(status) when status >= 500, do: :aws_unavailable
  defp by_status(status) when status in [401, 403], do: :aws_access_denied
  defp by_status(_status), do: :aws_refused
end
