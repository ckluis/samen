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
  the org-scoped `Samen.Web.Reads.page!/3` — both BOUNDED BY CONSTRUCTION). What a row is joined to is read for the
  rows at hand: a page of 25 accounts reads the customers, contacts and tickets of those 25. A number over the
  whole book (the headers) is one grouped statement (`Samen.Web.Operator.AccountStats`, `Samen.Web.Reads.Grouped`). The write side exposes ONLY
  domain-defined actions: the Org anchor create (account provisioning — always-authorized
  by the identity blueprint's bootstrap policy) and the desk `Ticket` create/destroy
  (member-gated). No account-org destroy is offered — see the write-side section note.

  Setting: `config :samen_web, :operator_walk_page, n` (positive integer, default 200) is the page size of the reads that list the whole
  book (`accounts/3`, `account_names/2`, `desk/2`); invalid values are ignored.
  """

  require Ash.Expr
  require Ash.Query

  alias Samen.Billing.Platform
  alias Samen.Identity.AccountRef
  alias Samen.Web.Billing.Reads, as: Billing
  alias Samen.Web.Mount
  alias Samen.Web.Operator.{AccountStats, HealthScore}
  alias Samen.Web.Reads.{Grouped, Guard}
  alias Samen.Web.Support.Reads, as: Support

  # A3 read-bounding (WS-A design §1.1 "read! elimination"): the most rows of one kind that a drill-down page shows. A
  # page that leaves some out says so.
  @lookup_limit 200

  # The page size of `read_all!/2`'s keyset walk. It bounds each READ, never the set read: the walk goes to its end, so a book with
  # more than one page of tenants is listed in full.
  @walk_page 200

  # Config seam (`:operator_walk_page`): a test that proves the walk goes past its first page shrinks the page instead of
  # seeding 200+ tenants (tens of thousands of sequential database round trips, each one slow on a busy machine).
  defp walk_page, do: walk_page_size(Application.get_env(:samen_web, :operator_walk_page))

  @doc false
  # Setting `config :samen_web, :operator_walk_page, n` (a positive integer) sets the page size of the operator's keyset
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

  It reads the whole book. A page shows `accounts_page/3`, and its header `account_metrics_result/3`.
  """
  def accounts(mount, scope, operator_org_id),
    do: mount |> accounts_result(scope, operator_org_id) |> Guard.value([])

  @doc """
  `[{tenant_org_id, name}]` for every account org filed under `operator_org_id` — the Org rows ALONE, none of the
  billing/desk/activity joins `accounts/3` assembles. For navigation chrome (the org switcher of the tenant plane),
  which needs only names: a failed billing/desk/activity join must not hide it. It lists the filed book only; the
  organisations people signed up are the console's list. `opts` are those of `Samen.Identity.AccountRef.asked/2`. Raises on a failed Org read (the caller reports).
  """
  @spec account_names(Mount.t(), String.t(), keyword()) :: [{String.t(), String.t()}]
  def account_names(mount, operator_org_id, opts \\ []) do
    query = mount |> account_query(operator_org_id, include_unfiled: false) |> AccountRef.asked(opts)

    if limit = opts[:limit] do
      # authz-scope: `account_query/3` filters by the operator's `org_id`, and `Org` holds no PII
      query |> Ash.Query.limit(limit) |> Ash.read!(authorize?: false) |> AccountRef.directory()
    else
      query |> Ash.Query.unset(:sort) |> read_all!(authorize?: false) |> Enum.sort_by(& &1.name) |> AccountRef.directory()
    end
  end

  @doc """
  `accounts/3` that can say it failed: `{:ok, rows}` (an empty list is an honest empty book) or
  `{:error, :unavailable}`. EVERY join read is part of the one guarded read, so a failed
  billing/desk/activity join fails the whole assembly instead of scoring accounts on a missing
  input (a missing past-due map reads as "nothing overdue", a missing activity map as "unknown").
  """
  def accounts_result(mount, scope, operator_org_id) do
    Guard.run(:operator_accounts, scope, fn ->
      now = DateTime.utc_now()

      mount
      |> account_orgs(operator_org_id, include_unfiled: true)
      |> Enum.chunk_every(@walk_page)
      |> Enum.flat_map(&account_rows(mount, scope, &1, now))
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
              filter_fields: [:name],
              count: true
            )

          %{page | items: account_rows(mount, scope, page.items, DateTime.utc_now())}
        end)
    end
  end

  defp account_rows(_mount, _scope, [], _now), do: []

  defp account_rows(mount, scope, orgs, now) do
    joins = account_joins(mount, scope, orgs, now)
    Enum.map(orgs, &account_row(&1, joins))
  end

  # The join maps for the accounts `orgs`, at most `@walk_page` of them: contacts, customer, subscription, open desk tickets.
  # Each underlying read asks for these accounts and is OrgScope'd. `now` is the ONE
  # clock reading for the whole assembly (B9 carry B4-P2-1): every past-due
  # determination downstream of these joins derives from it, so the evidence flag and
  # the score can never straddle a due-date crossing between two `utc_now` calls.
  defp account_joins(mount, scope, orgs, now) do
    refs = orgs |> Enum.map(&AccountRef.of/1) |> Enum.uniq()
    customers = customers_of(mount, scope, refs)
    # the newest customer of an account is the one its row shows
    customers_by_account = Map.new(customers, &{AccountRef.key(Platform.tenant_of(&1)), &1})

    %{
      admins_by_account: admins_by_account(mount, scope, refs),
      subs_by_customer: subscriptions_by_customer(mount, scope, customers_by_account),
      customers_by_account: customers_by_account,
      tickets_by_account: ticket_counts_by_account(mount, scope, refs),
      past_due_by_account: past_due_by_account(mount, scope, customers, now),
      activity_by_account: activity_by_account(refs, now)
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
  The numbers of platform billing (ADR-010 §4b), scoped to the operator org: `%{mrr_cents:, active_subs:, subscriptions:, invoices:,
  past_due_cents:, past_due:}`, where the last and the two middle ones are counts. The platform's MRR is computed by the function
  the tenant's own billing page uses (`Samen.Web.Billing.Reads.mrr_cents/3`). Each is a count or a sum in SQL; the lists beside them are
  `billing_subscriptions_page/3` and `billing_invoices_page/3`.
  """
  def platform_billing(mount, scope) do
    mount
    |> platform_billing_result(scope)
    |> Guard.value(%{subscriptions: 0, invoices: 0, past_due: 0, mrr_cents: 0, past_due_cents: 0, active_subs: 0})
  end

  @doc """
  `platform_billing/2` that can say it failed: `{:ok, map}` or `{:error, :unavailable}`. The screen
  renders the error state, never `$0` MRR over an empty subscription list.
  """
  def platform_billing_result(mount, scope) do
    Guard.run(:operator_platform_billing, scope, fn ->
      active = mount |> Mount.resource(Subscription) |> Ash.Query.filter(status == :active)
      [past_due] = mount |> past_due_invoices(DateTime.utc_now()) |> Grouped.rows!([], [count: :count, cents: {:sum, :amount_due_cents}], scope: scope)

      %{
        mrr_cents: Billing.mrr_cents(mount, scope, active),
        active_subs: Ash.count!(active, scope: scope),
        subscriptions: mount |> Mount.resource(Subscription) |> Ash.count!(scope: scope),
        invoices: mount |> Mount.resource(Invoice) |> Ash.count!(scope: scope),
        past_due: past_due.count,
        past_due_cents: past_due.cents
      }
    end)
  end

  @doc """
  One keyset page of the tenants' subscriptions to the SaaS, each with its customer (PII CLEAR: the SaaS's own) and plan. Only an
  active one has an amount.
  """
  def billing_subscriptions_page(mount, scope, state) do
    page = Billing.subscriptions_page(mount, scope, state)

    Guard.page(:operator_billing_subscriptions_page, scope, state, fn ->
      monthly = Billing.monthly_cents_by_plan(mount, scope, Enum.map(page.items, & &1.plan_id))
      %{page | items: Enum.map(page.items, &Map.put(&1, :__mrr_cents__, if(&1.status == :active, do: Map.get(monthly, &1.plan_id, 0), else: 0)))}
    end)
  end

  @doc "One keyset page of the invoices the SaaS issues tenants, each with its customer and whether it is past due (`:__past_due__`)."
  def billing_invoices_page(mount, scope, state) do
    now = DateTime.utc_now()
    page = Billing.invoices_page(mount, scope, state)
    %{page | items: Enum.map(page.items, &Map.put(&1, :__past_due__, past_due?(&1, now)))}
  end

  @doc """
  The SaaS help desk (ADR-010 §4c): the operator `Support.Ticket` rows tenants filed WITH the
  SaaS, each joined to its requester (a tenant-admin `Identity.User`, PII CLEAR) and its
  handling agent (a SaaS `Support.Agent`, PII CLEAR — both are the SaaS's own). SLA/priority
  ride the Ticket columns. Returns a list of ticket maps: the whole desk. A page shows `desk_page/3`.
  """
  def desk(mount, scope), do: mount |> desk_result(scope) |> Guard.value([])

  @doc "`desk/2` that can say it failed: `{:ok, rows}` or `{:error, :unavailable}`."
  def desk_result(mount, scope) do
    Guard.run(:operator_desk, scope, fn ->
      tickets =
        Mount.resource(mount, Ticket)
        |> Ash.Query.ensure_selected([:subject, :status, :priority, :sla_breach_at, :breached, :custom, :inserted_at])
        |> read_all!(scope: scope)
        |> oldest_first()

      tickets |> Enum.chunk_every(@walk_page) |> Enum.flat_map(&desk_rows(mount, scope, &1))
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
        |> Ash.Query.ensure_selected([:subject, :status, :priority, :sla_breach_at, :breached, :custom, :inserted_at])
        |> Samen.Web.Reads.page!(state, scope: scope, filter_fields: [:subject], count: true)

      %{page | items: desk_rows(mount, scope, page.items)}
    end)
  end

  defp desk_rows(_mount, _scope, []), do: []

  defp desk_rows(mount, scope, tickets) do
    joins = desk_joins(mount, scope, tickets)
    Enum.map(tickets, &desk_row(&1, joins))
  end

  # What the rows of these tickets show: who asked, the agent who answered first, the tags.
  defp desk_joins(mount, scope, tickets) do
    agent_by_ticket = Support.first_agent_by_ticket(mount, scope, Enum.map(tickets, & &1.id))

    %{
      users_by_id: users_by_id(mount, scope, Enum.map(tickets, &AccountRef.uuid((&1.custom || %{})["requester_user_id"]))),
      agents_by_id: Support.agents_by_id(mount, scope, Map.values(agent_by_ticket)),
      agent_by_ticket: agent_by_ticket,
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
    requester_user_id = AccountRef.uuid((ticket.custom || %{})["requester_user_id"])
    requester_org_id = get_in(ticket.custom || %{}, ["requester_org_id"])

    %{
      id: ticket.id,
      subject: ticket.subject,
      status: ticket.status,
      priority: ticket.priority,
      inserted_at: ticket.inserted_at,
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
        [row] = desk_rows(mount, scope, [ticket])

        row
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
    threads =
      Mount.resource(mount, Conversation)
      |> Ash.Query.ensure_selected([:channel, :status, :subject, :ticket_id])
      |> Ash.Query.filter(ticket_id == ^ticket_id)
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.Query.limit(@lookup_limit)
      |> Ash.read!(scope: scope)
      |> Enum.map(&{&1, messages_for_conversation(mount, scope, &1.id)})

    agents = Support.agents_by_id(mount, scope, for({_conv, {messages, _}} <- threads, message <- messages, do: message.agent_id))

    for {conv, {messages, truncated?}} <- threads do
      %{
        id: conv.id,
        channel: conv.channel,
        status: conv.status,
        subject: conv.subject,
        messages: Enum.map(messages, &thread_message(&1, agents)),
        earlier_hidden: truncated?
      }
    end
  end

  defp thread_message(message, agents) do
    %{
      id: message.id,
      sender_type: message.sender_type,
      message_type: message.message_type,
      body: message.body,
      created_via: message.created_via,
      __agent__: message.agent_id && Map.get(agents, message.agent_id)
    }
  end

  # Messages on ONE conversation, oldest first, `body` resolved through PiiResolution on the
  # scope's plane — CLEAR on the operator's own tenant plane, `%Masked{}` (→ ••••) on an
  # operator-plane mount. NEVER unwraps.
  defp messages_for_conversation(mount, scope, conversation_id) do
    {rows, truncated?} =
      Mount.resource(mount, Message)
      |> Ash.Query.ensure_selected([:sender_type, :message_type, :agent_id, :conversation_id, :body, :created_via])
      |> Ash.Query.filter(conversation_id == ^conversation_id)
      |> Samen.Web.Reads.newest_window(@lookup_limit, scope: scope)

    {resolve_pii(rows, mount, Message, scope), truncated?}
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
          # text: stored on the ticket, for everybody who reads it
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

  The numbers are those of `accounts/3`, account by account, and no account is read for them: one SQL statement groups the book by
  what the health score depends on (`Samen.Web.Operator.AccountStats`), and each group is scored once.
  """
  def account_metrics_result(mount, scope, operator_org_id) do
    Guard.run(:operator_accounts, scope, fn ->
      groups =
        mount
        |> account_query(operator_org_id, include_unfiled: true)
        |> AccountStats.groups!(mount, scope, DateTime.utc_now())
        |> Enum.map(&{&1.accounts, &1.mrr_cents, HealthScore.score(&1).band})

      %{
        accounts: groups |> Enum.map(&elem(&1, 0)) |> Enum.sum(),
        active: Enum.sum(for {accounts, _, :healthy} <- groups, do: accounts),
        at_risk: Enum.sum(for {accounts, _, band} when band in [:at_risk, :critical] <- groups, do: accounts),
        mrr_cents: groups |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      }
    end)
  end

  @doc """
  Assemble ONE account's drill-down (WS-B / B4, AC-G17-4): the scored account row
  (`%HealthScore.HealthBreakdown{}` on `__health__`), its `mov` movement timeline,
  its desk tickets, and its invoices — the linked evidence behind each factor.

  Every read is the EXISTING governed path: the account `Org` row is the same trusted
  non-PII grouping read as `account_orgs/3` (the console's account filter +
  `limit(1)`); the `mov` timeline is an OrgScope'd, explicitly-bounded Ash read of
  token-blind columns; tickets/invoices are those of this account, asked for in SQL, the newest
  #{@lookup_limit} of each (requester PII resolves through `PiiResolution` per plane — CLEAR on the
  operator's own tenant plane, `••••` on any odd operator-plane mount, AC-G17-5).

  ONE clock reading (B9 carry B4-P2-1): `now` is captured once here and threaded to
  every past-due determination — the score's dunning evidence AND each invoice's
  rendered `__past_due__` flag derive from the SAME instant, so a due date crossing
  "now" mid-assembly can never desync the flag from the score. The LiveView renders
  `__past_due__` verbatim and NEVER reads a clock.

  Returns `%{account:, movements:, tickets:, invoices:, more: %{movements:, tickets:, invoices:}}` (`more`: whether older
  ones were left out) or `nil` (unknown account / read error) — the LiveView renders "not found", never a crash.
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
        [row] = account_rows(mount, scope, [org], now)
        customer_id = row.__customer__ && row.__customer__.id
        {movements, more_movements?} = movements_for_customer(mount, scope, customer_id)
        {tickets, more_tickets?} = tickets_of_account(mount, scope, row.tenant_org_id)
        {invoices, more_invoices?} = invoices_of_customer(mount, scope, customer_id)

        %{
          account: row,
          movements: movements,
          tickets: tickets,
          invoices: Enum.map(invoices, &Map.put(&1, :__past_due__, past_due?(&1, now))),
          more: %{movements: more_movements?, tickets: more_tickets?, invoices: more_invoices?}
        }
    end
  end

  @doc "The one account row `account_org_id` of the console, as `account_detail_result/5` finds it, or `nil`."
  @spec account_org(Mount.t(), String.t(), String.t()) :: {:ok, struct() | nil} | {:error, term()}
  def account_org(mount, operator_org_id, account_org_id), do: Guard.run(:operator_account_org, nil, fn -> find_account_org(mount, operator_org_id, account_org_id) end)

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
  defp movements_for_customer(_mount, _scope, nil), do: {[], false}

  defp movements_for_customer(mount, scope, customer_id) do
    rows =
      Mount.resource(mount, SubscriptionEvent)
      |> Ash.Query.ensure_selected([:kind, :mrr_delta_cents, :mrr_before_cents, :mrr_after_cents, :occurred_at, :customer_id])
      |> Ash.Query.filter(customer_id == ^customer_id)
      # T121: `id` belt makes this a STRICT TOTAL ORDER (not merely deterministic-in-
      # practice) — two mov rows sharing an `occurred_at` instant resolve to ONE defined
      # order regardless of timestamp precision, mirroring the ledger read's tiebreak.
      |> Ash.Query.sort(occurred_at: :desc, id: :desc)
      |> Ash.Query.limit(@lookup_limit + 1)
      |> Ash.read!(scope: scope)

    {Enum.take(rows, @lookup_limit), length(rows) > @lookup_limit}
  end

  # The tickets this account filed, oldest first, the newest `@lookup_limit` of them.
  defp tickets_of_account(mount, scope, ref) do
    {tickets, more?} =
      mount
      |> Mount.resource(Ticket)
      |> Ash.Query.ensure_selected([:subject, :status, :priority, :sla_breach_at, :breached, :custom])
      |> asked_by([ref])
      |> Samen.Web.Reads.newest_window(@lookup_limit, scope: scope)

    {desk_rows(mount, scope, tickets), more?}
  end

  defp invoices_of_customer(_mount, _scope, nil), do: {[], false}

  defp invoices_of_customer(mount, scope, customer_id) do
    mount
    |> Mount.resource(Invoice)
    |> Ash.Query.ensure_selected([:status, :amount_due_cents, :amount_paid_cents, :currency, :due_date, :paid_at, :customer_id])
    |> Ash.Query.filter(customer_id == ^customer_id)
    |> Samen.Web.Reads.newest_window(@lookup_limit, scope: scope)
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
  # it, so the unfiled one is left out of the list, the drill-down and the metrics (its revenue is counted once). The comparison in
  # the database is `AccountRef.of/1` for a slug that names a tenant.
  defp without_mirrored(query, mount, operator_org_id) do
    filed_for_it =
      Ash.Expr.expr(org_id == ^operator_org_id and id != ^operator_org_id and fragment("lower(btrim(?)) = ?::text", slug, parent(id)))

    # `exists(Org, …)`, with a module that the mount names
    has_a_filed_row = %Ash.Query.Exists{related?: false, resource: Mount.resource(mount, Org), path: [], at_path: [], expr: filed_for_it}
    Ash.Query.filter(query, not (is_nil(org_id) and ^has_a_filed_row))
  end

  # The contacts of the accounts `refs` (an `acct:` handle and a Membership of any role), PII-resolved on the tenant plane (CLEAR),
  # grouped by their account's tenant_org_id. The account linkage rides the User's non-PII
  # `handle` (seeded to `"acct:<tenant_org_id>"`) — every contact in the operator namespace
  # carries `org_id == operator_org_id`, so the per-ACCOUNT grouping cannot come from `org_id`;
  # the handle is the account back-reference (non-PII, an existing column, no tnt_field).
  defp admins_by_account(mount, scope, refs) do
    contacts =
      mount
      |> user_query()
      |> Ash.Query.filter(fragment("? LIKE 'acct:%' AND lower(btrim(substr(?, 6))) = ANY(?)", handle, handle, ^refs))
      |> Samen.Web.Reads.all!(scope: scope)

    member_ids = mount |> member_ids(scope, Enum.map(contacts, & &1.id)) |> MapSet.new()

    contacts
    |> Enum.filter(&MapSet.member?(member_ids, &1.id))
    |> resolve_pii(mount, User, scope)
    |> Enum.group_by(&account_key(&1.handle))
  end

  @doc "Whether a user's `handle` marks a customer's contact (`\"acct:<tenant_org_id>\"`), not a person of the operator's own team."
  @spec contact_handle?(String.t() | nil) :: boolean()
  def contact_handle?(handle), do: is_binary(handle) and String.starts_with?(handle, "acct:")

  # A contact's handle encodes its account: `"acct:<tenant_org_id>"`.
  defp account_key("acct:" <> tid), do: AccountRef.key(tid)
  defp account_key(_), do: nil

  # Which of these people are members. A person removed from the operator's organisation is no contact of an account any more.
  defp member_ids(_mount, _scope, []), do: []

  defp member_ids(mount, scope, user_ids) do
    mount
    |> Mount.resource(Membership)
    |> Ash.Query.filter(user_id in ^user_ids and (is_nil(status) or status != "removed"))
    |> Grouped.rows!([:user_id], [], scope: scope, limit: :all)
    |> Enum.map(& &1.user_id)
  end

  defp user_query(mount), do: mount |> Mount.resource(User) |> Ash.Query.ensure_selected([:handle, :status, :full_name, :emails])

  defp users_by_id(mount, scope, ids) do
    mount
    |> user_query()
    |> Samen.Web.Reads.by_ids!(ids, scope: scope)
    |> Map.values()
    |> resolve_pii(mount, User, scope)
    |> Map.new(&{&1.id, &1})
  end

  # -- private: Billing ---------------------------------------------------------

  # The customers that stand for the tenants `refs` (`Samen.Billing.Platform.of_tenants/2`), oldest first, PII resolved.
  defp customers_of(mount, scope, refs) do
    customer = Mount.resource(mount, Customer)

    customer
    |> Ash.Query.ensure_selected([:billing_name, :billing_email, :status, :currency, :inserted_at, Platform.link_field(customer)])
    |> Platform.of_tenants(refs)
    |> Samen.Web.Reads.all!(scope: scope)
    |> oldest_first()
    |> resolve_pii(mount, Customer, scope)
  end

  # customer id → its newest subscription, with the plan and the monthly amount (only an active one has one)
  defp subscriptions_by_customer(mount, scope, customers_by_account) do
    customer_by_id = Map.new(customers_by_account, fn {_ref, customer} -> {customer.id, customer} end)

    subscriptions =
      mount
      |> Mount.resource(Subscription)
      |> Ash.Query.ensure_selected([:status, :customer_id, :plan_id, :current_period_end, :inserted_at])
      |> Ash.Query.filter(customer_id in ^Map.keys(customer_by_id))
      |> Samen.Web.Reads.all!(scope: scope)
      |> oldest_first()
      |> Map.new(&{&1.customer_id, &1})

    plan_ids = subscriptions |> Map.values() |> Enum.map(& &1.plan_id)
    plans = mount |> Mount.resource(Plan) |> Ash.Query.ensure_selected([:name, :label, :interval]) |> Samen.Web.Reads.by_ids!(plan_ids, scope: scope)
    monthly = Billing.monthly_cents_by_plan(mount, scope, plan_ids)

    Map.new(subscriptions, fn {customer_id, sub} ->
      {customer_id,
       %{
         id: sub.id,
         status: sub.status,
         customer_id: customer_id,
         plan_id: sub.plan_id,
         current_period_end: sub.current_period_end,
         __customer__: Map.get(customer_by_id, customer_id),
         __plan__: Map.get(plans, sub.plan_id),
         __mrr_cents__: if(sub.status == :active, do: Map.get(monthly, sub.plan_id, 0), else: 0)
       }}
    end)
  end

  # -- private: Support ---------------------------------------------------------

  # The tickets that the tenants `refs` filed: the reference is a custom field of the ticket.
  defp asked_by(query, refs),
    do: Ash.Query.filter(query, fragment("lower(btrim(?)) = ANY(?)", get_path(custom, ["requester_org_id"]), ^refs))

  # Per-account desk load: open (status open/pending) + SLA-breaching ticket counts —
  # the support factor's bounded inputs (ADR-019).
  defp ticket_counts_by_account(mount, scope, refs) do
    mount
    |> Mount.resource(Ticket)
    |> Ash.Query.filter(status in [:open, :pending] or breached == true)
    |> asked_by(refs)
    |> Grouped.rows!([{:ref, {:text_in, :custom, "requester_org_id"}}, :status, :breached], [count: :count], scope: scope, limit: :all)
    |> Enum.reduce(%{}, fn row, acc ->
      open = if row.status in [:open, :pending], do: row.count, else: 0
      breaching = if row.breached, do: row.count, else: 0
      Map.update(acc, AccountRef.key(row.ref), %{open: open, breaching: breaching}, &%{open: &1.open + open, breaching: &1.breaching + breaching})
    end)
  end

  # Per-account DUNNING evidence (the billing factor's inputs — the incoherence fix,
  # AC-G17-2): count / amount / oldest-days-overdue of past-due invoices, grouped by
  # the invoice customer's tenant_org_id back-reference; an account's older customers count too. Day counts are computed HERE so
  # the score stays clock-free. `now` arrives from the caller (ONE reading per assembly — B9 carry B4-P2-1).
  defp past_due_by_account(mount, scope, customers, now) do
    ref_by_customer = Map.new(customers, &{&1.id, AccountRef.key(Platform.tenant_of(&1))})

    mount
    |> past_due_invoices(now)
    |> Ash.Query.filter(customer_id in ^Map.keys(ref_by_customer))
    |> Grouped.rows!([:customer_id], [count: :count, amount_cents: {:sum, :amount_due_cents}, oldest: {:min, :due_date}], scope: scope, limit: :all)
    |> Enum.reduce(%{}, fn row, acc ->
      past_due = %{count: row.count, amount_cents: row.amount_cents, max_days_overdue: activity_days(row.oldest, now)}

      Map.update(acc, ref_by_customer[row.customer_id], past_due, fn known ->
        %{
          count: known.count + past_due.count,
          amount_cents: known.amount_cents + past_due.amount_cents,
          max_days_overdue: max(known.max_days_overdue, past_due.max_days_overdue)
        }
      end)
    end)
  end

  # `past_due?/2` as a query
  defp past_due_invoices(mount, now),
    do: mount |> Mount.resource(Invoice) |> Ash.Query.filter(status in [:open, :draft] and due_date < ^now)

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
  # BOUNDED BY CONSTRUCTION: asked for the accounts at hand, and the newest event of each is one lookup in the index (org, occurred_at):
  # `Samen.Web.Operator.AccountStats.last_events!/2` reads ONLY the org and the time, NO
  # PII (`pae` carries no subject identity column by construction; `pae_actor_ref` is
  # never touched). The day count is computed HERE so the score stays
  # clock-free (one `now` per assembly — B9 carry B4-P2-1). A read FAILURE is not "no
  # events yet": it raises into the caller's `Guard.run`, so the account list says it could not load
  # rather than scoring every account's activity factor as `:unknown`.
  defp activity_by_account(refs, now),
    do: refs |> Enum.map(&AccountRef.uuid/1) |> Enum.reject(&is_nil/1) |> AccountStats.last_events!() |> Map.new(fn {ref, at} -> {ref, activity_days(at, now)} end)

  # Whole days between a time (of an event, of a due date) and `now` — non-negative (a future-stamped
  # row clamps to 0, never a negative age), the exact shape the score's activity bands
  # expect.
  defp activity_days(occurred_at, now) do
    div(max(DateTime.diff(now, occurred_at), 0), 86_400)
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
