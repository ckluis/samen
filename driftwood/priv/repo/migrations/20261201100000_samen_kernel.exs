defmodule Driftwood.Repo.Migrations.SamenKernel do
  @moduledoc """
  The framework's kernel schema (ADR-055): one delegate migration. This host carries copied migrations for the kernel
  tables, which the delegate adopts unchanged; it creates the ones this host never had.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :driftwood, repo: Driftwood.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :driftwood, repo: Driftwood.Repo)
end
