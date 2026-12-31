defmodule Samen.Web.Operator.AccountActions do
  @moduledoc """
  What an operator does with an account, on `/operator/accounts/:id/actions`: suspend it and lift that, change its plan, give money back for an
  invoice, and write a note.

  Every write asks for an operator write role (`Samen.Web.Operator.Authz.write_role?/1`), a signed-in operator person who is the actor of record, an
  account of the operator's book, and a reason from a fixed list (`reasons/0`); a note is its own reason. Each writes its audit row. The plan and
  money back ask for the role `:operator_admin` (`money?/1`), which the owners and admins of the operator's organization have.

    * **Suspend, lift**: `Identity.Org :suspend` and `:resume`. What it means is in `Samen.Identity.Suspended`.
    * **Plan**: where the app sells plans (`Samen.Billing.Platform`), the live subscription moves to another plan at the payment provider
      (`Samen.Billing.PlatformWrites.change_plan/4`). An account without one has only a plan name, which `Identity.Org :name_plan` writes.
    * **Refund**: `Samen.Billing.PlatformWrites.refund/6`.
    * **Note**: `Samen.Scopes.Support.AccountNote`, in an app that lists the suite Support, also while the suite is off.
  """

  use Gettext, backend: Samen.Web.Gettext

  require Ash.Query

  alias Samen.Billing.{Platform, PlatformWrites}
  alias Samen.Identity.{AccountRef, AuditAccountWrite}
  alias Samen.RowSecurity
  alias Samen.Scopes.Support.AccountNote
  alias Samen.Type.Money, as: Cents
  alias Samen.Web.{Mount, Operator}
  alias Samen.Web.Operator.Authz
  alias Samen.Web.Reads.Guard

  @writes ~w(suspend resume plan refund note)
  @max_note 4000
  @notes 50

  @doc "The reasons an operator chooses from."
  @spec reasons() :: [String.t()]
  def reasons, do: AuditAccountWrite.reasons()

  @doc "The page's path for `mount` and the account `id`."
  @spec path(Mount.t(), String.t()) :: String.t()
  def path(mount, id), do: "#{Mount.label(mount, :operator_path, "/operator")}/accounts/#{id}/actions"

  @doc """
  What the page shows for the account `id`: `{:ok, nil}` when it is none of the operator's, else a map with the organization, its subscription, the
  plans it can move to, the invoices that can be refunded and the notes. A part that could not be read is `:unavailable`.
  """
  @spec load(Mount.t(), String.t()) :: {:ok, map() | nil} | {:error, term()}
  def load(mount, id) do
    case account(mount, id) do
      {:ok, org} ->
        tenant = AccountRef.of(org)
        platform = platform(mount)

        with {:ok, tenant_org} <- organization(mount, tenant) do
          {:ok,
           %{
             org: org,
             tenant: tenant_org,
             held: part(Platform.subscription(platform, tenant)),
             plans: platform |> Platform.plans() |> part() |> for_sale(),
             invoices: part(PlatformWrites.refundable(platform, tenant)),
             unanswered: PlatformWrites.unanswered(platform, tenant),
             notes: if(notes?(), do: notes(mount, tenant), else: :off)
           }}
        end

      {:error, :not_an_account} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp part({:ok, value}), do: value
  defp part({:error, :no_operator_org}), do: nil

  defp part({:error, reason}) do
    Guard.report(:operator_account_actions, nil, reason)
    :unavailable
  end

  defp for_sale(plans) when is_list(plans), do: Enum.filter(plans, &Platform.for_sale?/1)
  defp for_sale(other), do: other

  @doc "Whether the app has the suite of the notes."
  @spec notes?() :: boolean()
  def notes?, do: Samen.Suite.Names.runs?(Samen.Scopes.Support)

  defp notes(mount, tenant) do
    scope = Operator.scope(mount)

    AccountNote
    |> Ash.Query.filter(account_org_id == ^tenant)
    |> Ash.Query.ensure_selected([:body])
    |> Ash.Query.sort(inserted_at: :desc, id: :desc)
    |> Ash.Query.limit(@notes)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, notes} -> Samen.Api.PiiResolution.resolve(notes, AccountNote, scope.actor, repo: mount.repo)
      {:error, reason} -> part({:error, reason})
    end
  end

  @doc """
  Do `what` (`"suspend"`, `"resume"`, `"plan"`, `"refund"` or `"note"`) with the account `id`, as the operator person `operator_id` holding `role`. `form`
  is what was posted. The answer is the code of the sentence the page shows (`message/1`).
  """
  @spec run(Mount.t(), term(), String.t() | nil, String.t(), String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def run(mount, role, operator_id, id, what, form) when what in @writes do
    # text: for whoever reads the code
    RowSecurity.across("the operator works on an account, which is an organization of its own", fn ->
      with :ok <- if(may?(role, what), do: :ok, else: {:error, :forbidden}),
           :ok <- if(is_binary(operator_id) and operator_id != "", do: :ok, else: {:error, :no_operator}),
           {:ok, org} <- account(mount, id),
           {:ok, reason} <- reason(what, form["reason"]),
           {:ok, code} <- write(what, %{mount: mount, org: org, tenant: AccountRef.of(org), who: %{actor_id: operator_id, reason: reason}}, form) do
        {:ok, code}
      else
        {:error, reason} -> {:error, code(reason)}
      end
    end)
  end

  def run(_mount, _role, _operator_id, _id, _what, _form), do: {:error, "unknown"}

  defp may?(role, what) when what in ["plan", "refund"], do: money?(role)
  defp may?(role, _what), do: Authz.write_role?(role)

  @doc false
  # Whether the operator role `role` changes what an account pays: its plan, and money back.
  @spec money?(term()) :: boolean()
  def money?(role), do: role == :operator_admin

  defp reason("note", _reason), do: {:ok, nil}
  defp reason(_what, reason), do: if(reason in reasons(), do: {:ok, reason}, else: {:error, :no_reason})

  # An account is suspended since the first time, and one that is already as it was asked for gets no second audit row.
  defp write(what, ctx, _form) when what in ["suspend", "resume"] do
    case organization(ctx.mount, ctx.tenant) do
      {:ok, %{suspended_at: at}} when is_nil(at) and what == "resume" -> {:ok, "resumed"}
      {:ok, %{suspended_at: at}} when not is_nil(at) and what == "suspend" -> {:ok, "suspended"}
      _to_do -> if what == "suspend", do: org_write(ctx, :suspend, %{}, "suspended"), else: org_write(ctx, :resume, %{}, "resumed")
    end
  end

  defp write("plan", ctx, form) do
    plan = text(form["plan"])

    case Platform.subscription(platform(ctx.mount), ctx.tenant) do
      {:ok, %{live?: true}} -> with {:ok, _} <- PlatformWrites.change_plan(platform(ctx.mount), ctx.tenant, plan, ctx.who), do: {:ok, "plan_asked"}
      # nothing is sold to this account, so the plan is only a name
      {:ok, _none} -> name_plan(ctx, plan)
      {:error, :no_operator_org} -> name_plan(ctx, plan)
      {:error, reason} -> {:error, reason}
    end
  end

  defp write("refund", ctx, form) do
    with {:ok, cents} <- cents(text(form["amount"])),
         {:ok, key} <- Ecto.UUID.cast(text(form["key"])),
         {:ok, outcome} <- PlatformWrites.refund(platform(ctx.mount), ctx.tenant, text(form["invoice"]), cents, key, ctx.who) do
      {:ok, if(outcome == :pending, do: "refund_pending", else: "refund_asked")}
    else
      :error -> {:error, :invalid_amount}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write("note", ctx, form) do
    body = String.trim(text(form["body"]))
    scope = Operator.scope(ctx.mount)

    cond do
      not notes?() -> {:error, :no_notes}
      body == "" or String.length(body) > @max_note -> {:error, :invalid_note}
      true -> with {:ok, _} <- create_note(ctx, scope, body), do: {:ok, "noted"}
    end
  end

  # The name goes into the audit row too, so it is one short line. The id of a plan on sale comes from a page that was opened while there was a
  # subscription.
  defp name_plan(ctx, plan) do
    name = String.trim(plan)

    cond do
      match?({:ok, _}, Ecto.UUID.cast(name)) -> {:error, :no_subscription}
      not Regex.match?(~r/\A[^[:cntrl:]]{1,60}\z/u, name) -> {:error, :invalid_plan}
      true -> org_write(ctx, :name_plan, %{plan: name}, "plan_named")
    end
  end

  defp create_note(ctx, scope, body) do
    AccountNote
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_context(%{samen_operator_write: true, samen_operator_id: ctx.who.actor_id})
    |> Ash.Changeset.for_create(:create, %{org_id: scope.actor.org_id, account_org_id: ctx.tenant, body: body}, scope: scope)
    |> Ash.create()
  end

  # The organization the account stands for: it is the one people work in.
  defp org_write(ctx, action, attrs, code) do
    with {:ok, %{} = org} <- organization(ctx.mount, ctx.tenant),
         {:ok, _} <-
           org
           |> Ash.Changeset.new()
           |> Ash.Changeset.set_context(%{samen_operator_write: true, samen_operator_id: ctx.who.actor_id, samen_reason: ctx.who.reason})
           |> Ash.Changeset.for_update(action, attrs, scope: Operator.scope(ctx.mount))
           |> Ash.update() do
      {:ok, code}
    else
      {:ok, nil} -> {:error, :not_an_account}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- reads ---------------------------------------------------------------------------------------------------------

  # The account row `id` of the operator's book, as the account page finds it.
  defp account(mount, id) do
    with operator when is_binary(operator) <- Operator.org_id(mount),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %{} = org} <- Samen.Web.Operator.Reads.account_org(mount, operator, id) do
      {:ok, org}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_an_account}
    end
  end

  defp organization(mount, id) do
    mount
    |> Mount.resource(Org)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.ensure_selected([:id, :org_id, :name, :slug, :plan, :suspended_at])
    # authz-scope: the one organization an account of the operator's book stands for; the policy of the write judges it again
    |> Ash.read_one(authorize?: false)
  end

  defp platform(mount), do: %{namespace: mount.namespace, repo: mount.repo, operator_org_id: Operator.org_id(mount)}

  # An empty amount is all of it. What is typed is read in one way only: at most two decimals after a point or a comma, and no mark for the thousands.
  defp cents(""), do: {:ok, nil}

  defp cents(text) do
    with [_, whole | rest] <- Regex.run(~r/\A(\d{1,7})(?:[.,](\d{1,2}))?\z/, text),
         cents when cents > 0 <- String.to_integer(whole) * 100 + (rest |> Enum.join() |> String.pad_trailing(2, "0") |> String.to_integer()) do
      {:ok, cents}
    else
      _ -> :error
    end
  end

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""

  @codes ~w(forbidden no_operator not_an_account no_reason not_configured not_implemented no_subscription not_for_sale same_plan not_refundable invalid_amount no_notes invalid_note invalid_plan refused not_asked)a

  defp code(reason) when reason in @codes, do: Atom.to_string(reason)
  defp code(:unanswered), do: "refund_unanswered"
  # reported where the provider was asked
  defp code(:outcome_unknown), do: "unavailable"
  defp code(%Ash.Error.Forbidden{}), do: "forbidden"
  defp code(%Ash.Error.Invalid{}), do: "invalid"

  defp code(reason) do
    Guard.report(:operator_account_write, nil, reason)
    "unavailable"
  end

  @doc "The sentence for a code of `run/6`: `{:info | :error, text}`, or `nil`."
  @spec message(String.t() | nil) :: {:info | :error, String.t()} | nil
  def message("suspended"), do: {:info, gettext("The account is suspended. Nobody can work in it, by page, key or workflow, until you lift it.")}
  def message("resumed"), do: {:info, gettext("The suspension is lifted. Everybody can work again.")}
  def message("plan_asked"), do: {:info, gettext("The payment provider was asked for the new plan. This page shows it as soon as the provider reports it.")}
  def message("plan_named"), do: {:info, gettext("The plan of the account was written. Nothing is charged for it.")}
  def message("refund_asked"), do: {:info, gettext("The payment provider took the refund. The invoice shows it as soon as the provider reports it.")}
  def message("refund_pending"), do: {:info, gettext("The payment provider took the refund, and the money is still under way. Look there later whether it arrived.")}
  def message("noted"), do: {:info, gettext("The note was added.")}
  def message("forbidden"), do: {:error, gettext("You don't have permission to do this. Nothing was changed.")}
  def message("no_operator"), do: {:error, gettext("No operator person is signed in, so nothing was changed.")}
  def message("not_an_account"), do: {:error, gettext("That is not an account of yours. Nothing was changed.")}
  def message("no_reason"), do: {:error, gettext("Choose a reason. Nothing was changed.")}
  def message("not_configured"), do: {:error, gettext("No payment provider is configured, so nothing was changed.")}
  def message("not_implemented"), do: {:error, gettext("The payment provider of this app cannot give money back from here. Do it in the provider's own console. Nothing was changed.")}
  def message("no_subscription"), do: {:error, gettext("This account has no subscription at the payment provider. Nothing was changed.")}
  def message("not_for_sale"), do: {:error, gettext("That plan is not on sale. Nothing was changed.")}
  def message("same_plan"), do: {:error, gettext("The account has that plan already. Nothing was changed.")}
  def message("not_refundable"), do: {:error, gettext("That is not a paid invoice of this account. Nothing was changed.")}
  def message("invalid_amount"), do: {:error, gettext("That is not an amount of at most what was paid. Nothing was changed.")}
  def message("refused"), do: {:error, gettext("The payment provider refused. Look at the invoice or the subscription in its own console. Nothing was changed.")}
  def message("not_asked"), do: {:error, gettext("The payment provider could not be asked for the refund. Nothing was changed.")}

  def message("refund_unanswered"),
    do: {:error, gettext("An earlier refund of this invoice has no clear answer yet. Ask for that amount again first: it is given back once. Nothing was changed.")}

  def message("no_notes"), do: {:error, gettext("This app keeps no notes about accounts.")}
  def message("invalid_note"), do: {:error, gettext("A note has at least one character and at most 4000. Nothing was written.")}
  def message("invalid_plan"), do: {:error, gettext("The name of a plan is one line of at most 60 characters. Nothing was changed.")}
  def message("invalid"), do: {:error, gettext("That could not be saved: check what you filled in. Nothing was changed.")}
  def message("unavailable"), do: {:error, gettext("We cannot say whether that was done. Look here and at the payment provider before you try again.")}
  def message(_code), do: nil

  @doc "What the page of the account calls the way to this one."
  @spec link_text() :: String.t()
  def link_text, do: gettext("Suspend, plan, refund, notes")

  @doc "The words for a reason of `reasons/0`."
  @spec reason_label(String.t()) :: String.t()
  def reason_label("nonpayment"), do: gettext("Not paid")
  def reason_label("abuse"), do: gettext("Abuse")
  def reason_label("security"), do: gettext("Security")
  def reason_label("requested"), do: gettext("Asked for by the account")
  def reason_label("agreement"), do: gettext("Agreed with the account")
  def reason_label("other"), do: gettext("Something else")

  @doc false
  def paid(invoice), do: money(invoice, invoice.amount_paid_cents)

  @doc false
  # The refunds of the listed invoices whose outcome nobody knows, in words.
  def unanswered(account) do
    for %{invoice: id, cents: cents} <- account.unanswered, invoice <- account.invoices, invoice.id == id do
      day = if invoice.paid_at, do: Samen.Format.date(invoice.paid_at), else: "—"

      if cents == "all",
        do: gettext("All of the invoice of %{day}", day: day),
        else: gettext("%{amount} of the invoice of %{day}", amount: money(invoice, String.to_integer(cents)), day: day)
    end
  end

  defp money(invoice, cents), do: Samen.Format.money(Cents.from_cents(cents, invoice.currency |> to_string() |> String.upcase()))
end
