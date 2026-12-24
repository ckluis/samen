defmodule Samen.Kms.StoreSchema do
  @moduledoc """
  The tables of the managed key store (`Samen.Kms.DatabaseBacked`, ADR-057): a schema component of its own, with its own row in
  `samen_schema_version` beside the one of `Samen.Schema`. An app installs it when it chooses that store, with a delegate
  migration:

      def up, do: Samen.Kms.StoreSchema.up(__MODULE__, version: 1)
      def down, do: Samen.Kms.StoreSchema.down(__MODULE__, version: 0)

  `Samen.Kms.StoreSchema.V01` says what the tables hold and what the database refuses. `mix samen.verify.kms_store` compares
  them with the committed snapshot.
  """
  use Samen.Schema.Component, id: "samen_kms_store", steps: [Samen.Kms.StoreSchema.V01]
end
