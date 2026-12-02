defmodule Samen.Transformers.VaultDerivedUnsortable do
  @moduledoc """
  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter
  keys.

  A public expression calculation that derives from a vault-routed attribute of its OWN resource, directly or through other
  calculations of that resource (public or not, to any depth), is a sort and filter key of its own, so it must declare
  `sortable? false` and `filterable? false` too. This transformer makes the resource fail to compile (a
  `Spark.Error.DslError` aborts the build) unless it does. It needs no other resource, which is why it can run while the
  resource compiles.

  References through relationships (an aggregate over a destination's field, `owner.dob`, an inline `first(contacts, field:
  :dob)`) need the destination resources compiled, so they are checked after compilation by
  `Samen.Verifiers.VaultDerivedUnsortable` (a warning) and by `mix samen.verify.vault_declared_parity` (a failed gate). The one
  walk is `Samen.VaultDerived`.
  """
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  def before?(_), do: false

  @impl true
  def after?(Samen.Transformers.MaterializePii), do: true
  def after?(_), do: false

  @impl true
  def transform(dsl_state) do
    module = Transformer.get_persisted(dsl_state, :module)

    case Samen.VaultDerived.own_violations(dsl_state) do
      [] -> {:ok, dsl_state}
      [finding | _] -> {:error, Spark.Error.DslError.exception(Samen.VaultDerived.error_opts(module, finding))}
    end
  end
end
