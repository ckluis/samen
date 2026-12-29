defmodule Samen.WebTest.Repo.Migrations.FingerprintsToFindBy do
  @moduledoc """
  Version 13 of the framework's schema (`Samen.Schema.V13`): the fingerprints a contact and a billing customer are found by
  (`Samen.Pii.Lookup`). An empty table.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 13, otp_app: :samen_web, repo: Samen.WebTest.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 12, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
