defmodule Samen.Web.AI.SupportDraftLive do
  @moduledoc """
  Surface 5/5 — the D5 support-reply DRAFT composer. `Samen.AI.SupportOperator.draft_reply/3`
  grounds (masked), persists a `Samen.AI.SupportReplyDraft` row, and opens a PENDING
  `ai_support_reply` approval decided by a DISTINCT human — it NEVER sends. The kit is
  host-agnostic: draft PERSISTENCE requires the host to have adopted `Samen.AI.Domain` (repo
  + migration + approval registration; proven end-to-end in driftwood, T155). Until a host
  adopts it, `draft_reply/3` fail-honests and this surface reports it truthfully — never a
  fabricated "draft saved".

  `org_id` is injected into the draft attrs from the TRUSTED scope by the server, never from
  client params; the draft LIST is org-scoped (patch 142).
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Live, only: [assign_mount: 2]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, name: 2]
  import Samen.Web.AI.Asking, only: [asking: 1]
  import Samen.Web.AI.Components

  alias Samen.Web.AI.{Asking, Server}
  alias Samen.Web.Mount

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    mount = socket.assigns[:samen_mount]
    org_id = Samen.Web.CurrentOrg.resolve(mount, params, session)
    {:ok, load(socket, org_id)}
  end

  @doc "The framework page-load seam."
  def load(socket, org_id, opts \\ []) do
    mount = socket.assigns[:samen_mount]
    drafts_result = Server.list_drafts_result(mount, org_id)

    socket
    |> Phoenix.Component.assign(:org_id, org_id)
    |> Phoenix.Component.assign(:drafts_error, Samen.Web.Reads.Guard.unavailable?(drafts_result))
    |> Phoenix.Component.assign(:to_subscriber_id, Keyword.get(opts, :to_subscriber_id, ""))
    |> Phoenix.Component.assign(:inbound_ref, Keyword.get(opts, :inbound_ref, ""))
    |> Phoenix.Component.assign(:instruction, Keyword.get(opts, :instruction, ""))
    |> Phoenix.Component.assign(:drafts, Samen.Web.Reads.Guard.value(drafts_result, []))
    |> Phoenix.Component.assign(:outcome, Keyword.get(opts, :outcome, nil))
    |> Phoenix.Component.assign_new(:busy, fn -> false end)
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{busy: true}} = socket), do: {:noreply, socket}

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}

  def handle_event("compose", params, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns

    attrs =
      %{
        to_subscriber_id: present(params["to_subscriber_id"]),
        inbound_ref: present(params["inbound_ref"]),
        body: present(params["instruction"]) || gettext("Draft a reply.")
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    socket = load(socket, org_id, typed(params))

    if org_id,
      do: {:noreply, Asking.start(socket, fn -> Server.support_draft(mount, org_id, attrs) end, &answered/2)},
      else: {:noreply, socket}
  end

  @impl true
  def handle_async(:ask, result, socket), do: {:noreply, Asking.done(socket, result, &answered/2)}

  # The list is read again: a draft that was saved is in it.
  defp answered(socket, answer) do
    %{org_id: org_id, to_subscriber_id: to, inbound_ref: ref, instruction: instruction} = socket.assigns
    load(socket, org_id, to_subscriber_id: to, inbound_ref: ref, instruction: instruction, outcome: classify_outcome(answer))
  end

  defp typed(params) do
    [to_subscriber_id: params["to_subscriber_id"] || "", inbound_ref: params["inbound_ref"] || "", instruction: params["instruction"] || ""]
  end

  # A draft compose returns {:ok, %{draft, approval}} on a host that adopted the domain;
  # otherwise a fail-honest error term — surfaced truthfully (never "saved" on failure).
  defp classify_outcome({:ok, _}), do: {:saved, gettext("Draft persisted; a pending approval was opened (no send).")}
  defp classify_outcome({:error, :not_configured}), do: {:not_configured, Server.configuration_hint()}
  # The ONE not-adopted case: this host never configured the AI draft domain (decided structurally).
  defp classify_outcome({:error, {:persist_unavailable, :not_adopted}}),
    do: {:unavailable, gettext("This host has not adopted the AI draft domain — nothing was persisted.")}

  # A real failure (an outage): value-free, and it is safe to try again.
  defp classify_outcome({:error, :unavailable}),
    do: {:unavailable, gettext("Draft could not be saved — nothing was saved. Try again.")}

  # A real denial: say so — it is not an outage and retrying will not help.
  defp classify_outcome({:error, :forbidden}),
    do: {:denied, gettext("You are not allowed to compose a support draft here — nothing was saved.")}

  defp classify_outcome({:error, _}), do: {:unavailable, gettext("Draft could not be persisted — nothing was saved.")}

  defp present(nil), do: nil
  defp present(""), do: nil
  defp present(v), do: v

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell>
      <:sidebar>
        <.sidebar title={name(@samen_mount, @org_id)} subtitle={gettext("AI")} logo={Mount.label(@samen_mount, :glyph, gettext("AI"))}>
          <.ai_sidebar_nav active={:support} base={ai_base(@samen_mount)} />
          <:footer>
            <.account_footer mount={@samen_mount} org_id={@org_id} initials={gettext("AI")} />
          </:footer>
        </.sidebar>
      </:sidebar>

      <.topbar title={gettext("AI · Support draft")} crumbs={[gettext("AI"), gettext("Support draft")]} />
      <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />
      <.ai_tabs active={:support} base={ai_base(@samen_mount)} />

      <%= if is_nil(@org_id) do %>
        <.no_org_card mount={@samen_mount} />
      <% else %>
        <div class="pane" style="display:flex;flex-direction:column;gap:16px;padding:16px">
          <form phx-submit="compose" class="card" style="display:flex;flex-direction:column;gap:10px;padding:16px">
            <label style="font-size:13px;font-weight:600">{gettext("Recipient subscriber id (token)")}</label>
            <input type="text" name="to_subscriber_id" id="ai-support-subscriber" value={@to_subscriber_id} placeholder={gettext("subscriber UUID")} />

            <label style="font-size:13px;font-weight:600">{gettext("Inbound ref (object-ref, optional)")}</label>
            <input type="text" name="inbound_ref" id="ai-support-inbound" value={@inbound_ref} />

            <label style="font-size:13px;font-weight:600">{gettext("Draft instruction")}</label>
            <textarea name="instruction" id="ai-support-instruction" rows="3">{@instruction}</textarea>

            <div><.button variant="primary" type="submit" disabled={@busy} busy_text={gettext("Working…")}>{gettext("Compose draft (never sends)")}</.button></div>
          </form>

          <.asking busy={@busy} />
          <.compose_outcome :if={@outcome} outcome={@outcome} />

          <div class="card" id="ai-support-drafts" style="padding:16px">
            <h3 style="margin:0 0 8px;font-size:14px">{gettext("Drafts in this org")}</h3>
            <.error_state :if={@drafts_error} class="ai-drafts-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
            <%= if @drafts == [] and not @drafts_error do %>
              <.empty_state title={gettext("No drafts yet")} body={gettext("Compose one above. Drafts are human-approved before any send.")} icon="✎" />
            <% else %>
              <ul style="list-style:none;margin:0;padding:0">
                <li :for={d <- @drafts} class="ai-draft-row" id={"ai-draft-#{d.id}"} data-simulated={to_string(draft_simulated?(d))} style="padding:8px 0;border-bottom:1px solid var(--line,#222)">
                  <.pill variant={status_variant(d.status)}>{Samen.UI.Names.name(d.status)}</.pill>
                  <%!-- PP-16: a stored keyless/deterministic (SIMULATED) draft carries the loud
                        honesty badge from the persisted `:simulated` provenance — never laundered
                        as a genuine model reply. --%>
                  <.pill :if={draft_simulated?(d)} variant="warn"><span class="ai-draft-badge">{gettext("SIMULATED — not a real model")}</span></.pill>
                  <span style="margin-left:8px">{draft_body(d)}</span>
                </li>
              </ul>
            <% end %>
          </div>
        </div>
      <% end %>
    </.app_shell>
    """
  end

  attr :outcome, :any, required: true

  defp compose_outcome(%{outcome: {:saved, msg}} = assigns) do
    assigns = assign(assigns, :msg, msg)

    ~H"""
    <div class="card" id="ai-support-outcome" data-state="saved" style="padding:12px">
      <.pill variant="ok">{gettext("Draft saved")}</.pill>
      <span style="margin-left:8px;color:var(--muted);font-size:13px">{@msg}</span>
    </div>
    """
  end

  defp compose_outcome(%{outcome: {:not_configured, hint}} = assigns) do
    assigns = assign(assigns, :hint, hint)

    ~H"""
    <div class="card" id="ai-support-outcome" data-state="not_configured" style="padding:12px">
      <.pill variant="bad">{gettext("No AI provider wired")}</.pill>
      <pre id="ai-support-hint" style="white-space:pre-wrap;margin:8px 0 0;font-size:12px">{@hint}</pre>
    </div>
    """
  end

  defp compose_outcome(%{outcome: {:unavailable, msg}} = assigns) do
    assigns = assign(assigns, :msg, msg)

    ~H"""
    <div class="card" id="ai-support-outcome" data-state="unavailable" style="padding:12px">
      <.pill variant="warn">{gettext("Not persisted")}</.pill>
      <span style="margin-left:8px;color:var(--muted);font-size:13px">{@msg}</span>
    </div>
    """
  end

  defp compose_outcome(%{outcome: {:denied, msg}} = assigns) do
    assigns = assign(assigns, :msg, msg)

    ~H"""
    <div class="card" id="ai-support-outcome" data-state="denied" style="padding:12px">
      <.pill variant="bad">{gettext("Not allowed")}</.pill>
      <span style="margin-left:8px;color:var(--muted);font-size:13px">{@msg}</span>
    </div>
    """
  end

  defp status_variant(:draft), do: "info"
  defp status_variant(:sent), do: "ok"
  defp status_variant(:discarded), do: "mut"
  defp status_variant(_), do: "mut"

  defp draft_body(%{body: body}) when is_binary(body), do: String.slice(body, 0, 120)
  defp draft_body(_), do: "—"

  # PP-16: the persisted T152 honesty provenance — a stored draft whose body came from a
  # keyless/deterministic (SIMULATED) provider. A missing/false flag is a genuine draft (no
  # badge), so the badge is driven by the persisted flag, never assumed.
  defp draft_simulated?(%{simulated: true}), do: true
  defp draft_simulated?(_), do: false
end
