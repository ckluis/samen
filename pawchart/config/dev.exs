import Config

config :pawchart, PawChart.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "pawchart_dev",
  pool_size: 10

config :logger, level: :info

# In dev the Endpoint actually serves HTTP (boot + curl dogfood evidence).
config :pawchart, PawChartWeb.Endpoint,
  server: true,
  # A fixed local value; a production build reads SECRET_KEY_BASE in config/runtime.exs.
  secret_key_base: "pawchart_local_dogfood_secret_key_base_at_least_64_bytes_long_00000000"

# Local dev KMS key store (file-backed).
config :samen_core, :kms_key_dir, Path.expand("../priv/dev_keystore", __DIR__)

config :pawchart, PawChart.Repo, log: false

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# in production a web app's config/runtime.exs derives the key from SECRET_KEY_BASE, and a headless app has none.
config :ash, keyset_signing_secret: "pawchart_local_dogfood_keyset_signing_secret_at_least_32_bytes"
