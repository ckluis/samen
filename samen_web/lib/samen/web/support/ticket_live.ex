defmodule Samen.Web.Support.TicketLive do
  @moduledoc """
  Framework Support / Ticket Detail — conversation thread + ticket metadata, host-agnostic
  (ADR-009).

  Reads the host's Support `Ticket` / `Conversation` / `Message` / `Agent` via
  `Samen.Web.Support.Reads`. PII surface:

    * `Agent.full_name` (composite vault), `Agent.email` (scalar vault) — shown per message
      and in the Details tab.
    * `Message.body` (scalar vault) — the message thread body.

  All plane-resolved by `Samen.Api.PiiResolution` (tenant CLEAR / operator ••••). This
  LiveView NEVER calls the vault or unwraps a `%Masked{}`; it renders whatever the resolver
  returned.

  ## A3 write side — reply + status (AC-G1-1/2, MC-1/MC-2)

  The sanctioned "ticket reply/status" writes:

    * **Reply composer** — a `simple_form/1` over the Message create. `body` is
      🔒 VAULT-ROUTED (a NEW PII write surface): the tenant's plaintext submits
      through `Samen.Vault.Change` (MC-2); on the operator plane the composer is
      absent (posture) AND the write itself is REJECTED by `Samen.Pii.WriteGuard`
      at the Ash write path (MC-1 / RP-G1-7). `conversation_id` / `sender_type` /
      `org_id` are server-side facts, never client input.
    * **Status select** — the blueprint's `update: :*` on the ticket. The submitted
      status is matched against the BOUNDED enum in `Reads.update_ticket_status/4`
      (client input never mints an atom; garbage is refused).

  Write affordances are offered on the tenant plane only
  (`Samen.Web.TenantActor.writable?/2`, the `:can_write` assign); enforcement stays in the kernel.

  ## Composer suggestion (T78, spec §I5; D5/T68 AI-plane path)

  While an agent has the reply composer open, `@kb_suggestion` (computed in
  `load/3` from the ticket's `subject` — non-PII; `Message.body` is
  deliberately NOT fed to the AI plane here, out of T78's scope) surfaces
  semantically-relevant KB articles via `Samen.Web.Support.KbReads.
  suggest_for_agent/3` (`Samen.AI.Embeddings.search/3`, never a provider
  called directly). "Insert" (`handle_event("insert_suggestion", ...)`)
  appends the article's title + snippet to the CURRENT reply body via
  `AshPhoenix.Form.validate/2` — the same governed write path every other
  edit on this form takes (`Samen.Vault.Change` still runs on submit; this
  event only edits the draft `AshPhoenix.Form` state, it never itself writes
  to the DB). Honest states throughout: no KB namespace wired → the panel
  renders nothing (not an error); no AI provider wired → `:not_configured`
  with `Samen.AI.configuration_hint()`; the keyless `:test`-only deterministic
  ranking is signposted `SIMULATED` (T152's mechanism) — never presented as a
  real semantic match.

  ## Macros composer palette (T79, spec §I6) — coexists with the KB panel

  `@macros` (`Reads.macros/2`, org-scoped, `enabled: true` Tier-0 rows) renders
  as a palette of buttons ABOVE the reply composer, alongside the KB
  suggestion panel — ONE composer, both surfaces. "Insert"
  (`handle_event("insert_macro", ...)`) expands the macro's `{{agent_name}}`
  placeholder (`Reads.expand_macro/2`) against `@agents` — the SAME
  plane-resolved list already used to render sender names in the thread
  above, so the substitution is masking-safe BY CONSTRUCTION (no new vault
  call; a `%Masked{}` interpolates to `••••` via `String.Chars`, the same
  convention `Samen.Delivery.Rendering` documents) — then appends the
  expanded text to the CURRENT draft body via `AshPhoenix.Form.validate/2`,
  the identical edit-only-the-draft mechanism `insert_suggestion` uses. Honest
  empty: no macros → the palette renders nothing (not an error).

  ## CSAT (T79, spec §I6) — the response lands on the Details tab

  `@csat` (`Reads.csat_for_ticket/3`) shows the RECORDED response (score +
  comments), if any, on the Details tab — "somewhere honest" (spec wording):
  no response yet → nothing renders (never a fabricated score). The full
  request→response→aggregate loop (survey send via the C2 chokepoint,
  single-use token redemption, org-wide `csat_avg`) lives in
  `Samen.Scopes.Support.CsatSurvey` / `Samen.Web.Support.CsatRespondLive` /
  `Samen.Web.Support.TicketsLive`'s existing metrics tile — this page is only
  the per-ticket landing spot.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Support.Live, only: [assign_mount: 2, support_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.ObjectRef.FieldValue, only: [opaque: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount

  alias Samen.Web.Reads.Guard
  alias Samen.Web.Support.Reads
  alias Samen.Web.Support.KbReads
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    ticket_id = Map.get(params, "id")

    {:ok, socket |> assign(org_id: org_id, ticket_id: ticket_id, active_tab: "conversation", return_to: nil) |> LoadOnce.mounted(session, {org_id, ticket_id}, &load(&1, org_id, ticket_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    ticket_id = Map.get(params, "id") || socket.assigns.ticket_id
    tab = Map.get(params, "tab") || "conversation"

    {:noreply, socket |> assign(org_id: org_id, ticket_id: ticket_id, active_tab: tab, return_to: return_path(uri)) |> LoadOnce.params({org_id, ticket_id}, &load(&1, org_id, ticket_id))}
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id, socket.assigns.ticket_id)}
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, active_tab: tab)}
  end

  # -- A3 write events (reply + status) ----------------------------------------

  def handle_event("validate_reply", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.reply_form, reply_params(params, socket))
    {:noreply, assign(socket, reply_form: form)}
  end

  # The reply submit. `conversation_id` / `sender_type` / `org_id` are server-side
  # facts (reply_params/2) — never client input. On the tenant plane the vaulted
  # `body` routes through the vault (MC-2); on the operator plane
  # `Samen.Pii.WriteGuard` REJECTS the plaintext at the Ash write path (MC-1) and
  # the error renders inline — this LiveView adds no policy of its own.
  def handle_event("save_reply", %{"form" => params}, socket) do
    if TenantActor.member?(socket),
      do: save_reply(params, socket),
      else: {:noreply, put_flash(socket, :error, Guard.write_copy(:forbidden, gettext("send that reply")))}
  end

  # T78 (spec §I5) — composer suggestion "Insert": appends the suggested article's
  # title + snippet to the CURRENT draft reply body. Edits ONLY the in-memory
  # AshPhoenix.Form draft (AshPhoenix.Form.validate/2) — it does not itself write
  # to the DB; the vaulted `body` still routes through Samen.Vault.Change on the
  # eventual "Send reply" submit, exactly like any other edit to this form.
  # H4 — the crash-gate: a FRESH ticket (no conversation seeded yet) has
  # `reply_form == nil` (`new_reply_form/3` below). `AshPhoenix.Form.value/2`
  # calls `to_form!/1` on its first arg, which RAISES on anything that isn't
  # already a Form/changeset — so this clause MUST come first and MUST be a
  # true no-op (never falls through to the `AshPhoenix.Form.value(nil, ...)`
  # clause below). The UI already renders Insert `disabled` in this state
  # (`render_kb_suggestion/2`); this is the defense-in-depth guard for the
  # handler itself.
  def handle_event("insert_suggestion", _params, %{assigns: %{reply_form: nil}} = socket) do
    {:noreply, socket}
  end

  def handle_event("insert_suggestion", %{"article_id" => article_id}, socket) do
    case find_suggested_article(socket.assigns.kb_suggestion, article_id) do
      nil ->
        {:noreply, socket}

      hit ->
        current_body = draft_body(socket.assigns.reply_form)
        current_type = AshPhoenix.Form.value(socket.assigns.reply_form, :message_type) || "reply"

        new_body = insert_snippet(current_body, hit)

        form =
          AshPhoenix.Form.validate(socket.assigns.reply_form, %{
            "body" => new_body,
            "message_type" => to_string(current_type)
          })

        {:noreply, assign(socket, reply_form: form)}
    end
  end

  # T79 (spec §I6) — macro "Insert": expands the macro's `{{agent_name}}`
  # placeholder against `@agents` (ALREADY plane-resolved — masking-safe by
  # construction, see `Reads.expand_macro/2` moduledoc) and appends the
  # result to the CURRENT draft reply body. Same edit-only-the-draft
  # mechanism as `insert_suggestion` — no DB write here; the vaulted `body`
  # still routes through `Samen.Vault.Change` on the eventual "Send reply"
  # submit.
  def handle_event("insert_macro", %{"macro_id" => macro_id}, socket) do
    case Enum.find(socket.assigns.macros, fn m -> to_string(m.id) == macro_id end) do
      nil ->
        {:noreply, socket}

      macro ->
        current_body = draft_body(socket.assigns.reply_form)
        current_type = AshPhoenix.Form.value(socket.assigns.reply_form, :message_type) || "reply"

        expanded = Reads.expand_macro(macro, socket.assigns.agents)
        new_body = String.trim(current_body <> "\n\n" <> expanded)

        form =
          AshPhoenix.Form.validate(socket.assigns.reply_form, %{
            "body" => new_body,
            "message_type" => to_string(current_type)
          })

        {:noreply, assign(socket, reply_form: form)}
    end
  end

  # M3 — the first-reply affordance: a UI-created ticket seeds NO conversation
  # (`support/blueprint.ex`'s plain `create: :*`), so `new_reply_form/3` returns
  # nil and the composer never renders — the agent could read the ticket but had
  # no way to start answering it. `ticket_id` is the page's own server-side fact,
  # never client input; the write goes through the SAME sanctioned `Conversation`
  # create action set (`Samen.Web.Support.Reads.create_conversation/3`) as every
  # other write on this page, so OrgScope + SameOrgFk apply — this handler adds no
  # policy of its own. On success, `load/3` picks up the new conversation and
  # builds a real `reply_form`, which also flips the KB Insert + macro palette
  # from gated/disabled to live.
  def handle_event("start_conversation", _params, socket) do
    %{samen_mount: mount, org_id: org_id, ticket_id: ticket_id, acting_scope: scope} = socket.assigns

    case Reads.create_conversation(mount, scope, ticket_id) do
      {:ok, _conversation} ->
        {:noreply, load(assign(socket, conversation_error: nil), org_id, ticket_id)}

      {:error, _reason} ->
        {:noreply, assign(socket, conversation_error: gettext("Could not start the conversation."))}
    end
  end

  # The sanctioned status change. The status STRING is matched against the bounded
  # blueprint enum inside Reads.update_ticket_status/4 — garbage is refused, no atom
  # is ever minted from client input.
  def handle_event("set_status", %{"status" => status}, socket) do
    %{samen_mount: mount, org_id: org_id, ticket_id: ticket_id, acting_scope: scope} = socket.assigns

    case Reads.update_ticket_status(mount, scope, ticket_id, status) do
      {:ok, _ticket} ->
        {:noreply, load(assign(socket, status_error: nil), org_id, ticket_id)}

      {:error, _reason} ->
        {:noreply, assign(socket, status_error: gettext("Could not update the ticket status."))}
    end
  end

  defp save_reply(params, socket) do
    case Guard.submit_form(:support_save_reply, socket.assigns[:org_id], socket.assigns.reply_form, reply_params(params, socket)) do
      {:ok, _message} ->
        {:noreply, load(socket, socket.assigns.org_id, socket.assigns.ticket_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("send that reply")))}

      {:error, form} ->
        {:noreply, assign(socket, reply_form: form)}
    end
  end

  @doc false
  def load(socket, nil, _ticket_id) do
    current_tab = Map.get(socket.assigns, :active_tab, "conversation")

    socket
    |> ensure_return_to()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, ticket: nil, ticket_tags: [], conversations: [], agents: [], active_tab: current_tab)
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
    |> assign(reply_form: nil, kb_suggestion: nil, macros: [], csat: nil, first_answer: nil, load_error: nil, section_errors: [])
    |> assign_new(:status_error, fn -> nil end)
    |> assign_new(:conversation_error, fn -> nil end)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read, nothing
  # can be written, and the page is re-resolved on every `handle_params`.
  def load(socket, org_id, ticket_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, ticket_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: org_id, ticket_id: ticket_id}} = socket), do: load(socket, org_id, ticket_id)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: org_id}} = socket), do: load_refused(socket, org_id)

  # The person's role or id changed while the page was open: the reply form built at load holds the scope it was built
  # with, so it is built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, acting_scope: scope, conversations: conversations}} = socket),
    do: assign(socket, reply_form: new_reply_form(mount, scope, conversations))

  defp load_refused(socket, org_id) do
    current_tab = Map.get(socket.assigns, :active_tab, "conversation")

    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, ticket: nil, ticket_tags: [], conversations: [], agents: [], active_tab: current_tab)
    |> assign(reply_form: nil, kb_suggestion: nil, macros: [], csat: nil, first_answer: nil, load_error: nil, section_errors: [])
    |> assign_new(:status_error, fn -> nil end)
    |> assign_new(:conversation_error, fn -> nil end)
  end

  defp load_for(socket, org_id, ticket_id, scope) do
    mount = socket.assigns.samen_mount

    # A FAILED read is not "not found" / "no thread yet" (WP6): `load_error` and `section_errors`
    # name what failed and the page shows the kit error state with a retry — never the empty
    # state with its "Start conversation" CTA (audit F08: that duplicated conversations).
    {ticket, load_error} =
      if ticket_id do
        case Reads.get_ticket_result(mount, scope, ticket_id) do
          {:ok, tk} -> {tk, nil}
          {:error, :unavailable} -> {nil, Guard.message()}
          {:error, _not_found} -> {nil, nil}
        end
      else
        {nil, nil}
      end

    {ticket_tags, conversations, agents, macros, csat, first_answer, section_errors} =
      if ticket do
        {tags, e0} = section(Reads.ticket_tag_names_result(mount, scope, ticket_id), [], :tags)
        {convs, e1} = section(Reads.conversations_for_ticket_result(mount, scope, ticket_id), [], :conversations)
        {ags, e2} = section(Reads.agents_result(mount, scope), [], :agents)
        {macros, e3} = section(Reads.macros_result(mount, scope), [], :macros)
        {csat, e4} = section(Reads.csat_for_ticket_result(mount, scope, ticket_id), nil, :csat)
        {first_answer, e5} = section(Reads.first_answer_result(mount, scope, ticket), nil, :first_answer)
        {tags, convs, ags, macros, csat, first_answer, e0 ++ e1 ++ e2 ++ e3 ++ e4 ++ e5}
      else
        {[], [], [], [], nil, nil, []}
      end

    current_tab = Map.get(socket.assigns, :active_tab, "conversation")

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      ticket: ticket,
      load_error: load_error,
      section_errors: section_errors,
      first_answer: first_answer,
      ticket_tags: ticket_tags,
      conversations: conversations,
      agents: agents,
      active_tab: current_tab
    )
    |> assign(reply_form: new_reply_form(mount, scope, conversations))
    |> assign(kb_suggestion: kb_suggestion(mount, scope, ticket))
    |> assign(macros: macros)
    |> assign(csat: csat)
    |> assign_new(:status_error, fn -> nil end)
    |> assign_new(:conversation_error, fn -> nil end)
  end

  # A tagged read result as `{value, errors}`: the value (or `default`) and `[section]` iff the
  # read FAILED. A denial is not a failure (same empty value as ever).
  defp section({:ok, value}, _default, _section), do: {value, []}
  defp section({:error, :unavailable}, default, section), do: {default, [section]}
  defp section({:error, _denied}, default, _section), do: {default, []}

  # T78 (spec §I5) — composer suggestion. Query on the ticket SUBJECT (non-PII); the
  # message body is vault-routed 🔒 and deliberately not fed to the AI plane here.
  defp kb_suggestion(_mount, _scope, nil), do: nil

  defp kb_suggestion(mount, scope, %{subject: subject}) when is_binary(subject) do
    KbReads.suggest_for_agent(KbReads.kb_mount(mount), scope, subject)
  end

  defp find_suggested_article(%{state: :ok, hits: hits}, article_id) do
    Enum.find(hits, fn %{article: a} -> to_string(a.id) == article_id end)
  end

  defp find_suggested_article(_, _), do: nil

  # The draft reply body. `body` is vault-routed, so a pending (not yet sent) value rides a
  # redacting `%Samen.Pii.Plaintext{}` (ADR-052 §2.1) — the composer edits its OWN draft, so it
  # opens it here.
  defp draft_body(form),
    do: Samen.Pii.Plaintext.unwrap(AshPhoenix.Form.value(form, :body)) || ""

  defp insert_snippet(current_body, %{article: article, snippet: snippet}) do
    line = gettext("See: %{title}", title: article.title) <> if(snippet, do: " — #{snippet}", else: "")
    String.trim(current_body <> "\n\n" <> line)
  end

  # The reply targets the LATEST conversation on the ticket — a server-side fact.
  # No conversation → no composer (nil form).
  defp new_reply_form(mount, scope, conversations) do
    case List.last(conversations) do
      nil ->
        nil

      _conv ->
        Mount.resource(mount, Message)
        |> AshPhoenix.Form.for_create(:create, scope: scope)
        |> to_form()
    end
  end

  # Server-side facts for the reply write — the client controls body + message_type
  # only; the conversation binding, sender type, and org are the page's.
  defp reply_params(params, socket) do
    conv = List.last(socket.assigns.conversations)

    params
    |> Map.put("org_id", socket.assigns.org_id)
    |> Map.put("conversation_id", conv && conv.id)
    |> Map.put("sender_type", "agent")
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="support-ticket">
      <.app_shell>
        <:sidebar>
          <.support_sidebar mount={@samen_mount} org_id={@org_id} active={:support_tickets} return_to={@return_to} />
        </:sidebar>

        <.topbar title={ticket_subject(@ticket)} crumbs={crumbs(@samen_mount, @org_id, ticket_subject(@ticket))}>
          <:actions>
            <.button href={"#{Mount.label(@samen_mount, :support_path, "/support")}?org=#{@org_id}"}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M19 12H5M12 5l-7 7 7 7" />
                </svg>
              </:icon>
              {gettext("Back to inbox")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Ticket")} nothing={gettext("there is no ticket to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Support org: %{org_id}", org_id: @org_id)}</span>

          <%= if @ticket == nil do %>
            <div class="wrap">
              <%= if @load_error do %>
                <.error_state body={@load_error} retry_event="retry_load" />
              <% else %>
                <div class="card" style="padding:22px 20px;color:var(--muted)">{gettext("Ticket not found.")}</div>
              <% end %>
            </div>
          <% else %>
            <div class="wrap" style="margin-bottom:0">
              <div class="card" id="ticket-header" style="padding:18px 20px;display:flex;align-items:center;gap:12px;flex-wrap:wrap">
                <div style="flex:1;min-width:0">
                  <div style="font-size:11px;color:var(--muted);margin-bottom:4px">{gettext("Ticket")}</div>
                  <div class="tk-subject-title" style="font-weight:600;font-size:15px;color:#2a2b35">
                    {@ticket.subject}
                  </div>
                </div>
                <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
                  <.pill variant={status_variant(@ticket.status)}>{status_label(@ticket.status)}</.pill>
                  <.pill variant={priority_variant(@ticket.priority)}>{priority_label(@ticket.priority)}</.pill>
                  {sla_badge(@ticket)}
                  <form :if={@can_write} id="ticket-status-form" phx-change="set_status" style="margin:0">
                    <select name="status" aria-label={gettext("Set ticket status")} style="font-size:12px">
                      <option
                        :for={status <- Reads.ticket_statuses()}
                        value={Atom.to_string(status)}
                        selected={@ticket.status == status}
                      >
                        {status_label(status)}
                      </option>
                    </select>
                  </form>
                </div>
              </div>
              <div :if={@status_error} class="card form-error" id="status-error" style="margin-top:8px;padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
                {@status_error}
              </div>
            </div>

            <div class="wrap" style="margin-bottom:0;padding-top:0">
              <.tabs>
                <.tab label={gettext("Conversation")} href={"?org=#{@org_id}&tab=conversation"} active={@active_tab == "conversation"} />
                <.tab label={gettext("Details")} href={"?org=#{@org_id}&tab=details"} active={@active_tab == "details"} />
              </.tabs>
            </div>

            <%= if @active_tab == "conversation" do %>
              <div class="wrap" id="conversation-pane">
                <%= cond do %>
                <% :conversations in @section_errors -> %>
                  <.error_state body={Guard.message()} retry_event="retry_load" />
                <% @conversations == [] -> %>
                  <.empty_state
                    class="conversation-empty"
                    icon="❝"
                    title={gettext("No conversation thread yet.")}
                    body={gettext("Replies to this ticket appear here as a threaded conversation.")}
                  >
                    <:actions :if={@can_write}>
                      <.button variant="primary" phx-click="start_conversation" id="start-conversation-btn">
                        {gettext("Start conversation")}
                      </.button>
                    </:actions>
                  </.empty_state>
                  <div :if={@conversation_error} class="card form-error" id="conversation-error" style="margin-top:8px;padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
                    {@conversation_error}
                  </div>
                <% true -> %>
                  <%= for conv <- @conversations do %>
                    <div class="card" id={"conv-#{conv.id}"} style="margin-bottom:12px">
                      <div style="padding:14px 18px 10px;border-bottom:1px solid var(--border);font-size:11px;color:var(--muted)">
                        {gettext("Channel: %{channel}", channel: channel_label(conv.channel))} &nbsp;·&nbsp; {gettext("Status: %{status}", status: Samen.UI.Names.name(conv.status))}
                      </div>
                      <%= if conv.__messages__ == [] do %>
                        <div style="padding:18px 20px;color:var(--muted)">{gettext("No messages yet.")}</div>
                      <% else %>
                        <div style="padding:0 20px">
                          <div :if={Map.get(conv, :__earlier_hidden__)} class="earlier-messages-hidden" style="padding:10px 0;color:var(--muted);font-size:12px;border-bottom:1px solid var(--border)">
                            {gettext("Earlier messages are not shown — this is the latest part of the conversation.")}
                          </div>
                          <%= for msg <- conv.__messages__ do %>
                            <div class="msg-row" id={"msg-#{msg.id}"} style={"padding:14px 0;border-bottom:1px solid var(--border);#{msg == List.last(conv.__messages__) && "border-bottom:none" || ""}"}>
                              <div style="display:flex;align-items:flex-start;gap:10px">
                                <div class="av" style={"width:30px;height:30px;border-radius:50%;font-size:11px;font-weight:700;display:flex;align-items:center;justify-content:center;flex-shrink:0;background:#{sender_bg(msg.sender_type)};color:#{sender_fg(msg.sender_type)}"}>
                                  {msg_avatar(msg)}
                                </div>
                                <div style="flex:1;min-width:0">
                                  <div style="display:flex;align-items:center;gap:8px;margin-bottom:6px">
                                    <span class="msg-sender" style="font-weight:600;font-size:13px;color:#2a2b35">
                                      {render_sender(msg)}
                                    </span>
                                    <span style="font-size:11px;color:var(--muted)">{sender_type_label(msg.sender_type)}</span>
                                    <span style="font-size:11px;color:var(--muted);margin-left:auto">{message_type_label(msg.message_type)}</span>
                                  </div>
                                  <div class="msg-body" style="font-size:13px;color:#3a3b45;line-height:1.6;white-space:pre-wrap;word-break:break-word">
                                    {render_body(msg.body)}
                                  </div>
                                </div>
                              </div>
                            </div>
                          <% end %>
                        </div>
                      <% end %>
                    </div>
                  <% end %>
                <% end %>

                <.error_state :if={:macros in @section_errors} title={gettext("Macros couldn't be loaded")} body={Guard.message()} retry_event="retry_load" />
                {render_kb_suggestion(@kb_suggestion, @can_write and @reply_form != nil)}
                {render_macro_palette(@macros, @can_write and @reply_form != nil)}

                <div :if={@can_write and @reply_form != nil} class="card" id="reply-composer" style="padding:16px 18px">
                  <div class="gtitle" style="margin-bottom:10px"><h3>{gettext("Reply")} <small style="font-weight:400;color:var(--muted)">{gettext("(🔒 body is vault-routed PII)")}</small></h3></div>
                  <.simple_form :let={f} for={@reply_form} id="reply-form" phx-change="validate_reply" phx-submit="save_reply">
                    <.form_field field={f[:body]} label={gettext("Message (🔒 PII)")} type="textarea" rows="3" placeholder={gettext("Write a reply…")} />
                    <.form_field
                      field={f[:message_type]}
                      label={gettext("Type")}
                      type="select"
                      options={[{gettext("reply"), "reply"}, {gettext("internal note"), "note"}]}
                    />
                    <:actions>
                      <.button variant="primary" type="submit">{gettext("Send reply")}</.button>
                    </:actions>
                  </.simple_form>
                </div>
              </div>
            <% else %>
              <div class="wrap" id="details-pane">
                <div class="card" style="padding:20px">
                  <div class="gtitle" style="margin-bottom:16px"><h3>{gettext("Ticket details")}</h3></div>
                  <table style="width:100%;font-size:13px;border-collapse:collapse">
                    <tr style="border-bottom:1px solid var(--border)">
                      <td style="padding:10px 0;color:var(--muted);width:160px">{gettext("Status")}</td>
                      <td style="padding:10px 0"><.pill variant={status_variant(@ticket.status)}>{status_label(@ticket.status)}</.pill></td>
                    </tr>
                    <tr style="border-bottom:1px solid var(--border)">
                      <td style="padding:10px 0;color:var(--muted)">{gettext("Priority")}</td>
                      <td style="padding:10px 0"><.pill variant={priority_variant(@ticket.priority)}>{priority_label(@ticket.priority)}</.pill></td>
                    </tr>
                    <tr style="border-bottom:1px solid var(--border)">
                      <td style="padding:10px 0;color:var(--muted)">{gettext("SLA deadline")}</td>
                      <td style="padding:10px 0;font-size:12px;color:var(--muted)">{format_dt(@ticket.sla_breach_at)}</td>
                    </tr>
                    <tr style="border-bottom:1px solid var(--border)">
                      <td style="padding:10px 0;color:var(--muted)">{gettext("First answer")}</td>
                      <td id="first-answer" style="padding:10px 0">{first_answer(@first_answer)}</td>
                    </tr>
                    <tr style="border-bottom:1px solid var(--border)">
                      <td style="padding:10px 0;color:var(--muted)">{gettext("Breached")}</td>
                      <td style="padding:10px 0">{if @ticket.breached, do: gettext("Yes"), else: gettext("No")}</td>
                    </tr>
                    <tr style="border-bottom:1px solid var(--border)">
                      <td style="padding:10px 0;color:var(--muted)">{gettext("Resolved at")}</td>
                      <td style="padding:10px 0;font-size:12px;color:var(--muted)">{format_dt(@ticket.resolved_at)}</td>
                    </tr>
                    <tr style="border-bottom:1px solid var(--border)">
                      <td style="padding:10px 0;color:var(--muted)">{gettext("Tags")}</td>
                      <td style="padding:10px 0;font-size:12px;color:var(--muted)"><%= if :tags in @section_errors do %><span class="tags-unavailable">{gettext("couldn't be loaded")}</span><% else %>{tags_label(@ticket_tags)}<% end %></td>
                    </tr>
                  </table>

                  <.error_state :if={:csat in @section_errors} title={gettext("CSAT couldn't be loaded")} body={Guard.message()} retry_event="retry_load" />
                  {render_csat(@csat)}

                  <.error_state :if={:agents in @section_errors} title={gettext("Agents couldn't be loaded")} body={Guard.message()} retry_event="retry_load" />
                  <%= if @agents != [] do %>
                    <div class="gtitle" style="margin:20px 0 12px"><h3>{gettext("Agents")} <small style="font-weight:400;color:var(--muted)">{gettext("(PII resolved per plane)")}</small></h3></div>
                    <.data_table>
                      <:head>
                        <th>{gettext("Handle")}</th>
                        <th>{gettext("Name (🔒 PII)")}</th>
                        <th>{gettext("Email (🔒 PII)")}</th>
                        <th>{gettext("Role")}</th>
                        <th>{gettext("Status")}</th>
                      </:head>
                      <tr :for={agent <- @agents} class="agent-row" id={"agent-#{agent.id}"}>
                        <td class="ag-handle" style="font-weight:500">{agent.handle}</td>
                        <td class="ag-name" style="font-size:12px;color:var(--muted)">{render_agent_name(agent.full_name)}</td>
                        <td class="ag-email" style="font-size:12px;color:var(--muted)">{render_agent_email(agent.email)}</td>
                        <td class="ag-role" style="font-size:12px;color:var(--muted)">{Samen.UI.Names.name(agent.role)}</td>
                        <td class="ag-status"><.pill variant={agent_status_variant(agent.status)}>{Samen.UI.Names.name(agent.status)}</.pill></td>
                      </tr>
                    </.data_table>
                  <% end %>
                </div>
              </div>
            <% end %>
          <% end %>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- composer suggestion panel (T78, spec §I5) -----------------------------

  defp render_kb_suggestion(nil, _composer_offered?), do: Phoenix.HTML.raw("")
  defp render_kb_suggestion(%{state: :no_kb_namespace}, _composer_offered?), do: Phoenix.HTML.raw("")
  defp render_kb_suggestion(%{state: :empty}, _composer_offered?), do: Phoenix.HTML.raw("")

  # H4/M3 — the Insert button is GATED exactly like the macro palette
  # (`render_macro_palette/2`'s `composer_offered?`): on a FRESH ticket
  # `@reply_form` is nil (no conversation seeded yet), and
  # `AshPhoenix.Form.value(nil, :body)` raises. The suggestion panel itself
  # still renders (the ranking is computed from the ticket subject, independent
  # of any conversation) but Insert renders `disabled` with no `phx-click` when
  # there's no composer to insert into — a genuine gated/disabled state, never
  # a live button wired to a handler that would crash.
  defp render_kb_suggestion(%{state: :ok, simulated: simulated, hits: hits}, composer_offered?) do
    assigns = %{hits: hits, simulated: simulated, composer_offered?: composer_offered?}

    ~H"""
    <div id="kb-suggestion-panel" class="card" style="padding:14px 18px;margin-bottom:12px;background:var(--surface-2, #F9FAFB)">
      <div style="font-size:12px;color:var(--muted);margin-bottom:8px">
        {gettext("Suggested articles")}
        <span :if={@simulated} id="kb-suggestion-simulated-badge" class="pill mut" style="margin-left:6px">{gettext("SIMULATED ranking (keyless test embedder)")}</span>
      </div>
      <div :for={hit <- @hits} class="kb-suggestion-hit" id={"kb-suggestion-#{hit.article.id}"} style="display:flex;align-items:center;gap:8px;padding:6px 0;border-top:1px solid var(--border)">
        <div style="flex:1;min-width:0">
          <div style="font-weight:500;font-size:13px">{hit.article.title}</div>
          <div :if={hit.snippet} style="font-size:12px;color:var(--muted)">{hit.snippet}</div>
        </div>
        <.button
          type="button"
          phx-click={@composer_offered? && "insert_suggestion"}
          phx-value-article_id={hit.article.id}
          disabled={!@composer_offered?}
          title={!@composer_offered? && gettext("Start a conversation to insert this suggestion into a reply.")}
          class="kb-suggestion-insert-btn"
        >
          {gettext("Insert")}
        </.button>
      </div>
    </div>
    """
  end

  defp render_kb_suggestion(%{state: :not_configured, configuration_hint: hint}, _composer_offered?) do
    assigns = %{hint: hint}

    ~H"""
    <div id="kb-suggestion-panel" class="card" style="padding:10px 14px;margin-bottom:12px;color:var(--muted);font-size:12px">
      <div id="kb-suggestion-not-configured">{gettext("Article suggestions are not configured.")}</div>
      <div style="margin-top:4px;font-size:11px">{@hint}</div>
    </div>
    """
  end

  defp render_kb_suggestion(%{state: :error}, _composer_offered?), do: Phoenix.HTML.raw("")

  # -- macros composer palette (T79, spec §I6) -------------------------------
  # Coexists with the KB suggestion panel above — one composer, both surfaces.
  # Honest empty: no macros OR the composer itself isn't offered (operator
  # plane / no conversation yet) → nothing renders, not an error.

  defp render_macro_palette([], _composer_offered?), do: Phoenix.HTML.raw("")
  defp render_macro_palette(_macros, false), do: Phoenix.HTML.raw("")

  defp render_macro_palette(macros, true) do
    assigns = %{macros: macros}

    ~H"""
    <div id="macro-palette" class="card" style="padding:14px 18px;margin-bottom:12px;background:var(--surface-2, #F9FAFB)">
      <div style="font-size:12px;color:var(--muted);margin-bottom:8px">{gettext("Macros")}</div>
      <div :for={macro <- @macros} class="macro-option" id={"macro-#{macro.id}"} style="display:flex;align-items:center;gap:8px;padding:6px 0;border-top:1px solid var(--border)">
        <div style="flex:1;min-width:0">
          <div style="font-weight:500;font-size:13px">{macro.name}</div>
          <div :if={macro.description} style="font-size:12px;color:var(--muted)">{macro.description}</div>
        </div>
        <.button type="button" phx-click="insert_macro" phx-value-macro_id={macro.id} class="macro-insert-btn">
          {gettext("Insert")}
        </.button>
      </div>
    </div>
    """
  end

  # -- CSAT (T79, spec §I6) — the response landing spot on the Details tab --
  # Honest empty: no response recorded yet → nothing renders, never a
  # fabricated score.

  defp render_csat(nil), do: Phoenix.HTML.raw("")

  defp render_csat(%{score: score, comments: comments, responded_at: responded_at}) do
    assigns = %{score: score, comments: comments, responded_at: responded_at}

    ~H"""
    <div id="csat-response" class="gtitle" style="margin:20px 0 12px">
      <h3>
        {gettext("Customer satisfaction")}
        <small style="font-weight:400;color:var(--muted)">{@score}/5 — {format_dt(@responded_at)}</small>
      </h3>
    </div>
    <div :if={@comments} id="csat-comments" style="font-size:13px;color:#3a3b45;margin-bottom:8px">{@comments}</div>
    """
  end

  # -- helpers (MASKING INVARIANT) -------------------------------------------

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Support"), gettext("Inbox"), leaf]

  defp ticket_subject(nil), do: gettext("Ticket")
  defp ticket_subject(%{subject: s}), do: s

  defp status_variant(:open), do: "info"
  defp status_variant(:pending), do: "warn"
  defp status_variant(:on_hold), do: "mut"
  defp status_variant(:resolved), do: "ok"
  defp status_variant(:closed), do: "ok"
  defp status_variant(_), do: "mut"

  defp status_label(:open), do: gettext("open")
  defp status_label(:pending), do: gettext("pending")
  defp status_label(:on_hold), do: gettext("on hold")
  defp status_label(:resolved), do: gettext("resolved")
  defp status_label(:closed), do: gettext("closed")
  defp status_label(other), do: Samen.UI.Names.name(other)

  defp priority_variant(:low), do: "mut"
  defp priority_variant(:normal), do: "info"
  defp priority_variant(:high), do: "warn"
  defp priority_variant(:urgent), do: "bad"
  defp priority_variant(_), do: "mut"

  defp priority_label(:low), do: gettext("low")
  defp priority_label(:normal), do: gettext("normal")
  defp priority_label(:high), do: gettext("high")
  defp priority_label(:urgent), do: gettext("urgent")
  defp priority_label(other), do: Samen.UI.Names.name(other)

  defp agent_status_variant(:active), do: "ok"
  defp agent_status_variant(:inactive), do: "mut"
  defp agent_status_variant(:suspended), do: "bad"
  defp agent_status_variant(_), do: "mut"

  defp first_answer(nil), do: gettext("couldn't be loaded")
  defp first_answer(%{minutes: nil, target: target}), do: gettext("none yet") <> first_answer_target(target)
  defp first_answer(%{minutes: minutes, target: target}), do: gettext("after %{count} min", count: minutes) <> first_answer_target(target)

  defp first_answer_target(nil), do: ""
  defp first_answer_target(target), do: " " <> gettext("(target %{count} min)", count: target)

  defp sla_badge(%{breached: true}) do
    Samen.UI.Value.pill("bad", gettext("SLA breached"))
  end

  defp sla_badge(%{sla_breach_at: %DateTime{} = dt, status: status})
       when status not in [:resolved, :closed] do
    now = DateTime.utc_now()

    case DateTime.diff(dt, now, :second) do
      secs when secs < 0 ->
        Samen.UI.Value.pill("bad", gettext("SLA breached"))

      secs when secs < 3600 ->
        mins = div(secs, 60)
        Samen.UI.Value.pill("warn", gettext("%{count}m left", count: mins))

      _ ->
        Phoenix.HTML.raw("")
    end
  end

  defp sla_badge(_), do: Phoenix.HTML.raw("")

  defp channel_label(:email), do: gettext("Email")
  defp channel_label(:chat), do: gettext("Chat")
  defp channel_label(:api), do: gettext("API")
  defp channel_label(:internal), do: gettext("Internal")
  defp channel_label(other), do: Samen.UI.Names.name(other)

  defp sender_type_label(:customer), do: gettext("customer")
  defp sender_type_label(:agent), do: gettext("agent")
  defp sender_type_label(:system), do: gettext("system")
  defp sender_type_label(other), do: Samen.UI.Names.name(other)

  defp message_type_label(:reply), do: gettext("reply")
  defp message_type_label(:note), do: gettext("note")
  defp message_type_label(:escalation), do: gettext("escalation")
  defp message_type_label(:resolution), do: gettext("resolution")
  defp message_type_label(other), do: Samen.UI.Names.name(other)

  defp sender_bg(:customer), do: "#DDE7F5"
  defp sender_bg(:agent), do: "#D1FAE5"
  defp sender_bg(:system), do: "#F3F4F6"
  defp sender_bg(_), do: "#F3F4F6"

  defp sender_fg(:customer), do: "#3B4CCA"
  defp sender_fg(:agent), do: "#065F46"
  defp sender_fg(:system), do: "#6B7280"
  defp sender_fg(_), do: "#6B7280"

  defp msg_avatar(%{sender_type: :agent, __agent__: %{handle: handle}}) when is_binary(handle) do
    handle |> String.upcase() |> String.slice(0, 2)
  end

  defp msg_avatar(%{sender_type: :customer}), do: "CX"
  defp msg_avatar(%{sender_type: :system}), do: "SY"
  defp msg_avatar(_), do: "??"

  defp render_sender(%{sender_type: :agent, __agent__: %{full_name: full_name, handle: handle}}) do
    case full_name do
      m when opaque(m) -> m
      name when is_binary(name) -> decode_full_name(name) || handle
      nil -> handle || gettext("Agent")
      _ -> handle || gettext("Agent")
    end
  end

  defp render_sender(%{sender_type: :agent}), do: gettext("Agent")
  defp render_sender(%{sender_type: :customer}), do: gettext("Customer")
  defp render_sender(%{sender_type: :system}), do: gettext("System")
  defp render_sender(_), do: gettext("Unknown")

  defp render_body(body) when opaque(body), do: body
  defp render_body(body) when is_binary(body), do: body
  defp render_body(nil), do: "—"
  defp render_body(_), do: "—"

  defp render_agent_name(name) when opaque(name), do: name
  defp render_agent_name(name) when is_binary(name), do: decode_full_name(name) || name
  defp render_agent_name(nil), do: "—"
  defp render_agent_name(_), do: "—"

  defp render_agent_email(email) when opaque(email), do: email
  defp render_agent_email(email) when is_binary(email), do: email
  defp render_agent_email(nil), do: "—"
  defp render_agent_email(_), do: "—"

  defp decode_full_name(name) when is_binary(name) do
    case Jason.decode(name) do
      {:ok, %{"first" => first, "last" => last}} -> String.trim("#{first} #{last}")
      _ -> name
    end
  end

  defp format_dt(nil), do: "—"

  defp format_dt(%DateTime{} = dt),
    do: Samen.Format.datetime(dt, zone_name: true)

  defp format_dt(_), do: "—"

  defp tags_label([]), do: "—"
  defp tags_label(tags) when is_list(tags), do: Enum.join(tags, ", ")
  defp tags_label(_), do: "—"
end
