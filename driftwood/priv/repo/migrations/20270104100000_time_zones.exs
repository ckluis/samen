defmodule Driftwood.Repo.Migrations.TimeZones do
  @moduledoc """
  Version 14 of the framework's schema (`Samen.Schema.V14`): the time zone of a person, an organization and a workflow's schedule. No row changes.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 14, otp_app: :driftwood, repo: Driftwood.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 13, otp_app: :driftwood, repo: Driftwood.Repo)
end
