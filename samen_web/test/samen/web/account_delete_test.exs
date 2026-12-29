defmodule Samen.Web.AccountDeleteTest do
  @moduledoc """
  A person deletes their own account (`<settings>/security/delete-account`): driven with real logins through the real router and its
  CSRF-protected pipeline.

  Each refusal is paired with the same request that succeeds.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  import Samen.WebTest.Brackets, only: [assert_messages!: 1, assert_translated!: 1, assert_translated!: 2, pseudo_only!: 0]

  require Ash.Query

  alias Samen.Billing.Platform
  alias Samen.Identity.AccountDelete
  alias Samen.Web.Settings
  alias Samen.Auth.{SessionCreate, SessionResolve, TokenConsume, TokenMint}
  alias Samen.Identity.SignIn
  alias Samen.Scopes.Identity
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.OpenWindow
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @endpoint Samen.WebTest.SecurityEndpoint
  @path "/protected-settings/security/delete-account"
  @password "correct horse battery staple"
  @sure %{"account" => %{"proof" => @password, "sure" => "yes"}}

  setup do
    OpenWindow.pin!([:password_change_credential, :totp_verify_credential])
    H.setup_accounts()
  end

  defp send_form(login, form \\ @sure), do: login |> Browser.open(@path) |> Browser.submit("delete-account-form", form)
  defp status(conn), do: conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("status")
  defp deleted?(conn), do: redirected_to(conn) =~ "/account-deleted"
  defp signs_in?(account), do: match?({:ok, _}, SignIn.authenticate(account.email, @password, %{credential: Identity.Credential}))
  defp live?(raw), do: match?({:ok, _}, SessionResolve.resolve(Identity.Session, raw))

  defp members(org_id), do: Identity.Membership |> Ash.Query.filter(org_id == ^org_id and status == "active") |> Ash.read!(authorize?: false) |> Enum.map(& &1.user_id)
  defp asked?(user_id), do: user_id |> to_string() |> then(&Samen.AuditEvent.for_subject(Repo, &1)) |> Enum.any?(&(&1.detail =~ "erasure" or &1.event_type == "erasure"))

  defp session!(account) do
    {:ok, _row, raw} = SessionCreate.create(%{session: Identity.Session, org: Identity.Org, membership: Identity.Membership, user: Identity.User}, account.credential.id)
    raw
  end

  test "the account signs in nowhere, its memberships and sessions are gone, its profile is on the way to erasure, and others stay", ctx do
    login = H.log_in(ctx.member)
    other = session!(ctx.member)
    bystander = session!(ctx.admin)
    {:ok, _row, link} = TokenMint.mint(Identity.AuthToken, ctx.member.credential.id, :password_reset, "x", 3600)
    user_id = SpineAccounts.user_id(ctx.member, ctx.org_id)
    before = members(ctx.org_id)
    assert user_id in before
    assert login |> Browser.open(@path) |> html_response(200) =~ ~s(data-standing="leaves")

    conn = send_form(login)
    assert deleted?(conn)
    assert Browser.follow(conn) =~ "account-deleted"
    refute signs_in?(ctx.member)
    assert signs_in?(ctx.admin)
    refute live?(login.session["samen_session_token"])
    refute live?(other)
    assert live?(bystander)
    assert members(ctx.org_id) == before -- [user_id]
    assert asked?(user_id)
    assert TokenConsume.live_rows(Identity.AuthToken, :password_reset, {:digest, TokenMint.digest(link)}) == []
    assert ctx.member.credential.id |> to_string() |> then(&Samen.AuditEvent.for_subject(Repo, &1)) |> Enum.count(&(&1.detail =~ "identity.auth.account_deleted")) == 1

    # the address is free
    {:ok, bidx} = Samen.Auth.BlindIndex.compute(ctx.member.email)
    assert Identity.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.read!(authorize?: false) == []
  end

  test "the last owner of an organization with other members is refused, in the page and in the post; with a second owner it is done", ctx do
    login = H.log_in(ctx.owner)
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :owner)
    form = Browser.open(login, @path)
    assert html_response(form, 200) =~ "delete-account-form"
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :admin)

    page = login |> Browser.open(@path) |> html_response(200)
    assert page =~ ~s(data-standing="last_owner")
    refute page =~ "delete-account-form"
    # no page lets an owner make another one, so the way out it names is one that exists
    refute page =~ "Make somebody else an owner"
    assert page =~ "Remove the others on its members page first"
    assert status(Browser.submit(form, "delete-account-form", @sure)) == "last_owner"
    assert signs_in?(ctx.owner)
    assert length(members(ctx.org_id)) == 4
    assert live?(login.session["samen_session_token"])

    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :owner)
    assert deleted?(send_form(login))
    refute signs_in?(ctx.owner)
  end

  test "an owner who was suspended there leaves like everybody else: the organization had no active owner", ctx do
    login = H.log_in(ctx.owner)
    refute login |> Browser.open(@path) |> html_response(200) =~ "delete-account-form"
    SpineAccounts.suspend!(ctx.owner, ctx.org_id)
    page = login |> Browser.open(@path) |> html_response(200)
    refute page =~ ~s(data-standing="last_owner")
    assert deleted?(send_form(login))
    refute signs_in?(ctx.owner)
    assert length(members(ctx.org_id)) == 3
  end

  test "somebody who is alone in an organization can go", _ctx do
    account = SpineAccounts.register!()
    login = H.log_in(account)
    assert login |> Browser.open(@path) |> html_response(200) =~ ~s(data-standing="alone")
    assert deleted?(send_form(login))
    refute signs_in?(account)
    assert members(account.org.id) == []
  end

  defp put_env(app, key, value) do
    before = Application.fetch_env(app, key)
    Application.put_env(app, key, value)
    on_exit(fn -> if match?({:ok, _}, before), do: Application.put_env(app, key, elem(before, 1)), else: Application.delete_env(app, key) end)
  end

  test "the only member of the organization that runs the app is refused, in the page and in the post; with a second member they go", _ctx do
    account = SpineAccounts.register!()
    login = H.log_in(account)
    form = Browser.open(login, @path)
    assert html_response(form, 200) =~ "delete-account-form"
    put_env(Samen.WebTest.SecurityHost.otp_app(), :operator_org_id, account.org.id)

    page = login |> Browser.open(@path) |> html_response(200)
    assert page =~ ~s(data-standing="operator")
    refute page =~ "delete-account-form"
    assert status(Browser.submit(form, "delete-account-form", @sure)) == "operator_only"
    assert signs_in?(account)
    assert [_] = members(account.org.id)

    account |> SpineAccounts.accept_into!(:admin) |> SpineAccounts.set_role!(account.org.id, :owner)
    assert deleted?(send_form(login))
    refute signs_in?(account)
  end

  @operator "0f000000-0000-4000-8000-0000000000ad"
  @platform %{namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo, operator_org_id: @operator}

  # The organization `tenant` pays the app's own company; the row of its subscription.
  defp subscribe!(tenant, attrs \\ %{}) do
    put_env(:samen_core, :billing_provider, {Samen.Billing.FakeProvider, %{configured: true}})
    {:ok, _} = Platform.sync_plans(@platform, [%{key: "starter", label: "Starter", amount: 1900, features: [:basic], price_ref: "price_starter"}])
    customer = @platform |> Platform.resource(Customer) |> Platform.stand_for(tenant, %{org_id: @operator, provider_customer_ref: "cus_#{tenant}"}) |> Ash.create!()
    attrs = Map.merge(%{org_id: @operator, customer_id: customer.id, status: :active, provider_subscription_ref: "sub_#{tenant}"}, attrs)
    @platform |> Platform.resource(Subscription) |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
  end

  defp change!(row, attrs), do: row |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attributes(attrs) |> Ash.update!()

  test "somebody who is alone in an organization that pays ends the subscription first, on the page the app has for it", _ctx do
    account = SpineAccounts.register!()
    login = H.log_in(account)
    form = Browser.open(login, @path)
    row = subscribe!(account.org.id)

    page = login |> Browser.open(@path) |> html_response(200)
    assert page =~ ~s(data-standing="subscribed")
    assert page =~ ~s(href="/plan?org=#{account.org.id}")
    refute page =~ "delete-account-form"
    assert status(Browser.submit(form, "delete-account-form", @sure)) == "subscribed"
    assert signs_in?(account)

    # it ends with the paid period: nothing is charged any more
    change!(row, %{cancel_at: DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)})
    assert deleted?(send_form(login))
    refute signs_in?(account)
  end

  test "a subscription that ended, somebody who may not end one, no provider and no such page hold nobody up", ctx do
    account = SpineAccounts.register!()
    row = subscribe!(account.org.id)
    standings = fn router -> Settings.DeleteAccountLive.mods(mount(), router) |> AccountDelete.plan(account.credential.id) |> Enum.map(& &1.standing) end
    with_plan = Samen.WebTest.SecurityRouter
    assert standings.(with_plan) == [:subscribed]
    assert standings.(Samen.WebTest.OperatorSignInRouter) == [:alone]
    assert standings.(nil) == [:alone]

    Application.put_env(:samen_core, :billing_provider, nil)
    assert standings.(with_plan) == [:alone]
    Application.put_env(:samen_core, :billing_provider, {Samen.Billing.FakeProvider, %{configured: true}})
    SpineAccounts.set_role!(account, account.org.id, :member)
    assert standings.(with_plan) == [:alone]
    SpineAccounts.set_role!(account, account.org.id, :admin)
    assert standings.(with_plan) == [:subscribed]
    change!(row, %{status: :cancelled})
    assert standings.(with_plan) == [:alone]

    # others stay and pay
    subscribe!(ctx.org_id)
    assert login = H.log_in(ctx.member)
    assert deleted?(send_form(login))
  end

  test "the operator sees that an account has no members and its subscription runs on; not while somebody is there, nor after it ended", _ctx do
    account = SpineAccounts.register!()
    row = subscribe!(account.org.id)
    mount = Samen.Web.Mount.new(:operator, Samen.WebTest.Operator, Repo, labels: %{operator_org_id: @operator})
    running? = fn -> Samen.Web.Operator.Accounts.deserted?(mount, account.org.id, %{status: row.status}) end
    refute running?.()
    mods = Map.put(Settings.DeleteAccountLive.mods(mount()), :check_code, fn _ -> {:error, :wrong_code} end)
    assert {:ok, _, [%{standing: :alone}]} = AccountDelete.run(mods, account.credential.id, @password)
    assert running?.()
    refute Samen.Web.Operator.Accounts.deserted?(mount, account.org.id, %{status: :cancelled})
    refute Samen.Web.Operator.Accounts.deserted?(mount, account.org.id, nil)
  end

  defp mount, do: Samen.Web.Mount.new(:settings, Samen.WebTest.Operator, Repo)

  test "one organization that refuses keeps the person in every other one", ctx do
    second = SpineAccounts.register!()
    SpineAccounts.also_accept_into!(second, ctx.owner, :member)
    login = H.log_in(ctx.owner)
    page = login |> Browser.open(@path) |> html_response(200)
    assert page =~ ~s(data-standing="last_owner") and page =~ ~s(data-standing="leaves")
    mods = Samen.Web.Settings.DeleteAccountLive.mods(Samen.Web.Mount.new(:settings, Samen.WebTest.Operator, Repo))
    mods = Map.put(mods, :check_code, fn _ -> {:error, :wrong_code} end)
    assert {:error, :last_owner} = Samen.Identity.AccountDelete.run(mods, ctx.owner.credential.id, @password)
    assert length(members(second.org.id)) == 2
    SpineAccounts.set_role!(ctx.admin, ctx.org_id, :owner)
    assert {:ok, _, [_, _]} = Samen.Identity.AccountDelete.run(mods, ctx.owner.credential.id, @password)
    assert length(members(second.org.id)) == 1
  end

  test "without the tick, and with a wrong password, nothing is deleted; with both it is", ctx do
    login = H.log_in(ctx.member)
    assert status(send_form(login, %{"account" => %{"proof" => @password}})) == "not_ticked"
    assert status(send_form(login, %{"account" => %{"proof" => "not it", "sure" => "yes"}})) == "wrong_password"
    assert signs_in?(ctx.member)
    assert length(members(ctx.org_id)) == 4
    assert deleted?(send_form(login))
  end

  test "a post without the page's token is refused, a posted credential names nobody, and nobody signed in goes to the login page", ctx do
    login = H.log_in(ctx.member)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, false) |> post(@path, @sure)
    end

    assert redirected_to(get(build_conn(), @path)) =~ "/login"
    assert deleted?(send_form(login, Map.put(@sure, "credential_id", ctx.admin.credential.id)))
    assert signs_in?(ctx.admin)
    refute signs_in?(ctx.member)
  end

  test "the operator plane shows no form and refuses the post", ctx do
    login = H.log_in(ctx.member)
    refute login |> Browser.open("/operator-settings/security/delete-account") |> html_response(200) =~ "delete-account-form"
    assert login.conn |> Plug.Conn.put_private(:plug_skip_csrf_protection, true) |> post("/operator-settings/security/delete-account", @sure) |> response(403)
    assert signs_in?(ctx.member)
    assert deleted?(send_form(login))
  end

  test "in another language every word of the page is translated, with the organizations it names and what it answers", ctx do
    pseudo_only!()
    names = [ctx.owner.org.name, ctx.member.org.name]
    assert_translated!(ctx.member |> H.log_in() |> Browser.open(@path) |> html_response(200), names)
    login = H.log_in(ctx.owner)
    assert_translated!(login |> Browser.open(@path) |> html_response(200), names)
    assert_translated!(Browser.follow(send_form(H.log_in(ctx.member))))
    assert assert_messages!(Samen.Web.Settings.DeleteAccountLive) > 3
  end
end
