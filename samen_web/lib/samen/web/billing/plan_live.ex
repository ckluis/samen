defmodule Samen.Web.Billing.PlanLive do
  @moduledoc """
  The plan of an organisation with the app's own company (`GET /plan`, mounted by `Samen.Web.Router.samen_plan_routes/2`): the
  plans on sale, the subscription this organisation has, "Subscribe" and "Manage payment". What it reads and how it is bounded
  is `Samen.Billing.Platform`; the hosted pages of the provider take the payment, this app never sees a card.

    * Everybody in the organisation reads the page. An administrator acts: the button is shown to them only, and
      `Samen.Billing.Checkout` / `Samen.Billing.PaymentMethod` refuse anybody else whatever the page shows.
    * While no payment provider is set up the plans are listed, the page says that payments are not set up, and there is no
      button. A plan without a price at the provider is shown as not on sale.
    * An organisation with a running subscription is offered "Manage payment" (where the provider changes the plan, the card or
      ends the subscription), never a second subscription.
    * After the provider's page the browser comes back before the provider's event does: the page says that the payment is being
      confirmed until the subscription is in the book. Coming back is never taken as paid.

  No personal field is read: the operator's customer is reached through the organisation's id alone.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Billing.Live, only: [assign_mount: 2, billing_sidebar: 1, acting: 3]
  import Samen.Web.CurrentOrg, only: [no_org_card: 1, return_path: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Billing.{Checkout, PaymentMethod, Platform}
  alias Samen.Observability.Failure
  alias Samen.UI.Value
  alias Samen.Web.{CurrentOrg, Onboarding, TenantActor}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Reads
  require TenantActor

  @blank [plans: [], held: nil, chosen: nil, configured?: false, load_error: nil, action_error: nil, billing_actor: nil, admin?: false, role_unknown?: false]

  @impl true
  def mount(params, session, socket) do
    socket = socket |> assign_mount(session) |> Reads.assign_principal(params, session)
    mount = socket.assigns.samen_mount

    {:ok,
     socket
     |> assign(org_id: CurrentOrg.resolve(mount, params, session), user_id: Reads.current_user_id(mount, params, session))
     |> assign(returned: nil, return_to: nil, current_uri: nil, acting_scope: nil, actor_state: :ok)
     |> assign(@blank)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)

    {:noreply,
     socket
     |> assign(org_id: org_id, user_id: Reads.reresolve_user(socket, params, org_id))
     |> assign(returned: params["checkout"], return_to: return_path(uri), current_uri: uri)
     |> load(org_id)}
  end

  @doc false
  def load(socket, org_id) do
    socket = assign(socket, @blank)

    cond do
      is_nil(org_id) ->
        socket

      true ->
        case TenantActor.assign_actor(socket, org_id) do
          {:ok, socket} -> read(socket, org_id)
          {:refused, socket} -> socket
        end
    end
  end

  @doc false
  def actor_regained(socket), do: load(socket, socket.assigns.org_id)
  @doc false
  def actor_lost(socket), do: assign(socket, @blank)
  @doc false
  def actor_changed(socket), do: assign_acting(socket)

  defp read(socket, org_id) do
    platform = platform(socket.assigns.samen_mount)

    with {:ok, plans} <- Platform.plans(platform), {:ok, held} <- Platform.subscription(platform, org_id) do
      socket
      |> assign(plans: plans, held: held, chosen: chosen(socket, org_id), configured?: configured?())
      |> assign_acting()
    else
      {:error, reason} ->
        Guard.report(:platform_plan, org_id, reason)
        assign(socket, load_error: Guard.message())
    end
  end

  defp assign_acting(%{assigns: %{org_id: org_id, acting_scope: scope}} = socket) do
    {actor, failed?} = acting(socket, org_id, scope)
    assign(socket, billing_actor: actor, admin?: admin?(actor), role_unknown?: failed?)
  end

  defp admin?(%{role: role}), do: Samen.Scope.Role.at_least?(role, :admin)
  defp admin?(_), do: false

  # The plan the owner picked in the setup wizard: a choice, not a subscription.
  defp chosen(socket, org_id) do
    case Onboarding.org_result(socket.assigns.samen_mount, socket.assigns.acting_scope, org_id) do
      {:ok, org} -> org.plan
      _ -> nil
    end
  end

  defp platform(mount), do: %{namespace: mount.namespace, repo: mount.repo, operator_org_id: Samen.Web.Operator.configured_org_id(mount)}

  @doc false
  # Where the app `router` serves this page, or `nil`.
  @spec path(module() | nil) :: String.t() | nil
  def path(router), do: with({path, _mount} <- route(router), do: path)

  @doc false
  # Whether the person `user_id` can end a running subscription of `org_id` on this page of `router`. One that ends with the paid period has been ended.
  # `identity` is the mount that holds the memberships. A failed read raises.
  @spec ends_here?(module() | nil, Samen.Web.Mount.t(), String.t(), String.t()) :: boolean()
  def ends_here?(router, identity, org_id, user_id) do
    with {_path, mount} <- route(router),
         true <- configured?(),
         {:ok, membership} <- Samen.Auth.OrgActor.active_membership(Samen.Web.Mount.resource(identity, Membership), user_id, org_id),
         true <- admin?(membership) do
      case Platform.subscription(platform(mount), org_id) do
        {:ok, %{live?: true, customer_ref: ref, subscription: %{cancel_at: nil}}} -> is_binary(ref)
        {:ok, _none} -> false
        {:error, :no_operator_org} -> false
        {:error, reason} -> raise "the subscription could not be read: #{inspect(Failure.causes(reason))}"
      end
    else
      {:error, reason} -> raise "the membership could not be read: #{inspect(Failure.causes(reason))}"
      _no -> false
    end
  end

  defp route(nil), do: nil

  defp route(router) do
    Enum.find_value(Phoenix.Router.routes(router), fn
      %{path: path, metadata: %{phoenix_live_view: {__MODULE__, _action, _opts, %{extra: %{session: %{"samen_mount" => raw}}}}}} -> {path, Samen.Web.Mount.from_session(raw)}
      _other -> nil
    end)
  end

  # --- events ----------------------------------------------------------------------------------------------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}
  def handle_event("subscribe", %{"plan" => plan_id}, socket), do: {:noreply, act(socket, &subscribe(&1, plan_id))}
  def handle_event("manage_payment", _params, socket), do: {:noreply, act(socket, &manage_payment/1)}

  defp act(socket, fun) do
    with true <- socket.assigns.admin? || {:error, refusal(socket)},
         {:ok, provider, config} <- provider(),
         {:ok, %{url: url}} <- fun.(%{socket: socket, opts: [provider: provider, provider_config: config, actor: socket.assigns.billing_actor]}) do
      redirect(socket, external: url)
    else
      {:error, message} when is_binary(message) ->
        assign(socket, action_error: message)

      other ->
        Failure.report(:write, :platform_checkout, socket.assigns.org_id, reason(other), tag: "[Samen.Web.Reads]", event_prefix: [:samen, :web])
        assign(socket, action_error: gettext("The payment page could not be opened. Nothing was changed. Please try again."))
    end
  end

  defp reason({:error, reason}), do: reason
  defp reason(other), do: other

  # Read again, not taken from the page: another administrator may have subscribed since it was drawn.
  defp subscribe(%{socket: socket, opts: opts}, plan_id) do
    org_id = socket.assigns.org_id
    platform = platform(socket.assigns.samen_mount)

    with {:ok, plans} <- Platform.plans(platform),
         {:ok, held} <- Platform.subscription(platform, org_id),
         {:ok, customer_ref} <- Platform.customer_ref(platform, org_id) do
      entry = Enum.find(plans, &(&1.plan.id == plan_id))

      cond do
        held && held.live? -> {:error, gettext("This workspace already has a plan. Change it under Manage payment.")}
        is_nil(entry) or not Platform.for_sale?(entry) -> {:error, gettext("This plan is not on sale.")}
        true -> Checkout.create_session(checkout(socket, entry, customer_ref), opts)
      end
    end
  end

  defp checkout(socket, entry, customer_ref) do
    %{
      org_id: socket.assigns.org_id,
      plan_id: entry.plan.id,
      price_ref: entry.price.provider_price_ref,
      success_url: page_url(socket, %{"checkout" => "success"}),
      cancel_url: page_url(socket, %{"checkout" => "cancel"}),
      customer_ref: customer_ref
    }
  end

  defp manage_payment(%{socket: %{assigns: %{held: %{customer_ref: ref}}} = socket, opts: opts}) when is_binary(ref),
    do: PaymentMethod.create_portal_session(%{org_id: socket.assigns.org_id, customer_ref: ref, return_url: page_url(socket, %{})}, opts)

  defp manage_payment(_), do: {:error, gettext("This workspace has no plan yet.")}

  defp refusal(%{assigns: %{role_unknown?: true}}), do: gettext("We couldn't check your role right now, so nothing was changed. Try again.")
  defp refusal(_), do: gettext("Only an administrator can change the plan of this workspace.")

  defp page_url(socket, extra) do
    query = URI.encode_query(Map.merge(%{"org" => socket.assigns.org_id}, extra))
    %{URI.parse(socket.assigns.current_uri || "/plan") | query: query} |> URI.to_string()
  end

  defp provider do
    case Application.get_env(:samen_core, :billing_provider) do
      {module, config} when is_atom(module) and is_map(config) -> if module.configured?(config), do: {:ok, module, config}, else: {:error, :not_configured}
      _ -> {:error, :not_configured}
    end
  end

  defp configured?, do: match?({:ok, _, _}, provider())

  # --- page ------------------------------------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="plan-page">
      <.app_shell>
        <:sidebar><.billing_sidebar mount={@samen_mount} org_id={@org_id} active={nil} return_to={@return_to} /></:sidebar>
        <.topbar title={gettext("Plan")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Plan")]} />

        <%= cond do %>
          <% is_nil(@org_id) -> %>
            <.no_org_card mount={@samen_mount} />
          <% @actor_state in [:denied, :unavailable] -> %>
            <.actor_refused state={@actor_state} title={gettext("Plan")} nothing={gettext("there is no plan to show")} />
          <% @load_error -> %>
            <div class="wrap"><.error_state class="plan-error" body={@load_error} retry_event="retry_load" /></div>
          <% true -> %>
            <div class="wrap">
              <p :if={@action_error} id="plan-action-error" role="alert" class="card form-error" style="padding:10px 14px;margin-bottom:14px;color:var(--bad, #b91c1c)">{@action_error}</p>
              <p :if={@returned == "success" and not live?(@held)} id="plan-confirming" role="status" class="card" style="padding:10px 14px;margin-bottom:14px">
                {gettext("Your payment is being confirmed. The plan appears here as soon as the provider reports it; load the page again in a moment.")}
              </p>
              <p :if={@returned == "cancel" and not live?(@held)} id="plan-cancelled" role="status" class="card" style="padding:10px 14px;margin-bottom:14px">
                {gettext("The checkout was left before it was finished. Nothing was charged.")}
              </p>
              <p :if={not @configured?} id="plan-not-configured" class="card" style="padding:10px 14px;margin-bottom:14px">
                {gettext("Payments are not set up for this app yet, so a plan cannot be started here.")}
              </p>
              <.error_state :if={@role_unknown?} class="plan-role-error" body={gettext("We couldn't check your role right now. The buttons are hidden until we can.")} retry_event="retry_load" />

              <section id="plan-held" class="card" style="padding:16px;margin-bottom:20px">
                <h3 style="margin:0 0 6px">{gettext("Your plan")}</h3>
                <%= if @held do %>
                  <p style="margin:0">
                    <strong id="plan-held-name">{(@held.plan && (@held.plan.label || @held.plan.name)) || gettext("No longer listed")}</strong>
                    <.pill variant={if @held.subscription.status in [:active, :trialing], do: "ok", else: "warn"}>{status(@held.subscription.status)}</.pill>
                  </p>
                  <p :if={ending(@held.subscription)} id="plan-held-until" style="margin:6px 0 0;color:var(--muted)">{ending(@held.subscription)}</p>
                  <.button :if={@configured? and @admin? and @held.customer_ref} phx-click="manage_payment" id="plan-manage-payment" style="margin-top:12px">{gettext("Manage payment")}</.button>
                <% else %>
                  <p id="plan-none" style="margin:0;color:var(--muted)">{gettext("This workspace has no plan yet.")}</p>
                <% end %>
              </section>

              <.empty_state :if={@plans == []} class="plan-list-empty" icon="◫" title={gettext("No plans yet")} body={gettext("No plan is on offer at the moment.")} />

              <div :if={@plans != []} id="plan-list" style="display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:12px">
                <article :for={entry <- @plans} id={"plan-#{entry.plan.id}"} class="card" style="padding:16px">
                  <h4 style="margin:0">{entry.plan.label || entry.plan.name}</h4>
                  <p :if={entry.plan.description} style="margin:4px 0 0;color:var(--muted);font-size:12px">{entry.plan.description}</p>
                  <p style="margin:10px 0 0;font-size:18px;font-weight:600">{price(entry.price)}</p>
                  <ul :if={features(entry.plan) != []} style="margin:10px 0 0;padding-left:18px;font-size:12px">
                    <li :for={feature <- features(entry.plan)}>{feature}</li>
                  </ul>
                  <p :if={@chosen == entry.plan.name and not live?(@held)} class="plan-chosen" style="margin:10px 0 0;font-size:12px">{gettext("Chosen during setup, not started yet.")}</p>
                  <%= cond do %>
                    <% live?(@held) or not @configured? -> %>
                    <% not Platform.for_sale?(entry) -> %>
                      <p class="plan-not-for-sale" style="margin:12px 0 0;font-size:12px;color:var(--muted)">{gettext("Not on sale yet.")}</p>
                    <% @admin? -> %>
                      <.button variant="primary" phx-click="subscribe" phx-value-plan={entry.plan.id} id={"plan-subscribe-#{entry.plan.id}"} style="margin-top:12px;width:100%">{gettext("Subscribe")}</.button>
                    <% @role_unknown? -> %>
                    <% true -> %>
                      <p class="plan-admin-only" style="margin:12px 0 0;font-size:12px;color:var(--muted)">{gettext("Only an administrator can start a plan.")}</p>
                  <% end %>
                </article>
              </div>
            </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp live?(%{live?: live?}), do: live?
  defp live?(_), do: false

  defp status(:past_due), do: gettext("Payment overdue")
  defp status(status), do: Value.show(status)

  defp ending(%{status: :cancelled, current_period_end: %DateTime{} = at}), do: gettext("Ended. Access until %{at}.", at: date(at))
  defp ending(%{cancel_at: %DateTime{} = at}), do: gettext("Ends on %{at}.", at: date(at))
  defp ending(%{status: :trialing, trial_end: %DateTime{} = at}), do: gettext("Trial until %{at}.", at: date(at))
  defp ending(%{status: status, current_period_end: %DateTime{} = at}) when status in [:active, :trialing], do: gettext("Renews on %{date}.", date: date(at))
  defp ending(_), do: nil

  defp date(at), do: Samen.Format.date(at, zone: "Etc/UTC")

  defp price(nil), do: "—"
  defp price(price), do: interval(price.interval, Value.show(price.unit_amount))

  defp interval(:monthly, amount), do: gettext("%{amount} a month", amount: amount)
  defp interval(:annual, amount), do: gettext("%{amount} a year", amount: amount)
  defp interval(:one_time, amount), do: gettext("%{amount} once", amount: amount)
  defp interval(other, amount), do: "#{amount} #{Value.show(other)}"

  defp features(plan) do
    for({feature, true} <- plan.features || %{}, do: Samen.UI.Names.words(feature)) |> Enum.sort()
  end
end
