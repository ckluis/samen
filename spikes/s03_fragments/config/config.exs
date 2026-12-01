import Config

config :s03_fragments,
  ecto_repos: [S03Fragments.Repo],
  ash_domains: [S03Fragments.Clinical]

# Ash 3.32+: count string length in unicode codepoints (as Postgres does), the setting every samen app uses.
config :ash,
  disable_async?: true,
  default_string_length_count: :codepoints

# AshPostgres migration primary key shape (matches s02 spike convention).
config :s03_fragments, S03Fragments.Repo, migration_primary_key: [name: :id, type: :binary_id]

import_config "#{config_env()}.exs"
