defmodule Samen.Verifiers.VaultDerivedUnsortable do
  @moduledoc """
  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter
  keys.

  The check of a public aggregate or expression calculation derived from a vault-routed field THROUGH A RELATIONSHIP: a
  resource aggregate over a destination's field or filter, a reference such as `owner.dob`, an inline `first(contacts, field: :dob)`,
  and chains through other calculations and aggregates that lead to one.
  Such a derived value must declare `sortable? false` and `filterable? false`.

  It runs after the resources compile, so resources whose relationships point at each other are no obstacle. A Spark verifier
  reports as a compile warning (CI compiles with `--warnings-as-errors`, which makes it a failed build); a host that does not
  compile with that flag is stopped by `mix samen.verify.vault_declared_parity`, which runs the same walk
  (`Samen.VaultDerived.related_violations/1`). References to the resource's own attributes are checked earlier, by
  `Samen.Transformers.VaultDerivedUnsortable`, as a build error.
  """
  use Spark.Dsl.Verifier

  alias Spark.Dsl.Verifier

  @impl true
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)

    case Samen.VaultDerived.related_violations(dsl_state) do
      [] -> :ok
      findings -> {:warn, Enum.map(findings, &Samen.VaultDerived.message(module, &1))}
    end
  end
end
