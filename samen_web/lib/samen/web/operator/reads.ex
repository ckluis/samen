defmodule Samen.Web.Operator.Reads do
  @moduledoc """
  Operator control-plane read layer (ADR-010 §6). Reads the OPERATOR ORG's own book of
  business on the TENANT plane, so tenant-org accounts and their tenant-admins render PII
  CLEAR — the SaaS owns this data. Assembles "accounts" by joining the Identity/Billing/Support
  scopes over the operator org.

  ## MASKING INVARIANT (inherited from ADR-009)

  Never calls `Samen.Vault.reveal/3`, never unwraps a `%Masked{}`, never has a "show
  plaintext" branch. Tenant-admin PII (`User.full_name`/`emails`, `Customer.billing_name`/
  `billing_email`, `Message.body`) is clear ONLY because the operator-org TENANT-plane resolver
  clears own-org PII — the SAME `Samen.Api.PiiResolution.resolve/4` chokepoint the ADR-009 reads
  use. The DOWNSTREAM tenant's end-customer PII is never read here; that is the impersonation
  path (`Samen.Web.CRM.*` under `plane: :operator`), which this module does NOT touch.

  ## Why the account `Org` read is `authorize?: false` but PII stays governed

  The Identity `Org` anchor's read policy is `Samen.Policy.OrgIsSelf` (`id == actor.org_id`) —
  it authorizes only the reader's OWN org row, by design (an org anchor is org-less). The
  operator's per-tenant ACCOUNT rows are OTHER `Org` rows in the operator namespace, so a scoped
  Org read would return only the operator org itself. `Org` carries NO PII (name/slug/plan
  only — ADR-010 §8.3), so it is read here with an explicit account filter: the operator's book,
  plus the unfiled organisations for the console list (trusted framework read of its own book of business); the identity line is drawn on
  the PII-bearing joins (Users/Customers/Messages), which DO go through `OrgScope` +
  `PiiResolution` on the tenant plane. Reading a non-PII grouping row leaks nothing.

  ## A3 read-bounding + sanctioned writes

  The hot lists (Accounts, Desk) read through the paginated `accounts_page/3` /
  `desk_page/3` (Accounts on the T127 cross-tenant `Samen.Web.Reads.page_operator!/3`, Desk on
  the org-scoped `Samen.Web.Reads.page!/3` — both BOUNDED BY CONSTRUCTION); every
  join/lookup read carries an explicit `limit(#{200})`. The write side exposes ONLY
  domain-defined actions: the Org anchor create (account provisioning — always-authorized
  by the identity blueprint's bootstrap policy) and the desk `Ticket` create/destroy
  (member-gated). No account-org destroy is offered — see the write-side section note.

  Setting: `config :samen_web, :operator_walk_page, n` (positive integer, default 200) is the page size of the join walks; invalid values are ignored.
  """

  require Ash.Query

  alias Samen.Billing.Platform
  alias Samen.Identity.AccountRef
  alias Samen.Web.Mount
  alias Samen.Web.Operator.HealthScore
  alias Samen.Web.Reads.Guard

  # A3 read-bounding (WS-A design §1.1 "read! elimination"): every join/lookup read on
  # the operator surfaces carries an explicit limit — the kit's hard page cap. These are
  # book-of-business fan-outs (admins per account, agents, price rows), not hot lists;
  # the hot lists themselves read through the paginated `accounts_page/3` / `desk_page/3`.
  @lookup_limit 200

  # The page size of `read_all!/2`'s keyset walk. It bounds each READ, never the set read: every join below is
  # walked to its end, so a book with more than one page of tenants is summed, scored and listed in full.
  @walk_page 200

  # Config seam (`:operator_walk_page`): a test that proves the walk goes past its first page shrinks the page instead of
  # seeding 200+ tenants (tens of thousands of sequential database round trips, each one slow on a busy machine).
  defp walk_page, do: walk_page_size(Application.get_env(:samen_web, :operator_walk_page))

  @doc false
  # Setting `config :samen_web, :operator_walk_page, n` (a positive integer) sets the page size of the operator joins' keyset
  # walk, default 200; anything else (nil, 0, negative, not an integer) is ignored and the default stays.
  def walk_page_size(n) when is_integer(n) and n > 0, do: n
  def walk_page_size(_), do: @walk_page

  @doc """
  Assemble the operator's ACCOUNTS (ADR-010 §4a). Each account IS a tenant org
  (`Identity.Org` in the operator namespace), joined to:

    * `:__admins__`   — the account's contact `Identity.User`s (PII CLEAR — the tenant-admins,
      the SaaS's own signup contacts): the users whose handle names the account and who hold a membership. The
      membership's role is not read: a contact works in the TENANT, so it needs none in the operator's own organisation;
    * `:__subscription__` — the tenant's `Billing.Subscription` (+ Plan + monthly Price →
      `mrr_cents`), the subscription TO the SaaS;
    * `:__seats__`    — the account's membership count (a minimal-viable seat proxy);
    * `:__open_tickets__` — count of the account's open desk `Support.Ticket`s;
    * `:tenant_org_id`   — the tenant the account stands for (`Samen.Identity.AccountRef`, ADR-010 Bridge-B).

  `operator_org_id` is the operator org whose book this is; account rows are the OTHER Org
  rows of the operator's book (`org_id == operator_org_id`, `id != operator_org_id`) and the
  organisations filed under no organisation (the ones people made by signing up).
  """
  def accounts(mount, scope, operator_org_id),
    do: mount |> accounts_result(scope, operator_org_id) |> Guard.value([])

  @doc """
  `[{tenant_org_id, name}]` for every account org filed under `operator_org_id` — the Org rows ALONE, none of the
  billing/desk/activity joins `accounts/3` assembles. For navigation chrome (the org switcher of the tenant plane),
  which needs only names: a failed billing/desk/activity join must not hide it. It lists the filed book only; the
  organisations people signed up are the console's list. Raises on a failed Org read (the caller reports).
  """
  @spec account_names(Mount.t(), String.t()) :: [{String.t(), String.t()}]
  def account_names(mount, operator_org_id) do
    mount |> account_orgs(operator_org_id, include_unfiled: false) |> AccountRef.directory()
  end

  @doc """
  `accounts/3` that can say it failed: `{:ok, rows}` (an empty list is an honest empty book) or
  `{:error, :unavailable}`. EVERY join read is part of the one guarded read, so a failed
  billing/desk/activity join fails the whole assembly instead of scoring accounts on a missing
  input (a missing past-due map reads as "nothing overdue", a missing activity map as "unknown").
  """
  def accounts_result(mount, scope, operator_org_id) do
    Guard.run(:operator_accounts, scope, fn ->
      orgs = account_orgs(mount, operator_org_id, include_unfiled: true)
      joins = account_joins(mount, scope, operator_org_id, orgs)
      Enum.map(orgs, &account_row(&1, joins))
    end)
  end

  @doc """
  Read ONE keyset page of the operator's ACCOUNTS — the A2 `ListLive` reads contract
  (`(mount, scope, %ListState{}) -> %Page{}`, ADR-016 §3), the A3 retrofit of
  `accounts/3`. The account `Org` rows are the same trusted non-PII grouping read as
  `account_orgs/3` (a DELIBERATE operator-plane cross-tenant read — see the moduledoc;
  `OrgIsSelf` would return only the operator org's own row), routed through
  `Samen.Web.Reads.page_operator!/3` (the T127 sanctioned cross-tenant page path), which
  PINS the read BY CONSTRUCTION (`account_scope: operator_org_id` with `include_unfiled: true`
  → the operator's book plus the unfiled organisations; one filed under another org is never read) and is BOUNDED BY
  CONSTRUCTION (`limit(page_size + 1)`, hostile page sizes clamped, keyset-stable). A bare
  `page!/3` `authorize?: false` is refused; the cross-tenant intent is named here instead.

  The PII-bearing joins (tenant-admin name/email) resolve exactly as in `accounts/3`:
  `OrgScope` + tenant-plane `PiiResolution` — CLEAR because the SaaS owns population
  (1); this function adds no plaintext path. Sort/filter fields (`name`/`plan`) are
  bounded non-PII attributes. On any read error the page is EMPTY, never unbounded.

  The operator org id resolves from the mount (`Samen.Web.Operator.org_id/1`); with no
  operator org the page is empty.
  """
  def accounts_page(mount, scope, state) do
    case Samen.Web.Operator.org_id(mount) do
      nil ->
        empty_page(state)

      operator_org_id ->
        Guard.page(:operator_accounts_page, scope, state, fn ->
          page =
            Mount.resource(mount, Org)
            |> Ash.Query.ensure_selected([:name, :slug, :plan, :org_id])
            |> Ash.Query.filter(id != ^operator_org_id)
            |> without_mirrored(mount, operator_org_id)
            |> Samen.Web.Reads.page_operator!(state,
              scope: scope,
              account_scope: operator_org_id,
              include_unfiled: true,
              filter_fields: [:name]
            )

          joins = account_joins(mount, scope, operator_org_id, page.items)
          %{page | items: Enum.map(page.items, &account_row(&1, joins))}
        end)
    end
  end

  # The join maps for the accounts `orgs` (admins / subscription / customer / open desk tickets) —
  # each underlying read is OrgScope'd. `now` is the ONE
  # clock reading for the whole assembly (B9 carry B4-P2-1): every past-due
  # determination downstream of these joins derives from it, so the evidence flag and
  # the score can never straddle a due-date crossing between two `utc_now` calls.
  defp account_joins(mount, scope, operator_org_id, orgs, now \\ DateTime.utc_now()) do
    %{
      admins_by_account: admins_by_account(mount, scope),
      subs_by_customer: subscriptions_by_customer(mount, scope),
      customers_by_account: customers_by_account(mount, scope, operator_org_id),
      tickets_by_account: ticket_counts_by_account(mount, scope),
      past_due_by_account: past_due_by_account(mount, scope, now),
      activity_by_account: activity_by_account(Enum.map(orgs, &AccountRef.of/1), now)
    }
  end

  # The assembled account row + its `%HealthScore.HealthBreakdown{}` (ADR-019). Every
  # score input is a bounded count/enum/cent amount already on the row — the score is
  # a pure fold over this map, never a second read. `__activity_days__` is the G12
  # `pae` recency signal wired into the `:activity` factor (G17b): the whole-days age
  # of this account's most-recent `pae` event (a non-negative integer), or nil (→ the
  # `:unknown` activity factor, AC-G17-7) when the account has no `pae` events yet OR
  # no ProductEvent resource is wired — graceful degradation, never a faked number.
  defp account_row(org, joins) do
    tenant_org_id = AccountRef.of(org)
    admins = Map.get(joins.admins_by_account, tenant_org_id, [])
    customer = Map.get(joins.customers_by_account, tenant_org_id)
    subscription = customer && Map.get(joins.subs_by_customer, customer.id)
    tickets = Map.get(joins.tickets_by_account, tenant_org_id, %{open: 0, breaching: 0})
    past_due = Map.get(joins.past_due_by_account, tenant_org_id, %{count: 0, amount_cents: 0, max_days_overdue: 0})

    row = %{
      id: org.id,
      name: org.name,
      plan: org.plan,
      tenant_org_id: tenant_org_id,
      __admins__: admins,
      __customer__: customer,
      __subscription__: subscription,
      __mrr_cents__: (subscription && subscription.__mrr_cents__) || 0,
      __seats__: length(admins),
      __open_tickets__: tickets.open,
      __breaching_tickets__: tickets.breaching,
      __past_due__: past_due,
      __activity_days__: Map.get(joins.activity_by_account, tenant_org_id)
    }

    Map.put(row, :__health__, HealthScore.score(row))
  end

  defp empty_page(state) do
    %Samen.Web.Page{
      items: [],
      page_size: Samen.Web.Reads.bounded_page_size(state.page_size)
    }
  end

  @doc """
  Platform billing (ADR-010 §4b): per-tenant subscriptions-to-the-SaaS (customer PII CLEAR),
  the invoices the SaaS issues tenants, dunning (past-due), and total platform MRR — computed
  by the SAME monthly-price sum the ADR-009 `Billing.Reads` MRR logic uses, scoped to the
  operator org. Returns `%{subscriptions:, invoices:, dunning:, mrr_cents:, past_due_cents:}`.
  """
  def platform_billing(mount, scope) do
    mount
    |> platform_billing_result(scope)
    |> Guard.value(%{subscriptions: [], invoices: [], dunning: [], mrr_cents: 0, past_due_cents: 0, active_subs: 0})
  end

  @doc """
  `platform_billing/2` that can say it failed: `{:ok, map}` or `{:error, :unavailable}`. The screen
  renders the error state, never `$0` MRR over an empty subscription list.
  """
  def platform_billing_result(mount, scope) do
    Guard.run(:operator_platform_billing, scope, fn ->
      subs = subscriptions(mount, scope)
      invoices = invoices(mount, scope)
      mrr_cents = Enum.reduce(subs, 0, fn s, acc -> if s.status == :active, do: acc + s.__mrr_cents__, else: acc end)

      now = DateTime.utc_now()

      dunning =
        invoices
        |> Enum.filter(fn inv -> past_due?(inv, now) end)

      past_due_cents = Enum.reduce(dunning, 0, fn inv, acc -> acc + (inv.amount_due_cents || 0) end)

      %{
        subscriptions: subs,
        invoices: invoices,
        dunning: dunning,
        mrr_cents: mrr_cents,
        past_due_cents: past_due_cents,
        active_subs: Enum.count(subs, &(&1.status == :active))
      }
    end)
  end

  @doc """
  The SaaS help desk (ADR-010 §4c): the operator `Support.Ticket` rows tenants filed WITH the
  SaaS, each joined to its requester (a tenant-admin `Identity.User`, PII CLEAR) and its
  handling agent (a SaaS `Support.Agent`, PII CLEAR — both are the SaaS's own). SLA/priority
  ride the Ticket columns. Returns a list of ticket maps.
  """
  def desk(mount, scope), do: mount |> desk_result(scope) |> Guard.value([])

  @doc "`desk/2` that can say it failed: `{:ok, rows}` or `{:error, :unavailable}`."
  def desk_result(mount, scope) do
    Guard.run(:operator_desk, scope, fn ->
      tickets =
        Mount.resource(mount, Ticket)
        |> Ash.Query.ensure_selected([:subject, :status, :priority, :sla_breach_at, :breached, :custom])
        |> read_all!(scope: scope)
        |> oldest_first()

      joins = desk_joins(mount, scope, tickets)
      Enum.map(tickets, &desk_row(&1, joins))
    end)
  end

  @doc """
  Read ONE keyset page of the SaaS help desk — the A2 `ListLive` reads contract, the
  A3 retrofit of `desk/2`. The `Support.Ticket` read is OrgScope'd on the operator
  org's tenant plane and routed through `Samen.Web.Reads.page!/3` (BOUNDED BY
  CONSTRUCTION). Requester (tenant-admin) / agent joins resolve per plane through
  `PiiResolution` exactly as `desk/2` — CLEAR, the SaaS's own people. Sort/filter
  fields (`subject`/`status`/`priority`) are bounded non-vaulted ticket columns. On
  any read error the page is EMPTY, never unbounded.
  """
  def desk_page(mount, scope, state) do
    Guard.page(:operator_desk_page, scope, state, fn ->
      page =
        Mount.resource(mount, Ticket)
        |> Ash.Query.ensure_selected([:subject, :status, :priority, :sla_breach_at, :breached, :custom])
        |> Samen.Web.Reads.page!(state, scope: scope, filter_fields: [:subject])

      joins = desk_joins(mount, scope, page.items)
      %{page | items: Enum.map(page.items, &desk_row(&1, joins))}
    end)
  end

  defp desk_joins(mount, scope, tickets) do
    %{
      users_by_id: users_by_id(mount, scope),
      agents_by_id: agents_by_id(mount, scope),
      agent_by_ticket: agent_by_ticket(mount, scope),
      tags_by_ticket: tags_by_ticket(mount, scope, tickets)
    }
  end

  # F4/T46: the generic-Tag-backed read equivalent of the former `Ticket.tags`
  # array column — batched (one query for the tickets at hand, not N+1). Derives the ticket's object-ref key host-agnostically
  # (matches whatever `MigrateTicketTagsToTagScope` anchored on this host).
  defp tags_by_ticket(mount, scope, tickets) do
    subject_key = Samen.Web.ObjectRef.Catalog.key_for(Mount.resource(mount, Ticket))
    Samen.Web.Tags.names_by_subject(mount, scope, subject_key, Enum.map(tickets, & &1.id))
  end

  defp desk_row(ticket, joins) do
    requester_user_id = get_in(ticket.custom || %{}, ["requester_user_id"])
    requester_org_id = get_in(ticket.custom || %{}, ["requester_org_id"])

    %{
      id: ticket.id,
      subject: ticket.subject,
      status: ticket.status,
      priority: ticket.priority,
      sla_breach_at: ticket.sla_breach_at,
      breached: ticket.breached,
      tags: Map.get(joins.tags_by_ticket, ticket.id, []),
      __requester__: requester_user_id && Map.get(joins.users_by_id, requester_user_id),
      __requester_org_id__: requester_org_id,
      __agent__:
        Map.get(joins.agent_by_ticket, ticket.id)
        |> then(&(&1 && Map.get(joins.agents_by_id, &1)))
    }
  end

  @doc """
  Non-PII desk header metrics as DB aggregates (`Ash.count`) — no row set transferred,
  bounded by construction (A3: this replaced counts computed over the unbounded
  `desk/2` list).
  """
  def desk_metrics(mount, scope) do
    {stats, _failed} = desk_metrics_status(mount, scope)
    stats
  end

  @doc """
  `desk_metrics/2` plus the keys that could not be read: `{%{open:, breaching:, high:}, failed}`.
  A failed count is `0` in the map (the legacy value) but is NAMED in `failed`, so its tile shows
  "couldn't load" instead of a confident `0` (a quiet queue). Each count is its own guarded read.
  """
  def desk_metrics_status(mount, scope) do
    parts = [
      open:
        Guard.run(:operator_desk_metric_open, scope, fn ->
          count_tickets(mount, scope, &Ash.Query.filter(&1, status in [:open, :pending]))
        end),
      breaching:
        Guard.run(:operator_desk_metric_breaching, scope, fn ->
          count_tickets(mount, scope, &Ash.Query.filter(&1, breached == true))
        end),
      high:
        Guard.run(:operator_desk_metric_high, scope, fn ->
          count_tickets(mount, scope, &Ash.Query.filter(&1, priority in [:urgent, :high]))
        end)
    ]

    {Map.new(parts, fn {key, result} -> {key, Guard.value(result, 0)} end),
     for({key, result} <- parts, Guard.unavailable?(result), do: key)}
  end

  defp count_tickets(mount, scope, filter_fn) do
    Mount.resource(mount, Ticket)
    |> filter_fn.()
    |> Ash.count!(scope: scope)
  end

  # -- A3 write side (sanctioned domain actions only) ----------------------------
  #
  # The support blueprint defines `defaults([:read, :destroy, create: :*, update: :*])`
  # member-gated; the identity blueprint's Org create is always-authorized (the anchor
  # bootstrap). This module only exposes those. NO account-org destroy is offered: the
  # Org anchor's destroy is `OrgIsSelf`-gated (an account row is another org's anchor),
  # and the domain defines no operator offboarding action — wiring one would invent
  # policy (WS-A design: only sanctioned actions).

  @doc """
  Archive one desk ticket for `scope` (A3 CRUD wiring). The write goes through Ash so
  OrgScope + `RoleAtLeast(:member)` apply — this module adds NO policy of its own.

  ADR-040 §5.9/T37f: `Ticket` is `archivable true` and the cascade PARENT of `ticket
  ▸cascade conversation ▸cascade message` (§5.4). Routes through the explicit `:archive`
  action (not the plain default destroy) so the cascade engages — see
  `Samen.Web.Support.Reads.delete_ticket/3`'s identical moduledoc for the full rationale.
  A ticket with linked conversations/messages is no longer refused — it archives, and its
  conversations/messages archive with it at the same instant. `:ok` or `{:error, reason}`.
  """
  def delete_ticket(mount, scope, id) do
    with {:ok, id} <- cast_id(id) do
      Guard.write(:operator_delete_ticket, scope, fn ->
        record =
          Mount.resource(mount, Ticket)
          |> Ash.Query.filter(id == ^id)
          |> Ash.Query.limit(1)
          |> Ash.read_one!(scope: scope)

        case record do
          nil -> {:error, :not_found}
          record -> Ash.destroy(record, action: :archive, scope: scope)
        end
      end)
    end
  end

  # A client-supplied id is cast BEFORE it reaches a query: a malformed one is "not found" (no
  # error log, no outage), never an exception that a read guard would report as a failure.
  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  @doc """
  Assemble ONE desk ticket's DETAIL (T149 B1): the ticket row (`desk_row/2` shape —
  requester tenant-admin + handling agent PII resolved per plane, CLEAR on the operator's
  own tenant plane) PLUS its conversation threads with each message's body resolved through
  `PiiResolution` on the scope's plane (clear own-org; `••••` on an operator-plane mount) —
  NEVER unwraps a `%Masked{}`, NO plaintext branch. Returns the enriched row (with
  `:__conversations__`) or `nil` (unknown ticket / read error) — the LiveView renders
  "not found", never a crash. Every read is OrgScope'd + explicitly bounded.
  """
  def ticket_detail(mount, scope, ticket_id),
    do: mount |> ticket_detail_result(scope, ticket_id) |> Guard.value(nil)

  @doc """
  `ticket_detail/3` that can say it failed: `{:ok, row}`, `{:ok, nil}` (an unknown — or malformed —
  ticket id: a genuine "not found") or `{:error, :unavailable}` (the screen renders the error
  state with a retry, never "Ticket not found"). The id is cast first, so a malformed one is
  "not found" without a logged failure. The conversation threads are part of the same guarded
  read: a failed thread read fails the detail rather than rendering a ticket with an empty thread.
  """
  def ticket_detail_result(mount, scope, ticket_id) do
    case Ecto.UUID.cast(ticket_id) do
      :error -> {:ok, nil}
      {:ok, ticket_id} -> Guard.run(:operator_ticket_detail, scope, fn -> read_ticket_detail(mount, scope, ticket_id) end)
    end
  end

  defp read_ticket_detail(mount, scope, ticket_id) do
    ticket =
      Mount.resource(mount, Ticket)
      |> Ash.Query.ensure_selected([:subject, :status, :priority, :sla_breach_at, :breached, :custom])
      |> Ash.Query.filter(id == ^ticket_id)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(scope: scope)

    case ticket do
      nil ->
        nil

      ticket ->
        ticket
        |> desk_row(desk_joins(mount, scope, [ticket]))
        |> Map.put(:__conversations__, conversation_threads(mount, scope, ticket_id))
    end
  end

  @doc """
  Post an operator REPLY to a desk ticket (T149 B1 — the missing resolve affordance). The
  reply is a `Support.Message` (sender_type `:agent`, `:reply`) created through the SAME
  governed domain action the seeds/support engine use — so OrgScope + `RoleAtLeast(:member)`
  gate the write and the `body` is VAULT-routed by `Samen.Vault.Change` at the write boundary
  (this module adds NO policy, mints no plaintext column). Finds-or-creates the ticket's
  conversation (a fresh ticket has none). `org_id` is the server-side operator-org fact (never
  client input), threaded from the LiveView. Returns `:ok` or `{:error, reason}`.
  """
  def post_reply(mount, scope, org_id, ticket_id, body) when is_binary(body) do
    with {:ok, ticket_id} <- cast_id(ticket_id) do
      Guard.write(:operator_post_reply, scope, fn ->
        with {:ok, conversation_id} <- ensure_conversation(mount, scope, org_id, ticket_id),
             {:ok, _message} <- create_reply(mount, scope, org_id, conversation_id, body) do
          :ok
        end
      end)
    end
  end

  # The ticket's conversation threads, each with its messages' bodies resolved per plane.
  defp conversation_threads(mount, scope, ticket_id) do
    agents = agents_by_id(mount, scope)

    Mount.resource(mount, Conversation)
    |> Ash.Query.ensure_selected([:channel, :status, :subject, :ticket_id])
    |> Ash.Query.filter(ticket_id == ^ticket_id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.limit(@lookup_limit)
    |> Ash.read!(scope: scope)
    |> Enum.map(fn conv ->
      {msgs, truncated?} = messages_for_conversation(mount, scope, conv.id, agents)

      %{
        id: conv.id,
        channel: conv.channel,
        status: conv.status,
        subject: conv.subject,
        messages: msgs,
        earlier_hidden: truncated?
      }
    end)
  end

  # Messages on ONE conversation, oldest first, `body` resolved through PiiResolution on the
  # scope's plane — CLEAR on the operator's own tenant plane, `%Masked{}` (→ ••••) on an
  # operator-plane mount. NEVER unwraps.
  defp messages_for_conversation(mount, scope, conversation_id, agents) do
    {rows, truncated?} =
      Mount.resource(mount, Message)
      |> Ash.Query.ensure_selected([:sender_type, :message_type, :agent_id, :conversation_id, :body, :created_via])
      |> Ash.Query.filter(conversation_id == ^conversation_id)
      |> Samen.Web.Reads.newest_window(@lookup_limit, scope: scope)

    msgs =
      rows
      |> resolve_pii(mount, Message, scope)
      |> Enum.map(fn m ->
        %{
          id: m.id,
          sender_type: m.sender_type,
          message_type: m.message_type,
          body: m.body,
          created_via: m.created_via,
          __agent__: m.agent_id && Map.get(agents, m.agent_id)
        }
      end)

    {msgs, truncated?}
  end

  # Find the ticket's first conversation, or create one (a fresh ticket has none). Governed
  # create (`scope:` → OrgScope + RoleAtLeast(:member)); no LiveView policy.
  defp ensure_conversation(mount, scope, org_id, ticket_id) do
    existing =
      Mount.resource(mount, Conversation)
      |> Ash.Query.ensure_selected([:ticket_id])
      |> Ash.Query.filter(ticket_id == ^ticket_id)
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(scope: scope)

    case existing do
      %{id: id} ->
        {:ok, id}

      _ ->
        Mount.resource(mount, Conversation)
        |> Ash.Changeset.for_create(
          :create,
          %{org_id: org_id, ticket_id: ticket_id, channel: :internal, status: :open, subject: "Operator reply"},
          scope: scope
        )
        |> Ash.create()
        |> case do
          {:ok, conv} -> {:ok, conv.id}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp create_reply(mount, scope, org_id, conversation_id, body) do
    Mount.resource(mount, Message)
    |> Ash.Changeset.for_create(
      :create,
      %{
        org_id: org_id,
        conversation_id: conversation_id,
        sender_type: :agent,
        message_type: :reply,
        body: body,
        created_via: :web
      },
      scope: scope
    )
    |> Ash.create()
  end

  @doc "Non-PII operator summary metrics for the Accounts page header (bands per ADR-019)."
  def account_metrics(mount, scope, operator_org_id) do
    mount
    |> account_metrics_result(scope, operator_org_id)
    |> Guard.value(%{accounts: 0, active: 0, at_risk: 0, mrr_cents: 0})
  end

  @doc """
  `account_metrics/3` that can say it failed: `{:ok, metrics}` or `{:error, :unavailable}`. The
  Accounts header renders "couldn't load" tiles for the error, never `0 accounts · $0 MRR`.
  """
  def account_metrics_result(mount, scope, operator_org_id) do
    with {:ok, accounts} <- accounts_result(mount, scope, operator_org_id) do
      {:ok,
       %{
         accounts: length(accounts),
         active: Enum.count(accounts, &(&1.__health__.band == :healthy)),
         at_risk: Enum.count(accounts, &(&1.__health__.band in [:at_risk, :critical])),
         mrr_cents: Enum.reduce(accounts, 0, fn a, acc -> acc + a.__mrr_cents__ end)
       }}
    end
  end

  @doc """
  Assemble ONE account's drill-down (WS-B / B4, AC-G17-4): the scored account row
  (`%HealthScore.HealthBreakdown{}` on `__health__`), its `mov` movement timeline,
  its desk tickets, and its invoices — the linked evidence behind each factor.

  Every read is the EXISTING governed path: the account `Org` row is the same trusted
  non-PII grouping read as `account_orgs/3` (the console's account filter +
  `limit(1)`); the `mov` timeline is an OrgScope'd, explicitly-bounded Ash read of
  token-blind columns; tickets/invoices reuse the bounded `desk/2` / `invoices/2`
  joins (requester PII resolves through `PiiResolution` per plane — CLEAR on the
  operator's own tenant plane, `••••` on any odd operator-plane mount, AC-G17-5).

  ONE clock reading (B9 carry B4-P2-1): `now` is captured once here and threaded to
  every past-due determination — the score's dunning evidence AND each invoice's
  rendered `__past_due__` flag derive from the SAME instant, so a due date crossing
  "now" mid-assembly can never desync the flag from the score. The LiveView renders
  `__past_due__` verbatim and NEVER reads a clock.

  Returns `%{account:, movements:, tickets:, invoices:}` or `nil` (unknown account /
  read error) — the LiveView renders "not found", never a crash.
  """
  def account_detail(mount, scope, operator_org_id, account_org_id, opts \\ []),
    do: mount |> account_detail_result(scope, operator_org_id, account_org_id, opts) |> Guard.value(nil)

  @doc """
  `account_detail/5` that can say it failed: `{:ok, detail}`, `{:ok, nil}` (an unknown or malformed
  account id — a genuine "not found") or `{:error, :unavailable}` (the screen renders the error
  state with a retry, never "Account not found"). The id is cast before any query.
  """
  def account_detail_result(mount, scope, operator_org_id, account_org_id, opts \\ []) do
    case Ecto.UUID.cast(account_org_id) do
      :error ->
        {:ok, nil}

      {:ok, account_org_id} ->
        Guard.run(:operator_account_detail, scope, fn ->
          read_account_detail(mount, scope, operator_org_id, account_org_id, opts)
        end)
    end
  end

  defp read_account_detail(mount, scope, operator_org_id, account_org_id, opts) do
    case find_account_org(mount, operator_org_id, account_org_id) do
      nil ->
        nil

      org ->
        # ONE clock reading, captured once per assembly (B9 carry B4-P2-1). Defaults to
        # `DateTime.utc_now/0` in production; tests pin it via `:now` (the sanctioned
        # clock-injection opt — same pattern as `Samen.Retention`/`Samen.BreakGlass.Budget`)
        # so the not-yet-due boundary is deterministic instead of a wall-clock margin.
        now = Keyword.get(opts, :now, DateTime.utc_now())
        row = account_row(org, account_joins(mount, scope, operator_org_id, [org], now))
        customer_id = row.__customer__ && row.__customer__.id

        %{
          account: row,
          movements: movements_for_customer(mount, scope, customer_id),
          tickets: desk(mount, scope) |> Enum.filter(&(AccountRef.key(&1.__requester_org_id__) == row.tenant_org_id)),
          invoices:
            invoices(mount, scope)
            |> Enum.filter(&(&1.customer_id == customer_id))
            |> Enum.map(&Map.put(&1, :__past_due__, past_due?(&1, now)))
        }
    end
  end

  # The ONE account Org row — the same trusted non-PII grouping read as
  # `account_orgs/3` (see the moduledoc), narrowed to one id, `limit(1)`.
  defp find_account_org(mount, operator_org_id, account_org_id) do
    mount
    |> account_query(operator_org_id, include_unfiled: true)
    |> Ash.Query.filter(id == ^account_org_id)
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  # The account's `mov` timeline (B1 ledger — token-blind ids/enums/cents/timestamps,
  # AC-G7-3): OrgScope'd, newest first, explicitly bounded.
  defp movements_for_customer(_mount, _scope, nil), do: []

  defp movements_for_customer(mount, scope, customer_id) do
    Mount.resource(mount, SubscriptionEvent)
    |> Ash.Query.ensure_selected([:kind, :mrr_delta_cents, :mrr_before_cents, :mrr_after_cents, :occurred_at, :customer_id])
    |> Ash.Query.filter(customer_id == ^customer_id)
    # T121: `id` belt makes this a STRICT TOTAL ORDER (not merely deterministic-in-
    # practice) — two mov rows sharing an `occurred_at` instant resolve to ONE defined
    # order regardless of timestamp precision, mirroring the ledger read's tiebreak.
    |> Ash.Query.sort(occurred_at: :desc, id: :desc)
    |> Ash.Query.limit(@lookup_limit)
    |> Ash.read!(scope: scope)
  end

  # -- private: Identity --------------------------------------------------------

  # The account Org rows (operator namespace). `Org` carries NO PII; read with an explicit
  # org_id filter over the operator namespace (the `OrgIsSelf` policy would return only the
  # operator org's own row, so this trusted non-PII grouping read is authorize?: false — the
  # identity line lives on the PII joins below, all OrgScope + tenant-plane resolved).
  defp account_orgs(mount, operator_org_id, opts) do
    mount
    |> account_query(operator_org_id, opts)
    |> read_all!(authorize?: false)
    |> Enum.sort_by(& &1.name)
  end

  # The ONE account filter: every Org of the operator's book (`org_id == operator org`) but the operator's own row.
  # `include_unfiled: true` (the console's list, its drill-down and its metrics) also takes the organisations filed
  # under NO organisation: the ones people made by signing up. An org filed under another org is in neither. The org
  # directory of the tenant plane (`account_names/2`) takes the filed book only.
  defp account_query(mount, operator_org_id, opts) do
    query =
      Mount.resource(mount, Org)
      |> Ash.Query.ensure_selected([:name, :slug, :plan, :org_id])

    if Keyword.fetch!(opts, :include_unfiled) do
      query
      |> Ash.Query.filter((org_id == ^operator_org_id or is_nil(org_id)) and id != ^operator_org_id)
      |> without_mirrored(mount, operator_org_id)
    else
      Ash.Query.filter(query, org_id == ^operator_org_id and id != ^operator_org_id)
    end
  end

  # A tenant that signed up and that the operator's book also has a filed row for is ONE account: the filed row stands for
  # it, so the unfiled one is left out of the list, the drill-down and the metrics (its revenue is counted once).
  defp without_mirrored(query, mount, operator_org_id) do
    mirrored =
      for org <- account_orgs(mount, operator_org_id, include_unfiled: false), ref = AccountRef.of(org), ref != org.id, do: ref

    Ash.Query.filter(query, not (is_nil(org_id) and id in ^mirrored))
  end

  # All tenant contacts (an `acct:` handle and a Membership of any role), PII-resolved on the tenant plane (CLEAR),
  # grouped by their account's tenant_org_id. The account linkage rides the User's non-PII
  # `handle` (seeded to `"acct:<tenant_org_id>"`) — every contact in the operator namespace
  # carries `org_id == operator_org_id`, so the per-ACCOUNT grouping cannot come from `org_id`;
  # the handle is the account back-reference (non-PII, an existing column, no tnt_field).
  defp admins_by_account(mount, scope) do
    member_ids = mount |> memberships(scope) |> MapSet.new(& &1.user_id)

    users_by_id(mount, scope)
    |> Map.values()
    |> Enum.filter(&MapSet.member?(member_ids, &1.id))
    |> Enum.reduce(%{}, fn user, acc ->
      case account_key(user.handle) do
        nil -> acc
        tid -> Map.update(acc, tid, [user], &[user | &1])
      end
    end)
  end

  @doc "Whether a user's `handle` marks a customer's contact (`\"acct:<tenant_org_id>\"`), not a person of the operator's own team."
  @spec contact_handle?(String.t() | nil) :: boolean()
  def contact_handle?(handle), do: is_binary(handle) and String.starts_with?(handle, "acct:")

  # A contact's handle encodes its account: `"acct:<tenant_org_id>"`.
  defp account_key("acct:" <> tid), do: AccountRef.key(tid)
  defp account_key(_), do: nil

  # A person removed from the operator's organisation is no contact of an account any more.
  defp memberships(mount, scope) do
    Mount.resource(mount, Membership)
    |> Ash.Query.filter(is_nil(status) or status != "removed")
    |> Ash.Query.ensure_selected([:role, :status, :user_id, :org_id])
    |> read_all!(scope: scope)
  end

  defp users_by_id(mount, scope) do
    Mount.resource(mount, User)
    |> Ash.Query.ensure_selected([:handle, :status, :full_name, :emails])
    |> read_all!(scope: scope)
    |> resolve_pii(mount, User, scope)
    |> Map.new(&{&1.id, &1})
  end

  # -- private: Billing ---------------------------------------------------------

  # Subscriptions with their monthly-price MRR + status. Customer PII resolved (tenant plane).
  defp subscriptions(mount, scope) do
    prices_by_plan = monthly_prices_by_plan(mount, scope)
    plans_by_id = plans_by_id(mount, scope)
    customers = customers(mount, scope)
    customers_by_id = Map.new(customers, &{&1.id, &1})

    Mount.resource(mount, Subscription)
    |> Ash.Query.ensure_selected([:status, :customer_id, :plan_id, :current_period_end])
    |> read_all!(scope: scope)
    |> oldest_first()
    |> Enum.map(fn sub ->
      mrr = if sub.status == :active, do: Map.get(prices_by_plan, sub.plan_id, 0), else: 0

      %{
        id: sub.id,
        status: sub.status,
        customer_id: sub.customer_id,
        plan_id: sub.plan_id,
        current_period_end: sub.current_period_end,
        __customer__: Map.get(customers_by_id, sub.customer_id),
        __plan__: Map.get(plans_by_id, sub.plan_id),
        __mrr_cents__: mrr
      }
    end)
  end

  defp subscriptions_by_customer(mount, scope) do
    subscriptions(mount, scope) |> Map.new(&{&1.customer_id, &1})
  end

  # Map each account's tenant_org_id -> its Billing.Customer (`Samen.Billing.Platform.tenant_of/1`).
  defp customers_by_account(mount, scope, _operator_org_id) do
    customers(mount, scope)
    |> Enum.reduce(%{}, fn cust, acc ->
      case Platform.tenant_of(cust) do
        nil -> acc
        tid -> Map.put(acc, AccountRef.key(tid), cust)
      end
    end)
  end

  defp customers(mount, scope) do
    customer = Mount.resource(mount, Customer)

    customer
    |> Ash.Query.ensure_selected([:billing_name, :billing_email, :status, :currency, Platform.link_field(customer)])
    |> read_all!(scope: scope)
    |> oldest_first()
    |> resolve_pii(mount, Customer, scope)
  end

  defp invoices(mount, scope) do
    customers_by_id = customers(mount, scope) |> Map.new(&{&1.id, &1})

    Mount.resource(mount, Invoice)
    |> Ash.Query.ensure_selected([:status, :amount_due_cents, :amount_paid_cents, :currency, :due_date, :paid_at, :customer_id])
    |> read_all!(scope: scope)
    |> oldest_first()
    |> Enum.map(fn inv ->
      inv
      |> Map.take([:id, :status, :amount_due_cents, :amount_paid_cents, :currency, :due_date, :paid_at, :customer_id])
      |> Map.put(:__customer__, Map.get(customers_by_id, inv.customer_id))
    end)
  end

  defp plans_by_id(mount, scope) do
    Mount.resource(mount, Plan)
    |> Ash.Query.ensure_selected([:name, :label, :interval])
    |> read_all!(scope: scope)
    |> Map.new(&{&1.id, &1})
  end

  # ADR-036 §4.5(3): unit_amount_cents was dropped by the H1 Money migration;
  # unit_amount is now the money_with_currency composite — extract minor units.
  defp monthly_prices_by_plan(mount, scope) do
    Mount.resource(mount, Price)
    |> Ash.Query.ensure_selected([:plan_id, :unit_amount, :interval, :active])
    |> Ash.Query.filter(interval == :monthly and active == true)
    |> read_all!(scope: scope)
    |> Map.new(&{&1.plan_id, Samen.Type.Money.cents(&1.unit_amount)})
  end

  # -- private: Support ---------------------------------------------------------

  # Per-account desk load: open (status open/pending) + SLA-breaching ticket counts —
  # the support factor's bounded inputs (ADR-019). One pass over the bounded read.
  defp ticket_counts_by_account(mount, scope) do
    Mount.resource(mount, Ticket)
    |> Ash.Query.ensure_selected([:status, :breached, :custom])
    |> read_all!(scope: scope)
    |> Enum.reduce(%{}, fn t, acc ->
      case get_in(t.custom || %{}, ["requester_org_id"]) do
        nil ->
          acc

        tid ->
          tid = AccountRef.key(tid)

          acc
          |> bump_count(tid, :open, t.status in [:open, :pending])
          |> bump_count(tid, :breaching, t.breached == true)
      end
    end)
  end

  defp bump_count(acc, _tid, _key, false), do: acc

  defp bump_count(acc, tid, key, true) do
    Map.update(acc, tid, %{open: 0, breaching: 0} |> Map.put(key, 1), &Map.update!(&1, key, fn n -> n + 1 end))
  end

  # Per-account DUNNING evidence (the billing factor's inputs — the incoherence fix,
  # AC-G17-2): count / amount / oldest-days-overdue of past-due invoices, grouped by
  # the invoice customer's tenant_org_id back-reference. Reuses the bounded
  # `invoices/2` read; day counts are computed HERE so the score stays clock-free.
  # `now` arrives from the caller (ONE reading per assembly — B9 carry B4-P2-1).
  defp past_due_by_account(mount, scope, now) do
    invoices(mount, scope)
    |> Enum.filter(&past_due?(&1, now))
    |> Enum.reduce(%{}, fn inv, acc ->
      case Platform.tenant_of(inv.__customer__) do
        nil ->
          acc

        tid ->
          days = div(max(DateTime.diff(now, inv.due_date), 0), 86_400)

          Map.update(
            acc,
            AccountRef.key(tid),
            %{count: 1, amount_cents: inv.amount_due_cents || 0, max_days_overdue: days},
            fn pd ->
              %{
                count: pd.count + 1,
                amount_cents: pd.amount_cents + (inv.amount_due_cents || 0),
                max_days_overdue: max(pd.max_days_overdue, days)
              }
            end
          )
      end
    end)
  end

  # -- private: Analytics (pae recency → the health :activity factor, G17b) ------

  # The account's product-activity RECENCY signal — the G17b wire-up that feeds the
  # health score's `:activity` factor (`Samen.Web.Operator.HealthScore.activity_factor/1`:
  # ≤7d → 1.0, ≤30d → 0.7, ≤90d → 0.35, else 0.1; absent → `:unknown`, weights
  # renormalize). For each tenant org, the WHOLE-DAYS age of its most-recent `pae`
  # (`Analytics.ProductEvent`, ADR-021) event vs the threaded `now` — a non-negative
  # integer, mapped by the account's `tenant_org_id` (the `pae` `org_id` IS the tenant
  # org). nil (→ `:unknown`) ONLY when the account has no `pae` events yet OR no
  # ProductEvent resource is wired — graceful, never a faked number.
  #
  # Resolved via the FRAMEWORK config seam (`Samen.Analytics.product_event_resource/0`),
  # NOT `Mount.resource/2`: the Analytics scope materializes in its OWN namespace
  # (`Demo.Analytics.ProductEvent`), decoupled from the operator's Identity mount — the
  # very seam the `track/1` emit + cross-tenant `AnalyticsReads` rollup use to reach
  # `pae` across scopes. Unconfigured (samen_web's own default) → the read is inert
  # (`%{}`), exactly the pre-G17b nil behaviour.
  #
  # BOUNDED BY CONSTRUCTION: asked for the accounts at hand, one row per org (`DISTINCT ON
  # (org_id)` via Ash `distinct/2` + `distinct_sort/2`, latest `occurred_at` first). Reads ONLY `[:org_id, :occurred_at]` — a token-blind timestamp, NO
  # PII (`pae` carries no subject identity column by construction; `pae_actor_ref` is
  # never touched). `authorize?: false` reads the operator's OWN book cross-account (the
  # same trusted non-PII grouping posture as `account_orgs/3` and the cross-tenant
  # `AnalyticsReads` rollup); the day count is computed HERE so the score stays
  # clock-free (one `now` per assembly — B9 carry B4-P2-1). A read FAILURE is not "no
  # events yet": it raises into the caller's `Guard.run`, so the account list says it could not load
  # rather than scoring every account's activity factor as `:unknown`.
  defp activity_by_account(refs, now) do
    case Samen.Suites.on?(:analytics) && Samen.Analytics.product_event_resource() do
      none when none in [nil, false] -> %{}
      resource -> refs |> Enum.map(&AccountRef.uuid/1) |> Enum.reject(&is_nil/1) |> Enum.chunk_every(@walk_page) |> Enum.reduce(%{}, &latest_activity_days(resource, &1, now, &2))
    end
  end

  defp latest_activity_days(resource, refs, now, known) do
    resource
    |> Ash.Query.filter(org_id in ^refs)
    # `select/2`, not `ensure_selected/2` (verifier R-wording): ensure_selected ADDS to the
    # default select, so the "only these columns" claim held by resource shape, not by the
    # query; the RESTRICTING select/2 (the digest.ex `unread_recipients` form) makes it
    # structural — nothing beyond these two columns transfers.
    |> Ash.Query.select([:org_id, :occurred_at])
    |> Ash.Query.distinct([:org_id])
    |> Ash.Query.distinct_sort(occurred_at: :desc)
    |> Ash.Query.limit(length(refs))
    # authz-scope: operator-plane cross-tenant activity rollup — org-less BY DESIGN (one row
    # per org via distinct, for the accounts named, RESTRICTED by select/2 to token-blind
    # [:org_id, :occurred_at] only, NO PII); the S15 escapee, now justified at the read site
    |> Ash.read!(authorize?: false)
    |> Enum.reduce(known, fn ev, acc ->
      case ev.occurred_at do
        %DateTime{} = at -> Map.put(acc, ev.org_id, activity_days(at, now))
        _ -> acc
      end
    end)
  end

  # Whole days between an event timestamp and `now` — non-negative (a future-stamped
  # row clamps to 0, never a negative age), the exact shape the score's activity bands
  # expect.
  defp activity_days(occurred_at, now) do
    div(max(DateTime.diff(now, occurred_at), 0), 86_400)
  end

  defp agents_by_id(mount, scope) do
    Mount.resource(mount, Agent)
    |> Ash.Query.ensure_selected([:handle, :status, :role, :full_name, :email])
    |> read_all!(scope: scope)
    |> resolve_pii(mount, Agent, scope)
    |> Map.new(&{&1.id, &1})
  end

  # ticket_id -> agent_id, via the first agent-authored message on the ticket's conversation.
  defp agent_by_ticket(mount, scope) do
    convs_by_ticket =
      Mount.resource(mount, Conversation)
      |> Ash.Query.ensure_selected([:ticket_id])
      |> read_all!(scope: scope)
      |> Map.new(&{&1.id, &1.ticket_id})

    Mount.resource(mount, Message)
    |> Ash.Query.ensure_selected([:conversation_id, :agent_id, :sender_type])
    |> read_all!(scope: scope)
    |> oldest_first()
    |> Enum.reduce(%{}, fn msg, acc ->
      ticket_id = Map.get(convs_by_ticket, msg.conversation_id)

      if ticket_id && msg.agent_id && not Map.has_key?(acc, ticket_id) do
        Map.put(acc, ticket_id, msg.agent_id)
      else
        acc
      end
    end)
  end

  # -- private: shared ----------------------------------------------------------

  # Every row of `query`, read in keyset pages of `@walk_page` on `id` (the page bounds a read, not the set). The
  # caller orders the result in memory where order matters: the walk itself is ordered by `id`.
  defp read_all!(query, read_opts) do
    page_size = walk_page()

    Stream.unfold(:start, fn
      :done ->
        nil

      cursor ->
        page =
          query
          |> then(&if(cursor == :start, do: &1, else: Ash.Query.filter(&1, id > ^cursor)))
          |> Ash.Query.sort(id: :asc)
          |> Ash.Query.limit(page_size)
          |> Ash.read!(read_opts)

        case page do
          [] -> nil
          rows -> {rows, if(length(rows) < page_size, do: :done, else: List.last(rows).id)}
        end
    end)
    |> Enum.concat()
  end

  # Oldest first by insertion instant (a stable sort over the id-ordered walk, so ties keep id order).
  defp oldest_first(rows), do: Enum.sort_by(rows, &time_key(&1.inserted_at))

  defp time_key(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp time_key(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> time_key()
  defp time_key(_), do: 0

  defp resolve_pii(records, mount, name, scope) do
    Samen.Api.PiiResolution.resolve(
      records,
      Mount.resource(mount, name),
      actor_of(scope),
      repo: mount.repo
    )
  rescue
    e ->
      # Fail-CLOSED (records stay masked/unresolved, never guessed) but not silent: the failure is
      # reported by name + exception module like any other read failure.
      Guard.report(:operator_resolve_pii, scope, e)
      records
  end

  defp actor_of(%Samen.Scope{actor: actor}), do: actor
  defp actor_of(actor) when is_map(actor), do: actor
  defp actor_of(_), do: %{}

  defp past_due?(%{status: status, due_date: %DateTime{} = due}, now)
       when status in [:open, :draft],
       do: DateTime.compare(due, now) == :lt

  defp past_due?(_, _), do: false

  # NOTE (WS-B / B4): the old single-pill `health/1` (subscription status → pill,
  # ADR-010 §4a minimal-viable) is GONE — it ignored past-due invoices (the
  # gate-flagged health/dunning incoherence). `__health__` is now the composite
  # `Samen.Web.Operator.HealthScore` breakdown (ADR-019), whose billing factor is
  # dunning-aware by construction.
end
