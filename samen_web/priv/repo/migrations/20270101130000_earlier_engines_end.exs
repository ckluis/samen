defmodule Samen.WebTest.Repo.Migrations.EarlierEnginesEnd do
  @moduledoc """
  Version 11 of the framework's schema (ADR-062): the columns that only release 0.9.0 reads go. It refuses while the database holds work that
  only 0.9.0 can finish. There is no way back but a restore, so there is no `down/0`.
  """
  use Samen.Migration, phase: :contract

  def up, do: Samen.Schema.up(__MODULE__, version: 11, otp_app: :samen_web, repo: Samen.WebTest.Repo)
end
