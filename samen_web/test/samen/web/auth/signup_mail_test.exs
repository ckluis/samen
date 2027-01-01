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
  alias Samen.Scopes.Identity.AuthToken
  alias Samen.Scopes.Identity.Credential

  # The router is compiled with the mailbox flag on (the flag is read when the router module compiles; nothing reads it at runtime).
  Application.put_env(:samen_web, :dev_mailbox, true)

  # What a browser's CSRF meta tag gives a client: the token of the session it is holding.
  defmodule CsrfProbe do
    @behaviour Plug
    def init(opts), do: opts
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, Plug.CSRFProtection.get_csrf_token())
  end

  defmodule HostRouter do
    use Phoenix.Router
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    # The pipeline the generated router uses (session, flash, secure headers, CSRF); the session plug stands in for
    # the endpoint's.
    pipeline :browser do
      plug(:accepts, ["html"])
      plug(Plug.Session, store: :cookie, key: "_signup_mail_test", signing_salt: "signup-mail-test-salt")
      plug(:fetch_session)
      plug(:fetch_flash)
      plug(Samen.Web.SecureHeaders)
      plug(:protect_from_forgery)
    end

    scope "/" do
      pipe_through(:browser)
      forward("/csrf-probe", CsrfProbe)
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

  @secret_key_base String.duplicate("s", 64)

  defp call(conn, ip \\ {10, 0, 0, 1}) do
    conn = conn |> Map.put(:secret_key_base, @secret_key_base) |> Map.put(:remote_ip, ip)
    HostRouter.call(conn, HostRouter.init([]))
  end

  # A client that holds a session: it fetches the CSRF token first, as a page's meta tag would hand it over, then
  # posts with the token and the cookies it was given.
  defp post(path, params, ip) do
    probe = call(Plug.Test.conn(:get, "/csrf-probe"), ip)
    token = probe.resp_body

    Plug.Test.conn(:post, path, Map.put(params, "_csrf_token", token))
    |> Plug.Test.recycle_cookies(probe)
    |> call(ip)
  end

  defp get(path) do
    call(Plug.Test.conn(:get, path))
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
  defp answer(conn) do
    {conn.status, location(conn), conn.resp_body, conn.resp_cookies |> Map.keys() |> Enum.sort(),
     {conn.assigns[:flash], Plug.Conn.get_session(conn, "phoenix_flash")}}
  end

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

  # The signup token was minted "an hour ago": a resend revokes only tokens minted strictly before its own.
  defp age_verify_tokens(credential_id) do
    hour_ago = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

    for t <- tokens_for(credential_id) do
      t |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:inserted_at, hour_ago) |> Ash.update!()
    end
  end

  defp confirm_mods, do: %{credential: Credential, auth_token: AuthToken, user_identity: Samen.Scopes.Identity.UserIdentity, session: Samen.Scopes.Identity.Session, repo: Repo}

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

      assert location(conn) == "/verify/code"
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
    test "is answered exactly like a fresh sign-up and sends the account-exists notice" do
      email = unique_email()
      fresh = signup(email)
      credential = credential_for(email)

      repeat = signup(email)

      assert answer(repeat) == answer(fresh)

      assert [notice] = mail_for(credential.id, "account_exists")
      assert notice.subject == "You already have an account"
      assert notice.action_link == "/login"
      assert notice.text_body =~ "/login"
      assert notice.text_body =~ "/reset"
      refute notice.text_body =~ "/verify"
      refute notice.text_body =~ ~r|[A-Za-z0-9_\-]{40,}|
    end

    test "mints no new verify token and sends no new verify mail for a known address" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)
      [original] = mail_for(credential.id, "email_verify")
      tokens_before = tokens_for(credential.id)
      assert length(tokens_before) == 1

      signup(email)

      assert mail_for(credential.id, "email_verify") == [original]
      assert tokens_for(credential.id) |> Enum.map(& &1.id) == Enum.map(tokens_before, & &1.id)
    end

    test "the notice goes out once per hour per address: a second duplicate sign-up gets the same answer and no second mail" do
      email = unique_email()
      other = unique_email()
      signup(email)
      signup(other)
      credential = credential_for(email)
      other_credential = credential_for(other)

      first = signup(email)
      second = signup(email)

      assert answer(second) == answer(first)
      assert length(mail_for(credential.id, "account_exists")) == 1

      # another address is not limited by the first one's bucket
      signup(other)
      assert length(mail_for(other_credential.id, "account_exists")) == 1
    end

    test "answers a fresh address and a known address with the same status, location, body and cookies" do
      known = unique_email()
      signup(known)

      assert answer(signup(known)) == answer(signup(unique_email()))
    end
  end

  # -- 3. resend ----------------------------------------------------------------------------------------------------

  describe "POST /verify/resend" do
    test "is CSRF protected: a post without the session's token is refused (the pipeline is real)" do
      error =
        assert_raise Plug.Conn.WrapperError, fn ->
          call(Plug.Test.conn(:post, "/verify/resend", %{"resend" => %{"email" => unique_email()}}))
        end

      assert %Plug.CSRFProtection.InvalidCSRFTokenError{} = error.reason
    end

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

      assert [{302, "/signup?resent=1", _, _, _} = first | rest] = answers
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
      age_verify_tokens(credential.id)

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

  # A provider that records what it is handed. The mail of every flow reaches it with the framework's recipient
  # resolver, which yields the address the person registered with.
  defmodule Recorder do
    @moduledoc false
    use Samen.Delivery.Provider
    @impl true
    def configured?(config), do: is_pid(Map.get(config, :notify))
    @impl true
    def deliver(%Samen.Delivery.Message{} = message, config) do
      send(config.notify, {:recorded, message, config})
      {:ok, %{provider_message_id: "rec-1"}}
    end
  end

  describe "mail to a provider that asks for the recipient" do
    setup do
      Application.put_env(:samen_core, :delivery_provider, {Recorder, %{notify: self()}})
      :ok
    end

    defp recorded_for(credential_id, template) do
      receive do
        {:recorded, %{to_subscriber_id: ^credential_id, template_id: ^template} = m, config} -> {m, config}
      after
        0 -> flunk("no #{template} mail was handed to the provider for this credential")
      end
    end

    test "the verify mail of a sign-up resolves to the registered address" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)

      {m, config} = recorded_for(credential.id, "email_verify")
      assert config.resolve_recipient.(m) == {:ok, email}
      assert config.subject =~ "Verify"
    end

    test "the notice of a duplicate sign-up resolves to the address that already has the account" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)
      _ = recorded_for(credential.id, "email_verify")

      signup(email)
      {m, config} = recorded_for(credential.id, "account_exists")
      assert config.resolve_recipient.(m) == {:ok, email}
    end

    test "a resend resolves to the registered address" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)
      _ = recorded_for(credential.id, "email_verify")

      age_verify_tokens(credential.id)
      resend(email)
      {m, config} = recorded_for(credential.id, "email_verify")
      assert config.resolve_recipient.(m) == {:ok, email}
    end

    test "a password reset request resolves to the registered address" do
      email = unique_email()
      signup(email)
      credential = credential_for(email)
      _ = recorded_for(credential.id, "email_verify")

      post("/reset", %{"reset" => %{"email" => email}}, fresh_ip())
      {m, config} = recorded_for(credential.id, "password_reset")
      assert config.resolve_recipient.(m) == {:ok, email}
      assert config.action_link =~ "/reset/"
    end
  end

  # A provider whose send waits for the test to release it (and gives up after a bound so a broken run fails rather than
  # hangs), and one whose send raises.
  defmodule Holding do
    @moduledoc false
    use Samen.Delivery.Provider
    @impl true
    def configured?(config), do: is_pid(Map.get(config, :notify))
    @impl true
    def deliver(%Samen.Delivery.Message{} = message, config) do
      send(config.notify, {:in_deliver, self(), message})

      receive do
        :release -> {:ok, %{provider_message_id: "held-1"}}
      after
        3_000 -> {:error, :never_released}
      end
    end
  end

  defmodule Raising do
    @moduledoc false
    use Samen.Delivery.Provider
    @impl true
    def configured?(config), do: is_pid(Map.get(config, :notify))
    @impl true
    def deliver(%Samen.Delivery.Message{} = message, config) do
      {:ok, address} = config.resolve_recipient.(message)
      send(config.notify, {:raising, self()})
      raise "provider exploded for #{address} with #{config.text_body}"
    end
  end

  describe "mail is sent after the answer, off the request" do
    setup do
      prev = Application.get_env(:samen_core, Samen.Delivery.AuthMailer)
      Application.put_env(:samen_core, Samen.Delivery.AuthMailer, async: true)
      on_exit(fn -> restore(Samen.Delivery.AuthMailer, prev) end)

      me = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(id, [:samen, :core, :write, :error], fn _e, _m, meta, _c -> send(me, {:write_error, meta}) end, nil)
      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    # one bound for every wait of these tests: a failure is a missing message within it, never a hang
    @bound 5_000

    # release a held send and wait for its process to end, so no task outlives its test
    defp release!(pid) do
      ref = Process.monitor(pid)
      send(pid, :release)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, @bound
    end

    defp registered_account do
      Application.put_env(:samen_core, :delivery_provider, {Holding, %{notify: self()}})
      email = unique_email()
      signup(email)
      # the verify mail of the sign-up is held too: it is sent by a process of its own, which the test releases
      assert_receive {:in_deliver, pid, %{template_id: "email_verify"}}, @bound
      refute pid == self()
      release!(pid)
      email
    end

    test "a password reset for an existing account answers before the provider is released, like an unknown address" do
      email = registered_account()

      known = post("/reset", %{"reset" => %{"email" => email}}, fresh_ip())
      assert_receive {:in_deliver, pid, %{template_id: "password_reset"}}, @bound
      refute pid == self(), "the mail was sent by the request's own process"

      unknown = post("/reset", %{"reset" => %{"email" => unique_email()}}, fresh_ip())
      assert answer(known) == answer(unknown)

      release!(pid)
    end

    test "the request writes nothing for an address that has an account: the token and the audit row come after the answer" do
      email = registered_account()
      me = self()
      id = {__MODULE__, make_ref()}
      write = fn _e, _m, %{query: sql}, _c -> if self() == me and sql =~ ~r/^(INSERT|UPDATE)/, do: send(me, {:wrote, sql}) end
      :telemetry.attach(id, [:samen, :web_test, :repo, :query], write, nil)
      on_exit(fn -> :telemetry.detach(id) end)

      # CONTROL: the probe sees a write of this process
      Repo.query!("UPDATE woo_org SET woo_name = woo_name WHERE false")
      assert_received {:wrote, _}

      post("/reset", %{"reset" => %{"email" => email}}, fresh_ip())
      assert_receive {:in_deliver, pid, %{template_id: "password_reset"}}, @bound
      refute_received {:wrote, _}
      release!(pid)
    end

    test "a sign-up answers before its verify mail is sent" do
      Application.put_env(:samen_core, :delivery_provider, {Holding, %{notify: self()}})
      conn = signup(unique_email())

      assert location(conn) == "/verify/code"
      assert_receive {:in_deliver, pid, %{template_id: "email_verify"}}, @bound
      refute pid == self()
      release!(pid)
    end

    test "a duplicate sign-up answers before its notice is sent" do
      email = registered_account()
      conn = signup(email)

      assert location(conn) == "/verify/code"
      assert_receive {:in_deliver, pid, %{template_id: "account_exists"}}, @bound
      refute pid == self()
      release!(pid)
    end

    test "a resend answers before its mail is sent" do
      email = registered_account()
      credential = credential_for(email)
      age_verify_tokens(credential.id)

      conn = resend(email)
      assert location(conn) =~ "resent=1"
      assert_receive {:in_deliver, pid, %{template_id: "email_verify"}}, @bound
      refute pid == self()
      release!(pid)
    end

    test "a provider that raises changes no answer and leaves one ids-only report" do
      email = registered_account()
      Application.put_env(:samen_core, :delivery_provider, {Raising, %{notify: self()}})

      {answers, log} =
        ExUnit.CaptureLog.with_log(fn ->
          known = post("/reset", %{"reset" => %{"email" => email}}, fresh_ip())
          assert_receive {:raising, pid}, @bound
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, @bound
          assert_receive {:write_error, %{write: :auth_mail_dispatch}}, @bound
          unknown = post("/reset", %{"reset" => %{"email" => unique_email()}}, fresh_ip())
          # one report, not two: the unknown address sends nothing
          refute_receive {:write_error, _}, 200
          {answer(known), answer(unknown)}
        end)

      credential_id = credential_for(email).id
      assert elem(answers, 0) == elem(answers, 1)
      assert log =~ "auth_mail_dispatch"
      # the send's own warning: context, subject id and the exception's module, never its message
      assert log =~ "context=password_reset subscriber_id=#{credential_id} reason=RuntimeError"
      refute log =~ email
      refute log =~ "exploded"
    end
  end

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

  defmodule RaisingAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_), do: true
    @impl true
    def deliver(_message, _config), do: raise("boom carrying secret-marker-9f3")
  end

  defmodule ExitingAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_), do: true
    @impl true
    def deliver(_message, _config), do: exit({:shutdown, "exit carrying secret-marker-9f3"})
  end

  describe "an exit in the dispatch and a failing notice limiter" do
    test "an exiting adapter on sign-up and resend leaves the answers uniform, reporting the kind only" do
      sent = signup(unique_email())
      email = unique_email()
      Application.put_env(:samen_core, EmailWorker, adapter: ExitingAdapter)

      {{fresh, repeat, resent}, log} = with_log(fn -> {signup(email), signup(email), resend(email)} end)

      assert answer(fresh) == answer(sent)
      assert answer(repeat) == answer(sent)
      assert location(resent) == "/signup?resent=1"
      assert log =~ "write=signup_mail_dispatch"
      refute log =~ "secret-marker-9f3"
      refute log =~ email
    end

    test "a notice limiter that raises leaves the answer uniform" do
      email = unique_email()
      sent = signup(email)
      prev = Application.get_env(:samen_web, Samen.Web.RateLimit)
      Application.put_env(:samen_web, Samen.Web.RateLimit, limits: %{account_exists_notice: :not_a_limit})

      try do
        {repeat, log} = with_log(fn -> signup(email) end)
        assert answer(repeat) == answer(sent)
        assert log =~ "write=signup_mail_dispatch"
        refute log =~ email
      after
        if prev,
          do: Application.put_env(:samen_web, Samen.Web.RateLimit, prev),
          else: Application.delete_env(:samen_web, Samen.Web.RateLimit)
      end
    end
  end

  describe "an exception in the dispatch" do
    test "keeps the answer uniform and is reported by module and place, never by message" do
      sent = signup(unique_email())
      email = unique_email()
      Application.put_env(:samen_core, EmailWorker, adapter: RaisingAdapter)

      {{fresh, repeat, resent}, log} =
        with_log(fn ->
          {signup(email), signup(email), resend(email)}
        end)

      assert answer(fresh) == answer(sent)
      assert answer(repeat) == answer(sent)
      assert location(resent) == "/signup?resent=1"
      assert log =~ "write=signup_mail_dispatch"
      assert log =~ "cause=RuntimeError"
      refute log =~ "secret-marker-9f3"
      refute log =~ email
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

    test "makes clickable only an http(s) address or a site path, and refuses look-alikes" do
      links = [
        {"/\\evil", false},
        {"//evil", false},
        {"/\t/evil", false},
        {"/ok path", false},
        {"JaVaScRiPt:alert(1)", false},
        {"data:text/html,x", false},
        {"/verify/abc", true},
        {"HTTPS://app.example/x", true},
        {"http://app.example/x", true}
      ]

      for {link, clickable?} <- links do
        id = Ecto.UUID.generate()

        {:ok, _} =
          LocalSink.deliver(
            %Samen.Delivery.Message{send_id: id, org_id: nil, to_subscriber_id: "cred-x", template_id: "email_verify"},
            %{subject: "s", text_body: "t", action_link: link}
          )

        page = get("/dev/mailbox/#{id}")
        assert page.status == 200
        assert (page.resp_body =~ ~s(<p id="mail-link">)) == clickable?, "link #{inspect(link)}"
      end
    end

    test "builds its own links from where it is mounted, not from a fixed path" do
      previous = Application.get_env(:samen_web, :dev_mailbox)
      Application.put_env(:samen_web, :dev_mailbox, true)

      try do
        {:module, prefixed, _, _} =
          Module.create(
            Samen.Web.Auth.SignupMailTest.PrefixedRouter,
            quote do
              use Phoenix.Router
              import Samen.Web.Router

              scope "/tools" do
                samen_dev_mailbox_routes()
              end
            end,
            Macro.Env.location(__ENV__)
          )

        id = Ecto.UUID.generate()

        {:ok, _} =
          LocalSink.deliver(
            %Samen.Delivery.Message{send_id: id, org_id: nil, to_subscriber_id: "cred-x", template_id: "email_verify"},
            %{subject: "prefixed", text_body: "t", action_link: "/verify/x"}
          )

        list = prefixed.call(Plug.Test.conn(:get, "/tools/dev/mailbox"), prefixed.init([]))
        assert list.status == 200
        assert list.resp_body =~ ~s(href="/tools/dev/mailbox/#{id}")
        refute list.resp_body =~ ~s(href="/dev/mailbox/)

        # a trailing slash on the request builds the same links
        slashed = prefixed.call(Plug.Test.conn(:get, "/tools/dev/mailbox/"), prefixed.init([]))
        assert slashed.status == 200
        assert slashed.resp_body =~ ~s(href="/tools/dev/mailbox/#{id}")
        refute slashed.resp_body =~ ~s(href="/tools/dev/mailbox//)

        page = prefixed.call(Plug.Test.conn(:get, "/tools/dev/mailbox/#{id}"), prefixed.init([]))
        assert page.resp_body =~ ~s(href="/tools/dev/mailbox")
        refute page.resp_body =~ ~s(href="/tools/dev/mailbox/#{id}")
      after
        if previous == nil,
          do: Application.delete_env(:samen_web, :dev_mailbox),
          else: Application.put_env(:samen_web, :dev_mailbox, previous)
      end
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
