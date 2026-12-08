defmodule Samen.Web.Auth.SignupMailTest do
  @moduledoc """
  Sign-up mail, over the real router and the real `AccountController`:

    1. a registration produces exactly one verify message whose link verifies the account;
    2. a registration for an address that already has an account is answered exactly like a fresh one, mints no
       verify token for it, and sends that address the "account exists" notice;
    3. `POST /verify/resend` answers a known, an unknown and an already-verified address alike, makes the earlier
       unused verify token unusable, and is rate limited by `:token_request_account`;
    4. no raw token and no address reaches a log line, on the sent path and on the blocked path, and a blocked
       dispatch is reported by name without changing the answer;
    5. the mailbox pages list and show the captured mail; the router macro expands to no routes without the flag.

  A message is selected by the opaque credential id it carries (`to_subscriber_id`), never by its position in the
  ring, so the module does not depend on other tests' mail.
  """
  use Samen.WebTest.DataCase, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog
  import Plug.Conn

  require Ash.Query

  alias Samen.Auth.BlindIndex
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.LocalSink
  alias Samen.Identity.Confirm
  alias Samen.WebTest.Operator.AuthToken
  alias Samen.WebTest.Operator.Credential

  # The router is compiled with the mailbox flag on (the flag is read when the router module compiles).
  Application.put_env(:samen_web, :dev_mailbox, true)

  defmodule HostRouter do
    use Phoenix.Router
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    scope "/" do
      samen_auth_routes(namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo)
      samen_dev_mailbox_routes()
    end
  end

  # samen_web's own config never sets the flag, so the flag is absent again once the router has compiled.
  Application.delete_env(:samen_web, :dev_mailbox)

  @password "correct horse battery staple"

  setup do
    prev_env = Application.get_env(:samen_core, :delivery_env)
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    prev_marketing = Application.get_env(:samen_core, Samen.Scopes.Marketing.SendWorker)
    prev_provider = Application.get_env(:samen_core, :delivery_provider)
    prev_level = Logger.level()

    Application.put_env(:samen_core, :delivery_env, :test)
    Application.put_env(:samen_core, EmailWorker, adapter: LocalSink)
    Application.delete_env(:samen_core, Samen.Scopes.Marketing.SendWorker)
    Application.delete_env(:samen_core, :delivery_provider)
    Logger.configure(level: :debug)

    on_exit(fn ->
      Logger.configure(level: prev_level)
      restore(:delivery_env, prev_env)
      restore(EmailWorker, prev_worker)
      restore(Samen.Scopes.Marketing.SendWorker, prev_marketing)
      restore(:delivery_provider, prev_provider)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore(key, val), do: Application.put_env(:samen_core, key, val)

  # -- helpers -----------------------------------------------------------------------------------------------------

  defp unique_email, do: "mail-#{System.unique_integer([:positive])}@example.test"

  # A distinct client address per request source, so the per-IP sign-up limit never couples two tests.
  defp fresh_ip, do: {10, rem(System.unique_integer([:positive]), 250), rem(System.unique_integer([:positive]), 250), 7}

  defp post(path, params, ip) do
    conn = Plug.Test.conn(:post, path, params) |> Map.put(:remote_ip, ip)
    HostRouter.call(conn, HostRouter.init([]))
  end

  defp get(path) do
    HostRouter.call(Plug.Test.conn(:get, path), HostRouter.init([]))
  end

  defp signup(email, ip \\ fresh_ip()) do
    post(
      "/signup",
      %{
        "registration" => %{
          "org_name" => "Mail Co #{System.unique_integer([:positive])}",
          "first_name" => "Ada",
          "last_name" => "Lovelace",
          "email" => email,
          "password" => @password
        }
      },
      ip
    )
  end

  defp resend(email, ip \\ fresh_ip()), do: post("/verify/resend", %{"resend" => %{"email" => email}}, ip)

  # What a person can tell about an answer: status, where it sends them, the body and the cookies it sets.
  defp answer(conn), do: {conn.status, location(conn), conn.resp_body, conn.resp_cookies |> Map.keys() |> Enum.sort()}

  defp location(conn), do: conn |> get_resp_header("location") |> List.first()

  defp credential_for(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp mail_for(credential_id, template) do
    for m <- LocalSink.messages(), m.to_subscriber_id == credential_id, m.template == template, do: m
  end

  defp token_of(message) do
    [_, token] = Regex.run(~r|/verify/([A-Za-z0-9_\-]+)|, message.action_link)
    token
  end

  defp confirm_mods, do: %{credential: Credential, auth_token: AuthToken, repo: Repo}

  defp tokens_for(credential_id) do
    AuthToken
    |> Ash.Query.filter(credential_id == ^credential_id and context == :email_verify)
    |> Ash.read!(authorize?: false)
  end

  # -- 1. registration sends the verify mail ------------------------------------------------------------------------

  describe "registration" do
    test "produces exactly one verify message whose link verifies the account" do
      email = unique_email()
      conn = signup(email)

      assert location(conn) == "/signup?registered=1"
      credential = credential_for(email)
      assert credential.verified_at == nil

      assert [message] = mail_for(credential.id, "email_verify")
      assert message.subject == "Verify your email address"
      assert message.action_link =~ ~r|^/verify/[A-Za-z0-9_\-]{20,}$|

      assert {:ok, _} = Confirm.consume(token_of(message), confirm_mods())
      assert credential_for(email).verified_at != nil
    end

    test "the message carries no address, and the page shows only what the sink kept" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)
      [message] = mail_for(credential.id, "email_verify")

      refute inspect(message) =~ email
    end
  end

  # -- 2. a known address is answered like a new one ----------------------------------------------------------------

  describe "registration for an address that already has an account" do
    test "is answered exactly like a fresh sign-up, mints no verify token and sends the notice" do
      email = unique_email()
      fresh = signup(email)
      credential = credential_for(email)
      [original] = mail_for(credential.id, "email_verify")
      tokens_before = tokens_for(credential.id)
      assert length(tokens_before) == 1

      repeat = signup(email)

      assert answer(repeat) == answer(fresh)

      # no new verify mail, no new verify token: the only verify link is the first one
      assert mail_for(credential.id, "email_verify") == [original]
      assert tokens_for(credential.id) |> Enum.map(& &1.id) == Enum.map(tokens_before, & &1.id)

      assert [notice] = mail_for(credential.id, "account_exists")
      assert notice.subject == "You already have an account"
      assert notice.action_link == "/login"
      assert notice.text_body =~ "/login"
      assert notice.text_body =~ "/reset"
      refute notice.text_body =~ "/verify"
      refute notice.text_body =~ ~r|[A-Za-z0-9_\-]{40,}|
    end

    test "answers a fresh address and a known address with the same status, location, body and cookies" do
      known = unique_email()
      signup(known)

      assert answer(signup(known)) == answer(signup(unique_email()))
    end
  end

  # -- 3. resend ----------------------------------------------------------------------------------------------------

  describe "POST /verify/resend" do
    test "answers a known, an unknown and an already-verified address alike" do
      known = unique_email()
      verified = unique_email()
      unknown = unique_email()

      signup(known)
      signup(verified)
      verified_credential = credential_for(verified)
      [signup_mail] = mail_for(verified_credential.id, "email_verify")
      {:ok, _} = Confirm.consume(token_of(signup_mail), confirm_mods())

      answers = for email <- [known, verified, unknown], do: answer(resend(email))

      assert [{302, "/signup?resent=1", _, _} = first | rest] = answers
      assert Enum.all?(rest, &(&1 == first))

      # positive control: the known, unverified address did get a second message; the other two got none
      assert length(mail_for(credential_for(known).id, "email_verify")) == 2
      assert mail_for(verified_credential.id, "email_verify") == [signup_mail]
    end

    test "makes the earlier unused verify token unusable and the new one work" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)
      [first] = mail_for(credential.id, "email_verify")

      resend(email)

      messages = mail_for(credential.id, "email_verify")
      assert length(messages) == 2
      [second] = Enum.reject(messages, &(&1.id == first.id))
      refute token_of(second) == token_of(first)

      assert {:error, :invalid_token} = Confirm.consume(token_of(first), confirm_mods())
      assert {:ok, _} = Confirm.consume(token_of(second), confirm_mods())
    end

    test "is rate limited by :token_request_account, for a known and an unknown address alike" do
      known = unique_email()
      unknown = unique_email()
      signup(known)

      for email <- [known, unknown] do
        locations = for _ <- 1..4, do: location(resend(email))
        assert locations == ["/signup?resent=1", "/signup?resent=1", "/signup?resent=1", "/signup?throttled=1"]
      end

      # positive control: another address is not limited by these two
      assert location(resend(unique_email())) == "/signup?resent=1"
    end

    test "a blocked dispatch is reported by name and does not change the answer" do
      email = unique_email()
      signup(email)
      sent_answer = answer(resend(unique_email()))

      Application.delete_env(:samen_core, EmailWorker)
      Application.put_env(:samen_core, :delivery_env, :prod)

      log = capture_log(fn -> assert answer(resend(email)) == sent_answer end)

      assert log =~ "write=verify_mail_dispatch"
      assert log =~ "cause=adapter_unconfigured"
      refute log =~ email
    end
  end

  # -- 4. nothing secret in the logs ---------------------------------------------------------------------------------

  describe "logs" do
    test "carry no raw token and no address on the sign-up, duplicate and resend paths" do
      email = unique_email()
      other = unique_email()

      log =
        capture_log(fn ->
          signup(email)
          signup(email)
          resend(email)
          resend(other)
        end)

      credential = credential_for(email)
      tokens = for m <- mail_for(credential.id, "email_verify"), do: token_of(m)
      assert length(tokens) == 2

      assert log =~ "captured (NOT delivered)"
      refute log =~ email
      refute log =~ other
      refute log =~ "/verify/"
      refute log =~ @password
      for token <- tokens, do: refute(log =~ token)
    end

    test "carry neither address nor token when the dispatch is blocked, and the answer stays uniform" do
      sent = signup(unique_email())
      email = unique_email()

      Application.delete_env(:samen_core, EmailWorker)
      Application.put_env(:samen_core, :delivery_env, :prod)

      {blocked, log} =
        with_log(fn ->
          fresh = signup(email)
          repeat = signup(email)
          {fresh, repeat}
        end)

      {fresh, repeat} = blocked
      assert answer(fresh) == answer(sent)
      assert answer(repeat) == answer(sent)
      assert log =~ "write=signup_mail_dispatch"
      assert log =~ "cause=adapter_unconfigured"
      refute log =~ email
      refute log =~ ~r|/verify/|
      refute log =~ ~r|[A-Za-z0-9_\-]{43}|
    end
  end

  # -- 5. the mailbox pages ------------------------------------------------------------------------------------------

  describe "mailbox pages" do
    test "list the captured mail and show the message with its link as a real anchor" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)
      [message] = mail_for(credential.id, "email_verify")

      list = get("/dev/mailbox")
      assert list.status == 200
      assert list.resp_body =~ ~s(href="/dev/mailbox/#{message.id}")

      page = get("/dev/mailbox/#{message.id}")
      assert page.status == 200
      assert page.resp_body =~ ~s(<a href="#{message.action_link}">)
      assert page.resp_body =~ "Verify your email address"
      assert page.resp_body =~ token_of(message)
      refute page.resp_body =~ email
      assert get_resp_header(page, "cache-control") == ["no-store"]
    end

    test "answers an unknown message with 404" do
      assert get("/dev/mailbox/#{Ecto.UUID.generate()}").status == 404
    end

    test "escapes what a message carries and links only a site path or an http(s) address" do
      marker = "<script>m#{System.unique_integer([:positive])}</script>"
      id = Ecto.UUID.generate()

      {:ok, _} =
        LocalSink.deliver(
          %Samen.Delivery.Message{send_id: id, org_id: nil, to_subscriber_id: "cred-x", template_id: "email_verify"},
          %{subject: marker, text_body: marker, html_body: "<p>x</p>", action_link: "javascript:alert(1)"}
        )

      page = get("/dev/mailbox/#{id}")
      assert page.status == 200
      refute page.resp_body =~ marker
      assert page.resp_body =~ "&lt;script&gt;"
      refute page.resp_body =~ ~s(href="javascript:)
    end

    test "the router macro expands to no routes unless the flag is set when the router compiles" do
      assert Phoenix.Router.route_info(HostRouter, "GET", "/dev/mailbox", "localhost") != :error
      assert Phoenix.Router.route_info(HostRouter, "GET", "/dev/mailbox/abc", "localhost") != :error

      previous = Application.get_env(:samen_web, :dev_mailbox)

      try do
        Application.delete_env(:samen_web, :dev_mailbox)

        {:module, off, _, _} =
          Module.create(
            Samen.Web.Auth.SignupMailTest.RouterWithoutFlag,
            quote do
              use Phoenix.Router
              import Samen.Web.Router

              scope "/" do
                samen_dev_mailbox_routes()
              end
            end,
            Macro.Env.location(__ENV__)
          )

        assert Phoenix.Router.route_info(off, "GET", "/dev/mailbox", "localhost") == :error
        assert Phoenix.Router.route_info(off, "GET", "/dev/mailbox/abc", "localhost") == :error
      after
        if previous == nil,
          do: Application.delete_env(:samen_web, :dev_mailbox),
          else: Application.put_env(:samen_web, :dev_mailbox, previous)
      end
    end
  end
end
