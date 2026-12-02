defmodule SamenCore.Support.VaultDerivedExt do
  @moduledoc """
  Test-support extension: applies `Samen.Transformers.VaultDerivedUnsortable` to a plain Ash resource. A fixture resource
  cannot be a `Samen.Resource` without a row in the committed abbrev registry, so the throwaway resources that exercise the
  transformer in a compile cycle carry the real transformer through this extension.
  """
  use Spark.Dsl.Extension, transformers: [Samen.Transformers.VaultDerivedUnsortable]
end
