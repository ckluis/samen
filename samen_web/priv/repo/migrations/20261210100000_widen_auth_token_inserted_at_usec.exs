defmodule Samen.WebTest.Repo.Migrations.WidenAuthTokenInsertedAtUsec do
  @moduledoc """
  Widen the `Identity.AuthToken` mint timestamp from second precision (`:utc_datetime`) to MICROSECOND precision
  (`:utc_datetime_usec`), so a new confirmation code or link ends the ones minted before it in a strict order
  (`inserted_at`, then `id`): requests made in one second no longer tie (`Samen.Auth.TokenConsume.revoke_unused/4`).

  Existing rows widen losslessly (their second-precision values keep `.000000` microseconds). Mirrors
  `WidenSessionInsertedAtUsec`: a column type change on an already-cataloged table, so no `catalog_sync`.
  """
  use Ecto.Migration

  def up do
    alter table(:wot_auth_token) do
      modify(:wot_inserted_at, :utc_datetime_usec, from: :utc_datetime, null: false)
    end
  end

  def down do
    alter table(:wot_auth_token) do
      modify(:wot_inserted_at, :utc_datetime, from: :utc_datetime_usec, null: false)
    end
  end
end
