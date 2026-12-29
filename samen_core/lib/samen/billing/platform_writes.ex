defmodule Samen.Billing.PlatformWrites do
  @moduledoc """
  What the operator of an app changes about the money of one organization: another plan for its subscription, and money back for a paid
  invoice. Both are asked of the payment provider (`Samen.Billing.Provider`, `config :samen_core, :billing_provider`).

  Nothing here writes a subscription, an invoice or an entitlement. The provider decides, and its events change the operator's rows
  (`Samen.Billing.Reconciler`), as they do for every other change. Without a configured provider the answer is `{:error, :not_configured}`, and an adapter
  that cannot give money back answers `{:error, :not_implemented}`: nothing is done and nothing is said to be done.

  Each question writes two audit rows with the organization as subject and the operator person as actor: one before the provider is asked, so a call whose
  answer is lost leaves a trace, and one with the answer: done, refused, pending (the money is still under way) or unknown. Without the first there is no
  call.

  A refund whose outcome is unknown stays the same question. The first audit row holds the key it was asked under, so the same amount of the same invoice is
  asked again under that key, from any page and at any time, and another amount waits until the outcome is known. The provider gives money back once for a key.

  The caller has established that the person may do this (`Samen.Web.Operator.AccountActions`).
  """

  require Ash.Query

  import Ecto.Query, only: [from: 2]

  alias Samen.AuditEvent
  alias Samen.Billing.Platform
  alias Samen.Observability.Failure
  alias Samen.Scopes.Identity.Audit

  @plan_change %{
    asked: "auth.account_plan_change_asked",
    done: "auth.account_plan_change_done",
    refused: "auth.account_plan_change_refused",
    unknown: "auth.account_plan_change_unknown"
  }
  @refund %{
    asked: "auth.account_refund_asked",
    done: "auth.account_refund_done",
    pending: "auth.account_refund_pending",
    refused: "auth.account_refund_refused",
    unknown: "auth.account_refund_unknown"
  }

  @type who :: %{actor_id: String.t(), reason: String.t()}

  @doc """
  Move the live subscription of `tenant_org_id` to the plan `plan_id` of the operator. The provider settles the rest of the period (`create_prorations`).
  `{:error, :not_configured | :no_subscription | :not_for_sale | :same_plan | :refused | :outcome_unknown}`.
  """
  @spec change_plan(Platform.platform(), String.t(), String.t(), who()) :: {:ok, :done | :pending} | {:error, term()}
  def change_plan(platform, tenant_org_id, plan_id, who) do
    with {:ok, provider, config} <- provider(),
         {:ok, held} <- Platform.subscription(platform, tenant_org_id),
         {:ok, ref} <- subscription_ref(held),
         {:ok, plans} <- Platform.plans(platform),
         {:ok, entry} <- for_sale(plans, plan_id),
         :ok <- if(held.plan && held.plan.id == entry.plan.id, do: {:error, :same_plan}, else: :ok) do
      row = row(platform, tenant_org_id, who, @plan_change, "plan=#{entry.plan.id}")

      with {:ok, _} <- row.(:asked, ""),
           do: answered(row, false, provider.change_subscription(ref, %{price_ref: entry.price.provider_price_ref, proration_behavior: "create_prorations"}, config))
    end
  end

  defp subscription_ref(%{live?: true, subscription: %{provider_subscription_ref: ref}}) when is_binary(ref) and ref != "", do: {:ok, ref}
  defp subscription_ref(_held), do: {:error, :no_subscription}

  defp for_sale(plans, plan_id) do
    entry = Enum.find(plans, &(&1.plan.id == plan_id))
    if entry && Platform.for_sale?(entry), do: {:ok, entry}, else: {:error, :not_for_sale}
  end

  @doc "The paid invoices of `tenant_org_id` that the provider knows, the newest first: at most `limit`."
  @spec refundable(Platform.platform(), String.t(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def refundable(platform, tenant_org_id, limit \\ 24) do
    with {:ok, query} <- invoices(platform, tenant_org_id),
         # authz-scope: `invoices/2` filters by the operator's organization and the customers of the one asked for
         do: query |> Ash.Query.sort(paid_at: :desc_nils_last, id: :desc) |> Ash.Query.limit(limit) |> Ash.read(authorize?: false)
  end

  @doc """
  Give money back for the invoice `invoice_id` of `tenant_org_id`: `amount_cents`, or `nil` for all of it. `form` is one word per page, so a form that is
  sent twice gives money back once.

  `{:ok, :done}`, or `{:ok, :pending}` while the money is under way. `{:error, :not_configured | :not_implemented | :not_refundable | :invalid_amount}`;
  `:refused`, the provider said no (it knows what was given back before, and refuses more than was paid); `:not_asked`, the provider was not asked for it;
  `:unanswered`, an earlier refund of the invoice with another amount has no known outcome (`unanswered/2`); `:outcome_unknown`, nobody knows whether it was
  done, and the same amount asked again is the same refund.
  """
  @spec refund(Platform.platform(), String.t(), String.t(), pos_integer() | nil, String.t(), who()) :: {:ok, :done | :pending} | {:error, term()}
  def refund(platform, tenant_org_id, invoice_id, amount_cents, form, who) when is_binary(form) do
    with {:ok, provider, config} <- provider(),
         :ok <- if(refunds?(provider), do: :ok, else: {:error, :not_implemented}),
         {:ok, invoice} <- invoice(platform, tenant_org_id, invoice_id),
         :ok <- if(is_nil(amount_cents) or amount_cents in 1..invoice.amount_paid_cents//1, do: :ok, else: {:error, :invalid_amount}) do
      cents = to_string(amount_cents || "all")
      row = row(platform, tenant_org_id, who, @refund, "invoice=#{invoice.id} cents=#{cents} currency=#{invoice.currency}")

      with {:ok, {key, again?}} <- open_question(platform, tenant_org_id, %{invoice: invoice.id, cents: cents, form: form}, row),
           do: answered(row, again?, provider.refund_invoice(invoice.provider_invoice_ref, %{amount_cents: amount_cents, idempotency_key: "samen-refund-" <> key}, config), " key=#{key}")
    end
  end

  # The key of this question, and whether it was asked before and is still open; written down before the provider is asked. One at a time for an
  # invoice, so two pages that ask at once see each other.
  defp open_question(platform, tenant, asked, row) do
    platform.repo.transaction(fn ->
      platform.repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["samen:refund:" <> asked.invoice])
      questions = questions(platform, tenant, asked.invoice)
      same = Enum.filter(questions, &(&1.cents == asked.cents))

      case {Enum.find(same, &(asked.form in &1.forms)) || Enum.find(same, & &1.open?), Enum.any?(questions, & &1.open?)} do
        {nil, true} -> {:error, :unanswered}
        {nil, false} -> {Ecto.UUID.generate(), false}
        {%{key: key, open?: open?}, _} -> {key, open?}
      end
      |> written(row, asked.form)
      |> case do
        {:error, reason} -> platform.repo.rollback(reason)
        question -> question
      end
    end)
  end

  defp written({:error, reason}, _row, _form), do: {:error, reason}
  defp written({key, _again?} = question, row, form), do: with({:ok, _} <- row.(:asked, " form=#{form} key=#{key}"), do: question)

  @doc "The refunds of `tenant_org_id` whose outcome nobody knows: `%{invoice: id, cents: \"550\" | \"all\"}` each."
  @spec unanswered(Platform.platform(), String.t()) :: [map()]
  def unanswered(platform, tenant_org_id), do: for(%{open?: true} = question <- questions(platform, tenant_org_id, nil), do: Map.take(question, [:invoice, :cents]))

  # The questions the audit trail holds, one for each key. A question is open until its money was given back or is under way, or until the provider refused
  # it after the last time it was asked.
  defp questions(platform, tenant, invoice) do
    start = "identity.auth.account_refund_%" <> if(invoice, do: " invoice=#{invoice} %", else: "")

    from(e in AuditEvent, where: e.subject_id == ^to_string(tenant) and like(e.detail, ^start), order_by: [asc: e.occurred_at], select: e.detail)
    |> platform.repo.all()
    |> Enum.map(&question_row/1)
    |> Enum.filter(& &1["key"])
    |> Enum.group_by(& &1["key"])
    |> Enum.map(fn {key, [first | _] = rows} ->
      %{key: key, invoice: first["invoice"], cents: first["cents"], forms: rows |> Enum.map(& &1["form"]) |> Enum.reject(&is_nil/1), open?: open?(Enum.map(rows, & &1.event))}
    end)
  end

  defp open?(events), do: @refund.done not in events and @refund.pending not in events and List.last(events) != @refund.refused

  defp question_row("identity." <> detail) do
    [event | words] = String.split(detail)
    for word <- words, [name, value] <- [String.split(word, "=", parts: 2)], into: %{event: event}, do: {name, value}
  end

  @doc "Whether the configured provider can give money back."
  @spec refunds?() :: boolean()
  def refunds?, do: match?({:ok, _, _}, provider()) and refunds?(elem(provider(), 1))
  defp refunds?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :refund_invoice, 3)

  defp invoice(platform, tenant_org_id, invoice_id) do
    with {:ok, id} <- Ecto.UUID.cast(invoice_id),
         {:ok, query} <- invoices(platform, tenant_org_id),
         # authz-scope: one invoice by its id, of the customers `invoices/2` limits the query to
         {:ok, %{} = invoice} <- query |> Ash.Query.filter(id == ^id) |> Ash.read_one(authorize?: false) do
      {:ok, invoice}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_refundable}
    end
  end

  # The operator's invoices of the customers that stand for the organization: never another organization's.
  defp invoices(platform, tenant_org_id) do
    with {:ok, operator} <- Platform.operator_org_id(platform),
         {:ok, customers} <- Platform.customers(platform, operator, tenant_org_id) do
      ids = Enum.map(customers, & &1.id)

      {:ok,
       platform
       |> Platform.resource(Invoice)
       |> Ash.Query.filter(org_id == ^operator and customer_id in ^ids and status == :paid and amount_paid_cents > 0 and not is_nil(provider_invoice_ref))
       |> Ash.Query.ensure_selected([:amount_paid_cents, :currency, :paid_at, :provider_invoice_ref])}
    end
  end

  defp row(platform, tenant_org_id, who, events, detail) do
    fn what, more ->
      Audit.auth_event(platform.repo, event: Map.fetch!(events, what), subject_id: tenant_org_id, actor_id: who.actor_id, detail: "reason=#{who.reason} " <> detail <> more)
    end
  end

  # Writes what the provider answered and says it in the words of this module. `again?`: the question was open already.
  defp answered(row, again?, answer, key \\ "") do
    case answer do
      {:ok, %{status: status}} when status in ["failed", "canceled"] ->
        row.(:refused, "#{key} answer=#{status}")
        {:error, :refused}

      {:ok, %{status: status} = given} when is_binary(status) and status != "succeeded" ->
        row.(:pending, key <> cents("under_way", given))
        {:ok, :pending}

      {:ok, %{} = given} ->
        row.(:done, key <> cents("given", given))
        {:ok, :done}

      {:error, reason} ->
        outcome = outcome(reason, again?)
        row.(if(outcome == :outcome_unknown, do: :unknown, else: :refused), "#{key} answer=#{word(reason)}")
        if outcome == :outcome_unknown, do: Failure.report(:write, :platform_write_unanswered, nil, reason, [])
        {:error, outcome}
    end
  end

  # What the provider says that it gave back: of an invoice that was refunded in part before, less than was paid.
  defp cents(name, %{amount_cents: cents}) when is_integer(cents), do: " #{name}=#{cents}"
  defp cents(_name, _answer), do: ""

  # What an error says about the question. One that ended before the provider was asked says nothing about an earlier time it was asked, and
  # neither does a refusal of the caller (401, 403) or of so many calls (429).
  defp outcome({:not_asked, _reason}, again?), do: if(again?, do: :outcome_unknown, else: :not_asked)
  defp outcome(reason, again?) when reason in [:not_refundable, :not_configured, :not_implemented], do: if(again?, do: :outcome_unknown, else: reason)
  defp outcome({:http_error, status}, true) when status in [401, 403, 429], do: :outcome_unknown
  defp outcome(reason, _again?), do: if(refused?(reason), do: :refused, else: :outcome_unknown)

  # Whether what the provider answered says that nothing was done. A time-out, a fault of its own (500 and up) and a question it is still
  # working on (408, 409) say nothing.
  defp refused?({:http_error, status}), do: status in 400..499 and status not in [408, 409]
  defp refused?(reason), do: reason in [:several_items, :not_found]

  # Only the name of a refusal: a provider's own text can hold anything.
  defp word(reason) when is_atom(reason), do: reason
  defp word({:http_error, status}) when is_integer(status), do: "http_#{status}"
  defp word(reason) when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp word(_reason), do: "unknown"

  defp provider do
    case Application.get_env(:samen_core, :billing_provider) do
      {module, config} when is_atom(module) and is_map(config) -> if module.configured?(config), do: {:ok, module, config}, else: {:error, :not_configured}
      _ -> {:error, :not_configured}
    end
  end
end
