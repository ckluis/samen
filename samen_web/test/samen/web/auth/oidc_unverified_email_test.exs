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
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @password "correct horse battery staple"
  @new_password "a brand new password 123"
  @session_params_key "samen_oidc_session_params"
  @secret_key_base String.duplicate("a", 64)
  @counted [Op.Org, Op.Credential, Op.User, Op.Membership, Op.UserIdentity]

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
    do: %{org: Op.Org, credential: Op.Credential, user: Op.User, membership: Op.Membership, user_identity: Op.UserIdentity, repo: Repo}

  defp register_mods,
    do: %{org: Op.Org, credential: Op.Credential, user: Op.User, membership: Op.Membership, auth_token: Op.AuthToken, repo: Repo}

  defp confirm_mods,
    do: %{
      credential: Op.Credential,
      auth_token: Op.AuthToken,
      login_failure: Op.LoginFailure,
      user_identity: Op.UserIdentity,
      session: Op.Session,
      repo: Repo
    }

  defp reset_mods,
    do: %{credential: Op.Credential, auth_token: Op.AuthToken, session: Op.Session, user_identity: Op.UserIdentity, repo: Repo}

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
  defp sessions, do: Ash.count!(Op.Session, authorize?: false)
  defp location(conn), do: conn |> get_resp_header("location") |> List.first()

  defp credential_for(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    Op.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :verified_at, :password_hash, :hash_scheme])
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp identities(credential_id),
    do: Op.UserIdentity |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)

  defp session_revoked?(id) do
    [row] = Op.Session |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:id, :revoked_at]) |> Ash.read!(authorize?: false)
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
      Op.Credential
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
    Op.UserIdentity
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:provider, :google)
    |> Ash.Changeset.force_change_attribute(:provider_uid, provider_uid)
    |> Ash.Changeset.force_change_attribute(:linked_at, DateTime.utc_now())
    |> Ash.create!()
  end

  defp live_session!(credential_id) do
    Op.Session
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
      {:ok, _row, raw} = TokenMint.mint(Op.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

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
      {:ok, _row, code} = TokenMint.mint_code(Op.AuthToken, a.credential.id, a.bidx, 900)

      assert {:ok, _} = Confirm.consume_code(a.credential.id, code, confirm_mods())

      assert identities(a.credential.id) == []
      assert session_revoked?(a.session.id)
    end

    test "a completed password reset removes the identity, revokes its sessions, confirms the account and sets the new password" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Op.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)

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
      {:ok, _row, raw} = TokenMint.mint(Op.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)
      {:ok, _} = Confirm.consume(raw, confirm_mods())

      assert {:ok, %{status: :linked}} =
               OidcLink.link_or_provision(claims(a.email, uid(), true), link_mods(), signup: true)

      {:ok, _row, reset_raw} = TokenMint.mint(Op.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)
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
      {:ok, _row, raw} = TokenMint.mint(Op.AuthToken, account.credential.id, :password_reset, bidx, 3600)

      assert {:ok, _} = Reset.consume(raw, @new_password, reset_mods())

      assert length(identities(account.credential.id)) == 1
      # the reset itself still revokes every session of the credential
      assert session_revoked?(session.id)
    end
  end

  describe "the pages and options a host mounts" do
    test "the confirm link page removes the identity and revokes its sessions" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Op.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      conn = get(client(), "/verify/#{raw}")
      assert location(conn) =~ "verified="
      assert identities(a.credential.id) == []
      assert session_revoked?(a.session.id)
    end

    test "the reset page removes the identity, revokes its sessions and confirms the account" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Op.AuthToken, a.credential.id, :password_reset, a.bidx, 3600)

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
      {:ok, _row, code} = TokenMint.mint_code(Op.AuthToken, account.credential.id, bidx, 900)

      mods = Auth.ConfirmCode.mods(Mount.new(:auth, Samen.WebTest.Operator, Repo))
      assert {:ok, _} = Confirm.consume_code(account.credential.id, code, mods)

      assert identities(account.credential.id) == []
      assert session_revoked?(session.id)
    end
  end

  describe "the confirm page" do
    test "says what is left to do after an account with no password is confirmed by link; a password account is not told it" do
      a = sso_only_account!()
      {:ok, _row, raw} = TokenMint.mint(Op.AuthToken, a.credential.id, :email_verify, a.bidx, 3600)

      page = client() |> get(location(get(client(), "/verify/#{raw}"))) |> html_response(200)
      assert page =~ "Email verified"
      assert page =~ "You have no sign-in method yet"
      assert page =~ "Forgot password"

      account = register_only!()
      confirmed = client() |> get(location(get(client(), "/verify/#{account.raw_verify_token}"))) |> html_response(200)
      assert confirmed =~ "Email verified"
      refute confirmed =~ "You have no sign-in method yet"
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

  defp run_callback(raw, provider_opts) do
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
end
