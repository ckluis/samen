defmodule Samen.ProdEndpointSecretRuntimeTest do
  @moduledoc """
  A production build takes its endpoint secret from the environment (`SECRET_KEY_BASE`) and refuses to start without one;
  development and test carry fixed local values.

  Proven by EVALUATING `config/runtime.exs` with `Config.Reader`, the way a release does at boot: of every generated web
  shape (with and without `--deploy`) rendered from the templates, and of each in-repo host. In `:prod` the file requires
  the variable, sets the endpoint secret and the keyset signing key from it; in `:dev` and `:test` it sets nothing.
  """
  use ExUnit.Case, async: false

  alias Samen.Gen.App, as: Gen

  @var "SECRET_KEY_BASE"
  @value String.duplicate("k", 64) <> "-from-the-environment"
  # The rest of the deploy layer's variables, set so the `--deploy` shape evaluates past its own reads.
  @deploy_env %{
    "DATABASE_URL" => "postgres://u:p@ep-1-pooler.eu-central-1.aws.neon.tech/acme?sslmode=require",
    "SAMEN_KMS_KEY_ID" => "kms-key",
    "SAMEN_KMS_REGION" => "eu-west-1"
  }
  # Every generated web shape reads the public host and the two mail settings in production.
  @mail_env %{"PHX_HOST" => "acme.example", "POSTMARK_SERVER_TOKEN" => "pm-server-token", "MAIL_FROM" => "no-reply@acme.example"}

  setup do
    keys = [@var, "MAIL_PROVIDER" | Map.keys(@deploy_env) ++ Map.keys(@mail_env)] ++ ["DATABASE_DIRECT_URL", "DATABASE_SSL_VERIFY", "DATABASE_SSL_CACERTFILE"]
    prev = Map.new(keys, &{&1, System.get_env(&1)})
    Enum.each(keys, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    :ok
  end

  defp rendered_runtime(opts) do
    spec = Gen.build_spec(Keyword.merge([module: "Acme", prefix: "ac", abbrev: "acm", target: Gen.default_target()], opts))
    b = Gen.bindings(spec)

    src =
      Enum.find_value(Samen.Gen.Templates.files(spec.web?, spec.api?, spec.deploy?), fn {path, template} ->
        if Gen.render(path, b) == "config/runtime.exs", do: Gen.render(template, b)
      end)

    assert is_binary(src), "no config/runtime.exs is emitted for this shape"
    {src, b["secret_key_base"]}
  end

  defp write_tmp(src) do
    dir = Path.join(System.tmp_dir!(), "samen_endpoint_secret_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "runtime.exs")
    File.write!(path, src)
    path
  end

  defp eval(path, env), do: Config.Reader.read!(path, env: env)

  defp keyset(value), do: :crypto.mac(:hmac, :sha256, value, "ash keyset signing")

  @shapes [
    {"web", [web: true, api: false], @mail_env},
    {"web + api", [web: true, api: true], @mail_env},
    {"web + api + deploy", [web: true, api: true, deploy: true], Map.merge(@mail_env, @deploy_env)}
  ]

  for {label, opts, extra} <- @shapes do
    describe "the generated #{label} config/runtime.exs" do
      @describetag shape: {opts, extra}

      setup %{shape: {opts, extra}} do
        {src, local} = rendered_runtime(opts)
        System.put_env(extra)
        %{path: write_tmp(src), local: local}
      end

      test "ENDPOINTSECRETENV in prod the endpoint secret is the environment value", %{path: path, local: local} do
        System.put_env(@var, @value)
        cfg = eval(path, :prod)

        assert cfg[:acme][AcmeWeb.Endpoint][:secret_key_base] == @value
        refute cfg[:acme][AcmeWeb.Endpoint][:secret_key_base] == local
        assert cfg[:ash][:keyset_signing_secret] == keyset(@value)
      end

      test "ENDPOINTSECRETREQUIRED in prod it refuses to start without SECRET_KEY_BASE, naming it", %{path: path} do
        err = assert_raise RuntimeError, fn -> eval(path, :prod) end
        assert err.message =~ @var

        System.put_env(@var, "")
        err = assert_raise RuntimeError, fn -> eval(path, :prod) end
        assert err.message =~ @var
        assert err.message =~ "EMPTY"
      end

      test "dev and test do not read the variable and set no endpoint secret", %{path: path} do
        for env <- [:dev, :test] do
          cfg = eval(path, env)
          refute cfg[:acme][AcmeWeb.Endpoint][:secret_key_base]
          refute cfg[:ash][:keyset_signing_secret]
        end
      end
    end
  end

  test "a web app without --deploy asks for the secret, the public host and the mail settings; the deploy shape also asks for DATABASE_URL" do
    {web, _} = rendered_runtime(web: true, api: false)
    {deploy, _} = rendered_runtime(web: true, api: true, deploy: true)

    System.put_env(@var, @value)
    System.put_env(@mail_env)
    assert %{} = web |> write_tmp() |> eval(:prod) |> Map.new()

    err = assert_raise RuntimeError, fn -> deploy |> write_tmp() |> eval(:prod) end
    assert err.message =~ "DATABASE_URL"
  end

  describe "mail in production (every generated web shape)" do
    for {label, opts, extra} <- @shapes do
      test "#{label}: the delivery provider is Postmark from the two settings, and links are based on the public host" do
        {src, _} = rendered_runtime(unquote(opts))
        System.put_env(unquote(Macro.escape(extra)))
        System.put_env(@var, @value)
        cfg = src |> write_tmp() |> eval(:prod)

        assert {SamenPostmark.Provider, %{server_token: "pm-server-token", from: "no-reply@acme.example"} = provider} =
                 cfg[:samen_core][:delivery_provider]

        assert map_size(provider) == 2
        refute cfg[:samen_core][:mail_declared_none]
        assert cfg[:samen_core][Samen.Delivery.AuthMailer][:base_url] == "https://acme.example"
        assert cfg[:acme][AcmeWeb.Endpoint][:url] == [host: "acme.example", port: 443, scheme: "https"]
      end

      test "#{label}: without PHX_HOST the start is refused, naming it" do
        {src, _} = rendered_runtime(unquote(opts))
        System.put_env(unquote(Macro.escape(extra)))
        System.put_env(@var, @value)
        System.delete_env("PHX_HOST")

        err = assert_raise RuntimeError, fn -> src |> write_tmp() |> eval(:prod) end
        assert err.message =~ "PHX_HOST"
      end

      # exactly one of two mail states is accepted; each refusal has its own sentence, and a needle that is in
      # another branch's message would prove nothing, so the other sentences are refused too
      @refusal_sentences [
        "has no mail setting",
        "POSTMARK_SERVER_TOKEN is set but MAIL_FROM is missing",
        "MAIL_FROM is set but POSTMARK_SERVER_TOKEN is missing",
        "MAIL_PROVIDER=none together with POSTMARK_SERVER_TOKEN.",
        "MAIL_PROVIDER=none together with MAIL_FROM.",
        "MAIL_PROVIDER=none together with POSTMARK_SERVER_TOKEN and MAIL_FROM.",
        "MAIL_PROVIDER value this app does not accept"
      ]

      for {case_name, env, own, hidden} <- [
            {"nothing set", %{}, "has no mail setting", []},
            {"only the token", %{"POSTMARK_SERVER_TOKEN" => "secret-token-value"}, "POSTMARK_SERVER_TOKEN is set but MAIL_FROM is missing", ["secret-token-value"]},
            {"only the from address", %{"MAIL_FROM" => "a@b.test"}, "MAIL_FROM is set but POSTMARK_SERVER_TOKEN is missing", []},
            {"none with the token", %{"MAIL_PROVIDER" => "none", "POSTMARK_SERVER_TOKEN" => "t"}, "MAIL_PROVIDER=none together with POSTMARK_SERVER_TOKEN.", []},
            {"none with the from address", %{"MAIL_PROVIDER" => "none", "MAIL_FROM" => "a@b.test"}, "MAIL_PROVIDER=none together with MAIL_FROM.", []},
            {"none with both", %{"MAIL_PROVIDER" => "none", "POSTMARK_SERVER_TOKEN" => "t", "MAIL_FROM" => "a@b.test"}, "MAIL_PROVIDER=none together with POSTMARK_SERVER_TOKEN and MAIL_FROM.", []},
            {"another provider", %{"MAIL_PROVIDER" => "smtp-secret-value", "POSTMARK_SERVER_TOKEN" => "t", "MAIL_FROM" => "a@b.test"}, "MAIL_PROVIDER value this app does not accept", ["smtp-secret-value"]},
            {"whitespace only", %{"MAIL_PROVIDER" => "  ", "POSTMARK_SERVER_TOKEN" => "\t", "MAIL_FROM" => " \n "}, "has no mail setting", []}
          ] do
        test "#{label}: mail with #{case_name}: the start is refused, naming the variables" do
          {src, _} = rendered_runtime(unquote(opts))
          System.put_env(unquote(Macro.escape(extra)))
          System.put_env(@var, @value)
          for k <- ~w(POSTMARK_SERVER_TOKEN MAIL_FROM MAIL_PROVIDER), do: System.delete_env(k)
          System.put_env(unquote(Macro.escape(env)))

          err = assert_raise RuntimeError, fn -> src |> write_tmp() |> eval(:prod) end
          assert err.message =~ unquote(own), "#{unquote(own)} missing from: #{err.message}"

          for other <- @refusal_sentences, other != unquote(own), not String.contains?(unquote(own), other) and not String.contains?(other, unquote(own)) do
            refute err.message =~ other, "another branch's sentence #{other} is in: #{err.message}"
          end

          for value <- unquote(hidden), do: refute(err.message =~ value)
          assert err.message =~ "MAIL_PROVIDER"
        end
      end

      test "#{label}: values are trimmed: padded Postmark settings build the provider" do
        {src, _} = rendered_runtime(unquote(opts))
        System.put_env(unquote(Macro.escape(extra)))
        System.put_env(@var, @value)
        System.delete_env("MAIL_PROVIDER")
        System.put_env("POSTMARK_SERVER_TOKEN", "  padded-token \n")
        System.put_env("MAIL_FROM", " a@b.test ")

        cfg = src |> write_tmp() |> eval(:prod)
        assert {SamenPostmark.Provider, %{server_token: "padded-token", from: "a@b.test"}} = cfg[:samen_core][:delivery_provider]
      end

      test "#{label}: an unknown MAIL_PROVIDER value is refused with unsetting MAIL_PROVIDER among the ways out" do
        {src, _} = rendered_runtime(unquote(opts))
        System.put_env(unquote(Macro.escape(extra)))
        System.put_env(@var, @value)
        System.put_env("MAIL_PROVIDER", "smtp")

        err = assert_raise RuntimeError, fn -> src |> write_tmp() |> eval(:prod) end
        assert err.message =~ "Unset MAIL_PROVIDER to use Postmark or to run without mail, or set it to none"
      end

      test "#{label}: MAIL_PROVIDER=none starts with no provider and declares it" do
        {src, _} = rendered_runtime(unquote(opts))
        System.put_env(unquote(Macro.escape(extra)))
        System.put_env(@var, @value)
        for k <- ~w(POSTMARK_SERVER_TOKEN MAIL_FROM), do: System.delete_env(k)
        System.put_env("MAIL_PROVIDER", "none")

        cfg = src |> write_tmp() |> eval(:prod)
        refute cfg[:samen_core][:delivery_provider]
        assert cfg[:samen_core][:mail_declared_none] == true
      end

      test "#{label}: dev and test set no delivery provider (the local sink stays)" do
        {src, _} = rendered_runtime(unquote(opts))
        path = write_tmp(src)

        for env <- [:dev, :test] do
          cfg = eval(path, env)
          refute cfg[:samen_core][:delivery_provider]
        end
      end
    end
  end

  describe "the in-repo hosts' config/runtime.exs" do
    @hosts [
      {"driftwood", :driftwood, DriftwoodWeb.Endpoint},
      {"pawchart", :pawchart, PawChartWeb.Endpoint},
      {"demo", :demo, nil}
    ]

    for {dir, app, endpoint} <- @hosts do
      test "#{dir}: prod takes the endpoint secret and keyset key from the environment" do
        path = Path.expand("../../#{unquote(dir)}/config/runtime.exs", __DIR__)
        System.put_env(@var, @value)
        cfg = eval(path, :prod)

        assert cfg[:ash][:keyset_signing_secret] == keyset(@value)

        if unquote(endpoint) do
          assert cfg[unquote(app)][unquote(endpoint)][:secret_key_base] == @value
        end
      end

      test "#{dir}: prod refuses to start without SECRET_KEY_BASE; dev and test set nothing" do
        path = Path.expand("../../#{unquote(dir)}/config/runtime.exs", __DIR__)
        err = assert_raise RuntimeError, fn -> eval(path, :prod) end
        assert err.message =~ @var

        for env <- [:dev, :test] do
          cfg = eval(path, env)
          refute cfg[:ash][:keyset_signing_secret]
        end
      end
    end
  end
end
