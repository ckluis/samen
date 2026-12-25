defmodule Samen.Transformers.SuiteWriteRights do
  @moduledoc """
  Who may write a resource the framework declares (`use Samen.Resource, framework: true`), by construction. An app's own
  resource keeps its own policies; of what is below only the rule for `archived_at` holds for it too.

  **The role.** A create, update or destroy needs at least the member role. One policy, placed ahead of those the resource declares:

      policy {Samen.Policy.BelowWriteFloor, open: [...]} do
        forbid_if always()
      end

  `destroy_permanently` of an archivable resource is closed to every role: a row leaves for good through the retention and erasure
  engines (`Samen.Retention`, `Samen.Files`), which write it down. The policy never authorizes: the resource's own policies still decide, and a stricter one stays in force. No `bypass` of the resource
  skips it. A resource that opens an action to every role on purpose says so with the reason:

      samen do
        open_writes(update: "a person marks their own notification read")
      end

  **The state fields.** A field that says how far a record has come changes only through the action that owns the step:

      samen do
        owned_fields(status: [:publish, :mark_archived], published_at: [:publish])
      end

  No other action accepts the field, whoever calls it, so the forms, the API documents and the agent tools do not offer it either. `[]`
  means the framework alone sets it. `archived_at` of an archivable resource, an app's own included, is no input of any action: the
  archive and restore actions set it.

  `Samen.Policy.Rights` reads the result back: the lowest role each action needs.
  """
  use Spark.Dsl.Transformer

  alias Samen.Info
  alias Spark.Dsl.Transformer

  @impl true
  # the accept lists are complete once Ash and the operator's fields have filled them
  def after?(other), do: other in [Ash.Resource.Transformers.DefaultAccept, Samen.Transformers.OperatorFieldsAccept]

  @impl true
  # the policy of the API key's scopes stays the first of the list
  def before?(other), do: other == Samen.Transformers.ApiKeyScopePolicy

  @impl true
  def transform(dsl_state) do
    if Transformer.get_option(dsl_state, [:samen], :framework, false) == true do
      check!(dsl_state)
      {:ok, dsl_state |> own_fields() |> require_role()}
    else
      {:ok, own_fields(dsl_state)}
    end
  end

  defp require_role(dsl_state) do
    {:ok, forbid} =
      Transformer.build_entity(Ash.Policy.Authorizer, [:policies, :policy], :forbid_if, check: Ash.Policy.Check.Builtins.always())

    {:ok, policy} =
      Transformer.build_entity(Ash.Policy.Authorizer, [:policies], :policy,
        condition: {Samen.Policy.BelowWriteFloor, open: Keyword.keys(Info.open_writes(dsl_state)), closed: closed(dsl_state)},
        description: "a write needs at least the member role, and a row is destroyed for good by the framework only",
        policies: [forbid]
      )

    Transformer.add_entity(dsl_state, [:policies], policy)
  end

  defp closed(dsl_state), do: if(Info.archivable?(dsl_state), do: [:destroy_permanently], else: [])

  defp own_fields(dsl_state) do
    owned = Info.owned_fields(dsl_state)

    for %{type: type, accept: [_ | _]} = action <- actions(dsl_state), type in [:create, :update, :destroy], reduce: dsl_state do
      dsl_state ->
        accept = Enum.reject(action.accept, &(Keyword.has_key?(owned, &1) and action.name not in owned[&1]))
        Transformer.replace_entity(dsl_state, [:actions], %{action | accept: accept}, &(&1.name == action.name and &1.type == action.type))
    end
  end

  defp actions(dsl_state), do: Transformer.get_entities(dsl_state, [:actions])

  # a word that names nothing would leave the rule it stands for unsaid
  defp check!(dsl_state) do
    unless Ash.Policy.Authorizer in Transformer.get_persisted(dsl_state, :spark_extensions, []) do
      refuse!(dsl_state, [:policies], "a resource of the framework uses `authorizers: [Ash.Policy.Authorizer]`: who may write it is a policy")
    end

    names = Enum.map(actions(dsl_state), & &1.name)
    fields = Enum.map(Transformer.get_entities(dsl_state, [:attributes]), & &1.name)

    for {name, reason} <- Info.open_writes(dsl_state), name not in names or not is_binary(reason) or String.trim(reason) == "" do
      refuse!(dsl_state, [:samen, :open_writes], "`open_writes` names an action of the resource and says why every role may run it; got #{inspect({name, reason})}")
    end

    for {field, owners} <- Info.owned_fields(dsl_state), field not in fields or not is_list(owners) or owners -- names != [] do
      refuse!(dsl_state, [:samen, :owned_fields], "`owned_fields` names a field and actions of the resource; got #{inspect({field, owners})}")
    end
  end

  defp refuse!(dsl_state, path, message) do
    raise Spark.Error.DslError, module: Transformer.get_persisted(dsl_state, :module), path: path, message: message
  end
end
