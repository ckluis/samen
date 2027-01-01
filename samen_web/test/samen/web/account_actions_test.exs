defmodule Samen.Web.Operator.AccountActionsTest do
  @moduledoc """
  What an operator does with an account (`/operator/accounts/:id/actions`): suspend it and lift that, change its plan, give money back,
  write a note.

  The real resources and the real console: the operator person signs in, and the form the page serves is what is posted. The payment
  provider is the only stand-in, and it records what it was asked. Each refusal is paired with the same request that succeeds.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Phoenix.ConnTest
  import Samen.WebTest.Brackets, only: [assert_messages!: 1, assert_translated!: 2, pseudo_only!: 0]

  require Ash.Query

  alias Samen.Auth.OrgActor
  alias Samen.Billing.{FakeProvider, Platform, PlatformWrites}
  alias Samen.Identity.{AccountCommand, Suspended}
  alias Samen.RowSecurity
  alias Samen.Scopes.Identity
  alias Samen.Scopes.Support.AccountNote
  alias Samen.Web.Mount
  alias Samen.Web.Operator.AccountActions
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.{SecurityHost, SpineAccounts}

  @endpoint Samen.WebTest.OperatorSignInEndpoint
  @otp_app SecurityHost.otp_app()
  @org_id "0f000000-0000-4000-8000-0000000000ac"
  @platform %{namespace: Op, repo: Samen.WebTest.Repo, operator_org_id: @org_id}

  # An adapter from before there were refunds.
  defmodule NoRefunds do
    def configured?(_), do: true
  end

  # Answers what the test says, as an adapter answers for the provider.
  defmodule Answers do
    def configured?(_), do: true

    def refund_invoice(_invoice, refund, config) do
      send(self(), {:refund, refund})
      config.answer
    end

    def change_subscription(_subscription, _changes, config), do: config.answer
  end

  defmodule DenyAll do
    @moduledoc false
    @behaviour Samen.Reveal.Grant
    @impl true
    def granted?(_ctx), do: false
  end

  defmodule AllowAll do
    @moduledoc false
    @behaviour Samen.Reveal.Grant
    @impl true
    def granted?(_ctx), do: true
  end

  setup do
    values = [
      {@otp_app, :operator_org_id, @org_id},
      {@otp_app, :operator_authority, {Samen.Web.Operator.Authz, :operator_org_member_role, [@otp_app, Op]}},
      {:samen_core, :delivery_env, :test},
      {:samen_core, :billing_provider, nil},
      {:samen_web, :test_console_role, :operator_admin}
    ]

    before = for {app, key, value} <- values, do: {app, key, Application.fetch_env(app, key)} |> tap(fn _ -> Application.put_env(app, key, value) end)
    SecurityHost.arm!()
    Browser.use_endpoint(@endpoint)

    on_exit(fn ->
      SecurityHost.disarm!()

      for {app, key, old} <- before do
        case old do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    owner = SpineAccounts.register!()
    other = SpineAccounts.register!()
    %{owner: owner, id: owner.org.id, other: other, mount: Mount.new(:operator, Op, Repo, labels: %{otp_app: @otp_app, identity_namespace: Op})}
  end

  # -- the operator person, by the command and the sign-in form -----------------------------------------------------

  defp operator! do
    address = "op-#{System.unique_integer([:positive])}@example.test"
    {:ok, agent} = Agent.start_link(fn -> [] end)
    io = %{stdin: fn -> nil end, out: fn line -> Agent.update(agent, &[line | &1]) end, err: fn _ -> :ok end}
    names = [org: Org, credential: Credential, user: User, membership: Membership, auth_token: AuthToken, user_identity: UserIdentity, session: Session]
    mods = for {key, name} <- names, into: %{repo: Repo}, do: {key, Module.concat(Identity, name)}
    capture_log(fn -> assert 0 = AccountCommand.operator_create([address], mods, io, operator_org_id: @org_id, operator_org_name: "Test operator") end)
    password = agent |> Agent.get(& &1) |> Enum.find_value(&(String.starts_with?(&1, "password: ") && String.replace_prefix(&1, "password: ", "")))
    conn = post(build_conn(), "/login", %{"login" => %{"email" => address, "password" => password}})
    assert redirected_to(conn) == "/home"
    %{conn: recycle(conn), id: person(address)}
  end

  defp person(address) do
    {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)
    credential = Identity.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.read_one!(authorize?: false)
    credential.id
  end

  defp path(id), do: "/operator-roles/accounts/#{id}/actions"
  defp page(operator, id), do: operator |> Browser.open(path(id)) |> html_response(200)
  defp act(operator, id, what, form), do: operator |> Browser.open(path(id)) |> Browser.submit(form_id(what), %{"action" => form})
  defp form_id("note"), do: "account-note-form"
  defp form_id(what), do: "account-#{what}-form"
  defp status(conn), do: conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("status")

  defp org(id), do: Identity.Org |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:suspended_at, :plan]) |> Ash.read_one!(authorize?: false)
  defp active?(account), do: match?({:ok, _}, OrgActor.active_membership(Identity.Membership, account.user.id, account.org.id))
  defp rows(id, name), do: Repo |> Samen.AuditEvent.for_subject(to_string(id)) |> Enum.filter(&String.starts_with?(&1.detail, "identity.auth.#{name}"))

  # the role a key that `account` made acts with, from its membership as the key's plug reads it
  defp key_role(account) do
    membership = Identity.Membership |> Ash.Query.filter(user_id == ^account.user.id and org_id == ^account.org.id) |> Ash.Query.ensure_selected([:org_id, :role, :status]) |> Ash.read_one!(authorize?: false)
    Samen.Scope.ApiKey.effective_role(%{org_id: account.org.id, minter_role: "member"}, membership)
  end

  # -- suspend --------------------------------------------------------------------------------------------------------

  test "in a suspended account nobody is an active member; when it is lifted everybody is again", ctx do
    operator = operator!()
    assert active?(ctx.owner)
    assert key_role(ctx.owner) == {:ok, :member}
    conn = act(operator, ctx.id, "suspend", %{"reason" => "nonpayment"})
    assert status(conn) == "suspended"
    assert Browser.follow(conn) =~ "The account is suspended"
    refute active?(ctx.owner)
    assert active?(ctx.other)
    assert key_role(ctx.owner) == :error
    assert key_role(ctx.other) == {:ok, :member}
    assert {:ok, [_]} = Suspended.among(Identity.Membership, [ctx.id, ctx.other.org.id])
    assert [row] = rows(ctx.id, "account_suspended")
    assert row.actor_id == operator.id
    assert row.detail =~ "reason=nonpayment"

    # the person signs in, and finds no organization
    signed = post(build_conn(), "/login", %{"login" => %{"email" => ctx.owner.email, "password" => SpineAccounts.password()}})
    assert redirected_to(signed)

    assert page(operator, ctx.id) =~ "account-resume-form"
    assert status(act(operator, ctx.id, "resume", %{"reason" => "agreement"})) == "resumed"
    assert active?(ctx.owner)
    assert key_role(ctx.owner) == {:ok, :member}
    assert is_nil(org(ctx.id).suspended_at)
    assert [_] = rows(ctx.id, "account_resumed")
  end

  test "the operator's own organization is never suspended", ctx do
    operator = operator!()
    assert {:error, code} = AccountActions.run(ctx.mount, :operator_admin, operator.id, @org_id, "suspend", %{"reason" => "other"})
    assert code in ["forbidden", "not_an_account"]
    scope = Samen.Web.Operator.scope(ctx.mount)
    write = fn id -> id |> org() |> Ash.Changeset.new() |> Ash.Changeset.set_context(%{samen_operator_write: true, samen_operator_id: operator.id, samen_reason: "other"}) |> Ash.Changeset.for_update(:suspend, %{}, scope: scope) |> Ash.update() end
    assert {:error, %Ash.Error.Forbidden{}} = write.(@org_id)
    assert is_nil(org(@org_id).suspended_at)
    assert {:ok, _} = RowSecurity.across("what the page of the operator names", fn -> write.(ctx.id) end)
  end

  test "a tenant cannot suspend, resume or name a plan, not even its owner, and not an account of another operator", ctx do
    operator = operator!()
    owner = %Samen.Scope{actor: %{id: ctx.owner.user.id, org_id: ctx.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}

    for {action, attrs} <- [suspend: %{}, resume: %{}, name_plan: %{plan: "free"}] do
      named = ctx.id |> org() |> Ash.Changeset.new() |> Ash.Changeset.set_context(%{samen_operator_id: operator.id, samen_reason: "other"})
      assert {:error, %Ash.Error.Forbidden{}} = named |> Ash.Changeset.for_update(action, attrs, scope: owner) |> Ash.update()
      flagged = Ash.Changeset.set_context(named, %{samen_operator_write: true})
      assert {:error, %Ash.Error.Forbidden{}} = flagged |> Ash.Changeset.for_update(action, attrs, scope: owner) |> Ash.update()
      by_operator = fn -> flagged |> Ash.Changeset.for_update(action, attrs, scope: Samen.Web.Operator.scope(ctx.mount)) |> Ash.update() end
      assert {:ok, _} = RowSecurity.across("what the page of the operator names", by_operator)
    end
  end

  test "a suspension keeps the time it began, and an account that is open is not opened again", ctx do
    operator = operator!()
    run = fn what -> AccountActions.run(ctx.mount, :operator_admin, operator.id, ctx.id, what, %{"reason" => "abuse"}) end
    assert {:ok, "resumed"} = run.("resume")
    assert rows(ctx.id, "account_resumed") == []
    assert {:ok, "suspended"} = run.("suspend")
    since = DateTime.add(org(ctx.id).suspended_at, -86_400)
    ctx.id |> org() |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:suspended_at, since) |> Ash.update!()
    assert {:ok, "suspended"} = run.("suspend")
    assert org(ctx.id).suspended_at == since
    assert [_] = rows(ctx.id, "account_suspended")
    assert {:ok, "resumed"} = run.("resume")
    assert is_nil(org(ctx.id).suspended_at)
    assert [_] = rows(ctx.id, "account_resumed")
  end

  # -- who may --------------------------------------------------------------------------------------------------------

  test "a read-only operator sees the page without a form and is refused; a support operator is not", ctx do
    operator = operator!()
    served = Browser.open(operator, path(ctx.id))
    Application.put_env(:samen_web, :test_console_role, :operator_readonly)
    refute page(operator, ctx.id) =~ "<form id=\"account-"
    assert status(Browser.submit(served, "account-suspend-form", %{"action" => %{"reason" => "abuse"}})) == "forbidden"
    assert is_nil(org(ctx.id).suspended_at)
    Application.put_env(:samen_web, :test_console_role, :operator_support)
    assert status(act(operator, ctx.id, "suspend", %{"reason" => "abuse"})) == "suspended"
  end

  test "only an operator admin changes a plan and gives money back; a support operator suspends and lifts", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    Application.put_env(:samen_core, :billing_provider, {FakeProvider, %{configured: true}})
    served = Browser.open(operator, path(ctx.id))
    plan = %{"reason" => "requested", "plan" => sold.team.id}
    refund = %{"reason" => "agreement", "invoice" => sold.invoice.id, "amount" => ""}
    refute html_response(served, 200) =~ "account-actions-admin-only"

    Application.put_env(:samen_web, :test_console_role, :operator_support)
    support = page(operator, ctx.id)
    for form <- ["account-plan-form", "account-refund-form"], do: refute(support =~ form)
    assert support =~ "account-actions-admin-only" and support =~ "account-suspend-form"
    assert status(Browser.submit(served, "account-plan-form", %{"action" => plan})) == "forbidden"
    assert status(Browser.submit(served, "account-refund-form", %{"action" => refund})) == "forbidden"
    assert asked(:change_subscription) ++ asked(:refund_invoice) == []
    refute page(operator, ctx.other.org.id) =~ "account-plan-form"
    assert {:error, "forbidden"} = AccountActions.run(ctx.mount, :operator_support, operator.id, ctx.other.org.id, "plan", %{"reason" => "other", "plan" => "partner"})
    assert status(act(operator, ctx.id, "suspend", %{"reason" => "abuse"})) == "suspended"
    assert status(act(operator, ctx.id, "resume", %{"reason" => "agreement"})) == "resumed"

    Application.put_env(:samen_web, :test_console_role, :operator_admin)
    assert status(Browser.submit(served, "account-plan-form", %{"action" => plan})) == "plan_asked"
    assert status(Browser.submit(served, "account-refund-form", %{"action" => refund})) == "refund_asked"
    assert [[_], [_]] = [asked(:change_subscription), asked(:refund_invoice)]
  end

  test "a tenant's owner and nobody go to the sign-in page, for the page and the post, also where no gate stands in front", ctx do
    form = %{"action" => %{"reason" => "abuse"}}
    signed = recycle(post(build_conn(), "/login", %{"login" => %{"email" => ctx.owner.email, "password" => SpineAccounts.password()}}))

    for base <- ["/operator", "/operator-bare"], {conn, signed?} <- [{build_conn(), false}, {signed, true}] do
      page = "#{base}/accounts/#{ctx.other.org.id}/actions"
      assert redirected_to(get(conn, page)) == if(signed?, do: "/login", else: "/login?" <> URI.encode_query(return_to: page))
      assert redirected_to(post(conn, "#{base}/accounts/#{ctx.other.org.id}/actions/suspend", form)) == "/login"
    end

    assert is_nil(org(ctx.other.org.id).suspended_at)
    assert status(act(operator!(), ctx.other.org.id, "suspend", %{"reason" => "abuse"})) == "suspended"
  end

  test "without a reason of the list, for an unknown account and for an unknown action nothing is done", ctx do
    operator = operator!()
    run = fn id, what, form -> AccountActions.run(ctx.mount, :operator_admin, operator.id, id, what, form) end
    assert {:error, "no_reason"} = run.(ctx.id, "suspend", %{})
    assert {:error, "no_reason"} = run.(ctx.id, "suspend", %{"reason" => "Ada Lovelace asked"})
    assert {:error, "not_an_account"} = run.(Ash.UUID.generate(), "suspend", %{"reason" => "other"})
    assert {:error, "not_an_account"} = run.("no id", "suspend", %{"reason" => "other"})
    assert {:error, "unknown"} = run.(ctx.id, "destroy", %{"reason" => "other"})
    assert {:error, "no_operator"} = AccountActions.run(ctx.mount, :operator_admin, nil, ctx.id, "suspend", %{"reason" => "other"})
    assert is_nil(org(ctx.id).suspended_at)
    assert {:ok, "suspended"} = run.(ctx.id, "suspend", %{"reason" => "other"})
  end

  # -- plan -----------------------------------------------------------------------------------------------------------

  defp sell!(tenant, item \\ nil) do
    {:ok, _} =
      Platform.sync_plans(@platform, [
        %{key: "starter", label: "Starter", amount: 1900, features: [:basic], price_ref: "price_starter"},
        %{key: "team", label: "Team", amount: 4900, features: [:basic], price_ref: "price_team"}
      ])

    {:ok, plans} = Platform.plans(@platform)
    plan = fn name -> Enum.find(plans, &(&1.plan.name == name)).plan end
    create = fn name, attrs -> @platform |> Platform.resource(name) |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, @org_id), authorize?: false) |> Ash.create!() end
    customer = @platform |> Platform.resource(Customer) |> Platform.stand_for(tenant, %{org_id: @org_id, provider_customer_ref: "cus_#{tenant}"}) |> Ash.create!()
    create.(Subscription, %{customer_id: customer.id, plan_id: plan.("starter").id, status: :active, provider_subscription_ref: item || "sub_#{tenant}"})
    invoice = create.(Invoice, %{customer_id: customer.id, status: :paid, amount_paid_cents: 1900, amount_due_cents: 1900, currency: "EUR", provider_invoice_ref: "in_#{tenant}", paid_at: ~U[2031-01-01 00:00:00Z]})
    %{starter: plan.("starter"), team: plan.("team"), invoice: invoice}
  end

  defp asked(name), do: for({^name, args} <- FakeProvider.calls(), do: args)

  test "an account that pays nothing gets the name of a plan", ctx do
    conn = act(operator!(), ctx.id, "plan", %{"reason" => "agreement", "plan" => "partner"})
    assert status(conn) == "plan_named"
    assert org(ctx.id).plan == "partner"
    assert [%{detail: detail}] = rows(ctx.id, "account_plan_named")
    assert detail =~ "->partner"
  end

  test "a subscription moves at the provider, and only there; without one configured nothing happens and that is said", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    form = %{"reason" => "requested", "plan" => sold.team.id}
    assert status(act(operator, ctx.id, "plan", form)) == "not_configured"
    assert rows(ctx.id, "account_plan_change") == []

    Application.put_env(:samen_core, :billing_provider, {FakeProvider, %{configured: true}})
    assert status(act(operator, ctx.id, "plan", form)) == "plan_asked"
    assert [%{changes: %{price_ref: "price_team"}, provider_subscription_id: sub}] = asked(:change_subscription)
    assert sub == "sub_#{ctx.id}"
    assert {:ok, %{plan: %{name: "starter"}}} = Platform.subscription(@platform, ctx.id)
    assert ["account_plan_change_asked", "account_plan_change_done"] = for(%{detail: "identity.auth." <> rest} <- Enum.sort_by(rows(ctx.id, "account_plan_change"), & &1.detail), do: rest |> String.split() |> hd())
    assert status(act(operator, ctx.id, "plan", %{form | "plan" => sold.starter.id})) == "same_plan"
    assert status(act(operator, ctx.id, "plan", %{form | "plan" => Ash.UUID.generate()})) == "not_for_sale"
    assert [_] = asked(:change_subscription)
  end

  test "the name of a plan is one short line, and never the id of a plan on sale", ctx do
    operator = operator!()
    run = fn plan -> AccountActions.run(ctx.mount, :operator_admin, operator.id, ctx.id, "plan", %{"reason" => "agreement", "plan" => plan}) end
    before = org(ctx.id).plan
    for plan <- ["", "  ", "two\nlines", String.duplicate("x", 61)], do: assert({:error, "invalid_plan"} = run.(plan))
    # the page was opened while there was a subscription, and it has ended since
    assert {:error, "no_subscription"} = run.(Ash.UUID.generate())
    assert org(ctx.id).plan == before
    assert rows(ctx.id, "account_plan_named") == []
    assert {:ok, "plan_named"} = run.(" Partner 2026 ")
    assert org(ctx.id).plan == "Partner 2026"
  end

  # -- refund ---------------------------------------------------------------------------------------------------------

  test "money goes back for a paid invoice of the account, all of it or a part, and each question has its own key", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    Application.put_env(:samen_core, :billing_provider, {FakeProvider, %{configured: true}})
    assert page(operator, ctx.id) =~ sold.invoice.id
    served = Browser.open(operator, path(ctx.id))
    form = %{"reason" => "agreement", "invoice" => sold.invoice.id, "amount" => "5,50"}
    assert status(Browser.submit(served, "account-refund-form", %{"action" => form})) == "refund_asked"
    assert status(Browser.submit(served, "account-refund-form", %{"action" => form})) == "refund_asked"
    assert status(act(operator, ctx.id, "refund", %{form | "amount" => ""})) == "refund_asked"
    assert [third, second, first] = Enum.sort_by(asked(:refund_invoice), &is_nil(&1.refund.amount_cents), :desc)
    assert first.refund.amount_cents == 550 and is_nil(third.refund.amount_cents)
    # the same page sent twice is one question for the provider; a page that is opened again is another
    assert first.refund.idempotency_key == second.refund.idempotency_key
    refute first.refund.idempotency_key == third.refund.idempotency_key
    assert first.provider_invoice_id == "in_#{ctx.id}"
    assert length(rows(ctx.id, "account_refund_done")) == 3
    # the invoice is the provider's to change
    assert {:ok, [%{amount_paid_cents: 1900, status: :paid}]} = PlatformWrites.refundable(@platform, ctx.id)
  end

  test "another account's invoice, more than was paid and no amount give nothing back", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    foreign = sell!(ctx.other.org.id)
    Application.put_env(:samen_core, :billing_provider, {FakeProvider, %{configured: true}})
    run = fn form -> AccountActions.run(ctx.mount, :operator_admin, operator.id, ctx.id, "refund", Map.merge(%{"reason" => "other", "key" => Ash.UUID.generate(), "invoice" => sold.invoice.id, "amount" => ""}, form)) end
    assert {:error, "not_refundable"} = run.(%{"invoice" => foreign.invoice.id})
    assert {:error, "invalid_amount"} = run.(%{"amount" => "19.01"})
    for amount <- ["0", "-1", "1.999", "ten", "NaN", "1,000", "1.000", "1e1", " 5", "+5", "5."], do: assert({:error, "invalid_amount"} = run.(%{"amount" => amount}))
    assert {:error, "invalid_amount"} = run.(%{"key" => "x"})
    assert asked(:refund_invoice) == []
    assert {:ok, "refund_asked"} = run.(%{"amount" => "19.00"})
    assert [_] = asked(:refund_invoice)
  end

  test "only an answer that says no is a refusal; after any other one nobody knows whether it was done", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    refund = %{"reason" => "other", "key" => Ash.UUID.generate(), "invoice" => sold.invoice.id}

    for {what, form} <- [{"refund", refund}, {"plan", %{"reason" => "other", "plan" => sold.team.id}}],
        {answer, code} <- [{{:http_error, 402}, "refused"}, {{:http_error, 400}, "refused"}, {{:http_error, 429}, "refused"}, {{:http_error, 500}, "unavailable"}, {{:http_error, 409}, "unavailable"}, {:timeout, "unavailable"}] do
      Application.put_env(:samen_core, :billing_provider, {Answers, %{answer: {:error, answer}}})
      capture_log(fn -> assert {what, answer, AccountActions.run(ctx.mount, :operator_admin, operator.id, ctx.id, what, form)} == {what, answer, {:error, code}} end)
    end
  end

  # Ask for money back while the provider answers `answer`, from a page that was just opened; the code, and what the provider was asked.
  defp refund(ctx, sold, answer, form \\ %{}) do
    Application.put_env(:samen_core, :billing_provider, {Answers, %{answer: answer}})
    form = Map.merge(%{"reason" => "other", "key" => Ash.UUID.generate(), "invoice" => sold.invoice.id, "amount" => ""}, form)
    me = self()
    capture_log(fn -> send(me, {:code, elem(AccountActions.run(ctx.mount, :operator_admin, ctx.owner.user.id, ctx.id, "refund", form), 1)}) end)
    assert_received {:code, code}
    {code, asked_refund()}
  end

  defp asked_refund do
    receive do
      {:refund, refund} -> refund
    after
      0 -> nil
    end
  end

  defp given(status), do: {:ok, %{provider_refund_id: "re_1", amount_cents: 550, status: status}}

  test "a refund that failed or was cancelled is a refusal, and one that is under way is not called done", ctx do
    sold = sell!(ctx.id)

    for status <- ["failed", "canceled"] do
      assert {"refused", %{}} = refund(ctx, sold, given(status))
      assert [%{detail: detail} | _] = rows(ctx.id, "account_refund_refused")
      assert detail =~ "answer=#{status}"
      # as a field: the random key and invoice id in the line may hold the digits
      refute detail =~ ~r/=550\b/
    end

    for status <- ["pending", "requires_action"] do
      assert {"refund_pending", %{}} = refund(ctx, sold, given(status))
      assert {:info, text} = AccountActions.message("refund_pending")
      assert text =~ "under way"
    end

    assert [%{detail: one}, %{detail: _}] = rows(ctx.id, "account_refund_pending")
    assert one =~ "under_way=550"
    refute one =~ "given="
    assert rows(ctx.id, "account_refund_done") == []
    # CONTROL: these are given back
    for status <- ["succeeded", nil], do: assert({"refund_asked", %{}} = refund(ctx, sold, given(status)))
    assert [%{detail: done}, %{detail: _}] = rows(ctx.id, "account_refund_done")
    assert done =~ "given=550"
  end

  test "a question whose answer was lost is asked again as the same one, from any page, until the outcome is known", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    part = %{"amount" => "5.50"}
    assert {"unavailable", %{idempotency_key: key}} = refund(ctx, sold, {:error, :timeout}, part)
    assert [%{detail: unknown}] = rows(ctx.id, "account_refund_unknown")
    assert unknown =~ "answer=timeout"
    assert rows(ctx.id, "account_refund_refused") == []
    assert page(operator, ctx.id) =~ "account-refund-unanswered"

    # another amount would be another refund, so it waits; nothing is asked
    assert {"refund_unanswered", nil} = refund(ctx, sold, given("succeeded"), %{"amount" => "6"})
    assert {"refund_unanswered", nil} = refund(ctx, sold, given("succeeded"))
    # what says nothing about the first question leaves it open
    for answer <- [{:http_error, 500}, {:http_error, 429}, {:http_error, 401}, {:not_asked, :timeout}, :not_refundable],
        do: assert({"unavailable", %{idempotency_key: ^key}} = refund(ctx, sold, {:error, answer}, part))

    assert {"refund_asked", %{idempotency_key: ^key, amount_cents: 550}} = refund(ctx, sold, given("succeeded"), part)
    refute page(operator, ctx.id) =~ "account-refund-unanswered"

    # CONTROL: now it is known, so the same amount again is a new question, and another amount is free
    assert {"refund_asked", %{idempotency_key: again}} = refund(ctx, sold, given("succeeded"), part)
    assert {"refund_asked", %{idempotency_key: other}} = refund(ctx, sold, given("succeeded"), %{"amount" => "6"})
    assert length(Enum.uniq([key, again, other])) == 3
  end

  test "a refusal ends an unanswered question, and a question that was never sent leaves none", ctx do
    sold = sell!(ctx.id)
    assert {"not_asked", %{idempotency_key: unsent}} = refund(ctx, sold, {:error, {:not_asked, :timeout}})
    assert {"unavailable", %{idempotency_key: lost}} = refund(ctx, sold, {:error, :timeout})
    refute lost == unsent
    assert {"refused", %{idempotency_key: ^lost}} = refund(ctx, sold, {:error, {:http_error, 400}})
    assert {"refund_asked", %{idempotency_key: next}} = refund(ctx, sold, given("succeeded"), %{"amount" => "1"})
    refute next == lost
  end

  test "an unanswered question of one invoice holds up no other invoice, and the key is not the page's", ctx do
    sold = sell!(ctx.id)
    foreign = sell!(ctx.other.org.id)
    form = Ash.UUID.generate()
    assert {"unavailable", %{idempotency_key: key}} = refund(ctx, sold, {:error, :timeout}, %{"key" => form})
    refute key =~ form
    assert {"refund_asked", %{idempotency_key: other}} = refund(%{ctx | id: ctx.other.org.id}, foreign, given("succeeded"), %{"amount" => "1"})
    refute other == key
  end

  test "a plan change whose answer was lost has an audit row of its own name, and a refused one keeps the other", ctx do
    sold = sell!(ctx.id)
    run = fn -> AccountActions.run(ctx.mount, :operator_admin, ctx.owner.user.id, ctx.id, "plan", %{"reason" => "other", "plan" => sold.team.id}) end
    Application.put_env(:samen_core, :billing_provider, {Answers, %{answer: {:error, :timeout}}})
    capture_log(fn -> assert {:error, "unavailable"} = run.() end)
    assert {[%{detail: detail}], []} = {rows(ctx.id, "account_plan_change_unknown"), rows(ctx.id, "account_plan_change_refused")}
    assert detail =~ "answer=timeout"
    Application.put_env(:samen_core, :billing_provider, {Answers, %{answer: {:error, {:http_error, 402}}}})
    assert {:error, "refused"} = run.()
    assert {[_], [_]} = {rows(ctx.id, "account_plan_change_unknown"), rows(ctx.id, "account_plan_change_refused")}
  end

  test "the audit row of a refund says what the provider gave back", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    Application.put_env(:samen_core, :billing_provider, {Answers, %{answer: {:ok, %{provider_refund_id: "re_1", amount_cents: 1350, status: "succeeded"}}}})
    assert {:ok, "refund_asked"} = AccountActions.run(ctx.mount, :operator_admin, operator.id, ctx.id, "refund", %{"reason" => "other", "key" => Ash.UUID.generate(), "invoice" => sold.invoice.id})
    assert [%{detail: asked}] = rows(ctx.id, "account_refund_asked")
    assert asked =~ "cents=all"
    assert [%{detail: done}] = rows(ctx.id, "account_refund_done")
    assert done =~ "given=1350"
  end

  test "no provider, and one that cannot give money back, say so and leave no trace of a call", ctx do
    operator = operator!()
    sold = sell!(ctx.id)
    run = fn -> AccountActions.run(ctx.mount, :operator_admin, operator.id, ctx.id, "refund", %{"reason" => "other", "key" => Ash.UUID.generate(), "invoice" => sold.invoice.id}) end
    assert {:error, "not_configured"} = run.()
    Application.put_env(:samen_core, :billing_provider, {NoRefunds, %{}})
    assert {:error, "not_implemented"} = run.()
    assert rows(ctx.id, "account_refund") == []
    Application.put_env(:samen_core, :billing_provider, {FakeProvider, %{configured: true}})
    assert {:ok, "refund_asked"} = run.()
  end

  # -- notes ----------------------------------------------------------------------------------------------------------

  # The test host mounts the scope Support itself, so the framework's suite is listed here and its one table is made in the test's transaction.
  defp list_support do
    before = Application.get_env(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
    Application.put_env(:samen_core, :host_domains, before ++ [Samen.Scopes.Support])
    for sql <- Samen.Schema.V15.create_sql(:account_note_of_operator), do: Repo.query!(Samen.Schema.SuiteMove.render(sql, Samen.Suite.Names.prefixes(Samen.Scopes.Support)))
    :ok
  end

  @text "Called Ada Lovelace about the invoice"

  defp notes(ctx), do: AccountNote |> Ash.Query.filter(account_org_id == ^ctx.id) |> Ash.Query.ensure_selected([:org_id, :body]) |> Ash.read!(authorize?: false)

  test "a note is kept with its author, in the vault, and the page shows it to the operator's own people", ctx do
    list_support()
    operator = operator!()
    conn = act(operator, ctx.id, "note", %{"body" => @text})
    assert status(conn) == "noted"
    html = Browser.follow(conn)
    assert html =~ @text
    assert [%{org_id: @org_id, author_id: author, body: %Samen.Masked{}} = note] = notes(ctx)
    assert author == operator.id
    refute page(operator, ctx.other.org.id) =~ @text
    assert [%{actor_id: actor, detail: detail}] = rows(ctx.id, "account_note_added")
    assert actor == operator.id
    refute detail =~ "Ada"

    # the account reads none of it
    tenant = %Samen.Scope{actor: %{id: ctx.owner.user.id, org_id: ctx.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
    assert [] = Ash.read!(AccountNote, scope: tenant)
    assert [%{id: id}] = Ash.read!(AccountNote, scope: Samen.Web.Operator.scope(ctx.mount))
    assert id == note.id
  end

  test "the text of a note: clear on the operator organization's plane, masked on the operator plane, clear with a grant", ctx do
    list_support()
    assert status(act(operator!(), ctx.id, "note", %{"body" => @text})) == "noted"
    [note] = notes(ctx)
    clear = resolve_on_plane(note, AccountNote, :tenant, repo: Repo)
    assert_plane_clear!(clear.body, @text)
    masked = resolve_on_plane(note, AccountNote, :operator, repo: Repo, grant: DenyAll)
    assert_plane_masked!(masked.body, @text)
    assert_plane_clear!(resolve_on_plane(note, AccountNote, :operator, repo: Repo, grant: AllowAll).body, @text)
    # the check can fail: the clear value is one the masked assertion refuses
    assert_raise ExUnit.AssertionError, fn -> assert_plane_masked!(clear.body, @text) end

    # the page on the operator plane shows the mask and no reference
    mount = %{ctx.mount | plane: Samen.Web.Plane.operator("op-1", @org_id)}
    assert {:ok, %{notes: [%{body: %Samen.Masked{}}]}} = AccountActions.load(mount, ctx.id)
  end

  test "an empty note, one that is too long and one of a tenant are not written", ctx do
    operator = operator!()
    run = fn body -> AccountActions.run(ctx.mount, :operator_admin, operator.id, ctx.id, "note", %{"body" => body}) end
    # an app without the suite keeps no notes, and says so
    assert {:error, "no_notes"} = run.("x")
    refute page(operator, ctx.id) =~ "account-note-form"
    list_support()
    assert page(operator, ctx.id) =~ "account-note-form"
    assert {:error, "invalid_note"} = run.("   ")
    assert {:error, "invalid_note"} = run.(String.duplicate("x", 4001))
    tenant = %Samen.Scope{actor: %{id: ctx.owner.user.id, org_id: ctx.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
    create = fn scope, org_id, context -> AccountNote |> Ash.Changeset.new() |> Ash.Changeset.set_context(context) |> Ash.Changeset.for_create(:create, %{org_id: org_id, account_org_id: ctx.id, body: "x"}, scope: scope) |> Ash.create() end
    assert {:error, %Ash.Error.Forbidden{}} = create.(tenant, ctx.id, %{samen_operator_id: operator.id})
    assert {:error, %Ash.Error.Invalid{}} = create.(tenant, @org_id, %{samen_operator_write: true, samen_operator_id: operator.id})
    assert notes(ctx) == []
    assert {:ok, "noted"} = run.(String.duplicate("x", 4000))
  end

  test "in another language every word of the page is translated, with a plan, an invoice, a note and a suspension on it", ctx do
    list_support()
    operator = operator!()
    # the names in the records, and the plan an account starts with
    names = [ctx.owner.org.name, "Test operator", "free"]
    pseudo_only!()
    assert_translated!(page(operator, ctx.id), names)
    sell!(ctx.id)
    Application.put_env(:samen_core, :billing_provider, {FakeProvider, %{configured: true}})
    assert status(act(operator, ctx.id, "note", %{"body" => @text})) == "noted"
    html = Browser.follow(act(operator, ctx.id, "suspend", %{"reason" => "abuse"}))
    for id <- ["account-resume-form", "account-plan-form", "account-refund-form", "account-note-form"], do: assert(html =~ id)
    assert_translated!(html, [@text, "Starter", "Team", "EUR" | names])
    assert assert_messages!(AccountActions) > 15
    for reason <- AccountActions.reasons(), do: assert(AccountActions.reason_label(reason) =~ ~r/^\[/)
  end
end
