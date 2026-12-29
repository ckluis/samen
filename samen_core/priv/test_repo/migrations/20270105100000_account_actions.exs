defmodule SamenCore.TestRepo.Migrations.AccountActions do
  @moduledoc """
  Version 15 of the framework's schema (`Samen.Schema.V15`): what a person and an operator do with an account: the address a person asked to change to, the suspension of an organization, and the notes about an account. No row changes.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 15, otp_app: :samen_core, repo: SamenCore.TestRepo)
  def down, do: Samen.Schema.down(__MODULE__, version: 14, otp_app: :samen_core, repo: SamenCore.TestRepo)
end
