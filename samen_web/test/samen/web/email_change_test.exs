defmodule Samen.Web.EmailChangeTest do
  @moduledoc """
  Changing one's own sign-in address (`<settings>/security/email` and the mailed link `/email/:token`): driven with real logins through
  the real router and its CSRF-protected pipeline. The mails are taken from the delivery adapter, so the link is the one a person gets.

  Each refusal is paired with the same request that succeeds.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  import Samen.WebTest.Brackets, only: [assert_messages!: 1, assert_translated!: 1, pseudo_only!: 0]

  require Ash.Query

  alias Samen.Auth.{SessionResolve, TokenConsume, TokenMint}
  alias Samen.Identity.{EmailChange, SignIn}
  alias Samen.Scopes.Identity
  alias Samen.Web.RateLimit
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.OpenWindow
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings/security/email"
  @password "correct horse battery staple"

  defmodule Mails do
    @moduledoc "Hands each mail to the test."
    use Samen.Delivery.Provider
    @impl true
    def configured?(_config), do: true
    @impl true
    def deliver(message, %{test: pid} = config) do
      if config[:wait] do
        send(pid, {:waiting, message.template_id, self()})
        receive do: (:go -> :ok)
      end

      {:ok, to} = config.resolve_recipient.(message)
      send(pid, {:mail, to, config.subject <> "\n" <> config.text_body})
      if at_once = config[:at_once], do: at_once.(config.text_body)
      {:ok, %{provider_id: "m-#{System.unique_integer([:positive])}"}}
    end
  end

  setup do
    OpenWindow.pin!([:password_change_credential, :totp_verify_credential, :email_change_credential, :account_exists_notice])
    H.wire_notices()
    accounts = H.setup_accounts()
    before = Application.fetch_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker)
    Application.put_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Mails, adapter_config: %{test: self()})

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker, value)
        :error -> Application.delete_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker)
      end
    end)

    Map.put(accounts, :new, "new-#{System.unique_integer([:positive])}@example.test")
  end

  defp ask(login, address, proof \\ @password), do: login |> Browser.open(@path) |> Browser.submit("email-form", %{"email" => %{"new" => address, "proof" => proof}})
  defp status(conn), do: conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("status")
  defp signs_in?(email), do: match?({:ok, _}, SignIn.authenticate(email, @password, %{credential: Identity.Credential}))
  defp live?(login), do: match?({:ok, _}, SessionResolve.resolve(Identity.Session, login.session["samen_session_token"]))
  defp audits(account, detail), do: account.credential.id |> to_string() |> then(&Samen.AuditEvent.for_subject(Repo, &1)) |> Enum.count(&(&1.detail == "identity.auth.#{detail}"))

  # The mails since the last call, by the address they went to.
  defp mails(got \\ []) do
    receive do
      {:mail, to, text} -> mails([{to, text} | got])
    after
      0 -> Enum.reverse(got)
    end
  end

  defp token(mails, address) do
    text = Enum.find_value(mails, fn {to, text} -> if to == address and text =~ "/email/", do: text end)
    assert text, "no link was mailed to #{address}: #{inspect(mails)}"
    [_, token] = Regex.run(~r{/email/([A-Za-z0-9_\-]+)}, text)
    token
  end

  defp follow(token), do: build_conn() |> Browser.open("/email/#{token}")
  defp use_link(token), do: token |> follow() |> Browser.submit("email-change-form", %{})

  test "the link goes to the new address and a notice to the old one; only the click on the page changes the address", ctx do
    login = H.log_in(ctx.member)
    conn = ask(login, ctx.new)
    assert status(conn) == "sent"
    sent = mails()
    token = token(sent, ctx.new)
    assert {_, notice} = Enum.find(sent, fn {to, _} -> to == ctx.member.email end)
    refute notice =~ token
    refute notice =~ ctx.new
    refute Browser.follow(conn) =~ ctx.new

    # nothing changed yet, and reading the page of the link changes nothing either
    assert token |> follow() |> html_response(200) =~ "email-change-form"
    assert signs_in?(ctx.member.email)
    refute signs_in?(ctx.new)

    conn = use_link(token)
    assert status(conn) == "changed"
    assert Browser.follow(conn) =~ "Your sign-in address was changed"
    assert signs_in?(ctx.new)
    refute signs_in?(ctx.member.email)
    assert live?(login)

    # the address that was replaced is told so, and offered nothing that would need it
    assert [{old, done}] = mails()
    assert old == ctx.member.email
    assert done =~ "was changed" and not (done =~ ctx.new) and not (done =~ "/reset")

    # once
    assert token |> follow() |> html_response(200) =~ "email-change-invalid"
    assert {:error, :invalid_token} = EmailChange.confirm(Samen.Web.Auth.EmailChangeLive.mods(mount()), token)
    assert audits(ctx.member, "email_change_requested") == 1
    assert audits(ctx.member, "email_changed") == 1

    # mails to the account go to the new address from now on
    mails()
    assert {:ok, _} = Samen.Delivery.AuthMailer.dispatch(:email_change_notice, credential_id: ctx.member.credential.id, mods: Samen.Web.Auth.EmailChangeLive.mods(mount()))
    assert [{to, _}] = mails()
    assert to == ctx.new
  end

  test "the notice reaches the old address also when the link is used the moment it arrives", ctx do
    use_it = fn text -> with [_, token] <- Regex.run(~r{/email/([A-Za-z0-9_\-]+)}, text), do: assert({:ok, _} = EmailChange.confirm(Samen.Web.Auth.EmailChangeLive.mods(mount()), token)) end
    Application.put_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Mails, adapter_config: %{test: self(), at_once: use_it})
    assert status(ask(H.log_in(ctx.member), ctx.new)) == "sent"
    assert signs_in?(ctx.new)
    assert mails() |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort([ctx.member.email, ctx.member.email, ctx.new])
  end

  # The mails wait at the provider until `release/1`, as they do when it is slow or many are sent at once.
  defp hold_mails do
    before = Application.get_env(:samen_core, Samen.Delivery.AuthMailer, [])
    on_exit(fn -> Application.put_env(:samen_core, Samen.Delivery.AuthMailer, before) end)
    Application.put_env(:samen_core, Samen.Delivery.AuthMailer, Keyword.put(before, :async, true))
    Application.put_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Mails, adapter_config: %{test: self(), wait: true})
  end

  defp release(context) do
    assert_receive {:waiting, ^context, pid}, 5_000
    send(pid, :go)
    assert_receive {:mail, to, text}, 5_000
    {to, text}
  end

  test "a notice that is sent late still reaches the address of the day it was asked, and so does the one after the change", ctx do
    login = H.log_in(ctx.member)
    hold_mails()
    assert status(ask(login, ctx.new)) == "sent"
    assert {to, _} = link = release("email_change")
    assert to == ctx.new
    assert {:ok, _} = EmailChange.confirm(Samen.Web.Auth.EmailChangeLive.mods(mount()), token([link], ctx.new))
    assert signs_in?(ctx.new)
    assert {old, _} = release("email_change_notice")
    assert old == ctx.member.email
    assert {old, _} = release("email_changed_notice")
    assert old == ctx.member.email
    # CONTROL: a mail that names no address goes to the one of now
    assert {:ok, _} = Samen.Delivery.AuthMailer.dispatch_later(:email_change_notice, credential_id: ctx.member.credential.id, mods: Samen.Web.Auth.EmailChangeLive.mods(mount()))
    assert {now, _} = release("email_change_notice")
    assert now == ctx.new
  end

  defp mount, do: Samen.Web.Mount.new(:settings, Samen.WebTest.Operator, Repo)

  test "the old address leaves the profile, and the question with it", ctx do
    assert status(ask(H.log_in(ctx.member), ctx.new)) == "sent"
    row = fn -> Identity.User |> Ash.Query.filter(credential_id == ^ctx.member.credential.id) |> Ash.Query.sort(inserted_at: :asc, id: :asc) |> Ash.Query.ensure_selected([:emails, :new_email]) |> Ash.read!(authorize?: false) end
    assert [%Samen.Masked{}] = row.() |> Enum.map(& &1.new_email) |> Enum.reject(&is_nil/1)
    token = token(mails(), ctx.new)
    assert status(use_link(token)) == "changed"
    assert Enum.all?(row.(), &is_nil(&1.new_email))
    clear = Samen.Api.PiiResolution.resolve(row.(), Identity.User, %{plane: :tenant}, repo: Repo)
    assert length(clear) == 2

    for user <- clear do
      assert inspect(user.emails) =~ ctx.new
      refute inspect(user.emails) =~ ctx.member.email
    end
  end

  test "an address with an account gets a mail without a link, and the person who asks sees the same answer", ctx do
    login = H.log_in(ctx.member)
    taken = ask(login, ctx.admin.email)
    assert status(taken) == "sent"
    sent = mails()
    assert Enum.any?(sent, fn {to, _} -> to == ctx.admin.email end)
    refute Enum.any?(sent, fn {_, text} -> text =~ "/email/" end)
    free = ask(login, ctx.new)
    assert status(taken) == status(free)
    assert token(mails(), ctx.new)
    assert signs_in?(ctx.admin.email)
  end

  test "a wrong password, no address, a bad one and the same one change nothing; the right form does", ctx do
    login = H.log_in(ctx.member)

    for {address, proof, expected} <- [
          {ctx.new, "not it", "wrong_password"},
          {"", @password, "invalid_address"},
          {"no address", @password, "invalid_address"},
          {String.upcase(ctx.member.email), @password, "same_address"}
        ] do
      assert status(ask(login, address, proof)) == expected
      assert mails() == []
    end

    assert audits(ctx.member, "email_change_failed") == 1
    assert audits(ctx.member, "email_change_requested") == 0
    assert status(ask(login, ctx.new)) == "sent"
  end

  test "a later question ends the earlier one, and so does a new password", ctx do
    login = H.log_in(ctx.member)
    assert status(ask(login, "first-" <> ctx.new)) == "sent"
    first = token(mails(), "first-" <> ctx.new)
    assert status(ask(login, ctx.new)) == "sent"
    second = token(mails(), ctx.new)
    assert first |> follow() |> html_response(200) =~ "email-change-invalid"

    form = %{"password" => %{"current" => @password, "new" => "a different long sentence", "again" => "a different long sentence"}}
    assert login |> Browser.open("/protected-settings/security/password") |> Browser.submit("password-form", form) |> status() == "changed"
    assert second |> follow() |> html_response(200) =~ "email-change-invalid"
    refute signs_in?(ctx.new)
  end

  test "an address that got an account after the question is refused by the link; a free one is not", ctx do
    login = H.log_in(ctx.member)
    assert status(ask(login, ctx.new)) == "sent"
    token = token(mails(), ctx.new)
    {:ok, bidx} = Samen.Auth.BlindIndex.compute(ctx.new)
    move = fn bidx -> Identity.Credential |> Ash.Query.filter(id == ^ctx.viewer.credential.id) |> Ash.read_one!(authorize?: false) |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:email_bidx, bidx) |> Ash.update!() end
    move.(bidx)
    assert status(use_link(token)) == "address_taken"
    assert signs_in?(ctx.member.email)
    {:ok, back} = Samen.Auth.BlindIndex.compute(ctx.viewer.email)
    move.(back)
    assert status(use_link(token)) == "changed"
  end

  test "an address that gets an account in the same moment is answered as one that had it; CONTROL: later the link works", ctx do
    login = H.log_in(ctx.member)
    assert status(ask(login, ctx.new)) == "sent"
    token = token(mails(), ctx.new)
    table = AshPostgres.DataLayer.Info.table(Identity.Credential)
    [id, bidx] = for field <- [:id, :email_bidx], do: Ash.Resource.Info.attribute(Identity.Credential, field).source

    # another account takes the address between the look and the write
    Repo.query!("CREATE FUNCTION pg_temp.takes_it() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN UPDATE #{table} SET #{bidx} = NEW.#{bidx} WHERE #{id} = '#{ctx.viewer.credential.id}'; RETURN NEW; END $$")
    Repo.query!("CREATE TRIGGER takes_it BEFORE UPDATE ON #{table} FOR EACH ROW WHEN (NEW.#{id} = '#{ctx.member.credential.id}' AND NEW.#{bidx} <> OLD.#{bidx}) EXECUTE FUNCTION pg_temp.takes_it()")
    assert status(use_link(token)) == "address_taken"
    assert signs_in?(ctx.member.email)
    assert mails() == []

    Repo.query!("DROP TRIGGER takes_it ON #{table}")
    assert status(use_link(token)) == "changed"
  end

  test "too many questions are refused, for this person only", ctx do
    assert {n, _} = RateLimit.limit_for(:email_change_credential)
    login = H.log_in(ctx.member)
    for i <- 1..n, do: assert(status(ask(login, "#{i}-" <> ctx.new)) == "sent")
    assert status(ask(login, ctx.new)) == "rate_limited"
    assert status(ask(H.log_in(ctx.admin), ctx.new)) == "sent"
  end

  test "the question without the page's token is refused", ctx do
    login = H.log_in(ctx.member)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, false) |> post(@path, %{"email" => %{"new" => ctx.new, "proof" => @password}})
    end

    assert status(ask(login, ctx.new)) == "sent"
  end

  test "a link of another kind opens nothing", ctx do
    {:ok, _row, raw} = TokenMint.mint(Identity.AuthToken, ctx.member.credential.id, :password_reset, "x", 3600)
    assert raw |> follow() |> html_response(200) =~ "email-change-invalid"
    assert TokenConsume.live_rows(Identity.AuthToken, :password_reset, {:digest, TokenMint.digest(raw)}) != []
  end

  test "nobody signed in is sent to the login page; the operator plane gets no form", ctx do
    assert redirected_to(get(build_conn(), @path)) =~ "/login"
    login = H.log_in(ctx.member)
    page = login |> Browser.open("/operator-settings/security/email") |> html_response(200)
    refute page =~ "email-form"
    conn = login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post("/operator-settings/security/email", %{"email" => %{"new" => ctx.new, "proof" => @password}})
    assert response(conn, 403)
    assert mails() == []
    assert login |> Browser.open(@path) |> html_response(200) =~ "email-form"
    assert login |> Browser.open("/protected-settings/security?org=#{ctx.org_id}") |> html_response(200) =~ ~s(href="#{@path}")
  end

  test "a person who is a member nowhere has no profile to hold the question", ctx do
    login = H.log_in(ctx.member)
    for org_id <- [ctx.org_id, ctx.member.org.id], do: SpineAccounts.suspend!(ctx.member, org_id)
    mods = Samen.Web.Auth.EmailChangeLive.mods(mount())
    assert {:error, :no_profile} = Repo.transaction(fn -> EmailChange.ask(mods, ctx.member.credential, ctx.new) end) |> elem(1)
    assert mails() == []
    refute status(ask(login, ctx.new)) == "sent"
  end

  test "in another language every word of both pages, of what they answer and of the mails is translated", ctx do
    pseudo_only!()
    login = H.log_in(ctx.member)
    assert_translated!(login |> Browser.open(@path) |> html_response(200))
    conn = ask(login, ctx.new)
    assert_translated!(Browser.follow(conn))
    sent = mails()
    assert length(sent) == 2
    for {_to, text} <- sent, line <- String.split(text, "\n", trim: true), not (line =~ ~r{^(https?:|/)\S+$}), do: assert(line =~ ~r/^\[.*\]/, line)
    token = token(sent, ctx.new)
    assert_translated!(token |> follow() |> html_response(200))
    assert_translated!(Browser.follow(use_link(token)))
    assert_translated!("no-such-token" |> follow() |> html_response(200))
    assert assert_messages!(Samen.Web.Settings.EmailLive) > 5
  end
end
