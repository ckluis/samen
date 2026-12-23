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

# The Endpoint's secret_key_base is a fixed local value; a production build reads SECRET_KEY_BASE in config/runtime.exs.
config :pawchart, PawChartWeb.Endpoint, secret_key_base: "pawchart_local_dogfood_secret_key_base_at_least_64_bytes_long_00000000"

# In test: manual Oban (job rows visible but not auto-executed) + no plugins.
config :samen_core, Oban, testing: :manual, plugins: false

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# in production a web app's config/runtime.exs derives the key from SECRET_KEY_BASE, and a headless app has none.
config :ash, keyset_signing_secret: "pawchart_local_dogfood_keyset_signing_secret_at_least_32_bytes"

# A test reads the mail a request sent right after the request: the auth mail is sent inline here (production sends it
# after the answer, off the request: `Samen.Delivery.AuthMailer.dispatch_later/3`).
config :samen_core, Samen.Delivery.AuthMailer, async: false

# TEST-ONLY: the read of a generated MCP tool under Ash's authorization alone (no help gate), so the parity guard can
# prove that Ash and help agree (`Samen.AI.Mcp.Call.run_ash_alone_for_test/5`). Never set outside a test configuration.
config :samen_core, :mcp_ash_alone_for_test, true
