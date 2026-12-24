defmodule SamenKmsAws.StandIn do
  @moduledoc """
  A stand-in for AWS KMS on this machine, written after Amazon's documentation: `Encrypt` and `Decrypt` over HTTP, with the
  request checked as Amazon documents it. It computes signature version 4 itself, from the bytes it received, and shares no code
  with the client. **It is not AWS**: what it does not know, such as key policies, quotas and the wording of messages, is not proven.

  Checked, each with the documented error: the operation, the signature with its scope and age, that every `x-amz-*` header, the
  host and the content type are signed, the session token, the key and its state, the encryption context and the ciphertext.
  """
  use GenServer

  @algorithm "AWS4-HMAC-SHA256"
  @content_type "application/x-amz-json-1.1"

  defstruct [:listen, :port, :access_key_id, :secret, :token, keys: %{}, replies: [], requests: []]

  # ---- the tests' side -----------------------------------------------------------------------------------------------------

  @doc "Options: `:arns`, `:access_key_id`, `:secret`, `:token`."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def url, do: "http://127.0.0.1:#{GenServer.call(__MODULE__, :port)}"

  @doc "The state of a key: `:enabled`, `:disabled`, `:pending_deletion` or `:signing` (a key of another kind)."
  def key_state(arn, state), do: GenServer.call(__MODULE__, {:key_state, arn, state})

  @doc "Answer the next requests with these instead: `{status, headers, body}` or `:close` (hang up without an answer)."
  def reply(replies), do: GenServer.call(__MODULE__, {:reply, replies})

  def secret(secret), do: GenServer.call(__MODULE__, {:secret, secret})

  @doc "The requests since the last call: `%{target:, headers:, body:}`."
  def requests, do: GenServer.call(__MODULE__, :requests)

  # ---- the server ----------------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :http_bin, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    server = self()
    spawn_link(fn -> accept(listen, server) end)
    keys = Map.new(opts[:arns], &{&1, %{state: :enabled, material: :crypto.strong_rand_bytes(32)}})
    {:ok, %__MODULE__{listen: listen, port: port, access_key_id: opts[:access_key_id], secret: opts[:secret], token: opts[:token], keys: keys}}
  end

  @impl true
  def handle_call(:port, _, s), do: {:reply, s.port, s}
  def handle_call({:key_state, arn, state}, _, s), do: {:reply, :ok, put_in(s.keys[arn].state, state)}
  def handle_call({:reply, replies}, _, s), do: {:reply, :ok, %{s | replies: replies}}
  def handle_call({:secret, secret}, _, s), do: {:reply, :ok, %{s | secret: secret}}
  def handle_call(:requests, _, s), do: {:reply, Enum.reverse(s.requests), %{s | requests: []}}

  def handle_call({:request, headers, body}, _, s) do
    s = %{s | requests: [%{target: headers["x-amz-target"], headers: headers, body: body} | s.requests]}

    case s.replies do
      [reply | rest] -> {:reply, reply, %{s | replies: rest}}
      [] -> {:reply, answer(s, headers, body), s}
    end
  end

  defp accept(listen, server) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn(fn -> receive(do: (:go -> serve(socket, server))) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(listen, server)

      {:error, :closed} ->
        :ok
    end
  end

  defp serve(socket, server) do
    with {:ok, {:http_request, :POST, {:abs_path, "/"}, {1, 1}}} <- :gen_tcp.recv(socket, 0),
         {:ok, headers} <- headers(socket, %{}),
         :ok = :inet.setopts(socket, packet: :raw),
         {:ok, body} <- :gen_tcp.recv(socket, String.to_integer(headers["content-length"])),
         {status, more, answer} <- GenServer.call(server, {:request, headers, body}) do
      more = for {name, value} <- [{"content-length", byte_size(answer)}, {"content-type", @content_type} | more], do: "#{name}: #{value}\r\n"
      :ok = :gen_tcp.send(socket, ["HTTP/1.1 #{status} Answer\r\n", more, "\r\n", answer])
      :ok = :inet.setopts(socket, packet: :http_bin)
      serve(socket, server)
    else
      _ -> :gen_tcp.close(socket)
    end
  end

  defp headers(socket, read) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, {:http_header, _, name, _, value}} -> headers(socket, Map.put(read, name |> to_string() |> String.downcase(), value))
      {:ok, :http_eoh} -> {:ok, read}
      other -> other
    end
  end

  # ---- what Amazon documents -----------------------------------------------------------------------------------------------

  defp answer(s, headers, body) do
    with :ok <- signed(s, headers, body),
         {:ok, params} <- params(headers, body),
         {:ok, arn, key} <- key(s, params),
         {:ok, fields} <- operation(headers["x-amz-target"], params, arn, key.material) do
      {200, [], Jason.encode!(Map.merge(%{"KeyId" => arn, "EncryptionAlgorithm" => "SYMMETRIC_DEFAULT"}, fields))}
    else
      {:error, status, type} -> {status, [], Jason.encode!(%{"__type" => type, "message" => "the stand-in says no"})}
    end
  end

  defp params(headers, body) do
    if headers["content-type"] == @content_type, do: {:ok, Jason.decode!(body)}, else: {:error, 400, "SerializationException"}
  end

  defp key(s, %{"KeyId" => arn}) do
    case s.keys[arn] do
      nil -> {:error, 400, "NotFoundException"}
      %{state: :disabled} -> {:error, 400, "DisabledException"}
      %{state: :pending_deletion} -> {:error, 400, "KMSInvalidStateException"}
      %{state: :signing} -> {:error, 400, "InvalidKeyUsageException"}
      key -> {:ok, arn, key}
    end
  end

  defp key(_s, _params), do: {:error, 400, "ValidationException"}

  defp operation("TrentService.Encrypt", %{"Plaintext" => plaintext} = params, arn, material) do
    plaintext = Base.decode64!(plaintext)
    iv = :crypto.strong_rand_bytes(12)
    {sealed, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, material, iv, plaintext, context(params), true)
    if byte_size(plaintext) in 1..4096, do: {:ok, %{"CiphertextBlob" => Base.encode64(<<1, 1, 3, 0>> <> :crypto.hash(:sha256, arn) <> iv <> tag <> sealed)}}, else: {:error, 400, "ValidationException"}
  end

  defp operation("TrentService.Decrypt", %{"CiphertextBlob" => blob} = params, arn, material) do
    mine = :crypto.hash(:sha256, arn)

    case Base.decode64!(blob) do
      <<1, 1, 3, 0, ^mine::binary-32, iv::binary-12, tag::binary-16, sealed::binary>> ->
        case :crypto.crypto_one_time_aead(:aes_256_gcm, material, iv, sealed, context(params), tag, false) do
          :error -> {:error, 400, "InvalidCiphertextException"}
          plaintext -> {:ok, %{"Plaintext" => Base.encode64(plaintext)}}
        end

      <<1, 1, 3, 0, _another::binary-32, _::binary>> ->
        {:error, 400, "IncorrectKeyException"}

      _ ->
        {:error, 400, "InvalidCiphertextException"}
    end
  end

  defp operation(_target, _params, _arn, _material), do: {:error, 404, "UnknownOperationException"}

  defp context(params), do: params |> Map.get("EncryptionContext", %{}) |> Enum.sort() |> :erlang.term_to_binary()

  # ---- signature version 4 -------------------------------------------------------------------------------------------------
  # https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html

  defp signed(s, headers, body) do
    with %{"id" => id, "scope" => scope, "signed" => names, "signature" => signature} <- authorization(headers["authorization"]),
         [day, region, "kms", "aws4_request"] <- String.split(scope, "/") do
      cond do
        id != s.access_key_id or headers["x-amz-security-token"] != s.token -> {:error, 403, "UnrecognizedClientException"}
        must_be_signed(headers) -- String.split(names, ";") != [] -> {:error, 403, "IncompleteSignature"}
        not fresh?(headers["x-amz-date"], day) or not String.contains?(region, "-") -> {:error, 400, "InvalidSignatureException"}
        signature(s.secret, headers, names, scope, body) != signature -> {:error, 400, "InvalidSignatureException"}
        true -> :ok
      end
    else
      _ -> {:error, 403, "MissingAuthenticationTokenException"}
    end
  end

  defp authorization(nil), do: nil

  defp authorization(value) do
    Regex.named_captures(~r/\A#{@algorithm} Credential=(?<id>[^\/]+)\/(?<scope>[^,]+), ?SignedHeaders=(?<signed>[^,]+), ?Signature=(?<signature>[0-9a-f]{64})\z/, value)
  end

  defp must_be_signed(headers), do: ["host", "content-type" | for({"x-amz-" <> _ = name, _} <- headers, do: name)]

  defp fresh?(<<day::binary-8, "T", h::binary-2, m::binary-2, sec::binary-2, "Z">>, day) do
    <<y::binary-4, mo::binary-2, d::binary-2>> = day
    {:ok, at, 0} = DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{m}:#{sec}Z")
    abs(DateTime.diff(DateTime.utc_now(), at)) < 300
  end

  defp fresh?(_date, _day), do: false

  @doc "The signature of a `POST /` (or `method`) with these headers, computed from the documentation."
  def signature(secret, headers, names, scope, body, method \\ "POST") do
    canonical = [method, "/", "", Enum.map_join(String.split(names, ";"), &"#{&1}:#{String.trim(headers[&1])}\n"), names, hash(body)]
    to_sign = Enum.join([@algorithm, headers["x-amz-date"], scope, hash(Enum.join(canonical, "\n"))], "\n")

    scope |> String.split("/") |> Enum.reduce("AWS4" <> secret, &hmac(&2, &1)) |> hmac(to_sign) |> Base.encode16(case: :lower)
  end

  defp hash(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
  defp hmac(key, text), do: :crypto.mac(:hmac, :sha256, key, text)
end
