defmodule Samen.WebTest.Repo.Migrations.IndexesForMuchData do
  @moduledoc """
  Version 10 of the framework's schema (`Samen.Schema.V10`): the indexes that the pages, the scans and the jobs read by, and `BIGINT` for money in
  cents, metered quantities and the time a run took. No row and no other index changes.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 10, otp_app: :samen_web, repo: Samen.WebTest.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 9, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
