defmodule Samen.WebTest.Repo.Migrations.SamenSuites do
  @moduledoc """
  Version 3 of the framework's schema (ADR-058): the tables of Identity, Primitives and Approvals belong to the framework's suites. The
  rows and the names stay; lookup indexes that older migrations lack are built.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :samen_web, repo: Samen.WebTest.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 1, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
