defmodule Demo.Repo.Migrations.SupportSuite do
  @moduledoc """
  Support belongs to the framework (ADR-058): version 5 of the framework's schema takes over the tables of `Demo.SupportScope`. No table and
  no row changes.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 5, otp_app: :demo, repo: Demo.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 4, otp_app: :demo, repo: Demo.Repo)
end
