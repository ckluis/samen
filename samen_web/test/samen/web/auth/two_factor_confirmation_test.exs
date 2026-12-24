defmodule Samen.Web.Auth.TwoFactorConfirmationTest do
  @moduledoc """
  Turning two-factor on, off, onto another authenticator, and asking for new recovery codes each take a confirmation: a
  current authenticator or recovery code when two-factor is on, the current password when it is not. Driven with real
  logins, by the forms the page serves, through the CSRF-protected pipeline; the page has no other way to write.

  Each refusal is paired with the same request that succeeds.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.Web.Auth.Totp
  alias Samen.Web.RateLimit
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.Scopes.Identity
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings/security/2fa"

  setup do
    Samen.WebTest.OpenWindow.pin!([:password_change_credential, :totp_verify_credential])
    H.wire_notices()
    ctx = H.setup_accounts()
    Map.put(ctx, :login, H.log_in(ctx.member))
  end

  defp mods, do: %{credential: Identity.Credential, repo: Repo}

  defp enroll!(account) do
    secret = Totp.generate_secret()
    {:ok, _, codes} = Totp.confirm_enrollment(mods(), account.credential.id, secret, NimbleTOTP.verification_code(secret))
    {secret, codes}
  end

  defp state(account) do
    Identity.Credential
    |> Ash.Query.filter(id == ^account.credential.id)
    |> Ash.Query.select([:id, :totp_enabled_at, :totp_secret, :recovery_codes])
    |> Ash.read_one!(authorize?: false)
    |> Map.take([:totp_enabled_at, :totp_secret, :recovery_codes])
  end

  defp answer(conn), do: conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
  defp send_form(login, form, typed), do: login |> Browser.open(@path) |> Browser.submit(form, typed)
  defp confirmation(value), do: %{"confirmation" => value}

  # The enroll form as a person fills it in: the code the shown secret gives, and the confirmation.
  defp enroll(login, value) do
    served = Browser.open(login, @path)
    [_, b32] = Regex.run(~r/name="totp_secret" value="([^"]+)"/, html_response(served, 200))
    code = b32 |> Base.decode32!(padding: false) |> NimbleTOTP.verification_code()
    Browser.submit(served, "totp-enroll-confirm-form", %{"totp_enroll" => %{"code" => code}, "confirmation" => value})
  end

  defp audits(account, detail),
    do: account.credential.id |> to_string() |> then(&Samen.AuditEvent.for_subject(Repo, &1)) |> Enum.count(&(&1.detail == "identity.auth.#{detail}"))

  test "turning it off: no code, a wrong code and the password change nothing; a recovery code does", ctx do
    {_secret, codes} = enroll!(ctx.member)
    before = state(ctx.member)

    for value <- ["", "000000", "AAAA-BBBB", SpineAccounts.password()] do
      conn = send_form(ctx.login, "totp-disable-form", confirmation(value))
      assert answer(conn) == %{"error" => "confirmation"}
      assert Browser.follow(conn) =~ "nothing was changed"
      assert state(ctx.member) == before
    end

    assert audits(ctx.member, "two_factor_change_failed") == 1
    RateLimit.reset()
    conn = send_form(ctx.login, "totp-disable-form", confirmation(hd(codes)))
    assert answer(conn) == %{"disabled" => "1"}
    assert Browser.follow(conn) =~ "Two-factor authentication is off."
    assert is_nil(state(ctx.member).totp_enabled_at)
    assert audits(ctx.member, "recovery_code_used") == 1
  end

  test "turning it off takes an authenticator code too", ctx do
    {secret, _codes} = enroll!(ctx.member)
    assert answer(send_form(ctx.login, "totp-disable-form", confirmation(NimbleTOTP.verification_code(secret)))) == %{"disabled" => "1"}
    assert audits(ctx.member, "recovery_code_used") == 0
  end

  test "new recovery codes: refused without a current code, and made with one", ctx do
    {_secret, codes} = enroll!(ctx.member)
    before = state(ctx.member)
    assert answer(send_form(ctx.login, "totp-regenerate-form", confirmation(SpineAccounts.password()))) == %{"error" => "confirmation"}
    assert state(ctx.member) == before

    conn = send_form(ctx.login, "totp-regenerate-form", confirmation(hd(codes)))
    assert answer(conn) == %{"enrolled" => "1", "regenerated" => "1"}
    [shown] = Regex.run(~r/id="recovery-code-0"[^>]*>\s*([A-Z2-7]{4}-[A-Z2-7]{4})/, Browser.follow(conn), capture: :all_but_first)
    # the old set is dead, the new one works
    assert {:error, :wrong_code} = Totp.verify_factor(mods(), ctx.member.credential.id, Enum.at(codes, 1))
    assert {:ok, :recovery} = Totp.verify_factor(mods(), ctx.member.credential.id, shown)
  end

  test "another authenticator: the code of the new one alone is not enough", ctx do
    {_secret, codes} = enroll!(ctx.member)
    before = state(ctx.member)
    assert answer(enroll(ctx.login, "000000")) == %{"error" => "confirmation"}
    assert state(ctx.member) == before

    # a wrong code of the NEW authenticator after a right confirmation does not spend the recovery code
    typed = %{"totp_enroll" => %{"code" => "000000"}, "confirmation" => hd(codes)}
    assert answer(send_form(ctx.login, "totp-enroll-confirm-form", typed)) == %{"error" => "1"}
    assert state(ctx.member) == before

    assert answer(enroll(ctx.login, hd(codes))) == %{"enrolled" => "1"}
    refute state(ctx.member).totp_secret == before.totp_secret
  end

  test "turning it on asks for the current password", ctx do
    assert answer(enroll(ctx.login, "not the password")) == %{"error" => "confirmation"}
    assert is_nil(state(ctx.member).totp_enabled_at)
    assert answer(enroll(ctx.login, SpineAccounts.password())) == %{"enrolled" => "1"}
    refute is_nil(state(ctx.member).totp_enabled_at)
  end

  test "a person without a password is told how to set one, and a post is refused", ctx do
    served = Browser.open(ctx.login, @path)

    Identity.Credential
    |> Ash.get!(ctx.member.credential.id, authorize?: false)
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:password_hash, nil)
    |> Ash.update!()

    page = ctx.login |> Browser.open(@path) |> html_response(200)
    assert page =~ "totp-enroll-no-password"
    refute page =~ "totp-enroll-confirm-form"
    [_, b32] = Regex.run(~r/name="totp_secret" value="([^"]+)"/, html_response(served, 200))
    code = b32 |> Base.decode32!(padding: false) |> NimbleTOTP.verification_code()
    conn = Browser.submit(served, "totp-enroll-confirm-form", %{"totp_enroll" => %{"code" => code}, "confirmation" => ""})
    assert answer(conn) == %{"error" => "no_password"}
    assert is_nil(state(ctx.member).totp_enabled_at)
    # somebody with a password is let through
    assert answer(enroll(H.log_in(ctx.admin), SpineAccounts.password())) == %{"enrolled" => "1"}
  end

  test "the sixth code in a minute is refused, whichever form it is typed into, and it is the budget of the sign-in", ctx do
    {_secret, codes} = enroll!(ctx.member)
    for form <- ~w(totp-disable-form totp-regenerate-form totp-disable-form), do: send_form(ctx.login, form, confirmation("000000"))
    for _ <- 1..2, do: RateLimit.check(:totp_verify_credential, :credential, to_string(ctx.member.credential.id))
    conn = send_form(ctx.login, "totp-disable-form", confirmation(hd(codes)))
    assert answer(conn) == %{"error" => "rate_limited"}
    assert Browser.follow(conn) =~ "Too many attempts"
    refute is_nil(state(ctx.member).totp_enabled_at)
    RateLimit.reset()
    assert answer(send_form(ctx.login, "totp-disable-form", confirmation(hd(codes)))) == %{"disabled" => "1"}
  end

  test "the password asked for here and on the password page is one budget", ctx do
    for _ <- 1..5, do: assert(answer(enroll(ctx.login, "wrong")) == %{"error" => "confirmation"})
    assert answer(enroll(ctx.login, SpineAccounts.password())) == %{"error" => "rate_limited"}

    typed = %{"password" => %{"current" => SpineAccounts.password(), "new" => "a different sentence", "again" => "a different sentence"}}
    conn = ctx.login |> Browser.open("/protected-settings/security/password") |> Browser.submit("password-form", typed)
    assert answer(conn) == %{"status" => "rate_limited"}
    RateLimit.reset()
    assert answer(enroll(ctx.login, SpineAccounts.password())) == %{"enrolled" => "1"}
  end

  test "nobody signed in changes nothing, and a named credential is not acted on", ctx do
    {_secret, codes} = enroll!(ctx.member)
    typed = %{"confirmation" => hd(codes), "credential_id" => ctx.member.credential.id}
    raw = fn conn -> conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post(@path <> "/disable", typed) end
    assert answer(raw.(build_conn())) == %{"error" => "1"}
    # another person's session acts on that person's own account
    assert %{"error" => _} = answer(raw.(H.log_in(ctx.admin).conn))
    refute is_nil(state(ctx.member).totp_enabled_at)
    assert answer(raw.(ctx.login.conn)) == %{"disabled" => "1"}
  end
end
