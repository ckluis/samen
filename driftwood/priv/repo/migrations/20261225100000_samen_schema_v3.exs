defmodule Driftwood.Repo.Migrations.SamenSchemaV3 do
  @moduledoc """
  Version 3 of the framework's schema (ADR-058): a new file row is quarantined unless a scan says otherwise, in the database too. Rows
  keep the status they have.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :driftwood, repo: Driftwood.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 2, otp_app: :driftwood, repo: Driftwood.Repo)
end
