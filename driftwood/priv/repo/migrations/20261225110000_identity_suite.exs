defmodule Driftwood.Repo.Migrations.IdentitySuite do
  @moduledoc """
  Identity belongs to the framework (ADR-058): version 3 of the framework's schema takes over its tables. The rows and the names stay;
  lookup indexes that older migrations lack are built.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :driftwood, repo: Driftwood.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 2, otp_app: :driftwood, repo: Driftwood.Repo)
end
