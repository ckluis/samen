defmodule Samen.WebTest.Repo.Migrations.IndexesForMuchData do
  @moduledoc """
  Version 11 of the framework's schema (`Samen.Schema.V11`): the indexes that the pages, the scans and the jobs read by. No row and no other index changes.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 11, otp_app: :samen_web, repo: Samen.WebTest.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 10, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
