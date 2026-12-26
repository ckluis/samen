defmodule Samen.Web.PlanLiveTest do
  @moduledoc """
  `/plan`: an organisation sees the plans the app's own company sells and starts one. Who reads, who acts, what an
  organisation sees of another's subscription (nothing), and what the page says while no payment provider is set up.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  alias Samen.Billing.{Platform, PlatformMirror}
  alias Samen.Web.Billing.PlanLive
  alias Samen.WebTest.{Operator, SecurityHost}
  alias Samen.Scopes.Identity

  @endpoint Samen.WebTest.HomeEndpoint
  @operator "0f000000-0000-4000-8000-0000000000bb"
  @platform %{namespace: Operator, repo: Samen.WebTest.Repo, operator_org_id: @operator}

  defmodule Provider do
    @moduledoc "A provider whose hosted pages answer the attributes they were opened with."
    def configured?(config), do: is_binary(config[:secret_key])
    def create_checkout_session(attrs, _), do: hosted("checkout", attrs)
    def create_portal_session(attrs, _), do: hosted("portal", attrs)

    defp hosted(page, attrs) do
      send(self(), {page, attrs})
      {:ok, %{id: page, url: "https://pay.example.test/#{page}"}}
    end
  end

  defmodule BrokenProvider do
    @moduledoc "Set up, and its answer is an error."
    def configured?(_), do: true
    def create_checkout_session(_, _), do: {:error, {:provider_error, 500}}
  end

  setup do
    before = Application.fetch_env(:samen_core, :billing_provider)
    configure({Provider, %{secret_key: "sk_test_x"}})

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:samen_core, :billing_provider, value)
        :error -> Application.delete_env(:samen_core, :billing_provider)
      end
    end)

    {:ok, _} =
      Platform.sync_plans(@platform, [
        %{key: "starter", label: "Starter", amount: 1900, features: [:basic], price_ref: "price_starter"},
        %{key: "team", label: "Team", amount: 4900, features: [:basic, :api_access], price_ref: nil}
      ])

    {:ok, tenant: Ash.UUID.generate()}
  end

  defp configure(value), do: Application.put_env(:samen_core, :billing_provider, value)

  defp plan_id(key) do
    {:ok, plans} = Platform.plans(@platform)
    Enum.find(plans, &(&1.plan.name == key)).plan.id
  end

  defp member!(org_id, role) do
    user = Identity.User |> Ash.Changeset.for_create(:create, %{org_id: org_id, handle: "plan-#{role}"}) |> Ash.create!(authorize?: false)
    Identity.Membership |> Ash.Changeset.for_create(:create, %{org_id: org_id, user_id: user.id, role: role}) |> Ash.create!(authorize?: false)
    user
  end

  defp page(org_id, role, assigns \\ []) do
    mount = Samen.Web.Mount.new(:settings, Operator, Samen.WebTest.Repo, labels: %{operator_org_id: @operator})

    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(samen_mount: mount, samen_acting_as: false, user_id: member!(org_id, role).id, org_id: org_id)
    |> Phoenix.Component.assign(return_to: "/plan", current_uri: "http://localhost/plan?org=#{org_id}", returned: nil)
    |> Phoenix.Component.assign(assigns)
    |> PlanLive.load(org_id)
  end

  defp html(socket), do: render_html(PlanLive, socket.assigns)

  defp event(socket, name, params \\ %{}) do
    {:noreply, socket} = PlanLive.handle_event(name, params, socket)
    socket
  end

  defp subscribed!(org_id, overrides \\ %{}) do
    snapshot =
      Map.merge(
        %{provider_subscription_id: "sub_#{org_id}", provider_customer_id: "cus_#{org_id}", status: :active, plan_ref: "price_starter", current_period_end: ~U[2031-02-01 00:00:00Z]},
        overrides
      )

    {:ok, %{}} = PlatformMirror.activate(@platform, %{org_id: org_id, snapshot: snapshot})
  end

  describe "an organisation without a plan" do
    test "GREEN: its administrator sees the plans and starts one, for this organisation and the operator's price", %{tenant: tenant} do
      page = page(tenant, :admin)
      out = html(page)
      assert out =~ ~s(id="plan-none") and out =~ "Starter" and out =~ "$19.00 a month" and out =~ "Api access"
      assert out =~ ~s(id="plan-subscribe-#{plan_id("starter")}")

      assert event(page, "subscribe", %{"plan" => plan_id("starter")}).redirected == {:redirect, %{external: "https://pay.example.test/checkout", status: 302}}
      assert_received {"checkout", %{org_id: ^tenant, price_ref: "price_starter", success_url: success, cancel_url: cancel} = attrs}
      assert attrs.plan_id == plan_id("starter")
      assert success =~ "org_id=#{tenant}" and success =~ "checkout=success" and cancel =~ "checkout=cancel"
    end

    test "while Billing is off (Samen.Suites) it starts one just the same: what it pays the app's company is not the suite an app sells", %{tenant: tenant} do
      on_exit(fn -> Application.delete_env(:samen_core, Samen.Suites) end)
      Application.put_env(:samen_core, Samen.Suites, off: [:billing])
      assert event(page(tenant, :admin), "subscribe", %{"plan" => plan_id("starter")}).redirected == {:redirect, %{external: "https://pay.example.test/checkout", status: 302}}
      assert_received {"checkout", %{org_id: ^tenant, price_ref: "price_starter"}}
    end

    test "RED: a member and a viewer read the page and cannot start a plan, also when they send the event; CONTROL: an owner can", %{tenant: tenant} do
      for role <- [:member, :viewer] do
        page = page(tenant, role)
        assert html(page) =~ "Starter" and html(page) =~ "plan-admin-only"
        refute html(page) =~ "plan-subscribe-"

        refused = event(page, "subscribe", %{"plan" => plan_id("starter")})
        assert refused.redirected == nil and html(refused) =~ "Only an administrator can change the plan"
        refute_received {"checkout", _}
      end

      assert event(page(tenant, :owner), "subscribe", %{"plan" => plan_id("starter")}).redirected
    end

    test "RED: a plan without a price at the provider has no button and is refused, and so is a plan of another organisation", %{tenant: tenant} do
      page = page(tenant, :admin)
      refute html(page) =~ "plan-subscribe-#{plan_id("team")}"
      assert html(page) =~ "Not on sale yet."

      foreign = Operator.Plan |> Ash.Changeset.for_create(:create, %{org_id: tenant, name: "own", label: "Own plan", interval: :monthly}, authorize?: false) |> Ash.create!()
      refute html(page(tenant, :admin)) =~ "Own plan"

      for id <- [plan_id("team"), foreign.id, "nonsense"] do
        refused = event(page, "subscribe", %{"plan" => id})
        assert refused.redirected == nil and html(refused) =~ "This plan is not on sale."
      end

      refute_received {"checkout", _}
    end

    test "back from the provider the page says the payment is being confirmed; it does not claim a plan", %{tenant: tenant} do
      out = html(page(tenant, :admin, returned: "success"))
      assert out =~ ~s(id="plan-confirming") and out =~ ~s(id="plan-none")
      assert html(page(tenant, :admin, returned: "cancel")) =~ "Nothing was charged"

      subscribed!(tenant)
      refute html(page(tenant, :admin, returned: "success")) =~ "plan-confirming"
    end

    test "a provider that answers an error leaves the page with a sentence, not a redirect", %{tenant: tenant} do
      configure({BrokenProvider, %{}})
      {failed, log} = ExUnit.CaptureLog.with_log(fn -> event(page(tenant, :admin), "subscribe", %{"plan" => plan_id("starter")}) end)
      assert failed.redirected == nil and html(failed) =~ "The payment page could not be opened."
      assert log =~ "write failed write=platform_checkout"
    end
  end

  describe "no payment provider" do
    test "RED: the page says that payments are not set up and offers nothing; CONTROL: set up, it offers the plan", %{tenant: tenant} do
      for unset <- [nil, {Provider, %{}}] do
        configure(unset)
        page = page(tenant, :admin)
        assert html(page) =~ ~s(id="plan-not-configured") and html(page) =~ "Starter"
        refute html(page) =~ "plan-subscribe-"

        {forced, _log} = ExUnit.CaptureLog.with_log(fn -> event(page, "subscribe", %{"plan" => plan_id("starter")}) end)
        assert forced.redirected == nil and html(forced) =~ "could not be opened"
      end

      configure({Provider, %{secret_key: "sk_test_x"}})
      refute html(page(tenant, :admin)) =~ "plan-not-configured"
    end
  end

  describe "an organisation with a plan" do
    test "GREEN: it sees its plan and manages the payment; RED: another organisation sees nothing of it", %{tenant: tenant} do
      subscribed!(tenant)
      page = page(tenant, :admin)
      assert html(page) =~ ~s(id="plan-held-name") and html(page) =~ "Renews on 2031-02-01."
      refute html(page) =~ "plan-subscribe-"

      assert event(page, "manage_payment").redirected == {:redirect, %{external: "https://pay.example.test/portal", status: 302}}
      assert_received {"portal", %{customer_ref: ref, org_id: ^tenant}}
      assert ref == "cus_#{tenant}"

      other = page(Ash.UUID.generate(), :admin)
      assert html(other) =~ ~s(id="plan-none")
      refute html(other) =~ "plan-held-name"
      assert event(other, "manage_payment").redirected == nil
      refute_received {"portal", _}
    end

    test "RED: a member cannot open the payment page, and a second subscription is refused, also from a page drawn before the first", %{tenant: tenant} do
      stale = page(tenant, :admin)
      subscribed!(tenant)

      member = page(tenant, :member)
      refute html(member) =~ "plan-manage-payment"
      assert event(member, "manage_payment").redirected == nil

      refused = event(stale, "subscribe", %{"plan" => plan_id("starter")})
      assert refused.redirected == nil and html(refused) =~ "already has a plan"
      refute_received {_, _}
    end

    test "after the subscription ended a plan can be started again, for the same customer at the provider", %{tenant: tenant} do
      subscribed!(tenant, %{status: :cancelled, current_period_end: ~U[2020-01-01 00:00:00Z]})
      page = page(tenant, :admin)
      assert html(page) =~ "Ended. Access until 2020-01-01."
      assert event(page, "subscribe", %{"plan" => plan_id("starter")}).redirected
      ref = "cus_#{tenant}"
      assert_received {"checkout", %{customer_ref: ^ref}}
    end
  end

  test "a read that fails is an error state with a retry, never \"no plan\"", %{tenant: tenant} do
    page = page(tenant, :admin)
    table = AshPostgres.DataLayer.Info.table(Operator.Subscription)
    subscribed!(tenant)
    Samen.WebTest.Repo.query!("ALTER TABLE #{table} RENAME TO zz_gone_#{table}")

    {failed, _log} = ExUnit.CaptureLog.with_log(fn -> event(page, "retry_load") end)
    assert html(failed) =~ "plan-error"
    refute html(failed) =~ "plan-none"
  end

  describe "the route" do
    setup do
      prev = Application.get_env(SecurityHost.otp_app(), :auth_required?)

      on_exit(fn ->
        if is_nil(prev), do: Application.delete_env(SecurityHost.otp_app(), :auth_required?), else: Application.put_env(SecurityHost.otp_app(), :auth_required?, prev)
      end)
    end

    test "RED: signed out, an enforcing host redirects to sign-in and shows no plan; CONTROL: in development the page renders", %{tenant: tenant} do
      SecurityHost.arm!()
      conn = get(build_conn(), "/plan?org=#{tenant}")
      assert redirected_to(conn) =~ "/login"
      refute conn.resp_body =~ "Starter"

      SecurityHost.disarm!()
      member = member!(tenant, :admin)
      assert html_response(get(build_conn(), "/plan?org=#{tenant}&user=#{member.id}"), 200) =~ "Starter"
    end

    test "the home page links it where it is mounted" do
      assert Samen.UI.Routes.path(Samen.UI.Routes.for(Samen.WebTest.HomeRouter), :plan) == "/plan"
    end
  end
end
