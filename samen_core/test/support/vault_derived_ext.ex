defmodule SamenCore.Support.VaultDerivedExt do
  @moduledoc """
  Test-support extension: applies the vault-derived transformer and verifier to a plain Ash resource. A fixture resource
  cannot be a `Samen.Resource` without a row in the committed abbrev registry, so the throwaway resources that exercise the
  check in a relationship cycle carry the real transformer and verifier through this extension.
  """
  use Spark.Dsl.Extension,
    transformers: [Samen.Transformers.VaultDerivedUnsortable],
    verifiers: [Samen.Verifiers.VaultDerivedUnsortable]
end
