defmodule Driftwood.Repo.Migrations.TicketsNewestFirst do
  @moduledoc """
  Version 16 of the framework's schema (`Samen.Schema.V16`): the index of the ticket list, which shows the newest ticket first. No row changes.
  """
  use Ecto.Migration

  def up, do: Samen.Schema.up(__MODULE__, version: 16, otp_app: :driftwood, repo: Driftwood.Repo)
  def down, do: Samen.Schema.down(__MODULE__, version: 15, otp_app: :driftwood, repo: Driftwood.Repo)
end
