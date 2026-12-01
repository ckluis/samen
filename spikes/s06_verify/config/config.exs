import Config

config :s06_verify,
  ecto_repos: [S06Verify.Repo],
  ash_domains: [S06Verify.Crm]

# Ash 3.32+: count string length in unicode codepoints (as Postgres does), the setting every samen app uses.
config :ash,
  disable_async?: true,
  default_string_length_count: :codepoints

config :s06_verify, S06Verify.Repo, migration_primary_key: [name: :id, type: :binary_id]

import_config "#{config_env()}.exs"
