defmodule Samen.Web.LanguageTest do
  @moduledoc """
  Which language a page and a mail are in, over real logins and the real router (`Samen.Web.Language`, `Samen.Identity.Language`).

  The app of these tests offers English, Dutch and the pseudo-language `en_XA`, whose texts are in brackets, so a text that passed through
  Gettext is seen to follow. A request runs in the process of the test, so the language it left there is the one its page was in.
  """
  # MUTATION_OWNS: samen_core/lib/samen/identity/language.ex
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Plug.Conn, only: [put_req_header: 3]

  alias Samen.Delivery.{AuthMailer, LocalSink, Rendering}
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Identity.Language, as: Stored
  alias Samen.Languages
  alias Samen.Scopes.Identity
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.OperatorRecordsHarness, as: Console
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @moduletag :capture_log
  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings"
  @mods %{user: Identity.User, invitation: Identity.Invitation, credential: Identity.Credential, repo: Samen.WebTest.Repo}

  setup do
    offer(["en", "nl", "en_XA"])
    H.setup_accounts()
  end

  defp offer(languages, default \\ "en") do
    before = Application.get_env(:samen_core, Languages)
    Application.put_env(:samen_core, Languages, default: default, offered: languages)
    on_exit(fn -> if(before, do: Application.put_env(:samen_core, Languages, before), else: Application.delete_env(:samen_core, Languages)) end)
  end

  # stored without the actions, so that a language the app does not offer can be stored too
  defp store!(module, id, language) do
    column = &(module |> Ash.Resource.Info.attribute(&1) |> Map.fetch!(:source))
    sql = "UPDATE #{AshPostgres.DataLayer.Info.table(module)} SET #{column.(:language)} = $1 WHERE #{column.(:id)} = $2"
    %{num_rows: 1} = Samen.WebTest.Repo.query!(sql, [language, Ecto.UUID.dump!(id)])
    :ok
  end

  defp user(account, org_id) do
    require Ash.Query
    Identity.User |> Ash.Query.filter(credential_id == ^account.credential.id and org_id == ^org_id) |> Ash.read_one!(authorize?: false)
  end

  defp org(id), do: Ash.get!(Identity.Org, id, authorize?: false)

  # the language a request left in the process, which is what its page was rendered in
  defp language_of(request) do
    Gettext.put_locale("de")
    request.()
    Languages.current()
  end

  defp page(login, org_id, path \\ @path), do: Browser.open(login, "#{path}?org=#{org_id}")

  describe "what is stored" do
    test "a person's own language comes first, then the organization's, then the app's; one no longer offered is as none", ctx do
      user = user(ctx.member, ctx.org_id)
      person = {:credential, ctx.member.credential.id}
      assert Stored.of_person(@mods, person, ctx.org_id) == "en"

      store!(Identity.Org, ctx.org_id, "nl")
      assert Stored.of_person(@mods, person, ctx.org_id) == "nl"
      assert Stored.of_organization(@mods, ctx.org_id) == "nl"

      store!(Identity.User, user.id, "en_XA")
      assert Stored.of_person(@mods, person, ctx.org_id) == "en_XA"
      assert Stored.of_person(@mods, {:user, user.id}, ctx.org_id) == "en_XA"
      # somebody else in the organization keeps its default
      assert Stored.of_person(@mods, {:credential, ctx.admin.credential.id}, ctx.org_id) == "nl"

      store!(Identity.User, user.id, "fr")
      assert Stored.of_person(@mods, person, ctx.org_id) == "nl"
      store!(Identity.Org, ctx.org_id, "fr")
      assert Stored.of_person(@mods, person, ctx.org_id) == "en"
      assert Stored.of_organization(@mods, ctx.org_id) == "en"
    end

    test "a person in two organizations has a language in each, and mail to the person takes the one that was chosen", ctx do
      other = SpineAccounts.register!()
      SpineAccounts.also_accept_into!(other, ctx.member, :member)
      person = {:credential, ctx.member.credential.id}
      store!(Identity.Org, ctx.org_id, "nl")
      store!(Identity.User, user(ctx.member, other.org.id).id, "en_XA")

      assert Stored.of_person(@mods, person, ctx.org_id) == "nl"
      assert Stored.of_person(@mods, person, other.org.id) == "en_XA"
      # no organization is named: a choice counts before the default of any organization
      assert Stored.of_person(@mods, person) == "en_XA"
    end

    test "with one language nothing is read; a read that fails is reported by name and gives the app's default", ctx do
      broken = %{user: Samen.WebTest.NoSuchUser}
      log = capture_log(fn -> assert Stored.of_person(broken, {:credential, ctx.member.credential.id}, ctx.org_id) == "en" end)
      assert log =~ "person_language"

      offer(["nl"], "nl")
      assert capture_log(fn -> assert Stored.of_person(broken, {:credential, ctx.member.credential.id}, ctx.org_id) == "nl" end) == ""
    end
  end

  describe "a tenant page" do
    test "is in the language of the person who looks at it, and says so", ctx do
      store!(Identity.User, user(ctx.member, ctx.org_id).id, "en_XA")
      html = ctx.member |> H.log_in() |> page(ctx.org_id) |> html_response(200)
      assert html =~ "[Language of your pages and emails]"

      # CONTROL: a colleague, at the same moment
      html = ctx.admin |> H.log_in() |> page(ctx.org_id) |> html_response(200)
      assert html =~ "Language of your pages and emails"
      refute html =~ "[Language of your pages and emails]"
    end

    test "is in it in the live render too, which is another process without the plug", ctx do
      store!(Identity.User, user(ctx.member, ctx.org_id).id, "en_XA")
      store!(Identity.Org, ctx.org_id, "nl")
      mounted = &language_of(fn -> H.live_socket(H.log_in(&1), Samen.Web.Settings.ProfileLive, @path, ctx.org_id) end)
      assert mounted.(ctx.member) == "en_XA"
      # CONTROL: somebody who chose nothing
      assert mounted.(ctx.viewer) == "nl"
    end

    test "is in the default of the organization for who chose nothing", ctx do
      store!(Identity.Org, ctx.org_id, "en_XA")
      login = H.log_in(ctx.viewer)
      assert language_of(fn -> page(login, ctx.org_id) end) == "en_XA"
      assert language_of(fn -> page(login, ctx.org_id, "/crm/contacts") end) == "en_XA"
    end

    test "of the person's credential, such as the one for a password, is in the person's language too", ctx do
      store!(Identity.User, user(ctx.member, ctx.org_id).id, "nl")
      login = H.log_in(ctx.member)
      assert language_of(fn -> page(login, ctx.org_id, @path <> "/security/password") end) == "nl"
    end

    test "the framework's layout names the language in `lang`" do
      Languages.put("nl")
      assert Phoenix.LiveViewTest.rendered_to_string(Samen.Web.Layouts.root(%{samen_layout_title: "T", inner_content: "", __changed__: nil})) =~ ~s(<html lang="nl">)
    end
  end

  describe "choosing" do
    test "a person chooses on the profile: the next page is in it, and so is the sign-in page after signing out", ctx do
      served = ctx.member |> H.log_in() |> page(ctx.org_id)
      answered = Browser.submit(served, "language-form-person", %{"language" => "en_XA"})
      html = Browser.follow(answered)
      assert html =~ "[The language was saved.]"
      assert html =~ ~r/<option value="en_XA"[^>]* selected/
      assert user(ctx.member, ctx.org_id).language == "en_XA"

      signed_out = answered |> recycle() |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post("/logout")
      assert language_of(fn -> signed_out |> recycle() |> get("/login") |> html_response(200) end) == "en_XA"
    end

    test "a person goes back to the language of the organization", ctx do
      store!(Identity.Org, ctx.org_id, "nl")
      store!(Identity.User, user(ctx.member, ctx.org_id).id, "en_XA")
      login = H.log_in(ctx.member)
      cleared = login |> page(ctx.org_id) |> Browser.submit("language-form-person", %{"language" => ""})
      assert user(ctx.member, ctx.org_id).language == nil
      assert language_of(fn -> Browser.follow(cleared) end) == "nl"
    end

    test "an admin chooses the default of the organization; a member has no such form, and a post of theirs changes nothing", ctx do
      served = ctx.admin |> H.log_in() |> page(ctx.org_id)
      assert served |> Browser.submit("language-form-organization", %{"language" => "nl"}) |> Browser.follow() =~ "The language was saved."
      assert org(ctx.org_id).language == "nl"

      login = H.log_in(ctx.member)
      html = login |> page(ctx.org_id) |> html_response(200)
      assert Browser.form(html, "language-form-person")
      refute Browser.form(html, "language-form-organization")
      answered = crafted(login, @path <> "/language/organization", %{"org" => ctx.org_id, "language" => "en_XA"})
      assert Browser.follow(answered) =~ "The language was not saved"
      assert org(ctx.org_id).language == "nl"
    end

    test "a default that cannot be read is said, and not offered as none", ctx do
      login = H.log_in(ctx.owner)
      :ok = Samen.Web.Reads.Guard.inject_faults([:settings_org_language])
      on_exit(&Samen.Web.Reads.Guard.clear_faults/0)
      html = login |> page(ctx.org_id) |> html_response(200)
      assert html =~ "settings-language-unavailable"
      refute Browser.form(html, "language-form-organization")
      assert Browser.form(html, "language-form-person")
    end

    test "a language the app does not offer is refused, for a person and for the organization", ctx do
      login = H.log_in(ctx.owner)

      for {path, stored} <- [{"/language", fn -> user(ctx.owner, ctx.org_id).language end}, {"/language/organization", fn -> org(ctx.org_id).language end}] do
        assert login |> crafted(@path <> path, %{"org" => ctx.org_id, "language" => "fr"}) |> Browser.follow() =~ "The language was not saved"
        assert stored.() == nil
        # CONTROL: the same post with one it offers
        crafted(login, @path <> path, %{"org" => ctx.org_id, "language" => "nl"})
        assert stored.() == "nl"
      end
    end

    test "a row that has a language no longer offered can be saved with it", ctx do
      user = user(ctx.member, ctx.org_id)
      store!(Identity.User, user.id, "fr")
      saved = user(ctx.member, ctx.org_id) |> Ash.Changeset.for_update(:update, %{handle: "renamed"}, authorize?: false) |> Ash.update!()
      assert {saved.handle, saved.language} == {"renamed", "fr"}
    end

    test "the posts name nobody: a person cannot choose for a colleague, and nobody chooses in an organization they are not in", ctx do
      other = SpineAccounts.register!()
      login = H.log_in(ctx.member)
      crafted(login, @path <> "/language", %{"org" => other.org.id, "user" => user(ctx.owner, ctx.org_id).id, "language" => "nl"})
      assert user(ctx.owner, ctx.org_id).language == nil
      assert user(other, other.org.id).language == nil
      assert org(other.org.id).language == nil
    end

    test "on the operator plane there is no form, and a post is refused", ctx do
      login = H.log_in(ctx.owner)
      assert login |> crafted("/operator-settings/language", %{"language" => "nl"}) |> response(403)
      assert login |> crafted("/operator-settings/language/organization", %{"language" => "nl"}) |> response(403)
    end

    test "an app with one language shows no choice", ctx do
      login = H.log_in(ctx.owner)
      assert login |> page(ctx.org_id) |> html_response(200) =~ "settings-language"
      offer(["en"])
      refute login |> page(ctx.org_id) |> html_response(200) =~ "settings-language"
    end

    defp crafted(login, path, params), do: login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post(path, params)
  end

  describe "nobody is signed in" do
    test "the page is in what the browser asks for, in the first render and in the live one" do
      asked = build_conn() |> put_req_header("accept-language", "fr, nl-BE;q=0.8, en;q=0.5")
      assert language_of(fn -> asked |> get("/login") |> html_response(200) end) == "nl"
      assert language_of(fn -> build_conn() |> get("/login") |> html_response(200) end) == "en"

      # the live render is another process, which has only the session of the page
      session = Samen.Web.Language.page_session(asked, %{"samen_mount" => %{}})
      assert language_of(fn -> {:cont, _} = Samen.Web.Language.on_mount(:page, %{}, session, %Phoenix.LiveView.Socket{}) end) == "nl"
    end

    test "every page of `samen_auth_routes` has the hook and its session" do
      pages =
        for %{metadata: %{phoenix_live_view: {page, _, _, live_session}}} <- Phoenix.Router.routes(Samen.WebTest.SecurityRouter),
            match?({Samen.Web.Language, :page_session, _}, get_in(live_session, [:extra, :session])),
            do: page

      # the page after somebody deleted their account is the one page of the settings where nobody is signed in
      {settings, pages} = Enum.split_with(pages, &(&1 == Samen.Web.Settings.AccountDeletedLive))
      assert settings != []
      assert Samen.Web.Auth.LoginLive in pages and Samen.Web.Auth.InviteAcceptLive in pages and Samen.Web.Auth.EmailChangeLive in pages and length(pages) == 9
    end
  end

  describe "a page that is no LiveView" do
    defp plug(conn, namespace \\ Samen.WebTest.Operator), do: Samen.Web.Language.call(conn, Samen.Web.Language.init(namespace: namespace))

    test "is in the language of who is signed in, else in what this browser chose, else in what it asks for", ctx do
      store!(Identity.User, user(ctx.member, ctx.org_id).id, "en_XA")
      asks = fn conn, session -> conn |> Plug.Test.init_test_session(session) |> put_req_header("accept-language", "nl") |> plug() end

      assert asks.(build_conn(), H.log_in(ctx.member).session).private.samen_language == "en_XA"
      assert asks.(build_conn(), %{"samen_current_user" => user(ctx.member, ctx.org_id).id}).private.samen_language == "en_XA"
      assert asks.(build_conn(), %{"samen_language" => "en_XA"}).private.samen_language == "en_XA"
      assert asks.(build_conn(), %{"samen_session_token" => "nobody's"}).private.samen_language == "nl"
      assert asks.(build_conn(), %{}).private.samen_language == "nl"
      assert Languages.current() == "nl"
    end

    test "a route without a session answers too: the page to unsubscribe" do
      conn = build_conn() |> put_req_header("accept-language", "nl")
      assert %{private: %{samen_language: "nl"}, resp_body: body} = Samen.WebTest.UnsubscribeRouter.call(%{conn | request_path: "/unsubscribe/none", path_info: ["unsubscribe", "none"], method: "GET"}, [])
      assert body =~ ~s(<html lang="nl">)
    end
  end

  test "a mail to a person is in the person's language, not in that of who caused it; an invitation is in the organization's", ctx do
    before = Application.get_env(:samen_core, EmailWorker)
    Application.put_env(:samen_core, EmailWorker, adapter: LocalSink)
    on_exit(fn -> if(before, do: Application.put_env(:samen_core, EmailWorker, before), else: Application.delete_env(:samen_core, EmailWorker)) end)

    subject = fn context, opts ->
      assert {:ok, _} = AuthMailer.dispatch(context, [raw_token: "t", mods: @mods] ++ opts)
      hd(LocalSink.messages()).subject
    end

    # who causes it reads Dutch, and the one who gets it the language in brackets
    Languages.put("nl")
    store!(Identity.User, user(ctx.member, ctx.org_id).id, "en_XA")
    assert subject.(:password_reset, credential_id: ctx.member.credential.id) == "[Reset your password]"
    assert subject.(:email_verify, credential_id: ctx.member.credential.id, code: "123456") == "[Verify your email address]"
    assert subject.(:account_exists, credential_id: ctx.member.credential.id) == "[You already have an account]"
    assert Languages.current() == "nl"

    # CONTROL: the same mail to somebody who chose nothing
    assert subject.(:password_reset, credential_id: ctx.admin.credential.id) == "Reset your password"

    {:ok, invitation} = invite(ctx, "new-#{System.unique_integer([:positive])}@example.test")
    assert subject.(:invite, invitation_id: invitation.id) == "You've been invited to join a team"
    store!(Identity.Org, ctx.org_id, "en_XA")
    assert subject.(:invite, invitation_id: invitation.id) == "[You've been invited to join a team]"
  end

  defp invite(ctx, email) do
    Identity.Invitation
    |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, email: email, role: :member}, authorize?: false)
    |> Ash.create()
  end

  test "every part of a mail is in its language, and what a person can click stays as it is" do
    for {context, opts} <- [email_verify: [code: "123456"], email_verify: [], password_reset: [], invite: []] do
      {subject, text, html} = Rendering.auth_content(context, "tok", "en_XA", [base_url: "https://a.test"] ++ opts)
      assert bracketed?(subject)
      assert text =~ "https://a.test/"
      for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "https://"), do: assert(bracketed?(String.trim_trailing(line, ":")), line)
      words = html |> String.replace(~r/<[^>]*>/, "\n") |> String.replace(~r/\[[^\]]*\]|https:\/\/\S+|\n| /, "")
      # the code is in bold, so the tags cut its sentence in two
      assert words in ["", "[Yourconfirmationcodeis123456]"]
    end

    {subject, text, html} = Rendering.account_exists_content("en_XA", base_url: "https://a.test")
    assert bracketed?(subject)
    for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "https://"), do: assert(bracketed?(line), line)
    assert html =~ ~s(<a href="https://a.test/login">[Sign in]</a>)
  end

  defp bracketed?(text), do: text =~ ~r/\A\[.*\]\z/

  describe "an operator's page" do
    test "is in the operator's own language, on a customer's records too" do
      %{operator: operator, a: customer} = Console.setup_people()
      store!(Identity.User, user(operator, operator.org.id).id, "en_XA")
      store!(Identity.Org, customer.org.id, "nl")
      store!(Identity.User, user(customer, customer.org.id).id, "nl")
      login = Console.log_in(operator)
      assert language_of(fn -> Console.dead_render(login, customer.org.id) end) == "en_XA"
      # CONTROL: the customer's own page is in theirs
      assert Stored.of_person(@mods, {:credential, customer.credential.id}, customer.org.id) == "nl"
    end
  end
end
