defmodule Samen.Web.Auth.ConfirmCodePathsTest do
  @moduledoc """
  Every other way a session could start, for an account whose address is not confirmed yet. For each: the account
  gets no session through it, or the path itself proves the address.

    * password sign-in — the code page, no session (`confirm_code_flow_test.exs` carries the full set);
    * OIDC — an existing unconfirmed account is not linked to an IdP identity and gets no session; a claim without a
      verified email provisions no account;
    * remember-me — the cookie is written only where a session is, and an unconfirmed sign-in has none;
    * invitation — accepting writes a credential that is confirmed by the invitation itself and starts no session; an
      existing unconfirmed credential that accepts stays unconfirmed and signs in through the code page;
    * password reset — starts no session; it confirms the address, so the next sign-in goes straight in;
    * API tokens — minting one needs a signed-in session, which an unconfirmed account does not have (no test of its
      own: there is no unauthenticated mint path);
    * the code page's forms are CSRF-protected.

  Each refusal sits next to the positive control of the same path for a confirmed account.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2, put_private: 3, get_session: 2, put_session: 3, fetch_session: 1]

  require Ash.Query

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.TokenMint
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink
  alias Samen.Identity.Confirm
  alias Samen.Identity.Invite
  alias Samen.Identity.OidcLink
  alias Samen.Identity.Register
  alias Samen.Web.Auth
  alias Samen.Web.Auth.OidcController
  alias Samen.Web.Mount
  alias Samen.WebTest.Operator, as: Op
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @password "correct horse battery staple"
  @session_params_key "samen_oidc_session_params"
  @secret_key_base String.duplicate("a", 64)

  setup do
    prev_env = Application.get_env(:samen_core, :delivery_env)
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    prev_armed = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    Application.put_env(:samen_core, :delivery_env, :test)
    Application.put_env(:samen_core, EmailWorker, adapter: LocalSink)
    SecurityHost.arm!()

    on_exit(fn ->
      restore(:samen_core, :delivery_env, prev_env)
      restore(:samen_core, EmailWorker, prev_worker)
      restore(SecurityHost.otp_app(), :auth_required?, prev_armed)
    end)

    :ok
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, val), do: Application.put_env(app, key, val)

  # -- harness ---------------------------------------------------------------------

  defp register_mods,
    do: %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Repo}

  defp confirm_mods,
    do: %{credential: Identity.Credential, auth_token: Identity.AuthToken, login_failure: Identity.LoginFailure, user_identity: Identity.UserIdentity, session: Identity.Session, repo: Repo}

  defp invite_mods,
    do: %{
      invitation: Identity.Invitation,
      credential: Identity.Credential,
      user: Identity.User,
      membership: Identity.Membership,
      auth_token: Identity.AuthToken,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      repo: Repo
    }

  defp unique_email, do: "paths-#{System.unique_integer([:positive])}@example.test"

  defp client do
    n = System.unique_integer([:positive])
    %{build_conn() | remote_ip: {10, rem(n, 250), rem(div(n, 250), 250), 11}}
  end

  defp register!(email \\ unique_email()) do
    attrs = %{org_name: "Paths Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "Lovelace", email: email, password: @password}
    {:ok, result} = Register.register(attrs, register_mods())
    Map.put(result, :email, email)
  end

  defp confirmed!(email \\ unique_email()) do
    account = register!(email)
    {:ok, _} = Confirm.consume(account.raw_verify_token, confirm_mods())
    account
  end

  defp login(conn, email, password \\ @password),
    do: post(conn, "/login", %{"login" => %{"email" => email, "password" => password}})

  defp location(conn), do: conn |> get_resp_header("location") |> List.first()
  defp sessions, do: Ash.count!(Identity.Session, authorize?: false)

  defp credential_for(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    Identity.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :verified_at])
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp identities(credential_id),
    do: Identity.UserIdentity |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)

  # -- OIDC (a stubbed IdP, the callback driven as oidc_totp_stepup_test.exs does) ------

  defmodule OidcStubStrategy do
    def authorize_url(config) do
      state = config[:test_state] || "stub-state"
      {:ok, %{url: "https://accounts.google.test/o/oauth2/auth?state=#{state}", session_params: %{state: state, nonce: "stub-nonce"}}}
    end

    def callback(config, _params), do: {:ok, %{user: config[:test_claims] || %{}}}
  end

  defp claims(email, verified?) do
    %{
      "sub" => "google-sub-#{System.unique_integer([:positive])}",
      "email" => email,
      "given_name" => "Ada",
      "family_name" => "Lovelace",
      "email_verified" => verified?
    }
  end

  defp stub_config(claims, state, signup?) do
    %{
      providers: %{
        google: [
          strategy: OidcStubStrategy,
          client_id: "test-client",
          client_secret: "test-secret",
          signup: signup?,
          redirect_uri: "https://app.test/auth/oidc/google/callback",
          strategy_opts: [test_claims: claims, test_state: state]
        ]
      }
    }
  end

  defp run_callback(claims, signup?) do
    state = "state-#{System.unique_integer([:positive])}"
    opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

    conn =
      Plug.Test.conn(:get, "/auth/oidc/google/callback")
      |> Map.put(:secret_key_base, @secret_key_base)
      |> Plug.Session.call(opts)
      |> fetch_session()
      |> put_session(@session_params_key, %{"state" => state, "nonce" => "stub-nonce"})
      |> put_private(:samen_mount, Mount.new(:auth, Samen.WebTest.Operator, Repo))
      |> put_private(:samen_oidc_config, stub_config(claims, state, signup?))
      |> put_private(:samen_login_path, "/login")
      |> put_private(:samen_totp_path, "/2fa")

    OidcController.callback(conn, %{"provider" => "google", "state" => state, "code" => "abc"})
  end

  describe "OIDC" do
    test "an IdP email that names an unconfirmed password account links nothing and starts no session; for a confirmed account it does" do
      unconfirmed = register!()
      before = sessions()

      c = claims(unconfirmed.email, true)
      conn = run_callback(c, true)

      assert location(conn) == "/login?error=oidc_unconfirmed"
      assert is_nil(get_session(conn, Auth.session_token_key()))
      assert sessions() == before
      assert identities(unconfirmed.credential.id) == []

      # the kernel answer behind it
      link_mods = %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, user_identity: Identity.UserIdentity, session: Identity.Session, auth_token: Identity.AuthToken, repo: Repo}

      assert {:error, :email_unconfirmed} =
               OidcLink.link_or_provision(%{provider: "google", provider_uid: "u-1", email: unconfirmed.email, email_verified: true}, link_mods)

      # positive control: the same IdP answer for a confirmed account signs in
      confirmed = confirmed!()
      ok = run_callback(claims(confirmed.email, true), true)
      assert is_binary(get_session(ok, Auth.session_token_key()))
      assert sessions() == before + 1
      assert length(identities(confirmed.credential.id)) == 1
    end

    test "an unconfirmed password account that already has an IdP identity gets no session from it either" do
      account = register!()
      c = claims(account.email, true)

      Identity.UserIdentity
      |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:credential_id, account.credential.id)
      |> Ash.Changeset.force_change_attribute(:provider, :google)
      |> Ash.Changeset.force_change_attribute(:provider_uid, c["sub"])
      |> Ash.Changeset.force_change_attribute(:linked_at, DateTime.utc_now())
      |> Ash.create!()

      before = sessions()
      conn = run_callback(c, true)
      assert location(conn) == "/login?error=oidc_unconfirmed"
      assert is_nil(get_session(conn, Auth.session_token_key()))
      assert sessions() == before
    end

    test "the sign-in page tells that person what to do: sign in with the password and enter the code" do
      page = client() |> get("/login?error=oidc_unconfirmed") |> html_response(200)
      assert page =~ "Confirm your email address first: sign in with your password and enter the code we send you."
    end

    test "an account with no password that the IdP leg provisioned without a verified email signs in as before" do
      email = unique_email()
      {:ok, bidx} = BlindIndex.compute(email)

      credential =
        Identity.Credential
        |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
        |> Ash.Changeset.force_change_attribute(:password_hash, nil)
        |> Ash.Changeset.force_change_attribute(:hash_scheme, nil)
        |> Ash.Changeset.force_change_attribute(:verified_at, nil)
        |> Ash.create!()

      c = claims(email, false)

      Identity.UserIdentity
      |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:credential_id, credential.id)
      |> Ash.Changeset.force_change_attribute(:provider, :google)
      |> Ash.Changeset.force_change_attribute(:provider_uid, c["sub"])
      |> Ash.Changeset.force_change_attribute(:linked_at, DateTime.utc_now())
      |> Ash.create!()

      before = sessions()

      conn = run_callback(c, true)
      assert is_binary(get_session(conn, Auth.session_token_key()))
      assert sessions() == before + 1
      assert is_nil(credential_for(email).verified_at)
      assert is_nil(Ash.get!(Identity.Credential, credential.id, authorize?: false).password_hash)
    end

    test "an IdP claim without a verified email provisions nothing and starts no session" do
      email = unique_email()
      before = sessions()

      conn = run_callback(claims(email, false), true)
      assert location(conn) == "/login?error=email_unverified"
      assert is_nil(get_session(conn, Auth.session_token_key()))
      assert sessions() == before
      assert is_nil(credential_for(email))
    end
  end

  describe "remember-me" do
    test "an unconfirmed sign-in with remember-me writes no remember cookie; the confirmed one does (positive control)" do
      unconfirmed = register!()
      confirmed = confirmed!()

      params = fn email -> %{"login" => %{"email" => email, "password" => @password, "remember_me" => "true"}} end

      refused = post(client(), "/login", params.(unconfirmed.email))
      assert location(refused) == "/verify/code"
      assert is_nil(refused.resp_cookies["samen_remember_token"])

      ok = post(client(), "/login", params.(confirmed.email))
      assert ok.resp_cookies["samen_remember_token"]
    end
  end

  describe "invitation" do
    defp invite_into!(host, email, role \\ :member) do
      scope = %Samen.Scope{
        actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
      }

      {:ok, _invitation, raw} = Invite.create(invite_mods(), scope, %{email: email, role: role})
      raw
    end

    test "a person who accepts with a new password has a confirmed credential, and no session is started" do
      host = confirmed!()
      email = unique_email()
      before = sessions()

      assert {:ok, _} = Invite.accept(invite_mods(), invite_into!(host, email), password: @password)
      assert sessions() == before
      refute is_nil(credential_for(email).verified_at)

      # positive control: the invited person signs in without a code
      assert location(login(client(), email)) == "/home"
    end

    test "an existing unconfirmed credential that accepts sets a new password and confirms the address; the earlier password never signs in" do
      host = confirmed!()
      existing = register!()
      raw = invite_into!(host, existing.email)
      before = sessions()
      new_password = "a brand new password 123"

      # the accept asks for a new password: without one nothing changes
      assert {:error, :password_required} = Invite.accept(invite_mods(), raw)
      assert is_nil(credential_for(existing.email).verified_at)

      assert {:ok, _} = Invite.accept(invite_mods(), raw, password: new_password)
      assert sessions() == before
      refute is_nil(credential_for(existing.email).verified_at)

      # the earlier password is refused and starts no session; the new one goes straight in (positive control)
      refused = login(client(), existing.email)
      assert is_nil(get_session(refused, Auth.session_token_key()))
      assert location(login(client(), existing.email, new_password)) == "/home"
    end
  end

  describe "password reset" do
    test "resetting the password of an unconfirmed account starts no session and confirms the address; the next sign-in goes straight in" do
      account = register!()
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, account.credential.id, :password_reset, bidx, 3600)
      before = sessions()

      done = post(client(), "/reset/#{raw}", %{"reset" => %{"password" => "a brand new password 123"}})
      assert location(done) == "/reset/#{raw}?reset=1"
      assert is_nil(get_session(done, Auth.session_token_key()))
      assert sessions() == before
      refute is_nil(credential_for(account.email).verified_at)

      assert location(login(client(), account.email, "a brand new password 123")) == "/home"

      # positive control: a confirmed account that resets signs in directly with the new password
      confirmed = confirmed!()
      {:ok, cbidx} = BlindIndex.compute(confirmed.email)
      {:ok, _row, craw} = TokenMint.mint(Identity.AuthToken, confirmed.credential.id, :password_reset, cbidx, 3600)
      post(client(), "/reset/#{craw}", %{"reset" => %{"password" => "a brand new password 123"}})
      assert location(login(client(), confirmed.email, "a brand new password 123")) == "/home"
    end
  end

  describe "sessions that already exist" do
    defp session_row_for!(credential_id) do
      {:ok, _row, raw} =
        Samen.Auth.SessionCreate.create(%{session: Identity.Session, org: Identity.Org, membership: Identity.Membership, user: Identity.User}, credential_id)

      raw
    end

    test "a live session row of an unconfirmed password account opens nothing; a confirmed account's opens /home" do
      unconfirmed = register!()
      confirmed = confirmed!()
      token_key = Auth.session_token_key()

      stale = client() |> Plug.Test.init_test_session(%{token_key => session_row_for!(unconfirmed.credential.id)}) |> get("/home")
      assert location(stale) == "/login?return_to=%2Fhome"

      # positive control: the same kind of row for a confirmed account is signed in (a new owner goes to setup)
      live = client() |> Plug.Test.init_test_session(%{token_key => session_row_for!(confirmed.credential.id)}) |> get("/home")
      assert location(live) =~ "/onboarding"
    end

    test "the person whose session was ended signs in through the code page" do
      account = register!()
      _ = session_row_for!(account.credential.id)

      logged = login(client(), account.email)
      assert location(logged) == "/verify/code"
      assert is_nil(get_session(logged, Auth.session_token_key()))
    end

    test "the remember-me cookie of an unconfirmed password account starts nothing; a confirmed account's does" do
      unconfirmed = register!()
      confirmed = confirmed!()
      key = Auth.session_token_key()

      resurrect = fn raw ->
        signed =
          Plug.Test.conn(:get, "/")
          |> Map.put(:secret_key_base, @secret_key_base)
          |> Auth.write_remember_cookie(raw)

        cookie = signed.resp_cookies["samen_remember_token"].value
        opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

        Plug.Test.conn(:get, "/")
        |> Map.put(:secret_key_base, @secret_key_base)
        |> Plug.Test.put_req_cookie("samen_remember_token", cookie)
        |> Plug.Session.call(opts)
        |> Auth.Plug.call(Auth.Plug.init(namespace: Op))
        |> get_session(key)
      end

      assert resurrect.(session_row_for!(unconfirmed.credential.id)) == nil
      raw = session_row_for!(confirmed.credential.id)
      assert resurrect.(raw) == raw
    end

    test "the second-factor step for a credential that needs confirmation starts no session; a confirmed one gets one" do
      unconfirmed = register!()
      confirmed = confirmed!()

      totp = fn account ->
        secret = Samen.Web.Auth.Totp.generate_secret()
        code = NimbleTOTP.verification_code(secret)
        {:ok, _c, _recovery} = Samen.Web.Auth.Totp.confirm_enrollment(%{credential: Identity.Credential, repo: Repo}, account.credential.id, secret, code)
        {:ok, bidx} = BlindIndex.compute(account.email)
        {:ok, _row, pending} = TokenMint.mint(Identity.AuthToken, account.credential.id, :totp_pending, bidx, 300)
        NimbleTOTP.verification_code(secret) |> then(&{pending, &1})
      end

      post_2fa = fn {pending, code} ->
        client() |> Plug.Test.init_test_session(%{Auth.totp_pending_key() => pending}) |> post("/2fa", %{"code" => code})
      end

      before = sessions()
      refused = post_2fa.(totp.(unconfirmed))
      assert is_nil(get_session(refused, Auth.session_token_key()))
      assert location(refused) =~ "/login"
      assert sessions() == before

      ok = post_2fa.(totp.(confirmed))
      assert is_binary(get_session(ok, Auth.session_token_key()))
      assert sessions() == before + 1
    end

    test "an API key minted by an account whose address is not confirmed authenticates: key auth reads the key row and its membership, not the credential" do
      account = register!()

      assert {:ok, raw, _row} =
               Samen.Web.Settings.ApiKeys.mint(
                 Mount.new(:settings, Op, Repo, plane: Samen.Web.Plane.tenant()),
                 %Samen.Scope{actor: %{id: account.user.id, org_id: account.org.id, role: :owner, kind: :tenant, plane: :tenant}},
                 membership_id: account.membership.id,
                 minter_role: :owner,
                 scopes: %{all: [:read]}
               )

      digest = :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
      assert is_nil(credential_for(account.email).verified_at)
      assert %{id: _} = Samen.Scope.ApiKey.active_query(Identity.ApiKey, digest) |> Ash.read_one!(authorize?: false)
    end
  end

  # -- CSRF: the code page's forms go through the host's protect_from_forgery -------

  defmodule CsrfProbe do
    @behaviour Plug
    def init(opts), do: opts
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, Plug.CSRFProtection.get_csrf_token())
  end

  defmodule HostRouter do
    use Phoenix.Router
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    pipeline :browser do
      plug(:accepts, ["html"])
      plug(Plug.Session, store: :cookie, key: "_confirm_code_paths_test", signing_salt: "confirm-code-paths-salt")
      plug(:fetch_session)
      plug(:fetch_flash)
      plug(Samen.Web.SecureHeaders)
      plug(:protect_from_forgery)
    end

    scope "/" do
      pipe_through(:browser)
      forward("/csrf-probe", CsrfProbe)
      samen_auth_routes(namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo)
    end
  end

  describe "CSRF" do
    defp call(conn), do: HostRouter.call(%{conn | secret_key_base: @secret_key_base}, HostRouter.init([]))

    test "the code and new-code forms are refused without a CSRF token and accepted with one" do
      for path <- ["/verify/code", "/verify/code/resend"] do
        error =
          assert_raise Plug.Conn.WrapperError, fn ->
            Plug.Test.conn(:post, path, %{"code" => %{"code" => "123456"}}) |> call()
          end

        assert %Plug.CSRFProtection.InvalidCSRFTokenError{} = error.reason

        probe = Plug.Test.conn(:get, "/csrf-probe") |> call()

        conn =
          Plug.Test.conn(:post, path, %{"_csrf_token" => probe.resp_body, "code" => %{"code" => "123456"}})
          |> Plug.Test.recycle_cookies(probe)
          |> call()

        # with the token the request reaches the action (no marker here, so it answers with the sign-in page)
        assert conn.status == 302
        assert location(conn) == "/login"
      end
    end

    test "the form of an address-change link is refused without a CSRF token and answered with one" do
      error = assert_raise Plug.Conn.WrapperError, fn -> Plug.Test.conn(:post, "/email/unknown") |> call() end
      assert %Plug.CSRFProtection.InvalidCSRFTokenError{} = error.reason

      probe = Plug.Test.conn(:get, "/csrf-probe") |> call()
      conn = Plug.Test.conn(:post, "/email/unknown", %{"_csrf_token" => probe.resp_body}) |> Plug.Test.recycle_cookies(probe) |> Plug.Conn.put_private(:phoenix_endpoint, Samen.WebTest.SecurityEndpoint) |> call()
      assert conn.status == 302
      assert location(conn) =~ "status=invalid_token"
    end
  end
end
