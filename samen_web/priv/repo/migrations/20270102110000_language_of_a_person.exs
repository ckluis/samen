defmodule Samen.WebTest.Repo.Migrations.LanguageOfAPerson do
  @moduledoc """
  Version 12 of the framework's schema (`Samen.Schema.V12`): the language of a person and of an organization. No row changes.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 12, otp_app: :samen_web, repo: Samen.WebTest.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 11, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
