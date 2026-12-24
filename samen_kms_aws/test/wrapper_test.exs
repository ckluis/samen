defmodule SamenKmsAws.WrapperTest do
  @moduledoc "The wrapper contract against the stand-in, and what is asked of Amazon, refused by it and shown to nobody."
  use SamenKmsAws.Case, async: false
  use Samen.Kms.WrapperCase, wrapper: SamenKmsAws.Wrapper, versions: ["aws2", "aws1"]

  import ExUnit.CaptureLog

  alias SamenKmsAws.{Case, Credentials, StandIn, Wrapper}

  defp wrapped do
    {:ok, "aws2", wrapped} = Wrapper.wrap("subject-a", @contract_dek)
    StandIn.requests()
    wrapped
  end

  defp open(wrapped), do: Wrapper.unwrap("subject-a", "aws2", wrapped)

  describe "a request" do
    test "names the key by its ARN, goes to the region of the key and carries the version and a hash of the subject" do
      wrapped = wrapped()
      assert {:ok, @contract_dek} = open(wrapped)
      assert [%{target: "TrentService.Decrypt", headers: headers, body: body}] = StandIn.requests()
      assert headers["authorization"] =~ "/eu-west-1/kms/aws4_request"
      arn = Case.arn2()
      assert %{"KeyId" => ^arn, "EncryptionContext" => %{"samen:version" => "aws2", "samen:subject" => hash} = context} = Jason.decode!(body)
      assert map_size(context) == 2
      # the log at Amazon outlives the person: it holds no id of theirs
      refute body =~ "subject-a"
      assert byte_size(hash) == 43
      assert {:error, :decrypt_failed} = Wrapper.unwrap("subject-b", "aws2", wrapped)
      assert [%{body: other}] = StandIn.requests()
      refute Jason.decode!(other)["EncryptionContext"]["samen:subject"] == hash
    end

    test "with temporary credentials carries and signs the session token" do
      stop_supervised!(StandIn)
      start_supervised!({StandIn, arns: [Case.arn2()], access_key_id: "AKIDSTANDIN", secret: Case.secret(), token: "a-session-token"})
      Application.put_env(:samen_kms_aws, :endpoint, StandIn.url())
      assert {:error, :aws_credentials_refused} = Wrapper.wrap("subject-a", @contract_dek)
      System.put_env("AWS_SESSION_TOKEN", "a-session-token")
      assert {:ok, "aws2", _} = Wrapper.wrap("subject-a", @contract_dek)
      assert [_, %{headers: headers}] = StandIn.requests()
      assert headers["authorization"] =~ "x-amz-security-token"
    end

    test "is signed with what the app's own function returns, asked each time" do
      Application.put_env(:samen_kms_aws, :credentials, {__MODULE__, :role, ["AKIDSTANDIN", Case.secret()]})
      for name <- ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"], do: System.delete_env(name)
      assert {:ok, "aws2", _} = Wrapper.wrap("subject-a", @contract_dek)

      for args <- [["AKIDSTANDIN", nil], [:raise, "x"], [:throw, "x"]] do
        Application.put_env(:samen_kms_aws, :credentials, {__MODULE__, :role, args})
        assert {:error, :aws_credentials_unavailable} = Wrapper.wrap("subject-a", @contract_dek)
      end

      Application.put_env(:samen_kms_aws, :credentials, :nonsense)
      assert {:error, :aws_credentials_unavailable, _} = Wrapper.readiness([])
    end
  end

  def role(:raise, secret), do: raise("no role: #{secret}")
  def role(:throw, secret), do: throw(secret)
  def role(id, secret), do: {:ok, %{access_key_id: id, secret_access_key: secret}}

  describe "without configuration" do
    test "every call says so, and nothing is sent" do
      wrapped = wrapped()

      for name <- ["SAMEN_KMS_AWS_KEYS", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"] do
        value = System.get_env(name)

        for nothing <- [fn -> System.delete_env(name) end, fn -> System.put_env(name, "") end] do
          nothing.()
          assert {:error, :not_configured} = Wrapper.wrap("subject-a", @contract_dek)
          assert {:error, :not_configured} = open(wrapped)
          assert {:error, :not_configured, message} = Wrapper.readiness([])
          assert message =~ name
        end

        System.put_env(name, value)
      end

      assert StandIn.requests() == []
      assert :ok = Wrapper.readiness([])
      System.delete_env("SAMEN_KMS_AWS_KEYS")
      assert {:error, :not_configured} = Wrapper.versions()
    end

    test "an address without TLS takes no request, except this machine's own outside production" do
      assert :ok = Wrapper.readiness(env_reader: fn -> :test end)
      assert {:error, :aws_endpoint_insecure, message} = Wrapper.readiness(env_reader: fn -> :prod end)
      assert message =~ "https"

      for url <- ["http://kms.example", "http://", "https://", "kms.example"] do
        Application.put_env(:samen_kms_aws, :endpoint, url)
        assert {:error, :aws_endpoint_insecure} = Wrapper.wrap("subject-a", @contract_dek)
      end

      for url <- [nil, "https://vpce-1.kms.example"] do
        Application.put_env(:samen_kms_aws, :endpoint, url)
        assert :ok = Wrapper.readiness(env_reader: fn -> :prod end)
      end
    end
  end

  describe "an answer of Amazon's" do
    test "that refuses the key names what is wrong with it" do
      wrapped = wrapped()

      for {state, cause} <- [disabled: :aws_key_not_usable, pending_deletion: :aws_key_not_usable, signing: :aws_key_not_usable] do
        StandIn.key_state(Case.arn2(), state)
        assert {:error, ^cause} = open(wrapped)
      end

      StandIn.key_state(Case.arn2(), :enabled)
      assert {:ok, @contract_dek} = open(wrapped)
      System.put_env("SAMEN_KMS_AWS_KEYS", "aws2:arn:aws:kms:eu-west-1:111122223333:key/unknown")
      assert {:error, :aws_key_not_found} = open(wrapped)
    end

    test "that refuses the signature or the rights is told apart from a key that does not open" do
      wrapped = wrapped()
      System.put_env("AWS_SECRET_ACCESS_KEY", "another secret")
      assert {:error, :aws_credentials_refused} = open(wrapped)
      System.put_env("AWS_SECRET_ACCESS_KEY", Case.secret())
      System.put_env("AWS_ACCESS_KEY_ID", "AKIDOTHER")
      assert {:error, :aws_credentials_refused} = open(wrapped)
      System.put_env("AWS_ACCESS_KEY_ID", "AKIDSTANDIN")

      for {reply, cause} <- [
            {{400, [], ~s({"__type":"com.amazonaws.kms#AccessDeniedException"})}, :aws_access_denied},
            {{403, [], "<html>"}, :aws_access_denied},
            {{401, [], ""}, :aws_access_denied},
            {{403, [{"x-amzn-errortype", "ExpiredTokenException:http://x"}], ""}, :aws_credentials_refused},
            {{400, [], ~s({"__type":"ValidationException"})}, :aws_refused},
            {{400, [], ~s({"__type":7})}, :aws_refused},
            {{302, [{"location", "http://127.0.0.1:1/"}], ""}, :aws_refused}
          ] do
        StandIn.requests()
        StandIn.reply([reply])
        assert {:error, ^cause} = open(wrapped)
        assert length(StandIn.requests()) == 1
      end
    end

    test "that is no answer, or too many requests, is asked for once more and then named" do
      wrapped = wrapped()
      throttled = {400, [], ~s({"__type":"ThrottlingException"})}

      for {reply, cause} <- [
            {throttled, :aws_throttled},
            {{429, [], ""}, :aws_throttled},
            {{500, [], ~s({"__type":"KMSInternalException"})}, :aws_unavailable},
            {{503, [], ""}, :aws_unavailable},
            {{408, [], ""}, :aws_unavailable},
            {:close, :aws_unavailable}
          ] do
        StandIn.requests()
        StandIn.reply([reply])
        assert {:ok, @contract_dek} = open(wrapped)
        StandIn.reply([reply, reply])
        assert {:error, ^cause} = open(wrapped)
        assert length(StandIn.requests()) == 4
      end

      stop_supervised!(StandIn)
      assert {:error, :aws_unavailable} = open(wrapped)
    end

    test "about another key, or without a whole key in it, is not taken" do
      wrapped = wrapped()
      dek = Base.encode64(@contract_dek)
      good = %{"KeyId" => Case.arn2(), "Plaintext" => dek}
      ok = fn fields -> StandIn.reply([{200, [], Jason.encode!(fields)}]) end

      ok.(good)
      assert {:ok, @contract_dek} = open(wrapped)

      for bad <- [%{good | "KeyId" => Case.arn1()}, Map.delete(good, "KeyId"), Map.delete(good, "Plaintext"), %{good | "Plaintext" => "%"}, %{good | "Plaintext" => ""}, %{good | "Plaintext" => Base.encode64("short")}, %{good | "Plaintext" => 7}, []] do
        ok.(bad)
        assert {:error, :aws_unexpected_answer} = open(wrapped)
      end

      StandIn.reply([{200, [], "not json"}])
      assert {:error, :aws_unexpected_answer} = open(wrapped)
      ok.(%{"KeyId" => Case.arn2(), "CiphertextBlob" => ""})
      assert {:error, :aws_unexpected_answer} = Wrapper.wrap("subject-a", @contract_dek)
    end
  end

  test "neither the secret, the token nor a subject's key shows in an answer, a message, the log or inspect" do
    System.put_env("AWS_SESSION_TOKEN", "a-session-token")
    {:ok, credentials} = Credentials.load()
    assert Credentials.reveal(credentials) == {"AKIDSTANDIN", Case.secret(), "a-session-token"}

    log =
      capture_log(fn ->
        said =
          for reply <- [:close, {500, [], "x"}, {403, [], "x"}, {200, [], "x"}] do
            StandIn.reply([reply, reply])
            inspect(Wrapper.wrap("subject-a", @contract_dek))
          end

        causes = ~w(not_configured aws_keys_malformed aws_key_duplicate aws_endpoint_insecure aws_credentials_unavailable aws_credentials_refused aws_access_denied aws_key_not_found aws_key_not_usable aws_throttled aws_unavailable aws_refused aws_unexpected_answer)a
        shown = Enum.join([inspect(credentials), inspect(credentials, structs: false), inspect(Map.from_struct(credentials)) | said] ++ Enum.map(causes, &Wrapper.describe/1))
        for hidden <- [Case.secret(), "a-session-token", Base.encode64(@contract_dek)], do: refute(shown =~ hidden)
        assert Enum.uniq(Enum.map(causes, &Wrapper.describe/1)) |> length() == length(causes)
      end)

    assert log == ""
  end

  test "the stand-in computes the signature of Amazon's published example, and refuses a request that leaves a header unsigned" do
    headers = %{"host" => "example.amazonaws.com", "x-amz-date" => "20150830T123600Z"}

    assert StandIn.signature("wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", headers, "host;x-amz-date", "20150830/us-east-1/service/aws4_request", "", "GET") ==
             "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"

    now = DateTime.utc_now()
    date = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    scope = Calendar.strftime(now, "%Y%m%d") <> "/eu-west-1/kms/aws4_request"
    body = Jason.encode!(%{"KeyId" => Case.arn2(), "Plaintext" => Base.encode64(@contract_dek)})
    "http://" <> host = StandIn.url()

    send_signed = fn names ->
      headers = %{"host" => host, "content-type" => "application/x-amz-json-1.1", "x-amz-date" => date, "x-amz-target" => "TrentService.Encrypt"}
      signature = StandIn.signature(Case.secret(), headers, names, scope, body)
      headers = Map.put(headers, "authorization", "AWS4-HMAC-SHA256 Credential=AKIDSTANDIN/#{scope}, SignedHeaders=#{names}, Signature=#{signature}")
      Req.post!(StandIn.url(), headers: headers, body: body, retry: false).status
    end

    assert send_signed.("content-type;host;x-amz-date;x-amz-target") == 200
    assert send_signed.("host;x-amz-date;x-amz-target") == 403
    assert send_signed.("content-type;host;x-amz-date") == 403
  end
end
