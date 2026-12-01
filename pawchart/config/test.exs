import Config

config :pawchart, PawChart.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "pawchart_test" <> System.get_env("SAMEN_TEST_DB_SUFFIX", ""),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :logger, level: :warning

config :pawchart, start_repo?: false

# In test: manual Oban (job rows visible but not auto-executed) + no plugins.
config :samen_core, Oban, testing: :manual, plugins: false

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# production has no key unless config/runtime.exs sets one.
config :ash, keyset_signing_secret: "pawchart_local_dogfood_keyset_signing_secret_at_least_32_bytes"
