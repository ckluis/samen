defmodule Samen.WebTest.Repo.Migrations.SalesSuites do
  @moduledoc """
  Crm, Marketing, Outreach and Mailbox belong to the framework (ADR-058): version 7 of the framework's schema takes over their tables. The rows and
  the names stay; lookup indexes that older migrations lack are built.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 7, otp_app: :samen_web, repo: Samen.WebTest.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 6, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
