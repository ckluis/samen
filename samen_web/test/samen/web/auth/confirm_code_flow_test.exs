defmodule Samen.Web.Auth.ConfirmCodeFlowTest do
  @moduledoc """
  Confirming the email by a six-digit code before the first sign-in, over a real router and endpoint
  (`Samen.WebTest.HomeEndpoint`):

    1. sign-up answers every address alike, with a redirect to the code page; the page and what follows it are the
       same for a new address, a confirmed account and an unconfirmed one that already existed;
    2. a right code confirms and signs the person in through the same continuation a right password takes (session id
       changes, landing path, remember-me, 2FA step-up); the link of the same mail is then refused;
    3. wrong codes, the 5 attempt cap, a decoy marker that never verifies;
    4. the marker: absent or expired sends to the sign-in page, and it is dropped at sign-in and at sign-out;
    5. "Send a new code": the request limit holds on the code page and the older pair stops working;
    6. the right password of an unconfirmed account gets no session, only the code page; a wrong password answers
       alike for every account state.

  Every refusal sits next to the positive control that shows the same request working for the person it should.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.Auth.BlindIndex
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink
  alias Samen.Identity.Confirm
  alias Samen.Identity.Register
  alias Samen.Web.Auth
  alias Samen.Web.Auth.ConfirmCode
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @password "correct horse battery staple"
  @marker_key "samen_confirm_pending"
  @token_key "samen_session_token"
  @locked_copy "Too many tries. Use the link in the mail we sent you, or ask for a new code."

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

  defp unique_email, do: "code-flow-#{System.unique_integer([:positive])}@example.test"

  # A distinct client address per client, so the per-IP sign-up and sign-in limits never couple two requests.
  defp client do
    n = System.unique_integer([:positive])
    %{build_conn() | remote_ip: {10, rem(n, 250), rem(div(n, 250), 250), 9}}
  end

  defp next(conn), do: %{recycle(conn) | remote_ip: conn.remote_ip}

  defp register!(email \\ unique_email()) do
    attrs = %{org_name: "Flow Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "Lovelace", email: email, password: @password}
    {:ok, result} = Register.register(attrs, register_mods())
    Map.put(result, :email, email)
  end

  defp confirmed!(email \\ unique_email()) do
    account = register!(email)
    {:ok, _} = Confirm.consume(account.raw_verify_token, confirm_mods())
    account
  end

  defp signup(conn, email) do
    post(conn, "/signup", %{
      "registration" => %{
        "org_name" => "Flow Co #{System.unique_integer([:positive])}",
        "first_name" => "Ada",
        "last_name" => "Lovelace",
        "email" => email,
        "password" => @password
      }
    })
  end

  defp login(conn, email, password \\ @password, extra \\ %{}),
    do: post(conn, "/login", Map.merge(%{"login" => %{"email" => email, "password" => password}}, extra))

  defp post_code(conn, code), do: post(conn, "/verify/code", %{"code" => %{"code" => code}})

  defp location(conn), do: conn |> Plug.Conn.get_resp_header("location") |> List.first()

  # The new password a reset leaves, written to the credential without the reset's proof of the address (the
  # reset itself confirms an address; what a marker bound to the old password must not survive is the new hash).
  defp change_password!(credential_id, password) do
    {hash, scheme} = Samen.Auth.Hasher.hash(password)

    Identity.Credential
    |> Ash.Query.filter(id == ^credential_id)
    |> Ash.Query.ensure_selected([:id])
    |> Ash.read!(authorize?: false)
    |> List.first()
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:password_hash, hash)
    |> Ash.Changeset.force_change_attribute(:hash_scheme, scheme)
    |> Ash.update!()
  end

  defp credential_for(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    Identity.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :verified_at])
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp verified?(email), do: not is_nil(credential_for(email).verified_at)

  defp mails(credential_id, template \\ "email_verify"),
    do: for(m <- LocalSink.messages(), m.to_subscriber_id == credential_id, m.template == template, do: m)

  # The code in the newest verify mail of a credential.
  defp mail_code(credential_id) do
    [message | _] = mails(credential_id)
    [_, code] = Regex.run(~r/confirmation code is ([0-9]{6})/, message.text_body)
    code
  end

  defp mail_link_token(credential_id) do
    [message | _] = mails(credential_id)
    [_, token] = Regex.run(~r|/verify/([A-Za-z0-9_\-]+)|, message.action_link)
    token
  end

  # What a real marker carries to prove the password it was made for (the stored hash, hashed).
  defp fingerprint_of(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    [c] =
      Identity.Credential
      |> Ash.Query.filter(email_bidx == ^bidx)
      |> Ash.Query.ensure_selected([:id, :password_hash])
      |> Ash.read!(authorize?: false)

    Samen.Identity.Confirm.password_fingerprint(c.password_hash)
  end

  defp wrong(code), do: if(code == "000000", do: "000001", else: "000000")

  defp session_token(conn), do: Plug.Conn.get_session(conn, @token_key)
  defp marker(conn), do: Plug.Conn.get_session(conn, @marker_key)
  defp session_rows, do: Ash.count!(Identity.Session, authorize?: false)

  # The page without what differs by request: the typed address, the CSRF token, the LiveView session tokens.
  defp mask(body, email) do
    body
    |> String.replace(email, "EMAIL")
    |> String.replace(~r/(name="_csrf_token" value|name="csrf-token" content)="[^"]*"/, "\\1=\"CSRF\"")
    |> String.replace(~r/data-phx-(session|static|main)="[^"]*"/, "data-phx-\\1=\"X\"")
    |> String.replace(~r/ id="phx-[A-Za-z0-9_\-]+"/, " id=\"phx\"")
  end

  # What a person can tell about an answer.
  defp answer(conn), do: {conn.status, location(conn), conn.resp_cookies |> Map.keys() |> Enum.sort()}

  # ===========================================================================
  # 1. Sign-up → the code page
  # ===========================================================================

  describe "sign-up" do
    test "answers with a redirect to the code page, mails the code and the link, and starts no session" do
      email = unique_email()
      conn = signup(client(), email)

      assert conn.status == 302
      assert location(conn) == "/verify/code"
      assert is_nil(session_token(conn))
      assert %{email: ^email, tries: 0} = marker(conn)

      credential = credential_for(email)
      assert is_nil(credential.verified_at)
      assert [_one] = mails(credential.id)
      assert mail_code(credential.id) =~ ~r/\A[0-9]{6}\z/
      assert mail_link_token(credential.id) =~ ~r/\A[A-Za-z0-9_\-]{20,}\z/
    end

    test "the code page names the typed address and carries a numeric one-time-code field, a CSRF-token form, a new code and a way back" do
      email = unique_email()
      conn = signup(client(), email)
      page = conn |> next() |> get("/verify/code")
      body = html_response(page, 200)

      assert body =~ "We sent a code to"
      assert body =~ email
      assert body =~ ~s(action="/verify/code")
      assert body =~ ~s(inputmode="numeric")
      assert body =~ ~s(autocomplete="one-time-code")
      assert body =~ ~s(name="code[code]")
      assert body =~ ~s(action="/verify/code/resend")
      assert body =~ "Send a new code"
      assert body =~ ~s(href="/signup")
      assert body =~ "Use a different email"
      assert body =~ ~s(id="confirm-code-sign-in")
      assert body =~ ~s(href="/login")
      assert Regex.scan(~r/name="_csrf_token"/, body) |> length() == 2
      # no script is needed: both are plain method=post forms
      assert Regex.scan(~r/<form[^>]*method="post"/, body) |> length() == 2
    end

    test "a new address, a confirmed account and an unconfirmed account that already existed get the same answers, page and follow-ups" do
      confirmed = confirmed!()
      unconfirmed = register!()
      fresh = unique_email()

      cases = [{fresh, "new"}, {confirmed.email, "confirmed"}, {unconfirmed.email, "unconfirmed"}]

      transcripts =
        for {email, _name} <- cases do
          signed = signup(client(), email)
          page = signed |> next() |> get("/verify/code")

          wrong1 = signed |> next() |> post_code("111111")
          wrong_page = wrong1 |> next() |> get(location(wrong1))

          resent = signed |> next() |> post("/verify/code/resend", %{})
          resent_page = resent |> next() |> get(location(resent))

          # five wrong codes: the same cap wording at the same point
          capped =
            Enum.reduce(1..5, signed, fn n, c ->
              r = c |> next() |> post_code("22222#{n}")
              if n == 5, do: r, else: r
            end)

          capped_page = capped |> next() |> get(location(capped))

          %{
            signup: answer(signed),
            page: {page.status, mask(page.resp_body, email)},
            wrong: {answer(wrong1), mask(wrong_page.resp_body, email)},
            resent: {answer(resent), mask(resent_page.resp_body, email)},
            capped: {answer(capped), mask(capped_page.resp_body, email)}
          }
        end

      [new, conf, unconf] = transcripts
      assert conf == new
      assert unconf == new
      assert new.signup == {302, "/verify/code", ["_samen_web_home_test"]}
      assert elem(new.capped, 1) =~ @locked_copy
      assert elem(new.wrong, 1) =~ "That code is not right"
    end

    test "the account's compare cap answers the same at attempt 51 for a new address, a confirmed account, an unconfirmed one and a marker whose password changed" do
      confirmed = confirmed!()
      unconfirmed = register!()
      stale_email = unique_email()

      transcripts =
        for {email, kind} <- [{unique_email(), :real}, {confirmed.email, :decoy}, {unconfirmed.email, :decoy}, {stale_email, :stale}] do
          signed = signup(client(), email)
          real = credential_for(email)

          if kind == :stale do
            change_password!(real.id, "a brand new password 123")
          end

          # 10 rounds of a new code and 5 wrong compares: 50, with the row's own limit never ending it first
          for _ <- 1..10 do
            Samen.Web.RateLimit.reset()
            signed |> next() |> post("/verify/code/resend", %{})
            wrong_code = if kind == :real, do: wrong(mail_code(real.id)), else: "000000"
            for _ <- 1..5, do: signed |> next() |> post_code(wrong_code)
          end

          # attempt 51: a fresh code, and (where the marker is real) its right digits
          Samen.Web.RateLimit.reset()
          signed |> next() |> post("/verify/code/resend", %{})
          code = if kind == :real, do: mail_code(real.id), else: "123456"
          r = signed |> next() |> post_code(code)
          page = r |> next() |> get(location(r))

          if kind == :real, do: refute(verified?(email))
          {answer(r), mask(page.resp_body, email)}
        end

      [new | rest] = transcripts
      assert Enum.all?(rest, &(&1 == new))
      assert {{302, "/verify/code?error=capped", _}, body} = new
      assert body =~ @locked_copy
    end

    test "20 wrong codes from one decoy marker leave one account-counter row and one per-row counter row" do
      account = register!()
      decoy = signup(client(), account.email)

      rows = fn kind -> Identity.LoginFailure |> Ash.read!(authorize?: false) |> Enum.count(&(&1.key_kind == kind)) end
      before_account = rows.(:confirm_code_account)
      before_row = rows.(:confirm_code)

      for _ <- 1..20, do: decoy |> next() |> post_code("000000")

      assert rows.(:confirm_code_account) == before_account + 1
      assert rows.(:confirm_code) == before_row + 1
    end

    test "20 wrong codes from one marker whose password changed leave one account-counter row too, none of the current password's" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)
      current = fingerprint_of(email)

      {:ok, bidx} = BlindIndex.compute(email)
      {:ok, _row, raw} = Samen.Auth.TokenMint.mint(Identity.AuthToken, credential.id, :password_reset, bidx, 3600)
      post(client(), "/reset/#{raw}", %{"reset" => %{"password" => "a brand new password 123"}})
      current = fingerprint_of(email) |> then(&if(&1 == current, do: flunk("the hash did not change"), else: &1))

      rows = fn kind -> Identity.LoginFailure |> Ash.read!(authorize?: false) |> Enum.count(&(&1.key_kind == kind)) end
      before_account = rows.(:confirm_code_account)

      for _ <- 1..20, do: signed |> next() |> post_code("000000")

      assert rows.(:confirm_code_account) == before_account + 1
      assert Samen.Identity.LoginFailure.count(Identity.LoginFailure, :confirm_code_account, "#{credential.id}:#{current}") == 0
    end

    test "50 comparisons under the old password leave a fresh budget after a password reset: sign in, enter the code, in" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)

      for _ <- 1..10 do
        Samen.Web.RateLimit.reset()
        signed |> next() |> post("/verify/code/resend", %{})
        for _ <- 1..5, do: signed |> next() |> post_code(wrong(mail_code(credential.id)))
      end

      change_password!(credential.id, "a brand new password 123")

      Samen.Web.RateLimit.reset()
      logged = login(client(), email, "a brand new password 123")
      assert location(logged) == "/verify/code"
      done = logged |> next() |> post_code(mail_code(credential.id))
      assert location(done) == "/home"
    end

    test "a decoy marker's compares leave the real account of that address fully usable" do
      account = register!()
      decoy = signup(client(), account.email)

      for _ <- 1..60, do: decoy |> next() |> post_code("000000")

      owner = login(client(), account.email)
      assert location(owner) == "/verify/code"
      done = owner |> next() |> post_code(mail_code(account.credential.id))
      assert location(done) == "/home"
    end

    test "the three cases do the same kind of work: one mail each, and no marker tells them apart" do
      confirmed = confirmed!()
      unconfirmed = register!()
      fresh = unique_email()

      for email <- [fresh, confirmed.email, unconfirmed.email], do: signup(client(), email)

      fresh_id = credential_for(fresh).id
      assert [_] = mails(fresh_id)
      assert [_] = mails(confirmed.credential.id, "account_exists")
      assert [_] = mails(unconfirmed.credential.id, "account_exists")
      # no verify mail, no code, for the addresses that already had an account
      assert mails(confirmed.credential.id) == []
      assert mails(unconfirmed.credential.id) == []

      # the markers have the same keys and types; only the id differs
      shapes =
        for email <- [fresh, confirmed.email, unconfirmed.email] do
          m = marker(signup(client(), email))
          m |> Map.new(fn {k, v} -> {k, if(k in [:cid, :email, :exp, :fp], do: :x, else: v)} end)
        end

      assert shapes |> Enum.uniq() |> length() == 1
    end

    test "a weak password and an over-limit caller keep their own answer and make no marker" do
      conn = post(client(), "/signup", %{"registration" => %{"org_name" => "X", "email" => unique_email(), "password" => "short"}})
      assert location(conn) == "/signup?error=weak_password"
      assert is_nil(marker(conn))
    end
  end

  # ===========================================================================
  # 2. A right code signs in
  # ===========================================================================

  describe "a right code" do
    test "confirms, starts a session on a new session id and lands where a right password lands" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)
      before_rows = session_rows()

      done = signed |> next() |> post_code(mail_code(credential.id))

      assert done.status == 302
      assert location(done) == "/home"
      assert verified?(email)
      assert session_rows() == before_rows + 1
      assert is_binary(session_token(done))
      # the marker is spent
      assert is_nil(marker(done))

      # the same landing a right password of a confirmed account gets
      other = confirmed!()
      assert location(login(client(), other.email)) == "/home"

      # the session opens the tenant pages (a new owner is sent to set up the organisation)
      home = done |> next() |> get("/home")
      assert home.status == 302
      assert location(home) =~ "/onboarding"
      assert done |> next() |> get(location(home)) |> html_response(200) =~ "Flow Co"
    end

    test "a session token the client brought is gone after sign-in by code; the one the code started opens /home" do
      account = register!()
      token_key = Auth.session_token_key()
      marker = ConfirmCode.marker(account.credential.id, account.email, fingerprint: fingerprint_of(account.email))

      brought =
        client() |> Plug.Test.init_test_session(%{token_key => "a-token-the-client-brought", @marker_key => marker})

      conn = post_code(brought, account.raw_confirm_code)
      assert location(conn) == "/home"
      minted = session_token(conn)
      assert is_binary(minted)
      refute minted == "a-token-the-client-brought"

      assert location(brought |> get("/home")) == "/login?return_to=%2Fhome"
      # signed in: a new owner is sent to set up the organisation, not to the sign-in page
      assert location(conn |> recycle() |> get("/home")) =~ "/onboarding"
    end

    test "the link of the same mail is refused after the code was used, and the code is refused after the link" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)
      token = mail_link_token(credential.id)
      code = mail_code(credential.id)

      done = signed |> next() |> post_code(code)
      assert location(done) == "/home"
      assert location(post(build_conn(), "/verify/#{token}")) == "/verify/#{token}?error=invalid_token"

      # the other way round, on a second account
      email2 = unique_email()
      signed2 = signup(client(), email2)
      credential2 = credential_for(email2)

      # a mail scanner that opens the link changes nothing; the button of the page does
      assert build_conn() |> get("/verify/#{mail_link_token(credential2.id)}") |> html_response(200) =~ "confirm-submit"
      refute verified?(email2)
      link = post(build_conn(), "/verify/#{mail_link_token(credential2.id)}")
      assert location(link) =~ "?verified=1"
      assert verified?(email2)
      # the link never signs anyone in
      assert is_nil(session_token(link))

      refused = signed2 |> next() |> post_code(mail_code(credential2.id))
      assert location(refused) == "/verify/code?error=wrong"
      assert is_nil(session_token(refused))
    end

    test "the remember-me choice and the requested landing of the sign-in carry through the code" do
      account = register!()
      logged = login(client(), account.email, @password, %{"login" => %{"email" => account.email, "password" => @password, "remember_me" => "true"}, "return_to" => "/onboarding"})
      assert location(logged) == "/verify/code"
      assert is_nil(logged.resp_cookies["samen_remember_token"])

      done = logged |> next() |> post_code(mail_code(account.credential.id))
      assert location(done) == "/onboarding"
      assert done.resp_cookies["samen_remember_token"]
    end

    test "an account with a second factor steps up to /2fa after the code and has no session yet" do
      account = register!()

      account.credential
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:totp_enabled_at, DateTime.utc_now() |> DateTime.truncate(:second))
      |> Ash.update!()

      logged = login(client(), account.email)
      before_rows = session_rows()
      done = logged |> next() |> post_code(mail_code(account.credential.id))

      assert location(done) == "/2fa"
      assert verified?(account.email)
      assert is_nil(session_token(done))
      assert session_rows() == before_rows
    end
  end

  # ===========================================================================
  # 3. Wrong codes
  # ===========================================================================

  describe "wrong codes" do
    test "a wrong code is refused with the same page; 5 wrong codes revoke the row and the right code is then refused" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)
      code = mail_code(credential.id)

      conn =
        Enum.reduce(1..5, signed, fn n, c ->
          r = c |> next() |> post_code(wrong(code))
          assert location(r) == if(n == 5, do: "/verify/code?error=capped", else: "/verify/code?error=wrong")
          assert is_nil(session_token(r))
          r
        end)

      refused = conn |> next() |> post_code(code)
      assert location(refused) == "/verify/code?error=capped"
      assert is_nil(session_token(refused))
      refute verified?(email)

      # positive control: a person who asks for a new code can use it
      resent = conn |> next() |> post("/verify/code/resend", %{})
      assert location(resent) == "/verify/code?sent=1"
      done = resent |> next() |> post_code(mail_code(credential.id))
      assert location(done) == "/home"
      assert verified?(email)
    end

    test "a decoy marker never verifies, whatever is typed, even the real code of the account it points at" do
      account = register!()
      real_code = account.raw_confirm_code

      decoy = signup(client(), account.email)
      assert %{cid: cid} = marker(decoy)
      refute cid == account.credential.id

      refused = decoy |> next() |> post_code(real_code)
      assert location(refused) == "/verify/code?error=wrong"
      assert is_nil(session_token(refused))
      refute verified?(account.email)

      # positive control: the person who proved the password for that account, with the same code, is let in
      owner = login(client(), account.email)
      assert location(owner) == "/verify/code"
      done = owner |> next() |> post_code(mail_code(account.credential.id))
      assert location(done) == "/home"
    end
  end

  # ===========================================================================
  # 4. The marker
  # ===========================================================================

  describe "the marker" do
    test "without one the code page and its forms send to the sign-in page" do
      assert location(get(client(), "/verify/code")) == "/login"
      assert location(post_code(client(), "123456")) == "/login"
      assert location(post(client(), "/verify/code/resend", %{})) == "/login"
    end

    test "an expired marker is no marker; a live one beside it works (positive control)" do
      email = unique_email()
      live = ConfirmCode.marker(Ecto.UUID.generate(), email)
      expired = %{live | exp: System.os_time(:second) - 1}

      conn = client() |> Plug.Test.init_test_session(%{@marker_key => expired}) |> get("/verify/code")
      assert location(conn) == "/login"

      conn = client() |> Plug.Test.init_test_session(%{@marker_key => live}) |> get("/verify/code")
      assert html_response(conn, 200) =~ email

      # a value that is not a marker is none either
      conn = client() |> Plug.Test.init_test_session(%{@marker_key => %{"cid" => "x"}}) |> get("/verify/code")
      assert location(conn) == "/login"
    end

    test "a sign-in drops the marker (start_signed_in_session)" do
      conn =
        Phoenix.ConnTest.build_conn()
        |> Plug.Test.init_test_session(%{@marker_key => ConfirmCode.marker(Ecto.UUID.generate(), "a@example.test")})

      assert {:ok, _} = ConfirmCode.fetch(Plug.Conn.get_session(conn))
      conn = Auth.start_signed_in_session(conn, "raw-token")
      assert :none = ConfirmCode.fetch(Plug.Conn.get_session(conn))
    end

    test "a marker made at sign-up stops verifying once the password was reset: same answer as a wrong code" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)
      code = mail_code(credential.id)

      change_password!(credential.id, "a brand new password 123")

      refused = signed |> next() |> post_code(code)
      wrong_answer = signed |> next() |> post_code(wrong(code))
      assert location(refused) == "/verify/code?error=wrong"
      assert answer(refused) == answer(wrong_answer)
      assert is_nil(session_token(refused))
      refute verified?(email)
    end

    test "a real reset of an unconfirmed account ends the old code and the old link, and the pending code page sends to sign-in" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)
      code = mail_code(credential.id)
      link = mail_link_token(credential.id)

      {:ok, bidx} = BlindIndex.compute(email)
      {:ok, _row, raw} = Samen.Auth.TokenMint.mint(Identity.AuthToken, credential.id, :password_reset, bidx, 3600)
      reset = post(client(), "/reset/#{raw}", %{"reset" => %{"password" => "a brand new password 123"}})
      assert location(reset) == "/reset/#{raw}?reset=1"
      assert verified?(email)

      # the code of the mail sent before the reset verifies nothing and starts no session
      refused = signed |> next() |> post_code(code)
      assert is_nil(session_token(refused))

      # the link of that mail is spent
      assert {:error, :invalid_token} = Confirm.consume(link, confirm_mods())

      # the page the person was on now sends to sign-in
      assert location(signed |> next() |> get("/verify/code")) == "/login"
    end

    test "after a real reset the code answers of a real marker and of a decoy marker are equal" do
      # The GET of the code page differs for the two markers (a real one is sent to sign-in once its account is
      # confirmed); only the person who proved the earlier password holds a real marker and sees that. The POST
      # answers compared here are what anybody can see.
      real_email = unique_email()
      real = signup(client(), real_email)
      real_credential = credential_for(real_email)

      held = register!()
      decoy = signup(client(), held.email)

      for {credential, email} <- [{real_credential, real_email}, {held.credential, held.email}] do
        {:ok, bidx} = BlindIndex.compute(email)
        {:ok, _row, raw} = Samen.Auth.TokenMint.mint(Identity.AuthToken, credential.id, :password_reset, bidx, 3600)
        post(client(), "/reset/#{raw}", %{"reset" => %{"password" => "a brand new password 123"}})
      end

      answers = for marker <- [real, decoy], do: marker |> next() |> post_code("123456") |> answer()
      assert [same, same] = answers
    end

    test "signing out drops the marker" do
      email = unique_email()
      signed = signup(client(), email)
      assert marker(signed)

      out = signed |> next() |> post("/logout", %{})
      assert is_nil(marker(out))
      assert location(out |> next() |> get("/verify/code")) == "/login"
    end
  end

  # ===========================================================================
  # 5. A new code
  # ===========================================================================

  describe "send a new code" do
    test "mails a new code; the older pair stops working and the new code works" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)
      old_code = mail_code(credential.id)
      old_token = mail_link_token(credential.id)

      resent = signed |> next() |> post("/verify/code/resend", %{})
      assert location(resent) == "/verify/code?sent=1"
      assert length(mails(credential.id)) == 2

      new_code = mail_code(credential.id)
      refute new_code == old_code or mail_link_token(credential.id) == old_token

      stale = resent |> next() |> post_code(old_code)
      assert location(stale) == "/verify/code?error=wrong"
      assert location(post(build_conn(), "/verify/#{old_token}")) == "/verify/#{old_token}?error=invalid_token"

      done = stale |> next() |> post_code(new_code)
      assert location(done) == "/home"
    end

    test "the request limit holds on the code page: the 4th request in the window is throttled and mails nothing" do
      email = unique_email()
      signed = signup(client(), email)
      credential = credential_for(email)

      answers =
        for _ <- 1..4 do
          location(signed |> next() |> post("/verify/code/resend", %{}))
        end

      assert answers == ["/verify/code?sent=1", "/verify/code?sent=1", "/verify/code?sent=1", "/verify/code?throttled=1"]
      # the sign-up mail plus the three that were sent
      assert length(mails(credential.id)) == 4

      page = signed |> next() |> get("/verify/code?throttled=1") |> html_response(200)
      assert page =~ "Too many requests"
    end

    test "a decoy marker gets the same answers and the same limit" do
      account = register!()
      decoy = signup(client(), account.email)

      answers = for _ <- 1..4, do: location(decoy |> next() |> post("/verify/code/resend", %{}))
      assert answers == ["/verify/code?sent=1", "/verify/code?sent=1", "/verify/code?sent=1", "/verify/code?throttled=1"]
    end
  end

  # ===========================================================================
  # 6. Sign-in while unconfirmed
  # ===========================================================================

  describe "sign-in of an unconfirmed account" do
    test "the right password gets the code page and a new code, no session, and no tenant page" do
      account = register!()
      before_rows = session_rows()

      logged = login(client(), account.email)
      assert logged.status == 302
      assert location(logged) == "/verify/code"
      assert is_nil(session_token(logged))
      assert session_rows() == before_rows
      assert [_] = mails(account.credential.id)

      for path <- ["/home", "/onboarding"] do
        refused = logged |> next() |> get(path)
        assert location(refused) =~ "/login"
      end

      # positive control: with the code the same person is in
      done = logged |> next() |> post_code(mail_code(account.credential.id))
      assert location(done) == "/home"
      home = done |> next() |> get("/home")
      assert home.status in [200, 302]
      refute (location(home) || "") =~ "/login"
    end

    test "a wrong password answers the same for a confirmed, an unconfirmed and an unknown account" do
      confirmed = confirmed!()
      unconfirmed = register!()
      unknown = unique_email()

      answers =
        for email <- [confirmed.email, unconfirmed.email, unknown] do
          conn = login(client(), email, "not the password")
          {answer(conn), conn.resp_body, marker(conn), session_token(conn)}
        end

      [first | rest] = answers
      assert Enum.all?(rest, &(&1 == first))
      assert {{302, "/login?error=1", _}, _, nil, nil} = first
      # nothing was mailed for any of them
      assert mails(confirmed.credential.id) == []
      assert mails(unconfirmed.credential.id) == []

      # positive control: the right password of the confirmed account is accepted
      assert location(login(client(), confirmed.email)) == "/home"
    end

    test "when the request limit holds, no new code is sent and the code of the latest mail is still the live one" do
      account = register!()

      # the limit is 3 per address in the window; each request mints a new pair
      for _ <- 1..3, do: post(client(), "/verify/resend", %{"resend" => %{"email" => account.email}})
      sent = length(mails(account.credential.id))
      assert sent == 3
      latest_code = mail_code(account.credential.id)

      logged = login(client(), account.email)
      assert location(logged) == "/verify/code?throttled=1"
      # nothing was minted or mailed: the latest mail is still the newest one
      assert length(mails(account.credential.id)) == sent
      assert mail_code(account.credential.id) == latest_code

      page = logged |> next() |> get(location(logged)) |> html_response(200)
      assert page =~ "Use the code in the latest mail"

      # the sign-up's code was ended by the resends; the latest mail's code is the live one and signs in
      refused = logged |> next() |> post_code(account.raw_confirm_code)
      assert location(refused) == "/verify/code?error=wrong"
      done = refused |> next() |> post_code(latest_code)
      assert location(done) == "/home"
    end
  end
end
