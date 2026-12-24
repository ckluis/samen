defmodule Samen.Web.Auth.MailDeclaredNoneTest do
  @moduledoc """
  A deployment whose operator declared it sends no mail (`config :samen_core, :mail_declared_none, true`):

    1. the sign-up page and the "forgot password" page say plainly that no mail is sent and that the administrator
       sets accounts and passwords, and show no form;
    2. `POST /signup` creates nothing and sends nothing; `POST /reset` mints no token and sends nothing;
    3. with the flag false (the default) both pages are the forms they always were, and the same two requests create
       the account and send the mail (the control that makes the refusals above mean something).
  """
  use Samen.WebTest.DataCase, async: false

  @moduletag :capture_log

  import Phoenix.ConnTest

  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink
  alias Samen.Identity.AccountCreate
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @notice "This deployment sends no mail, so accounts and passwords are set by the administrator."

  setup do
    prev = Application.get_env(:samen_core, :mail_declared_none)
    prev_env = Application.get_env(:samen_core, :delivery_env)
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    Application.put_env(:samen_core, :delivery_env, :test)
    Application.put_env(:samen_core, EmailWorker, adapter: LocalSink)
    SecurityHost.arm!()

    on_exit(fn ->
      restore(:mail_declared_none, prev)
      restore(:delivery_env, prev_env)
      restore(EmailWorker, prev_worker)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore(key, val), do: Application.put_env(:samen_core, key, val)

  defp declare_none!, do: Application.put_env(:samen_core, :mail_declared_none, true)

  defp mods do
    %{
      org: Identity.Org,
      credential: Identity.Credential,
      user: Identity.User,
      membership: Identity.Membership,
      auth_token: Identity.AuthToken,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      repo: Samen.WebTest.Repo
    }
  end

  defp counts do
    for {k, m} <- [org: Identity.Org, credential: Identity.Credential, token: Identity.AuthToken], into: %{} do
      {k, Ash.count!(m, authorize?: false)}
    end
  end

  # The mail the sink holds for one address's credential (the ring is bounded, so a total count would not move once it is full).
  defp mail_for(address) do
    {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)
    require Ash.Query

    case Identity.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.read!(authorize?: false) do
      [credential] -> for m <- LocalSink.messages(), m.to_subscriber_id == credential.id, do: m.template
      [] -> []
    end
  end

  defp signup_params(email) do
    %{
      "registration" => %{
        "org_name" => "None Co #{System.unique_integer([:positive])}",
        "first_name" => "Ada",
        "last_name" => "Lovelace",
        "email" => email,
        "password" => "correct horse battery staple"
      }
    }
  end

  test "mail declared none: the sign-up page says so and shows no form" do
    declare_none!()
    html = build_conn() |> get("/signup") |> html_response(200)
    assert html =~ @notice
    refute html =~ ~s|id="registration-form"|
  end

  test "mail declared none: the reset page says so and shows no form" do
    declare_none!()
    html = build_conn() |> get("/reset") |> html_response(200)
    assert html =~ @notice
    refute html =~ ~s|id="reset-request-form"|
  end

  test "mail declared none: POST /signup creates nothing and sends nothing" do
    declare_none!()
    before = counts()
    address = "none-#{System.unique_integer([:positive])}@example.test"

    conn = post(build_conn(), "/signup", signup_params(address))

    assert redirected_to(conn) == "/signup"
    assert counts() == before
    assert mail_for(address) == []
  end

  test "mail declared none: POST /reset mints no token and sends nothing, for an address that has an account" do
    address = "none-#{System.unique_integer([:positive])}@example.test"
    {:ok, _} = AccountCreate.create(%{email: address, password: "a long enough password", org_name: "N Co"}, mods())
    declare_none!()
    before = counts()
    mail = mail_for(address)

    conn = post(build_conn(), "/reset", %{"reset" => %{"email" => address}})

    assert redirected_to(conn) == "/reset"
    assert counts() == before
    assert mail_for(address) == mail
    refute "password_reset" in mail_for(address)
  end

  test "control, flag false: both pages are the forms, and the same requests create the account and send mail" do
    signup_html = build_conn() |> get("/signup") |> html_response(200)
    assert signup_html =~ ~s|id="registration-form"|
    refute signup_html =~ @notice
    reset_html = build_conn() |> get("/reset") |> html_response(200)
    assert reset_html =~ ~s|id="reset-request-form"|
    refute reset_html =~ @notice

    before = counts()
    address = "none-#{System.unique_integer([:positive])}@example.test"
    _ = post(build_conn(), "/signup", signup_params(address))

    after_signup = counts()
    assert after_signup.credential == before.credential + 1
    assert "email_verify" in mail_for(address)

    _ = post(build_conn(), "/reset", %{"reset" => %{"email" => address}})
    assert counts().token > after_signup.token
    assert "password_reset" in mail_for(address)
  end

  defp unconfirmed_account!(address) do
    {:ok, reg} =
      Samen.Identity.Register.register(
        %{org_name: "Resend Co", email: address, password: "a long enough password", first_name: "A", last_name: "B"},
        Map.take(mods(), [:org, :credential, :user, :membership, :auth_token, :repo])
      )

    reg
  end

  test "mail declared none: POST /verify/resend mints no token and sends nothing, and offers no mail action" do
    address = "none-#{System.unique_integer([:positive])}@example.test"
    unconfirmed_account!(address)
    declare_none!()
    before = counts()
    mail = mail_for(address)

    conn = post(build_conn(), "/verify/resend", %{"resend" => %{"email" => address}})

    assert redirected_to(conn) == "/signup"
    assert counts() == before
    assert mail_for(address) == mail

    html = build_conn() |> get("/signup?resent=1") |> html_response(200)
    refute html =~ ~s|id="resend-form"|
  end

  test "mail declared none: POST /verify/code/resend mints no token and sends nothing; the code page offers no new code" do
    address = "none-#{System.unique_integer([:positive])}@example.test"
    # the sign-up that put the marker in the session ran while mail was configured
    signed_up = post(build_conn(), "/signup", signup_params(address))
    assert redirected_to(signed_up) =~ "/verify/code"
    client = recycle(signed_up)

    mail = mail_for(address)
    assert mail != []
    declare_none!()
    before = counts()

    conn = post(client, "/verify/code/resend", %{})
    assert redirected_to(conn) == "/verify/code"
    assert counts() == before
    assert mail_for(address) == mail

    html = client |> get("/verify/code") |> html_response(200)
    refute html =~ ~s|id="confirm-code-resend-form"|
  end

  test "control, flag false: the new-code and new-link forms are offered and the requests mint and send" do
    address = "none-#{System.unique_integer([:positive])}@example.test"
    unconfirmed_account!(address)
    before = counts()
    mail = mail_for(address)
    _ = post(build_conn(), "/verify/resend", %{"resend" => %{"email" => address}})
    assert counts().token > before.token
    assert length(mail_for(address)) > length(mail)
    assert build_conn() |> get("/signup?resent=1") |> html_response(200) =~ ~s|id="resend-form"|
  end

  test "the flag defaults to false" do
    Application.delete_env(:samen_core, :mail_declared_none)
    refute Samen.Delivery.MailDeclaredNone.declared?()
  end
end
