defmodule Demo.Repo.Migrations.BillingSuite do
  @moduledoc """
  Billing belongs to the framework (ADR-058): version 4 of the framework's schema takes over the tables of `Demo.BillingScope`. The rows
  and the names stay; lookup indexes that older migrations lack are built.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 4, otp_app: :demo, repo: Demo.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 3, otp_app: :demo, repo: Demo.Repo)
end
