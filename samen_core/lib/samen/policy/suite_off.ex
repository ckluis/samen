defmodule Samen.Policy.SuiteOff do
  @moduledoc false
  # The condition of the policy ahead of all others on a resource of the framework (`Samen.Transformers.SuiteRules`): true while the
  # suite of the resource is off for the caller (`Samen.Suites`). The policy forbids, so it never lets anybody in.
  #
  # Billing and Support hold the operator organisation's own rows. The console reads them as that organisation, on the tenant plane, so
  # the organisation of the actor decides and not the plane. An operator who looks into a tenant has the tenant's organisation, and is
  # refused as the tenant is.
  #
  # A job of AshOban passes: its read finds no row while the suite is off (`Samen.Suites.NoRowsWhileOff`), so it ends without an error.
  use Ash.Policy.SimpleCheck

  alias Samen.Suites

  @impl true
  def describe(_opts), do: "the suite of this resource is switched off"

  @impl true
  def match?(actor, %{resource: resource} = context, _opts), do: {:ok, not Suites.on?(resource) and not passes?(actor, resource, context)}

  defp passes?(actor, resource, context) do
    AshOban.Checks.AshObanInteraction.match?(actor, context, []) == true or
      Suites.on_for?(resource, actor, AshPostgres.DataLayer.Info.repo(resource, :read))
  end
end
