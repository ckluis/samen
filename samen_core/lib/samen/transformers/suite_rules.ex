defmodule Samen.Transformers.SuiteRules do
  @moduledoc false
  # A resource of the framework answers nobody while its suite is off (`Samen.Suites`). Ahead of the policies the resource declares:
  #
  #     policy Samen.Policy.SuiteOff do
  #       forbid_if always()
  #     end
  #
  # It never authorizes, it applies to no call while the suite is on, and no `bypass` of the resource skips it. A resource with scans of
  # AshOban also gets `Samen.Suites.NoRowsWhileOff`. A mount in an app's own domain has the policy too; there it never applies.
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  def after?(other), do: other in [Ash.Resource.Transformers.DefaultAccept, Samen.Transformers.SuiteWriteRights, Samen.Transformers.SuiteReadRights]

  @impl true
  # the policy of the API key's scopes stays the first of the list
  def before?(other), do: other == Samen.Transformers.ApiKeyScopePolicy

  @impl true
  def transform(dsl_state) do
    if Transformer.get_option(dsl_state, [:samen], :framework, false) == true,
      do: dsl_state |> forbid() |> scans(),
      else: {:ok, dsl_state}
  end

  defp forbid(dsl_state) do
    {:ok, forbid} = Transformer.build_entity(Ash.Policy.Authorizer, [:policies, :policy], :forbid_if, check: Ash.Policy.Check.Builtins.always())

    {:ok, policy} =
      Transformer.build_entity(Ash.Policy.Authorizer, [:policies], :policy,
        condition: {Samen.Policy.SuiteOff, []},
        description: "the suite is not switched off",
        policies: [forbid]
      )

    Transformer.add_entity(dsl_state, [:policies], policy)
  end

  defp scans(dsl_state) do
    if AshOban in Transformer.get_persisted(dsl_state, :spark_extensions, []) do
      {:ok, preparation} = Ash.Resource.Builder.build_preparation(Samen.Suites.NoRowsWhileOff, on: [:read])
      {:ok, Transformer.add_entity(dsl_state, [:preparations], preparation)}
    else
      {:ok, dsl_state}
    end
  end
end
