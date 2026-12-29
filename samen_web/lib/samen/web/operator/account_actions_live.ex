defmodule Samen.Web.Operator.AccountActionsLive do
  @moduledoc false
  # The page `/operator/accounts/:id/actions`: what an operator does with an account (`Samen.Web.Operator.AccountActions`). Every write is a plain form to
  # `Samen.Web.Operator.AccountActionsController`. A note belongs to the operator organization, so its text is resolved for the plane the page is
  # on (`Samen.Api.PiiResolution`), as the desk does; the page shows nothing else that is personal.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Operator.Live

  alias Samen.Web.{LoadOnce, Outcome}
  alias Samen.Web.Operator.{AccountActions, Authz}

  @impl true
  def mount(%{"id" => id} = params, session, socket) do
    socket = socket |> assign_mount(session) |> assign(notice: socket |> Outcome.code(:account_actions, id, params) |> AccountActions.message())
    {:ok, LoadOnce.mounted(socket, session, id, &load(&1, id))}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket), do: {:noreply, LoadOnce.params(socket, id, &load(&1, id))}

  @doc false
  def load(socket, id) do
    {account, error?} =
      case AccountActions.load(socket.assigns.samen_mount, id) do
        {:ok, account} -> {account, false}
        {:error, _reason} -> {nil, true}
      end

    assign(socket, account_id: id, account: account, load_error: error?, writes?: Authz.write_role?(socket.assigns[:samen_operator_role]), money?: AccountActions.money?(socket.assigns[:samen_operator_role]), refund_key: Ecto.UUID.generate())
  end

  @impl true
  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.account_id)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="operator-account-actions">
      <.app_shell>
        <:sidebar>
          <.operator_sidebar mount={@samen_mount} active={:accounts} />
        </:sidebar>

        <.topbar title={gettext("What to do with this account")} crumbs={[gettext("Accounts"), (@account && @account.org.name) || "—"]}>
          <:actions>
            <a href={String.replace_suffix(AccountActions.path(@samen_mount, @account_id), "/actions", "")} id="back-to-account" style="font-size:12px;color:#3B4CCA">{gettext("← Account")}</a>
          </:actions>
        </.topbar>

        <div class="wrap" style="max-width:760px">
          <p :if={@notice} id="account-actions-notice" role="status" data-kind={elem(@notice, 0)} style={"color:" <> if(elem(@notice, 0) == :info, do: "#26307a", else: "#B91C1C")}>
            {elem(@notice, 1)}
          </p>
          <%= cond do %>
            <% @load_error -> %>
              <.error_state body={gettext("The account could not be read right now.")} retry_event="retry_load" />
            <% is_nil(@account) or is_nil(@account.tenant) -> %>
              <div class="card" id="account-actions-missing" style="padding:22px 20px;color:var(--muted)">{gettext("That is not an account of yours.")}</div>
            <% true -> %>
              <p :if={not @writes?} id="account-actions-read-only" style="color:var(--muted)">{gettext("Your role may look and not change anything here.")}</p>
              <p :if={@writes? and not @money?} id="account-actions-admin-only" style="color:var(--muted)">{gettext("Only an admin changes the plan or gives money back.")}</p>
              <.access account={@account} writes?={@writes?} mount={@samen_mount} id={@account_id} />
              <.plan account={@account} writes?={@money?} mount={@samen_mount} id={@account_id} />
              <.refund account={@account} writes?={@money?} mount={@samen_mount} id={@account_id} key={@refund_key} />
              <.notes :if={@account.notes != :off} account={@account} writes?={@writes?} mount={@samen_mount} id={@account_id} />
          <% end %>
        </div>
      </.app_shell>
    </div>
    """
  end

  defp access(assigns) do
    ~H"""
    <section class="card" id="account-access" style="padding:18px 20px;margin-bottom:16px">
      <h3 style="margin-top:0">{gettext("Access")}</h3>
      <p id="account-access-state">
        <%= if @account.tenant.suspended_at do %>
          {gettext("Suspended since %{when}.", when: Samen.Format.datetime(@account.tenant.suspended_at))}
        <% else %>
          {gettext("Not suspended.")}
        <% end %>
      </p>
      <p style="color:var(--muted)">{gettext("In a suspended account nobody can work: no page, no API key and no workflow. Nothing is deleted, and the subscription goes on.")}</p>
      <.act :if={@writes?} mount={@mount} id={@id} what={if @account.tenant.suspended_at, do: "resume", else: "suspend"}>
        <button type="submit" class={if @account.tenant.suspended_at, do: "btn primary", else: "btn danger"} id="account-access-submit">
          {if @account.tenant.suspended_at, do: gettext("Lift the suspension"), else: gettext("Suspend the account")}
        </button>
      </.act>
    </section>
    """
  end

  defp plan(assigns) do
    assigns = assign(assigns, sold?: match?(%{live?: true}, assigns.account.held))

    ~H"""
    <section class="card" id="account-plan" style="padding:18px 20px;margin-bottom:16px">
      <h3 style="margin-top:0">{gettext("Plan")}</h3>
      <%= cond do %>
        <% :unavailable in [@account.held, @account.plans] -> %>
          <p role="alert" id="account-plan-unavailable">{gettext("The plan could not be read right now.")}</p>
        <% @sold? -> %>
          <p id="account-plan-state">{(@account.held.plan && (@account.held.plan.label || @account.held.plan.name)) || gettext("A plan that is not in your list")}</p>
          <p style="color:var(--muted)">{gettext("The payment provider changes the subscription now and settles the rest of the period on the next invoice.")}</p>
          <.act :if={@writes?} mount={@mount} id={@id} what="plan">
            <label for="action-plan">{gettext("New plan")}</label>
            <select id="action-plan" name="action[plan]" required>
              <option value="">{gettext("Choose a plan")}</option>
              <option :for={entry <- @account.plans} :if={is_nil(@account.held.plan) or entry.plan.id != @account.held.plan.id} value={entry.plan.id}>{entry.plan.label || entry.plan.name}</option>
            </select>
            <button type="submit" class="btn primary" id="account-plan-submit">{gettext("Change the plan")}</button>
          </.act>
        <% true -> %>
          <p id="account-plan-state">{@account.tenant.plan || "—"}</p>
          <p style="color:var(--muted)">{gettext("This account pays nothing through a payment provider. Its plan is only a name.")}</p>
          <.act :if={@writes?} mount={@mount} id={@id} what="plan">
            <label for="action-plan">{gettext("New plan")}</label>
            <input type="text" id="action-plan" name="action[plan]" maxlength="60" required />
            <button type="submit" class="btn primary" id="account-plan-submit">{gettext("Write the plan")}</button>
          </.act>
      <% end %>
    </section>
    """
  end

  defp refund(assigns) do
    ~H"""
    <section class="card" id="account-refund" style="padding:18px 20px;margin-bottom:16px">
      <h3 style="margin-top:0">{gettext("Money back")}</h3>
      <%= cond do %>
        <% @account.invoices == :unavailable -> %>
          <p role="alert" id="account-refund-unavailable">{gettext("The invoices could not be read right now.")}</p>
        <% @account.invoices in [nil, []] -> %>
          <p id="account-refund-none" style="color:var(--muted)">{gettext("There is no paid invoice of a payment provider.")}</p>
        <% true -> %>
          <p style="color:var(--muted)">{gettext("The payment provider pays it back to what the invoice was paid with. This cannot be undone.")}</p>
          <div :if={AccountActions.unanswered(@account) != []} id="account-refund-unanswered" role="status">
            <p>{gettext("Nobody knows yet whether these were given back. Ask for the same amount again to find out: it is given back once.")}</p>
            <ul>
              <li :for={line <- AccountActions.unanswered(@account)}>{line}</li>
            </ul>
          </div>
          <.act :if={@writes?} mount={@mount} id={@id} what="refund">
            <input type="hidden" name="action[key]" value={@key} />
            <label for="action-invoice">{gettext("Invoice")}</label>
            <select id="action-invoice" name="action[invoice]" required>
              <option :for={invoice <- @account.invoices} value={invoice.id}>{AccountActions.paid(invoice)} · {if invoice.paid_at, do: Samen.Format.date(invoice.paid_at), else: "—"}</option>
            </select>
            <label for="action-amount">{gettext("Amount (empty: all of it)")}</label>
            <input type="text" id="action-amount" name="action[amount]" inputmode="decimal" autocomplete="off" />
            <button type="submit" class="btn danger" id="account-refund-submit">{gettext("Give the money back")}</button>
          </.act>
      <% end %>
    </section>
    """
  end

  defp notes(assigns) do
    ~H"""
    <section class="card" id="account-notes" style="padding:18px 20px;margin-bottom:16px">
      <h3 style="margin-top:0">{gettext("Notes")}</h3>
      <p style="color:var(--muted)">{gettext("Only your own organization reads these. The newest are first.")}</p>
      <form :if={@writes?} id="account-note-form" method="post" action={"#{AccountActions.path(@mount, @id)}/note"}>
        <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for("#{AccountActions.path(@mount, @id)}/note")} />
        <label for="action-body">{gettext("New note")}</label>
        <textarea id="action-body" name="action[body]" rows="3" maxlength="4000" style="width:100%" required></textarea>
        <button type="submit" class="btn primary" id="account-note-submit">{gettext("Add the note")}</button>
      </form>
      <%= if @account.notes == :unavailable do %>
        <p role="alert" id="account-notes-unavailable">{gettext("The notes could not be read right now.")}</p>
      <% else %>
        <article :for={note <- @account.notes} class="account-note" id={"note-#{note.id}"} style="border-top:1px solid var(--line);padding:10px 0">
          <div style="color:var(--muted);font-size:12px">{Samen.Format.datetime(note.inserted_at)}</div>
          <div class="account-note-body" style="white-space:pre-wrap">{Samen.UI.Value.show(note.body)}</div>
        </article>
      <% end %>
    </section>
    """
  end

  attr(:mount, Samen.Web.Mount, required: true)
  attr(:id, :string, required: true)
  attr(:what, :string, required: true)
  slot(:inner_block, required: true)

  # One form: the token of its own address, what the action needs, and why.
  defp act(assigns) do
    ~H"""
    <form id={"account-#{@what}-form"} method="post" action={"#{AccountActions.path(@mount, @id)}/#{@what}"} style="display:flex;flex-wrap:wrap;gap:8px;align-items:center">
      <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for("#{AccountActions.path(@mount, @id)}/#{@what}")} />
      <label for={"#{@what}-reason"}>{gettext("Why")}</label>
      <select id={"#{@what}-reason"} name="action[reason]" required>
        <option value="">{gettext("Choose a reason")}</option>
        <option :for={reason <- AccountActions.reasons()} value={reason}>{AccountActions.reason_label(reason)}</option>
      </select>
      {render_slot(@inner_block)}
    </form>
    """
  end
end
