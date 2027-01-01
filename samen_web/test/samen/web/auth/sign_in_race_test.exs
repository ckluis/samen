defmodule Samen.Web.Auth.SignInRaceTest do
  @moduledoc """
  A sign-in that is under way while the password is reset ends with the reset: `Samen.Auth.SessionCreate.create/3` reads the
  credential's row under a share lock and compares what the person proved. Rows are committed, because two connections take part.
  """
  use Samen.WebTest.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  require Ash.Query

  alias Samen.Auth.{SessionCreate, TokenMint}
  alias Samen.Identity.{Confirm, OidcLink, Register, Reset, SignIn}
  alias Samen.Scopes.Identity.{AuthToken, Credential, Membership, Org, Session, User, UserIdentity}
  alias Samen.Web.Auth
  alias Samen.Web.Auth.{SessionController, Totp, TotpStepUp}
  alias Samen.Web.Mount

  @old "correct horse battery staple"
  @new "a different passphrase 42"

  setup do
    prev = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    on_exit(fn -> if prev, do: Application.put_env(:samen_core, :delivery_env, prev), else: Application.delete_env(:samen_core, :delivery_env) end)
    :ok
  end

  defp mods, do: %{session: Session, org: Org, membership: Membership, user: User, credential: Credential, repo: Repo}
  defp reset_mods, do: %{credential: Credential, auth_token: AuthToken, session: Session, user_identity: UserIdentity, repo: Repo}

  defp account! do
    email = "race-#{System.unique_integer([:positive])}@example.test"
    attrs = %{org_name: "Race #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "Lovelace", email: email, password: @old}
    {:ok, result} = Register.register(attrs, %{org: Org, credential: Credential, user: User, membership: Membership, auth_token: AuthToken, repo: Repo})
    Samen.WebTest.SpineAccounts.confirm!(result)
    Map.put(result, :email, email)
  end

  defp proved!(email) do
    {:ok, credential} = SignIn.authenticate(email, @old, %{credential: Credential})
    {credential.id, Confirm.sign_in_basis(credential)}
  end

  defp reset!(credential_id) do
    {:ok, _row, raw} = TokenMint.mint(AuthToken, credential_id, :password_reset, nil, 600)
    {:ok, _} = Reset.consume(raw, @new, reset_mods())
  end

  defp live(credential_id), do: Session |> Ash.Query.filter(credential_id == ^credential_id and is_nil(revoked_at)) |> Ash.count!(authorize?: false)

  describe "SessionCreate.create/3" do
    test "RED: a sign-in that proved the old password starts no session after the reset; CONTROL: without a reset it does" do
      a = account!()
      {id, proved} = proved!(a.email)
      assert {:ok, _, _} = SessionCreate.create(mods(), id, proved: proved)

      reset!(id)
      assert {:error, :sign_in_outdated} = SessionCreate.create(mods(), id, proved: proved)
      assert live(id) == 0
    end

    test "RED: an account that is gone, and one that has to confirm its address, start none; a caller without the credential module is refused" do
      a = account!()
      {id, proved} = proved!(a.email)
      assert {:error, :sign_in_outdated} = SessionCreate.create(mods(), Ash.UUID.generate(), [])
      assert {:error, :sign_in_outdated} = SessionCreate.create(Map.delete(mods(), :credential), id, proved: proved)

      Repo.query!("UPDATE woc_credential SET woc_verified_at = NULL WHERE woc_id = $1", [Ecto.UUID.dump!(id)])
      assert {:error, :sign_in_outdated} = SessionCreate.create(mods(), id, proved: proved)
      assert live(id) == 0
    end

    test "an account without a password: its basis changes when its address is confirmed or the account is closed" do
      with_none = %{password_hash: nil, verified_at: DateTime.utc_now()}
      closed = %{password_hash: nil, verified_at: nil}
      assert Confirm.sign_in_basis(with_none) == Confirm.sign_in_basis(with_none)
      refute Confirm.sign_in_basis(with_none) == Confirm.sign_in_basis(closed)
      assert Confirm.sign_in_basis(%{password_hash: "h", verified_at: nil}) == Confirm.password_fingerprint("h")
    end
  end

  describe "Samen.Identity.OidcLink.with_live_identity/4" do
    test "an identity sign-in locks the account before the identity, as a proof of the address does" do
      a = account!()
      uid = "race-#{System.unique_integer([:positive])}"

      {:ok, %{status: :linked}} =
        OidcLink.link_or_provision(%{provider: "google", provider_uid: uid, email: a.email, email_verified: true}, Map.merge(mods(), %{user_identity: UserIdentity, auth_token: AuthToken}), [])

      test = self()
      :telemetry.attach("sign-in-order", [:samen, :web_test, :repo, :query], fn _e, _m, %{query: sql}, _c -> if self() == test and sql =~ "FOR SHARE", do: send(test, {:locked, sql}) end, nil)
      on_exit(fn -> :telemetry.detach("sign-in-order") end)
      assert {:ok, :ran} = OidcLink.with_live_identity(Map.merge(mods(), %{user_identity: UserIdentity}), "google", uid, fn -> :ran end)
      assert_received {:locked, first}
      assert_received {:locked, second}
      assert first =~ "credential"
      assert second =~ "user_identity"
    end
  end

  describe "with two connections (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      :ok
    end

    test "a sign-in that holds the account makes the reset wait, and its session ends with the others" do
      a = account!()
      {id, proved} = proved!(a.email)
      parent = self()

      signin =
        Task.async(fn ->
          Repo.transaction(fn ->
            {:ok, session, _raw} = SessionCreate.create(mods(), id, proved: proved)
            send(parent, {:held, self()})
            await_blocked_by_me!()
            session
          end)
        end)

      assert_receive {:held, _}, 10_000
      reset!(id)
      assert {:ok, session} = Task.await(signin, 30_000)
      assert %{revoked_at: %DateTime{}} = Session |> Ash.Query.filter(id == ^session.id) |> Ash.Query.select([:revoked_at]) |> Ash.read_one!(authorize?: false)
      assert live(id) == 0
      purge!(a)
    end
  end

  describe "the second step" do
    test "RED: a step armed with the old password after the reset starts no session; CONTROL: with what holds now it does" do
      a = account!()
      {id, proved} = proved!(a.email)
      secret = enroll!(id)
      reset!(id)

      refute signed_in?(second_step(id, proved, secret))
      assert live(id) == 0

      {:ok, now} = SignIn.authenticate(a.email, @new, %{credential: Credential})
      Repo.query!("UPDATE woc_credential SET woc_totp_last_verified_at = NULL WHERE woc_id = $1", [Ecto.UUID.dump!(id)])
      assert signed_in?(second_step(id, Confirm.sign_in_basis(now), secret))
    end
  end

  defp purge!(%{credential: %{id: id}, org: %{id: org_id}}) do
    for table <- ~w(wos_session wot_auth_token), do: Repo.query!("DELETE FROM #{table} WHERE #{String.slice(table, 0, 3)}_credential_id = $1", [Ecto.UUID.dump!(id)])
    for table <- ~w(wom_membership wou_user), do: Repo.query!("DELETE FROM #{table} WHERE #{String.slice(table, 0, 3)}_org_id = $1", [Ecto.UUID.dump!(org_id)])
    Repo.query!("DELETE FROM woc_credential WHERE woc_id = $1", [Ecto.UUID.dump!(id)])
    Repo.query!("DELETE FROM woo_org WHERE woo_id = $1", [Ecto.UUID.dump!(org_id)])
  end

  defp enroll!(id) do
    secret = Totp.generate_secret()
    {:ok, _, _} = Totp.confirm_enrollment(%{credential: Credential, repo: Repo}, id, secret, NimbleTOTP.verification_code(secret))
    secret
  end

  # the pending step is armed after the reset, which is what a sign-in that was under way does
  defp second_step(id, proved, secret) do
    mount = Mount.new(:auth, Samen.WebTest.Operator, Repo)
    opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "salt", encryption_salt: "esalt")

    conn =
      conn(:post, "/2fa")
      |> Map.put(:secret_key_base, String.duplicate("a", 64))
      |> Plug.Session.call(opts)
      |> fetch_session()
      |> put_private(:samen_mount, mount)
      |> put_private(:samen_login_path, "/login")
      |> put_private(:samen_totp_path, "/2fa")

    {:ok, conn} = TotpStepUp.challenge(conn, mount, id, proved: proved)
    SessionController.verify_totp(conn, %{"code" => NimbleTOTP.verification_code(secret)})
  end

  defp signed_in?(conn), do: is_binary(get_session(conn, Auth.session_token_key()))

  # the bound is one of failure only
  defp await_blocked_by_me!(left \\ 400) do
    %{rows: [[blocked]]} = Repo.query!("SELECT count(*) FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid))")

    cond do
      blocked >= 1 -> :ok
      left == 0 -> raise "the reset did not wait for the sign-in"
      true -> receive do after 25 -> await_blocked_by_me!(left - 1) end
    end
  end
end
