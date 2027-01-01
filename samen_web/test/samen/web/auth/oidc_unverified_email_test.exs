defmodule Samen.Web.Auth.OidcUnverifiedEmailTest do
  @moduledoc """
  What an identity provider's sign-in creates and keeps when the provider did not confirm the person's email address.

    * a claim without a verified email provisions nothing (no org, user, credential, membership or identity) and the
      login page says why;
    * a provider the operator declares `trust_email: true` counts an ABSENT `email_verified` claim as verified; an
      explicit `false` (boolean or string) is still unverified;
    * an account created through a provider with an identity but no confirmed address keeps signing in through that
      identity until the address is proved by mail; when it is proved (the confirm link, the confirm code, or a
      completed password reset) the identities bound before that moment are removed and their sessions revoked;
    * an identity linked to an account whose address was already confirmed is untouched by a later reset.

  Each refusal sits next to the positive control of the same path.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2, put_private: 3, get_session: 2, put_session: 3, fetch_session: 1]

  require Ash.Query

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.Hasher
  alias Samen.Auth.TokenMint
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink
  alias Samen.Identity.Confirm
  alias Samen.Identity.OidcLink
  alias Samen.Identity.Register
  alias Samen.Identity.Reset
  alias Samen.Web.Auth
  alias Samen.Web.Auth.OidcController
  alias Samen.Web.Mount
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @password "correct horse battery staple"
  @new_password "a brand new password 123"
  @session_params_key "samen_oidc_session_params"
  @secret_key_base String.duplicate("a", 64)
  @counted [Identity.Org, Identity.Credential, Identity.User, Identity.Membership, Identity.UserIdentity]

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

  # -- harness ------------------------------------------------------------------------

  defp link_mods,
    do: %{
      org: Identity.Org,
      credential: Identity.Credential,
      user: Identity.User,
      membership: Identity.Membership,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      auth_token: Identity.AuthToken,
      repo: Repo
    }

  defp register_mods,
    do: %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Repo}

  defp confirm_mods,
    do: %{
      credential: Identity.Credential,
      auth_token: Identity.AuthToken,
      login_failure: Identity.LoginFailure,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      repo: Repo
    }

  defp reset_mods,
    do: %{credential: Identity.Credential, auth_token: Identity.AuthToken, session: Identity.Session, user_identity: Identity.UserIdentity, repo: Repo}

  defp unique_email, do: "unverified-#{System.unique_integer([:positive])}@example.test"
  defp uid, do: "google-sub-#{System.unique_integer([:positive])}"

  defp client do
    n = System.unique_integer([:positive])
    %{build_conn() | remote_ip: {10, rem(n, 250), rem(div(n, 250), 250), 12}}
  end

  defp claims(email, uid, verified) do
    base = %{provider: "google", provider_uid: uid, email: email, first_name: "Ada", last_name: "Lovelace"}
    if verified == :absent, do: base, else: Map.put(base, :email_verified, verified)
  end

  defp counts, do: Enum.map(@counted, &Ash.count!(&1, authorize?: false))
  defp sessions, do: Ash.count!(Identity.Session, authorize?: false)
  defp location(conn), do: conn |> get_resp_header("location") |> List.first()

  defp credential_for(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    Identity.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :verified_at, :password_hash, :hash_scheme])
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp identities(credential_id),
    do: Identity.UserIdentity |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)

  defp session_revoked?(id) do
    [row] = Identity.Session |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:id, :revoked_at]) |> Ash.read!(authorize?: false)
    not is_nil(row.revoked_at)
  end

  # An account whose address is confirmed (a password account).
  defp confirmed_account!(email \\ unique_email()) do
    attrs = %{org_name: "Unverified Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "Lovelace", email: email, password: @password}
    {:ok, result} = Register.register(attrs, register_mods())
    {:ok, _} = Confirm.consume(result.raw_verify_token, confirm_mods())
    Map.put(result, :email, email)
  end

  # An account with no password whose address is not confirmed, holding one identity and one live session.
  defp sso_only_account!(email \\ unique_email(), provider_uid \\ uid()) do
    {:ok, bidx} = BlindIndex.compute(email)

    credential =
      Identity.Credential
      |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
      |> Ash.Changeset.force_change_attribute(:password_hash, nil)
      |> Ash.Changeset.force_change_attribute(:hash_scheme, nil)
      |> Ash.Changeset.force_change_attribute(:verified_at, nil)
      |> Ash.create!()

    identity = bind_identity!(credential.id, provider_uid)
    session = live_session!(credential.id)
    %{email: email, bidx: bidx, credential: credential, identity: identity, session: session, provider_uid: provider_uid}
  end

  defp bind_identity!(credential_id, provider_uid) do
    Identity.UserIdentity
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:provider, :google)
    |> Ash.Changeset.force_change_attribute(:provider_uid, provider_uid)
    |> Ash.Changeset.force_change_attribute(:linked_at, DateTime.utc_now())
    |> Ash.create!()
  end

  defp live_session!(credential_id) do
    Identity.Session
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:token_digest, :crypto.strong_rand_bytes(16) |> Base.encode16())
    |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.utc_now() |> DateTime.add(60, :day))
    |> Ash.create!()
  end

  # -- a claim without a verified email provisions nothing -------------------------------

  describe "an unverified claim provisions nothing" do
    test "a claim whose email_verified is false, the string false, null or absent provisions nothing and writes no row" do
      for verified <- [false, "false", nil, :absent] do
        before = counts()

        assert {:error, :email_unverified} =
                 OidcLink.link_or_provision(claims(unique_email(), uid(), verified), link_mods(), signup: true)

        assert counts() == before
      end
    end

    test "a verified claim provisions nothing unless the provider opted into signup" do
      before = counts()

      assert {:error, :no_account} = OidcLink.link_or_provision(claims(unique_email(), uid(), true), link_mods())
      assert counts() == before
    end

    test "the string true counts as a verified claim" do
      email = unique_email()

      assert {:ok, %{status: :provisioned}} =
               OidcLink.link_or_provision(claims(email, uid(), "true"), link_mods(), signup: true)

      refute is_nil(credential_for(email).verified_at)
    end

    test "a verified claim with signup: true provisions a verified account (positive control)" do
      email = unique_email()
      before = counts()

      assert {:ok, %{status: :provisioned, credential_id: cid}} =
               OidcLink.link_or_provision(claims(email, uid(), true), link_mods(), signup: true)

      refute is_nil(credential_for(email).verified_at)
      assert length(identities(cid)) == 1
      assert counts() == Enum.map(before, &(&1 + 1))
    end
  end

  # -- a provider the operator trusts for email -------------------------------------------

  describe "trust_email: true" do
    test "an absent email_verified claim provisions a verified account; without the option it provisions nothing" do
      email = unique_email()
      before = counts()

      assert {:error, :email_unverified} =
               OidcLink.link_or_provision(claims(email, uid(), :absent), link_mods(), signup: true)

      assert counts() == before

      assert {:ok, %{status: :provisioned}} =
               OidcLink.link_or_provision(claims(email, uid(), :absent), link_mods(), signup: true, trust_email: true)

      refute is_nil(credential_for(email).verified_at)
    end

    test "an explicit email_verified false or the string false is still unverified and writes no row" do
      for verified <- [false, "false"] do
        before = counts()

        assert {:error, :email_unverified} =
                 OidcLink.link_or_provision(claims(unique_email(), uid(), verified), link_mods(), signup: true, trust_email: true)

        assert counts() == before
      end
    end

    test "an absent claim links to a confirmed account only for a trusted provider" do
      account = confirmed_account!()
      c = claims(account.email, uid(), :absent)

      assert {:error, :email_unverified} = OidcLink.link_or_provision(c, link_mods(), signup: true)
      assert identities(account.credential.id) == []

      assert {:ok, %{status: :linked, credential_id: cid}} =
               OidcLink.link_or_provision(c, link_mods(), signup: true, trust_email: true)

      assert cid == account.credential.id

      # an explicit false still links nothing for a trusted provider
      other = confirmed_account!()

      assert {:error, :email_unverified} =
               OidcLink.link_or_provision(claims(other.email, uid(), false), link_mods(), trust_email: true)

      assert identities(other.credential.id) == []
    end
  end

  # -- an account created without a confirmed address ------------------------------------

  describe "an account with an identity and no confirmed address" do
    test "keeps signing in through its identity until the address is proved" do
      a = sso_only_account!()

      assert {:ok, %{status: :signed_in, credential_id: cid}} =
               OidcLink.link_or_provision(claims(a.email, a.provider_uid, false), link_mods(), signup: true)

      assert cid == a.credential.id
    end

    test "the confirm link removes the identity and revokes its sessions; the identity then gets no session and links nothing" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      assert {:ok, _} = Confirm.consume(raw, confirm_mods())

      refute is_nil(credential_for(a.email).verified_at)
      assert identities(a.credential.id) == []
      assert session_revoked?(a.session.id)

      assert {:error, :email_unverified} =
               OidcLink.link_or_provision(claims(a.email, a.provider_uid, false), link_mods(), signup: true)

      assert identities(a.credential.id) == []
    end

    test "the confirm code removes the identity and revokes its sessions" do
      a = sso_only_account!()
      {:ok, _row, code} = TokenMint.mint_code(Identity.AuthToken, a.credential.id, a.bidx, 900)

      assert {:ok, _} = Confirm.consume_code(a.credential.id, code, confirm_mods())

      assert identities(a.credential.id) == []
      assert session_revoked?(a.session.id)
    end

    test "a completed password reset removes the identity, revokes its sessions, confirms the account and sets the new password" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)

      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())

      credential = credential_for(a.email)
      refute is_nil(credential.verified_at)
      assert Hasher.verify(@new_password, credential.password_hash, credential.hash_scheme)
      assert identities(a.credential.id) == []
      assert session_revoked?(a.session.id)

      assert {:error, :email_unverified} =
               OidcLink.link_or_provision(claims(a.email, a.provider_uid, false), link_mods(), signup: true)
    end

    test "an identity bound after the address was confirmed survives" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)
      {:ok, _} = Confirm.consume(raw, confirm_mods())

      assert {:ok, %{status: :linked}} =
               OidcLink.link_or_provision(claims(a.email, uid(), true), link_mods(), signup: true)

      {:ok, _row, reset_raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)
      assert {:ok, _} = Reset.consume(reset_raw, @new_password, reset_mods())
      assert length(identities(a.credential.id)) == 1
    end

    test "proving the address of an account that is already confirmed removes no identity and revokes no session" do
      account = confirmed_account!()
      {:ok, %{status: :linked}} = OidcLink.link_or_provision(claims(account.email, uid(), true), link_mods(), signup: true)
      session = live_session!(account.credential.id)

      assert {:ok, _} = Confirm.verify_credential(confirm_mods(), account.credential.id)

      assert length(identities(account.credential.id)) == 1
      refute session_revoked?(session.id)
    end

    test "a confirmed account keeps its identity and its sessions through a password reset (positive control)" do
      account = confirmed_account!()
      {:ok, %{status: :linked}} = OidcLink.link_or_provision(claims(account.email, uid(), true), link_mods(), signup: true)
      session = live_session!(account.credential.id)
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, account.credential.id, :password_reset, bidx, 3600)

      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())

      assert length(identities(account.credential.id)) == 1
      # the reset itself still revokes every session of the credential
      assert session_revoked?(session.id)
    end
  end

  describe "the pages and options a host mounts" do
    test "the confirm link page removes the identity and revokes its sessions" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      # opening the link leaves everything as it is
      assert client() |> get("/verify/#{raw}") |> html_response(200) =~ "confirm-submit"
      assert length(identities(a.credential.id)) == 1
      refute session_revoked?(a.session.id)

      conn = post(client(), "/verify/#{raw}")
      assert location(conn) =~ "verified="
      assert identities(a.credential.id) == []
      assert session_revoked?(a.session.id)
    end

    test "the reset page removes the identity, revokes its sessions and confirms the account" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)

      done = post(client(), "/reset/#{raw}", %{"reset" => %{"password" => @new_password}})
      assert location(done) == "/reset/#{raw}?reset=1"
      assert identities(a.credential.id) == []
      assert session_revoked?(a.session.id)
      refute is_nil(credential_for(a.email).verified_at)
    end

    test "the confirm code options the code page builds remove the identity of an account with a password" do
      account = register_only!()
      bind_identity!(account.credential.id, uid())
      session = live_session!(account.credential.id)
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, code} = TokenMint.mint_code(Identity.AuthToken, account.credential.id, bidx, 900)

      mods = Auth.ConfirmCode.mods(Mount.new(:auth, Samen.WebTest.Operator, Repo))
      assert {:ok, _} = Confirm.consume_code(account.credential.id, code, mods)

      assert identities(account.credential.id) == []
      assert session_revoked?(session.id)
    end
  end

  describe "the confirm page" do
    test "says what is left to do after an account with no password is confirmed by link; a password account is not told it" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      page = client() |> get(location(post(client(), "/verify/#{raw}"))) |> html_response(200)
      assert page =~ "Email verified"
      assert page =~ "Sign in with your identity provider"
      assert page =~ "Forgot password"

      account = register_only!()
      confirmed = client() |> get(location(post(client(), "/verify/#{account.raw_verify_token}"))) |> html_response(200)
      assert confirmed =~ "Email verified"
      refute confirmed =~ "Sign in with your identity provider"
    end
  end

  defp register_only! do
    email = unique_email()
    attrs = %{org_name: "Page Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "Lovelace", email: email, password: @password}
    {:ok, result} = Register.register(attrs, register_mods())
    Map.put(result, :email, email)
  end

  # -- the controller ----------------------------------------------------------------------

  defmodule StubStrategy do
    def authorize_url(config) do
      state = config[:test_state] || "stub-state"
      {:ok, %{url: "https://accounts.google.test/o/oauth2/auth?state=#{state}", session_params: %{state: state, nonce: "stub-nonce"}}}
    end

    def callback(config, _params), do: {:ok, %{user: config[:test_claims] || %{}}}
  end

  defp raw_claims(email, verified) do
    base = %{"sub" => uid(), "email" => email, "given_name" => "Ada", "family_name" => "Lovelace"}
    if verified == :absent, do: base, else: Map.put(base, "email_verified", verified)
  end

  defp run_callback(raw, provider_opts, privates \\ []) do
    state = "state-#{System.unique_integer([:positive])}"
    opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

    config = %{
      providers: %{
        google:
          [
            strategy: StubStrategy,
            client_id: "test-client",
            client_secret: "test-secret",
            redirect_uri: "https://app.test/auth/oidc/google/callback",
            strategy_opts: [test_claims: raw, test_state: state]
          ] ++ provider_opts
      }
    }

    conn =
      Plug.Test.conn(:get, "/auth/oidc/google/callback")
      |> Map.put(:secret_key_base, @secret_key_base)
      |> Plug.Session.call(opts)
      |> fetch_session()
      |> put_session(@session_params_key, %{"state" => state, "nonce" => "stub-nonce"})
      |> put_private(:samen_mount, Mount.new(:auth, Samen.WebTest.Operator, Repo))
      |> put_private(:samen_oidc_config, config)
      |> put_private(:samen_login_path, "/login")
      |> put_private(:samen_totp_path, "/2fa")

    conn = Enum.reduce(privates, conn, fn {key, value}, acc -> put_private(acc, key, value) end)

    OidcController.callback(conn, %{"provider" => "google", "state" => state, "code" => "abc"})
  end

  describe "the callback" do
    test "a claim without a verified email redirects to the login page with the reason and starts no session" do
      before = {counts(), sessions()}

      conn = run_callback(raw_claims(unique_email(), false), signup: true)

      assert location(conn) == "/login?error=email_unverified"
      assert is_nil(get_session(conn, Auth.session_token_key()))
      assert {counts(), sessions()} == before

      page = client() |> get("/login?error=email_unverified") |> html_response(200)

      assert page =~
               "Your identity provider did not confirm your email address. Sign up with a password, or ask your administrator."
    end

    test "the same claim from a provider with trust_email: true signs in; an explicit false does not" do
      before = sessions()

      ok = run_callback(raw_claims(unique_email(), :absent), signup: true, trust_email: true)
      assert is_binary(get_session(ok, Auth.session_token_key()))
      assert sessions() == before + 1

      refused = run_callback(raw_claims(unique_email(), false), signup: true, trust_email: true)
      assert location(refused) == "/login?error=email_unverified"
      assert is_nil(get_session(refused, Auth.session_token_key()))
      assert sessions() == before + 1
    end
  end

  # ===========================================================================
  # Round 2
  # ===========================================================================

  # -- one place reads a provider's options -----------------------------------------------

  defp with_app_providers(provider_opts, fun) do
    prev = Application.get_env(:samen_web, Samen.Web.Auth.Oidc)
    state = "state-#{System.unique_integer([:positive])}"
    raw = fn email, verified -> raw_claims(email, verified) end

    on_exit(fn -> restore(:samen_web, Samen.Web.Auth.Oidc, prev) end)

    fun.(fn email, verified ->
      claims = raw.(email, verified)

      Application.put_env(:samen_web, Samen.Web.Auth.Oidc,
        providers: %{
          google:
            [
              strategy: StubStrategy,
              client_id: "test-client",
              client_secret: "test-secret",
              redirect_uri: "https://app.test/auth/oidc/google/callback",
              strategy_opts: [test_claims: claims, test_state: state]
            ] ++ provider_opts
        }
      )

      run_callback_from_app_env(state)
    end)
  end

  defp run_callback_from_app_env(state) do
    opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

    conn =
      Plug.Test.conn(:get, "/auth/oidc/google/callback")
      |> Map.put(:secret_key_base, @secret_key_base)
      |> Plug.Session.call(opts)
      |> fetch_session()
      |> put_session(@session_params_key, %{"state" => state, "nonce" => "stub-nonce"})
      |> put_private(:samen_mount, Mount.new(:auth, Samen.WebTest.Operator, Repo))
      |> put_private(:samen_login_path, "/login")
      |> put_private(:samen_totp_path, "/2fa")

    OidcController.callback(conn, %{"provider" => "google", "state" => state, "code" => "abc"})
  end

  describe "provider options are read where the provider config is read" do
    test "trust_email: true in the app config provisions an account on an absent claim" do
      with_app_providers([signup: true, trust_email: true], fn call ->
        before = sessions()
        conn = call.(unique_email(), :absent)
        assert is_binary(get_session(conn, Auth.session_token_key()))
        assert sessions() == before + 1
      end)
    end

    test "signup: true in the app config provisions an account on a verified claim; without it no account is made" do
      with_app_providers([signup: true], fn call ->
        email = unique_email()
        conn = call.(email, true)
        assert is_binary(get_session(conn, Auth.session_token_key()))
        refute is_nil(credential_for(email))
      end)

      with_app_providers([], fn call ->
        email = unique_email()
        conn = call.(email, true)
        assert location(conn) == "/login?error=oidc_no_account"
        assert is_nil(credential_for(email))
      end)
    end

    test "a flag is on only for the boolean true" do
      for off <- ["false", "true", "0", 0, 1, nil] do
        with_app_providers([signup: true, trust_email: off], fn call ->
          email = unique_email()
          conn = call.(email, :absent)
          assert location(conn) == "/login?error=email_unverified"
          assert is_nil(credential_for(email))
        end)
      end

      for off <- ["true", 1] do
        with_app_providers([signup: off], fn call ->
          email = unique_email()
          conn = call.(email, true)
          assert location(conn) == "/login?error=oidc_no_account"
          assert is_nil(credential_for(email))
        end)
      end
    end
  end

  # -- one answer for an unverified claim -------------------------------------------------

  describe "an unverified claim is answered alike" do
    test "signup on or off, address known or new: the same redirect and the same page" do
      existing = confirmed_account!()

      answers =
        for signup <- [true, false], email <- [existing.email, unique_email()] do
          conn = run_callback(raw_claims(email, false), signup: signup)
          location(conn)
        end

      assert Enum.uniq(answers) == ["/login?error=email_unverified"]
    end
  end

  # -- the proof of an address is one event -----------------------------------------------

  defp enroll_totp!(credential_id) do
    {:ok, _} = Samen.Identity.Totp.enroll(%{credential: Identity.Credential, repo: Repo}, credential_id, Base.encode64("secret-bytes"), ["recovery-1"])
  end

  defp totp_on?(credential_id) do
    [c] = Identity.Credential |> Ash.Query.filter(id == ^credential_id) |> Ash.Query.ensure_selected([:id, :totp_enabled_at]) |> Ash.read!(authorize?: false)
    not is_nil(c.totp_enabled_at)
  end

  defp pending_token!(credential_id) do
    {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, credential_id, :totp_pending, nil, 300)
    raw
  end

  defp pending_usable?(raw), do: match?({:ok, _}, Samen.Auth.TokenConsume.consume_once(Identity.AuthToken, TokenMint.digest(raw), :totp_pending))

  describe "what the proof of an address retires" do
    test "a reset of an account with no password ends its second factor and its pending sign-in" do
      a = sso_only_account!()
      enroll_totp!(a.credential.id)
      pending = pending_token!(a.credential.id)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)

      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())

      refute pending_usable?(pending)
      refute totp_on?(a.credential.id)
      assert %{enrolled?: false} = Samen.Web.Auth.TotpStepUp.sign_in_state(Identity.Credential, a.credential.id)
      assert identities(a.credential.id) == []
    end

    test "the confirm link on an account with no password ends its second factor and its pending sign-in" do
      a = sso_only_account!()
      enroll_totp!(a.credential.id)
      pending = pending_token!(a.credential.id)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      assert {:ok, _} = Confirm.consume(raw, confirm_mods())

      refute pending_usable?(pending)
      refute totp_on?(a.credential.id)
      assert identities(a.credential.id) == []

      # "forgot password" then signs in without a second factor
      {:ok, _row, reset_raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)
      assert {:ok, _} = Reset.consume(reset_raw, @new_password, reset_mods())
      assert %{enrolled?: false} = Samen.Web.Auth.TotpStepUp.sign_in_state(Identity.Credential, a.credential.id)
    end

    test "a reset of a password account that was already confirmed keeps its second factor" do
      account = confirmed_account!()
      enroll_totp!(account.credential.id)
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, account.credential.id, :password_reset, bidx, 3600)

      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())
      assert totp_on?(account.credential.id)
    end

    test "a reset of an unconfirmed password account ends its second factor" do
      account = register_only!()
      enroll_totp!(account.credential.id)
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, account.credential.id, :password_reset, bidx, 3600)

      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())
      refute totp_on?(account.credential.id)
    end

    test "the code on a password account removes its identities and sessions and keeps its second factor" do
      account = register_only!()
      enroll_totp!(account.credential.id)
      bind_identity!(account.credential.id, uid())
      session = live_session!(account.credential.id)
      pending = pending_token!(account.credential.id)
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, code} = TokenMint.mint_code(Identity.AuthToken, account.credential.id, bidx, 900)

      assert {:ok, _} = Confirm.consume_code(account.credential.id, code, confirm_mods())

      assert totp_on?(account.credential.id)
      assert identities(account.credential.id) == []
      assert session_revoked?(session.id)
      refute pending_usable?(pending)
    end

    test "options without the resources the proof retires through are refused and nothing changes" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      for key <- [:user_identity, :session, :auth_token] do
        assert {:error, :identity_mods_missing} = Confirm.consume(raw, Map.delete(confirm_mods(), key))
      end

      assert {:error, :identity_mods_missing} = Confirm.verify_credential(Map.delete(confirm_mods(), :session), a.credential.id)
      assert {:error, :identity_mods_missing} = Reset.consume("not-a-token", @new_password, Map.delete(reset_mods(), :user_identity))

      assert is_nil(credential_for(a.email).verified_at)
      assert length(identities(a.credential.id)) == 1
      refute session_revoked?(a.session.id)

      # the token was not spent: the same link works with complete options
      assert {:ok, _} = Confirm.consume(raw, confirm_mods())
    end

    test "a failure inside the proof leaves the address unconfirmed, the identity bound and the password unchanged" do
      a = sso_only_account!()
      fail = Map.put(confirm_mods(), :after_claim, fn -> {:error, :injected_test_failure} end)

      assert {:error, :injected_test_failure} = Confirm.verify_credential(fail, a.credential.id)
      assert is_nil(credential_for(a.email).verified_at)
      assert length(identities(a.credential.id)) == 1
      refute session_revoked?(a.session.id)

      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)
      fail_reset = Map.put(reset_mods(), :after_claim, fn -> {:error, :injected_test_failure} end)

      assert {:error, :injected_test_failure} = Reset.consume(raw, @new_password, fail_reset)
      credential = credential_for(a.email)
      assert is_nil(credential.verified_at)
      assert is_nil(credential.password_hash)
      assert length(identities(a.credential.id)) == 1
    end

    test "the proof is audited once, and a proof that retires nothing writes no retirement row" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)
      assert {:ok, _} = Confirm.consume(raw, confirm_mods())

      details = Enum.map(Samen.AuditEvent.for_subject(Repo, a.credential.id), & &1.detail)
      assert Enum.count(details, &(&1 =~ "identity.auth.address_proof_retired")) == 1

      plain = register_only!()
      {:ok, _} = Confirm.consume(plain.raw_verify_token, confirm_mods())
      details = Enum.map(Samen.AuditEvent.for_subject(Repo, plain.credential.id), & &1.detail)
      refute Enum.any?(details, &(&1 =~ "identity.auth.address_proof_retired"))
    end

    test "a reset of an account that was already confirmed writes no confirmation row and sends no welcome" do
      account = confirmed_account!()
      before = Samen.AuditEvent.for_subject(Repo, account.credential.id) |> Enum.count(&(&1.detail =~ "identity.auth.email_verified"))
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, account.credential.id, :password_reset, bidx, 3600)

      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())

      after_count = Samen.AuditEvent.for_subject(Repo, account.credential.id) |> Enum.count(&(&1.detail =~ "identity.auth.email_verified"))
      assert after_count == before
    end

    test "the count of removed identities and the empty case" do
      a = sso_only_account!()
      bind_identity!(a.credential.id, uid())
      assert {:ok, 2} = OidcLink.remove_identities(confirm_mods(), a.credential.id)
      assert {:ok, 0} = OidcLink.remove_identities(confirm_mods(), a.credential.id)
    end
  end

  # -- exactly one proof ------------------------------------------------------------------

  describe "two proofs of one address (committed rows, two processes)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      :ok
    end

    test "the retirement runs once and an identity bound after the first proof survives the second" do
      a = sso_only_account!()
      parent = self()

      hook = fn ->
        send(parent, {:claimed, self()})

        receive do
          :go -> :ok
        after
          10_000 -> {:error, :timed_out}
        end
      end

      counting = fn ->
        send(parent, :second_claimed)
        :ok
      end

      first = Task.async(fn -> Confirm.verify_credential(Map.put(confirm_mods(), :after_claim, hook), a.credential.id) end)
      assert_receive {:claimed, holder}, 10_000
      second = Task.async(fn -> Confirm.verify_credential(Map.put(confirm_mods(), :after_claim, counting), a.credential.id) end)
      send(holder, :go)

      assert {:ok, _} = Task.await(first, 30_000)
      assert {:ok, _} = Task.await(second, 30_000)
      refute_received :second_claimed
      assert identities(a.credential.id) == []

      # an identity bound after the first proof is not touched by a later proof
      bind_identity!(a.credential.id, uid())
      assert {:ok, _} = Confirm.verify_credential(Map.put(confirm_mods(), :after_claim, counting), a.credential.id)
      refute_received :second_claimed
      assert length(identities(a.credential.id)) == 1

      purge!(a)
    end

    test "the socket notice goes out once per revoked session, after the proof committed" do
      a = sso_only_account!()
      parent = self()

      hook = fn digests ->
        send(parent, {:revoked, digests, Repo.in_transaction?()})
      end

      assert {:ok, _} = Confirm.verify_credential(Map.put(confirm_mods(), :on_sessions_revoked, hook), a.credential.id)

      assert_received {:revoked, digests, false}
      assert digests == [a.session.token_digest]
      refute_received {:revoked, _, _}

      purge!(a)
    end

    test "a reset's notice carries the sessions it revoked, once, after commit" do
      a = sso_only_account!()
      parent = self()
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)
      hook = fn digests -> send(parent, {:revoked, digests, Repo.in_transaction?()}) end

      assert {:ok, _} = Reset.consume(raw, @new_password, Map.put(reset_mods(), :on_sessions_revoked, hook))

      assert_received {:revoked, digests, false}
      assert digests == [a.session.token_digest]
      refute_received {:revoked, _, _}

      purge!(a)
    end
  end

  defp purge!(%{credential: credential}) do
    for table <- ["wot_auth_token", "woi_user_identity", "wos_session"] do
      Repo.query!("DELETE FROM #{table} WHERE #{table_credential_column(table)} = $1", [Ecto.UUID.dump!(credential.id)])
    end

    Repo.query!("DELETE FROM #{AshPostgres.DataLayer.Info.table(Identity.Credential)} WHERE #{id_column(Identity.Credential)} = $1", [Ecto.UUID.dump!(credential.id)])
  end

  defp table_credential_column("wot_auth_token"), do: "wot_credential_id"
  defp table_credential_column("woi_user_identity"), do: "woi_credential_id"
  defp table_credential_column("wos_session"), do: "wos_credential_id"
  defp id_column(resource), do: Ash.Resource.Info.attribute(resource, :id).source |> to_string()

  # -- a verified claim is a proof --------------------------------------------------------

  describe "a verified claim on an account with an identity and no confirmed address" do
    test "proves the address, replaces the earlier identity and starts a session" do
      a = sso_only_account!()
      y = uid()

      assert {:ok, %{status: :linked, credential_id: cid}} =
               OidcLink.link_or_provision(claims(a.email, y, true), link_mods(), signup: true)

      assert cid == a.credential.id
      refute is_nil(credential_for(a.email).verified_at)
      assert [%{provider_uid: ^y}] = identities(a.credential.id)
      assert session_revoked?(a.session.id)

      # the earlier identity gets nothing now
      assert {:error, :email_unverified} =
               OidcLink.link_or_provision(claims(a.email, a.provider_uid, false), link_mods(), signup: true)

      assert [%{provider_uid: ^y}] = identities(a.credential.id)
    end

    test "through the callback: the new identity has a session, the earlier one is refused and writes nothing" do
      a = sso_only_account!()
      y = uid()
      before = counts()

      ok = run_callback(Map.put(raw_claims(a.email, true), "sub", y), signup: true)
      assert is_binary(get_session(ok, Auth.session_token_key()))

      refused = run_callback(Map.put(raw_claims(a.email, false), "sub", a.provider_uid), signup: true)
      assert location(refused) == "/login?error=email_unverified"
      assert is_nil(get_session(refused, Auth.session_token_key()))
      assert counts() == before
    end

    test "an account with a password that is not confirmed is still refused" do
      account = register_only!()

      assert {:error, :email_unconfirmed} =
               OidcLink.link_or_provision(claims(account.email, uid(), true), link_mods(), signup: true)

      assert identities(account.credential.id) == []
    end

    test "options without what the proof needs link nothing" do
      a = sso_only_account!()

      assert {:error, :identity_mods_missing} =
               OidcLink.link_or_provision(claims(a.email, uid(), true), Map.delete(link_mods(), :session), signup: true)

      assert is_nil(credential_for(a.email).verified_at)
      assert [%{provider_uid: uid}] = identities(a.credential.id)
      assert uid == a.provider_uid
    end
  end

  # -- a session starts only for an identity that still exists ---------------------------

  describe "the session of an identity sign-in" do
    test "is not started when the identity was retired after it was resolved" do
      a = sso_only_account!()
      c = claims(a.email, a.provider_uid, false)

      assert {:ok, %{status: :signed_in} = result} = OidcLink.link_or_provision(c, link_mods(), signup: true)

      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)
      assert {:ok, _} = Confirm.consume(raw, confirm_mods())

      before = sessions()
      conn = OidcController.start_for_identity(callback_conn(), c, result)

      assert location(conn) == "/login?error=oidc_failed"
      assert is_nil(get_session(conn, Auth.session_token_key()))
      assert sessions() == before
    end

    test "is started for an identity that still exists (positive control)" do
      a = sso_only_account!()
      c = claims(a.email, a.provider_uid, false)
      assert {:ok, %{status: :signed_in} = result} = OidcLink.link_or_provision(c, link_mods(), signup: true)

      conn = OidcController.start_for_identity(callback_conn(), c, result)
      assert is_binary(get_session(conn, Auth.session_token_key()))
    end
  end

  defp callback_conn do
    opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

    Plug.Test.conn(:get, "/auth/oidc/google/callback")
    |> Map.put(:secret_key_base, @secret_key_base)
    |> Plug.Session.call(opts)
    |> fetch_session()
    |> put_private(:samen_mount, Mount.new(:auth, Samen.WebTest.Operator, Repo))
    |> put_private(:samen_login_path, "/login")
    |> put_private(:samen_totp_path, "/2fa")
  end

  describe "the code page's options" do
    test "tell the web layer which sockets to close" do
      account = register_only!()
      session = live_session!(account.credential.id)
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, code} = TokenMint.mint_code(Identity.AuthToken, account.credential.id, bidx, 900)

      topic = Auth.SessionSockets.live_socket_id(session.token_digest)
      Samen.WebTest.HomeEndpoint.subscribe(topic)

      conn = %Plug.Conn{private: %{phoenix_endpoint: Samen.WebTest.HomeEndpoint}}
      mods = Auth.ConfirmCode.mods(Mount.new(:auth, Samen.WebTest.Operator, Repo), conn)

      assert {:ok, _} = Confirm.consume_code(account.credential.id, code, mods)
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
      refute_receive %Phoenix.Socket.Broadcast{topic: ^topic}, 0
    end
  end

  # ===========================================================================
  # Round 3
  # ===========================================================================

  defp lock_error?(sql, params) do
    case Repo.query(sql, params) do
      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} -> true
      {:ok, _} -> false
    end
  end

  defp credential_lock_sql(mode),
    do: "SELECT #{id_column(Identity.Credential)} FROM #{AshPostgres.DataLayer.Info.table(Identity.Credential)} WHERE #{id_column(Identity.Credential)} = $1 #{mode} NOWAIT"

  # Runs inside a transaction: returns once another backend is blocked on a lock this backend holds. The bound is a
  # failure bound only (the test fails with a message when it is reached); it is never a way to pass.
  defp await_blocked_by_me!(checks_left \\ 400) do
    %{rows: [[blocked]]} =
      Repo.query!("SELECT count(*) FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid))")

    cond do
      blocked >= 1 ->
        :ok

      checks_left == 0 ->
        raise "no other backend became blocked on this transaction's locks within the bound"

      true ->
        receive do
        after
          25 -> await_blocked_by_me!(checks_left - 1)
        end
    end
  end

  defp hold_inside(fun) do
    parent = self()

    task =
      Task.async(fn ->
        fun.(fn ->
          send(parent, {:held, self()})

          receive do
            :go -> :ok
          end
        end)
      end)

    assert_receive {:held, holder}, 10_000
    {task, holder}
  end

  describe "a proof through a provider sign-in (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      :ok
    end

    test "sends the socket notice for the sessions it revoked, once, after commit" do
      a = sso_only_account!()
      parent = self()
      hook = fn digests -> send(parent, {:revoked, digests, Repo.in_transaction?()}) end

      conn = run_callback(Map.put(raw_claims(a.email, true), "sub", uid()), [signup: true], samen_on_sessions_revoked: hook)

      assert is_binary(get_session(conn, Auth.session_token_key()))
      assert_received {:revoked, digests, false}
      assert digests == [a.session.token_digest]
      refute_received {:revoked, _, _}

      purge!(a)
    end
  end

  describe "the proof's locks (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      :ok
    end

    test "a proof in progress holds the credential row against another lock; once it committed the row is free" do
      a = sso_only_account!()
      id = Ecto.UUID.dump!(a.credential.id)

      {task, holder} =
        hold_inside(fn hold ->
          Confirm.verify_credential(Map.put(confirm_mods(), :after_claim, fn -> hold.() end), a.credential.id)
        end)

      assert lock_error?(credential_lock_sql("FOR NO KEY UPDATE"), [id])
      send(holder, :go)
      assert {:ok, _} = Task.await(task, 30_000)
      refute lock_error?(credential_lock_sql("FOR NO KEY UPDATE"), [id])

      purge!(a)
    end

    test "an identity sign-in in progress holds the identity row against an update" do
      a = sso_only_account!()
      id = Ecto.UUID.dump!(a.identity.id)

      {task, holder} =
        hold_inside(fn hold ->
          OidcLink.with_live_identity(link_mods(), :google, a.provider_uid, hold)
        end)

      sql = "SELECT woi_id FROM woi_user_identity WHERE woi_id = $1 FOR UPDATE NOWAIT"
      assert lock_error?(sql, [id])
      send(holder, :go)
      assert {:ok, :ok} = Task.await(task, 30_000)
      refute lock_error?(sql, [id])

      purge!(a)
    end

    test "the notice names a session a concurrent sign-in committed while it held the identity" do
      a = sso_only_account!()
      parent = self()
      hook = fn digests -> send(parent, {:revoked, digests}) end

      {signin, holder} =
        hold_inside(fn hold ->
          OidcLink.with_live_identity(link_mods(), :google, a.provider_uid, fn ->
            hold.()
            # The session is created only once the proof is waiting for a lock of this sign-in. The wait is on that
            # database state, not on time: how long the proof side takes to get there differs from machine to
            # machine, and the order of what each side reads is what this test pins.
            await_blocked_by_me!()
            live_session!(a.credential.id)
          end)
        end)

      # the proof runs in this process and waits for the credential, which the sign-in holds: the sign-in's session is
      # committed before the notice is read
      send(holder, :go)
      mods = Map.put(confirm_mods(), :on_sessions_revoked, hook)

      assert {:ok, _} = Confirm.verify_credential(mods, a.credential.id)
      assert {:ok, late} = Task.await(signin, 30_000)
      assert_received {:revoked, digests}
      assert Enum.sort(digests) == Enum.sort([a.session.token_digest, late.token_digest])
      assert session_revoked?(late.id)

      purge!(a)
    end

    test "a proof outside a transaction is refused" do
      a = sso_only_account!()
      assert {:error, :not_in_transaction} = Confirm.prove(confirm_mods(), a.credential.id)
      assert is_nil(credential_for(a.email).verified_at)
      purge!(a)
    end
  end

  describe "what follows a proof, in order" do
    test "the socket notice goes out before the audit rows, the unused link and the welcome" do
      a = sso_only_account!()
      parent = self()

      hook = fn _digests ->
        rows = Samen.AuditEvent.for_subject(Repo, a.credential.id) |> Enum.count(&(&1.detail =~ "identity.auth.email_verified"))
        send(parent, {:audit_rows_at_notice, rows})
      end

      assert {:ok, _} = Confirm.verify_credential(Map.put(confirm_mods(), :on_sessions_revoked, hook), a.credential.id)
      assert_received {:audit_rows_at_notice, 0}
    end

    test "a reset of a confirmed account names the sessions it revoked" do
      account = confirmed_account!()
      session = live_session!(account.credential.id)
      parent = self()
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, account.credential.id, :password_reset, bidx, 3600)
      hook = fn digests -> send(parent, {:revoked, digests}) end

      assert {:ok, _} = Reset.consume(raw, @new_password, Map.put(reset_mods(), :on_sessions_revoked, hook))
      assert_received {:revoked, [digest]}
      assert digest == session.token_digest
    end
  end

  describe "an enrollment that was started and not finished" do
    defp half_enroll!(credential_id) do
      [c] = Identity.Credential |> Ash.Query.filter(id == ^credential_id) |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false)

      c
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:totp_secret, Base.encode64("half-secret"))
      |> Ash.update!()
    end

    defp secret_stored?(credential_id) do
      %{rows: [[secret]]} =
        Repo.query!("SELECT #{Ash.Resource.Info.attribute(Identity.Credential, :totp_secret).source} FROM #{AshPostgres.DataLayer.Info.table(Identity.Credential)} WHERE #{id_column(Identity.Credential)} = $1", [
          Ecto.UUID.dump!(credential_id)
        ])

      not is_nil(secret)
    end

    test "is cleared by the proof of an account with no password" do
      a = sso_only_account!()
      half_enroll!(a.credential.id)
      assert secret_stored?(a.credential.id)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      assert {:ok, _} = Confirm.consume(raw, confirm_mods())
      refute secret_stored?(a.credential.id)
    end

    test "is cleared by a reset, and kept by the code on an account with a password" do
      a = sso_only_account!()
      half_enroll!(a.credential.id)
      {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)
      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())
      refute secret_stored?(a.credential.id)

      account = register_only!()
      half_enroll!(account.credential.id)
      {:ok, bidx} = BlindIndex.compute(account.email)
      {:ok, _row, code} = TokenMint.mint_code(Identity.AuthToken, account.credential.id, bidx, 900)
      assert {:ok, _} = Confirm.consume_code(account.credential.id, code, confirm_mods())
      assert secret_stored?(account.credential.id)
    end
  end
end
