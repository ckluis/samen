defmodule Samen.WebTest.Repo.Migrations.SamenKernel do
  @moduledoc """
  The framework's kernel schema (ADR-055) for the samen_web scratch host: one delegate migration. This host already carries
  copied migrations for impersonation sessions, the suspension flag, webhook events and the deliverability tables, which the
  delegate adopts unchanged; it creates the ones this host never had (the audit chain, the query ledger and the break-glass
  ledgers), so an audited write here chains instead of failing on a missing `aud_chain`.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_web, repo: Samen.WebTest.Repo)

  def down,
    do: Samen.Schema.down(__MODULE__, version: 0, allow_data_loss: true, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
