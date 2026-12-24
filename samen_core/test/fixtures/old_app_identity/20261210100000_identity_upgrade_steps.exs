defmodule Driftwood.Repo.Migrations.IdentityUpgradeSteps do
  @moduledoc "What the upgrade guide's steps C6 and C12 add to the Identity tables: unique API key digests, and auth tokens ordered within a second."
  use Ecto.Migration

  def up do
    create(unique_index(:dok_api_key, [:dok_token_digest], name: "dok_api_key_token_digest_uidx"))
    alter(table(:dot_auth_token), do: modify(:dot_inserted_at, :utc_datetime_usec, null: false))
  end

  def down do
    alter(table(:dot_auth_token), do: modify(:dot_inserted_at, :utc_datetime, null: false))
    drop(index(:dok_api_key, [:dok_token_digest], name: "dok_api_key_token_digest_uidx"))
  end
end
