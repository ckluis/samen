import Config

config :s04_catalog_tx,
  ecto_repos: [S04CatalogTx.Repo],
  ash_domains: [S04CatalogTx.Crm]

# Ash 3.32+: count string length in unicode codepoints (as Postgres does), the setting every samen app uses.
config :ash,
  disable_async?: true,
  default_string_length_count: :codepoints

config :s04_catalog_tx, S04CatalogTx.Repo, migration_primary_key: [name: :id, type: :binary_id]

import_config "#{config_env()}.exs"
