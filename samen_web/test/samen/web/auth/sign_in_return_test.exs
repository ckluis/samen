defmodule Samen.Web.Auth.SignInReturnTest do
  @moduledoc """
  A person who opens a page without being signed in lands on that page once signed in, over a real router and endpoint
  (`Samen.WebTest.HomeEndpoint`): through a wrong password, the code page and an identity provider too. An address of another site is never
  carried.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  alias Samen.Identity.{Confirm, Register}
  alias Samen.Scopes.Identity
  alias Samen.Web.{Mount, ReturnPath}
  alias Samen.Web.Auth.{LoginLive, OidcController}
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @password "correct horse battery staple"
  @foreign ["https://evil.test/x", "//evil.test", "/\\evil.test", "/\t/evil.test", "evil.test", "javascript:alert(1)", "", "/", nil, %{"a" => "b"}]

  setup do
    prev = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    prev_env = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      restore(SecurityHost.otp_app(), :auth_required?, prev)
      restore(:samen_core, :delivery_env, prev_env)
    end)
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

  defp client do
    n = System.unique_integer([:positive])
    %{build_conn() | remote_ip: {10, rem(n, 250), rem(div(n, 250), 250), 11}}
  end

  defp account!(confirmed? \\ true) do
    email = "return-#{System.unique_integer([:positive])}@example.test"
    mods = %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, user_identity: Identity.UserIdentity, session: Identity.Session, repo: Repo}
    {:ok, made} = Register.register(%{org_name: "Return Co", first_name: "Ada", last_name: "Lovelace", email: email, password: @password}, mods)
    if confirmed?, do: {:ok, _} = Confirm.consume(made.raw_verify_token, mods)
    email
  end

  # What the browser sends when the person fills in the form of `html`: its own hidden `return_to`, if it has one.
  defp sign_in(conn, html, email, password \\ @password) do
    carried = with [_, value] <- Regex.run(~r/name="return_to" value="([^"]*)"/, html), do: %{"return_to" => String.replace(value, "&amp;", "&")}
    post(conn, "/login", Map.merge(%{"login" => %{"email" => email, "password" => password}}, carried || %{}))
  end

  test "RETURNLANDS the page that was asked for, with its query, is where the sign-in ends" do
    sent = get(client(), "/plan?checkout=cancel&x=1")
    assert redirected_to(sent) == "/login?return_to=%2Fplan%3Fcheckout%3Dcancel%26x%3D1"

    html = client() |> get(redirected_to(sent)) |> html_response(200)
    assert redirected_to(sign_in(client(), html, account!())) == "/plan?checkout=cancel&x=1"

    # somebody who opened the sign-in page itself lands on the page of their own
    plain = client() |> get("/login") |> html_response(200)
    refute plain =~ "return_to"
    assert redirected_to(sign_in(client(), plain, account!())) == "/home"
  end

  test "RETURNWRONGPASSWORD a wrong password keeps the page that was asked for" do
    html = client() |> get("/login?return_to=%2Fplan") |> html_response(200)
    email = account!()
    refused = sign_in(client(), html, email, "not the password")
    assert redirected_to(refused) == "/login?error=1&return_to=%2Fplan"

    again = client() |> get(redirected_to(refused)) |> html_response(200)
    assert again =~ "Invalid email or password."
    assert redirected_to(sign_in(client(), again, email)) == "/plan"
  end

  test "RETURNFOREIGN an address of another site is neither put in the form nor followed" do
    for bad <- @foreign do
      assert ReturnPath.kept(bad) == nil
      assert ReturnPath.with_return("/login", bad) == "/login"
      refute mount_smoke(LoginLive, build_mount(:auth), %{"return_to" => bad}) =~ "return_to"
      # a request that hands one over by itself
      assert redirected_to(post(client(), "/login", %{"login" => %{"email" => account!(), "password" => @password}, "return_to" => bad})) == "/home"
      assert redirected_to(post(client(), "/login", %{"login" => %{"email" => "nobody@example.test", "password" => "x"}, "return_to" => bad})) == "/login?error=1"
    end

    # the control: a page of this site is
    assert mount_smoke(LoginLive, build_mount(:auth), %{"return_to" => "/plan"}) =~ ~s(name="return_to" value="/plan")
  end

  test "only a page that was opened is carried, and no address too long to be one" do
    assert ReturnPath.login("/in", Plug.Test.conn(:get, "/a?b=1")) == "/in?return_to=%2Fa%3Fb%3D1"
    assert ReturnPath.login("/in", Plug.Test.conn(:get, "/a")) == "/in?return_to=%2Fa"
    assert ReturnPath.login("/in", Plug.Test.conn(:post, "/a")) == "/in"
    assert ReturnPath.login("/in", %Plug.Conn{method: "GET", request_path: "//evil.test/a"}) == "/in"
    longest = "/a?b=" <> String.duplicate("x", 1_495)
    assert ReturnPath.kept(longest) == longest
    assert ReturnPath.kept(longest <> "x") == nil
    assert ReturnPath.login("/in", Plug.Test.conn(:get, longest <> "x")) == "/in"
    assert ReturnPath.login("/in", %Phoenix.LiveView.Socket{}) == "/in"
  end

  test "RETURNCODE an address that is confirmed first does not lose the page" do
    email = account!(false)
    sent = post(client(), "/login", %{"login" => %{"email" => email, "password" => @password}, "return_to" => "/plan"})
    assert redirected_to(sent) =~ "/verify/code"
    assert {:ok, %{return_to: "/plan"}} = Samen.Web.Auth.ConfirmCode.fetch(Plug.Conn.get_session(sent))
  end

  defmodule Idp do
    @moduledoc false
    def authorize_url(_config), do: {:ok, %{url: "https://idp.test/auth", session_params: %{state: "s1", nonce: "n"}}}
    def callback(config, _params), do: {:ok, %{user: config[:claims]}}
  end

  defp oidc(conn_or_path, session \\ %{})

  defp oidc(path, session) do
    claims = %{"sub" => "sub-#{System.unique_integer([:positive])}", "email" => "idp-#{System.unique_integer([:positive])}@example.test", "given_name" => "Ada", "family_name" => "L", "email_verified" => true}

    Plug.Test.conn(:get, path)
    |> Plug.Test.init_test_session(session)
    |> Plug.Conn.put_private(:samen_mount, Mount.new(:auth, Samen.WebTest.Operator, Repo))
    |> Plug.Conn.put_private(:samen_login_path, "/login")
    |> Plug.Conn.put_private(:samen_oidc_config, %{
      providers: %{google: [strategy: Idp, client_id: "c", client_secret: "s", redirect_uri: "https://app.test/cb", signup: true, strategy_opts: [claims: claims]]}
    })
  end

  defp through_idp(return_to) do
    started = OidcController.request(oidc("/auth/oidc/google"), %{"provider" => "google", "return_to" => return_to})
    OidcController.callback(oidc("/auth/oidc/google/callback", Plug.Conn.get_session(started)), %{"provider" => "google", "state" => "s1", "code" => "abc"})
  end

  test "RETURNPROVIDER the sign-in through an identity provider ends on the page too, and never on another site" do
    done = through_idp("/plan?x=1")
    assert redirected_to(done) == "/plan?x=1"
    assert is_nil(Plug.Conn.get_session(done, "samen_oidc_return_to"))

    for bad <- @foreign, do: assert(redirected_to(through_idp(bad)) == "/")

    # what went wrong there is said on the sign-in page, which still knows the page
    started = OidcController.request(oidc("/auth/oidc/google"), %{"provider" => "google", "return_to" => "/plan"})
    failed = OidcController.callback(oidc("/cb", Plug.Conn.get_session(started)), %{"provider" => "google", "state" => "other", "code" => "abc"})
    assert redirected_to(failed) =~ ~r"^/login\?error=.+&return_to=%2Fplan$"
  end
end
