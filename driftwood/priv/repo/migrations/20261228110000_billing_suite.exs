defmodule Driftwood.Repo.Migrations.BillingSuite do
  @moduledoc """
  Billing belongs to the framework (ADR-058): version 4 of the framework's schema takes over the tables of `Driftwood.Billing`, moves the rows
  of `Driftwood.Operator` into them, and drops the operator's tables. `down` makes them again, with every row the operator has by then.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 4, otp_app: :driftwood, repo: Driftwood.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 3, otp_app: :driftwood, repo: Driftwood.Repo)
end
