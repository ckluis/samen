defmodule Samen.Billing.ManualEntry do
  @moduledoc """
  What a person may enter in the billing records by hand. Invoices, subscriptions and entitlements are written by the billing engines
  (the provider mirrors, the checkout, dunning); no actor writes them through the resource. An admin of the organization who enters
  something from a billing page does it here:

    * `create_invoice/3`, `delete_invoice/3`;
    * `delete_subscription/3`;
    * `set_entitlement/3`.

  Each function asks for a person with at least the admin role, on the tenant's own plane, and works inside that person's
  organization: the `org_id` of the input is not read. The change and its audit event (`billing_manual_entry`: the person, the row
  and the action, no amounts and no names) are written in one transaction, so an entry that cannot be recorded does not take place.
  A caller who may not write, or whose app has Billing switched off (`Samen.Suites`), gets `{:error, :forbidden}`; a refused value comes back as the error of the write.
  """

  require Ash.Query

  alias Samen.Scope.Role

  @type result :: {:ok, struct()} | {:error, :forbidden | :not_found | term()}

  @doc "Enter an invoice by hand. `attrs` are the input of the resource's create."
  @spec create_invoice(module(), map(), Samen.Scope.t()) :: result()
  def create_invoice(invoice, attrs, scope), do: create(invoice, attrs, scope)

  @doc "Delete an invoice of the organization."
  @spec delete_invoice(module(), String.t(), Samen.Scope.t()) :: :ok | {:error, term()}
  def delete_invoice(invoice, id, scope), do: delete(invoice, id, scope)

  @doc "Delete a subscription of the organization."
  @spec delete_subscription(module(), String.t(), Samen.Scope.t()) :: :ok | {:error, term()}
  def delete_subscription(subscription, id, scope), do: delete(subscription, id, scope)

  @doc """
  Grant or withdraw a feature for a subscription (`:subscription_id`, `:feature`, `:granted`, and `:plan_id`/`:expires_at` when they
  are to change). There is one row per subscription and feature: a second call changes it.
  """
  @spec set_entitlement(module(), map(), Samen.Scope.t()) :: result()
  def set_entitlement(entitlement, %{subscription_id: subscription_id, feature: feature} = attrs, scope) do
    with {:ok, actor} <- admin(entitlement, scope),
         {:ok, row} <- one(Ash.Query.filter(entitlement, subscription_id == ^subscription_id and feature == ^feature), actor) do
      case row do
        nil -> create(entitlement, attrs, scope)
        row -> row |> changeset(:update, Map.drop(attrs, [:subscription_id, :feature, :org_id]), actor) |> Ash.update()
      end
    end
  end

  defp create(resource, attrs, scope) do
    with {:ok, actor} <- admin(resource, scope) do
      attrs = attrs |> Map.drop([:org_id, "org_id"]) |> put_org(actor.org_id)
      resource |> changeset(:create, attrs, actor) |> Ash.create()
    end
  end

  # the input of a form has text keys, and Ash takes one kind of key at a time
  defp put_org(attrs, org_id), do: Map.put(attrs, if(Enum.any?(Map.keys(attrs), &is_binary/1), do: "org_id", else: :org_id), org_id)

  defp delete(resource, id, scope) do
    with {:ok, actor} <- admin(resource, scope), {:ok, row} <- one(Ash.Query.filter(resource, id == ^id), actor) do
      if row, do: row |> changeset(:destroy, %{}, actor) |> Ash.destroy(), else: {:error, :not_found}
    end
  end

  # authz-scope: the caller is an admin of the organization the filter names
  defp one(query, actor), do: query |> Ash.Query.filter(org_id == ^actor.org_id) |> Ash.read_one(authorize?: false)

  defp changeset(subject, action, attrs, actor) do
    opts = [actor: actor, authorize?: false]

    case action do
      :create -> Ash.Changeset.for_create(subject, :create, attrs, opts)
      :update -> Ash.Changeset.for_update(subject, :update, attrs, opts)
      :destroy -> Ash.Changeset.for_destroy(subject, :destroy, attrs, opts)
    end
    |> Ash.Changeset.after_action(fn changeset, row -> with :ok <- audit(changeset, row, actor), do: {:ok, row} end)
  end

  defp admin(resource, %{actor: %{org_id: org_id} = actor}) when is_binary(org_id) do
    allowed? = Role.at_least?(Map.get(actor, :role), :admin) and Map.get(actor, :plane) != :operator

    if allowed? and Samen.Suites.on_for?(resource, actor, AshPostgres.DataLayer.Info.repo(resource, :read)), do: {:ok, actor}, else: {:error, :forbidden}
  end

  defp admin(_resource, _scope), do: {:error, :forbidden}

  defp audit(changeset, row, actor) do
    repo = AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate)

    case Samen.AuditChain.Writer.write(repo, %{
           org_id: actor.org_id,
           event_type: "billing_manual_entry",
           subject_id: row.id,
           actor_id: Map.get(actor, :id),
           detail: "resource=#{inspect(changeset.resource)} action=#{changeset.action.name}",
           occurred_at: DateTime.utc_now()
         }) do
      {:ok, _written} ->
        :ok

      {:error, reason} ->
        Samen.Observability.Failure.report_write(:billing_manual_entry_audit, actor.org_id, reason)
        {:error, :audit_unavailable}
    end
  end
end
