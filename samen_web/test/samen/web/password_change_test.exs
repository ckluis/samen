defmodule Samen.Web.PasswordChangeTest do
  @moduledoc """
  Changing one's own password (`<settings>/security/password`): driven with real logins through the real router and its
  CSRF-protected pipeline, by the form the page serves. The page has no other way to write.

  Each refusal is paired with the same request that succeeds.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.Auth.{SessionCreate, SessionResolve, TokenMint}
  alias Samen.Identity.{PasswordChange, SignIn}
  alias Samen.Web.Auth.{SessionSockets, Totp}
  alias Samen.Web.RateLimit
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.OpenWindow
  alias Samen.Scopes.Identity
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings/security/password"
  @current "correct horse battery staple"
  @new "a different long sentence"

  setup do
    OpenWindow.pin!([:password_change_credential, :totp_verify_credential])
    H.wire_notices()
    H.setup_accounts()
  end

  defp typed(changes \\ %{}), do: %{"password" => Map.merge(%{"current" => @current, "new" => @new, "again" => @new}, changes)}
  defp change(login, changes \\ %{}), do: login |> Browser.open(@path) |> Browser.submit("password-form", typed(changes))
  defp status(conn), do: conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("status")
  defp signs_in?(account, password), do: match?({:ok, _}, SignIn.authenticate(account.email, password, %{credential: Identity.Credential}))

  defp other_session!(account) do
    mods = %{session: Identity.Session, org: Identity.Org, membership: Identity.Membership, user: Identity.User}
    {:ok, _row, raw} = SessionCreate.create(mods, account.credential.id)
    raw
  end

  defp live?(raw), do: match?({:ok, _}, SessionResolve.resolve(Identity.Session, raw))

  defp enroll!(account) do
    secret = Totp.generate_secret()
    {:ok, _, codes} = Totp.confirm_enrollment(%{credential: Identity.Credential, repo: Repo}, account.credential.id, secret, NimbleTOTP.verification_code(secret))
    {secret, codes}
  end

  defp credential(account) do
    Identity.Credential
    |> Ash.Query.filter(id == ^account.credential.id)
    |> Ash.Query.ensure_selected([:password_hash, :hash_scheme, :totp_enabled_at])
    |> Ash.read_one!(authorize?: false)
  end

  defp token!(account, context) do
    {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, account.credential.id, context, "x", 3600)
    fn -> Samen.Auth.TokenConsume.live_rows(Identity.AuthToken, context, {:digest, TokenMint.digest(raw)}) != [] end
  end

  defp audits(account, detail),
    do: account.credential.id |> to_string() |> then(&Samen.AuditEvent.for_subject(Repo, &1)) |> Enum.count(&(&1.detail == "identity.auth.#{detail}"))

  # -- the change ----------------------------------------------------------------------------------------------------

  test "the new password signs in, the old one does not, this session stays and every other one ends", ctx do
    login = H.log_in(ctx.member)
    other = other_session!(ctx.member)
    bystander = other_session!(ctx.admin)
    topic = SessionSockets.live_socket_id_for_token(other)
    own = SessionSockets.live_socket_id_for_token(login.session["samen_session_token"])
    @endpoint.subscribe(topic)
    @endpoint.subscribe(own)
    reset_link = token!(ctx.member, :password_reset)
    pending = token!(ctx.member, :totp_pending)
    assert reset_link.() and pending.()

    conn = change(login)
    assert status(conn) == "changed"
    assert Browser.follow(conn) =~ "Your password was changed."

    assert signs_in?(ctx.member, @new)
    refute signs_in?(ctx.member, @current)
    assert live?(login.session["samen_session_token"])
    refute live?(other)
    assert live?(bystander)
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^topic}
    refute_receive %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^own}, 50
    refute reset_link.()
    refute pending.()

    assert audits(ctx.member, "password_changed") == 1
    own_users = Identity.User |> Ash.Query.filter(credential_id == ^ctx.member.credential.id) |> Ash.Query.select([:id]) |> Ash.read!(authorize?: false) |> Enum.map(& &1.id)
    assert [notice] = Samen.Scopes.Primitives.Notification |> Ash.Query.filter(event_type == "auth.password_changed") |> Ash.read!(authorize?: false)
    assert notice.recipient_id in own_users
  end

  test "a wrong current password, a weak one, the same one and a mistyped one change nothing; the right form does", ctx do
    login = H.log_in(ctx.member)
    other = other_session!(ctx.member)

    for {changes, expected} <- [
          {%{"current" => "not my password"}, "wrong_password"},
          {%{"new" => "short", "again" => "short"}, "weak_password"},
          {%{"new" => @current, "again" => @current}, "same_password"},
          {%{"again" => @new <> "x"}, "mismatch"}
        ] do
      conn = change(login, changes)
      assert status(conn) == expected
      page = Browser.follow(conn)
      assert page =~ "Nothing was changed"
      refute page =~ @new
      refute page =~ "not my password"
      refute redirected_to(conn) =~ "password="
      assert signs_in?(ctx.member, @current)
      assert live?(other)
    end

    assert audits(ctx.member, "password_change_failed") == 1
    assert audits(ctx.member, "password_changed") == 0
    assert status(change(login)) == "changed"
  end

  test "a post without the page's token is refused; a posted credential or session names nobody", ctx do
    login = H.log_in(ctx.member)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, false) |> post(@path, typed())
    end

    served = Browser.open(login, @path)
    extra = %{"credential_id" => ctx.owner.credential.id, "session_id" => Ash.UUID.generate()}
    assert status(Browser.submit(served, "password-form", Map.merge(typed(), extra))) == "changed"
    assert signs_in?(ctx.member, @new)
    refute signs_in?(ctx.owner, @new)
  end

  test "nobody signed in is sent to the login page, for the page and for the post", ctx do
    assert redirected_to(get(build_conn(), @path)) =~ "/login"
    assert redirected_to(post(Plug.Conn.put_private(build_conn(), :plug_skip_csrf_protection, true), @path, typed())) == "/login"
    assert signs_in?(ctx.member, @current)
    assert ctx.member |> H.log_in() |> Browser.open(@path) |> html_response(200) =~ "password-form"
  end

  test "the sixth attempt in a minute is refused, also with the right password", ctx do
    assert {5, _} = RateLimit.limit_for(:password_change_credential)
    login = H.log_in(ctx.member)
    for _ <- 1..5, do: assert(status(change(login, %{"current" => "wrong"})) == "wrong_password")
    assert status(change(login)) == "rate_limited"
    assert signs_in?(ctx.member, @current)
    # somebody else is not held up, and neither is this person once the minute is over
    assert status(change(H.log_in(ctx.admin))) == "changed"
    RateLimit.reset()
    assert status(change(login)) == "changed"
  end

  # -- two-factor ----------------------------------------------------------------------------------------------------

  test "with two-factor on a code is asked for: none and a wrong one change nothing, a current one does", ctx do
    login = H.log_in(ctx.member)
    refute html_response(Browser.open(login, @path), 200) =~ "password-code"
    {_secret, codes} = enroll!(ctx.member)
    assert html_response(Browser.open(login, @path), 200) =~ "password-code"
    enabled_at = credential(ctx.member).totp_enabled_at

    assert status(change(login)) == "wrong_code"
    assert status(change(login, %{"code" => "000000"})) == "wrong_code"
    assert signs_in?(ctx.member, @current)

    # a refusal after the code was right does not spend the code: the wrong password is judged first
    assert status(change(login, %{"code" => hd(codes), "current" => "wrong"})) == "wrong_password"
    assert status(change(login, %{"code" => hd(codes)})) == "changed"
    assert signs_in?(ctx.member, @new)
    assert credential(ctx.member).totp_enabled_at == enabled_at
    assert audits(ctx.member, "recovery_code_used") == 1

    # and it is spent now
    back = %{"current" => @new, "new" => @current, "again" => @current}
    RateLimit.reset()
    assert status(change(login, Map.put(back, "code", hd(codes)))) == "wrong_code"
    assert status(change(login, Map.put(back, "code", Enum.at(codes, 1)))) == "changed"
  end

  test "an authenticator code works once", ctx do
    login = H.log_in(ctx.member)
    {secret, _codes} = enroll!(ctx.member)
    code = NimbleTOTP.verification_code(secret)
    assert status(change(login, %{"code" => code})) == "changed"
    assert status(change(login, %{"code" => code, "current" => @new, "new" => @current, "again" => @current})) == "wrong_code"
    refute signs_in?(ctx.member, @current)
  end

  test "codes count against the budget of the sign-in", ctx do
    login = H.log_in(ctx.member)
    {_secret, codes} = enroll!(ctx.member)
    for _ <- 1..5, do: RateLimit.check(:totp_verify_credential, :credential, to_string(ctx.member.credential.id))
    assert status(change(login, %{"code" => hd(codes)})) == "rate_limited"
    RateLimit.reset()
    assert status(change(login, %{"code" => hd(codes)})) == "changed"
  end

  # -- people and hosts without a password ---------------------------------------------------------------------------

  test "a person who signs in through a provider gets the way to set a password, and a post is refused", ctx do
    login = H.log_in(ctx.member)
    form = Browser.open(login, @path)

    ctx.member
    |> credential()
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:password_hash, nil)
    |> Ash.update!()

    page = login |> Browser.open(@path) |> html_response(200)
    assert page =~ "password-provider-only"
    refute page =~ "password-form"
    assert status(Browser.submit(form, "password-form", typed())) == "no_password"
    assert is_nil(credential(ctx.member).password_hash)
    assert status(change(H.log_in(ctx.admin))) == "changed"
  end

  test "a host that has not opted in has no such page or post, and says who keeps the password", ctx do
    login = H.log_in(ctx.member)
    paths = for r <- Phoenix.Router.routes(Samen.WebTest.SecurityRouter), r.path =~ "security/password", do: {r.verb, r.path}
    assert {:post, @path} in paths and {:get, @path} in paths
    refute Enum.any?(paths, fn {_verb, path} -> path == "/settings/security/password" end)

    refute login |> Browser.open("/settings/security?org=#{ctx.org_id}") |> html_response(200) =~ "security-password-link"
    assert login |> Browser.open("/protected-settings/security?org=#{ctx.org_id}") |> html_response(200) =~ ~s(href="#{@path}")
  end

  test "the operator plane shows no form and refuses the post; the person's own page takes it", ctx do
    login = H.log_in(ctx.member)
    page = login |> Browser.open("/operator-settings/security/password") |> html_response(200)
    assert page =~ "password-operator-note"
    refute page =~ "password-form"
    conn = login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post("/operator-settings/security/password", typed())
    assert response(conn, 403)
    assert signs_in?(ctx.member, @current)
    assert status(change(login)) == "changed"
  end

  # -- two at once ---------------------------------------------------------------------------------------------------

  describe "with two connections" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      account = SpineAccounts.register!()
      on_exit(fn -> SpineAccounts.purge!([{account.org.id, account.credential.id}]) end)
      %{account: account}
    end

    test "of two changes at once one is made; the other finds its current password is no longer current", %{account: account} do
      test = self()
      session = other_session_id!(account)

      mods = %{
        credential: Identity.Credential,
        repo: Repo,
        session: Identity.Session,
        auth_token: Identity.AuthToken,
        user: Identity.User,
        check_code: fn _ -> {:error, :wrong_code} end
      }

      run = fn new, extra -> PasswordChange.run(Map.merge(mods, extra), account.credential.id, session, %{current: @current, new: new, code: ""}) end

      first =
        SpineAccounts.own_connection(fn ->
          run.("the first new password", %{
            after_lock: fn ->
              send(test, {:locked, self()})
              receive do: (:go -> :ok)
            end
          })
        end)

      assert_receive {:locked, pid}, 5_000
      second = SpineAccounts.own_connection(fn -> run.("the second new password", %{}) end)
      assert SpineAccounts.waits_for_lock?(second)
      send(pid, :go)

      assert {:ok, :password} = Task.await(first)
      assert {:error, :wrong_password} = Task.await(second)
      assert signs_in?(account, "the first new password")
    end
  end

  defp other_session_id!(account) do
    {:ok, row, _raw} = SessionCreate.create(%{session: Identity.Session, org: Identity.Org, membership: Identity.Membership, user: Identity.User}, account.credential.id)
    row.id
  end
end
