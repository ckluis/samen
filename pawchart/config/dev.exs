import Config

config :pawchart, PawChart.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "pawchart_dev",
  pool_size: 10

config :logger, level: :info

# In dev the Endpoint actually serves HTTP (boot + curl dogfood evidence).
config :pawchart, PawChartWeb.Endpoint, server: true

# Local dev KMS key store (file-backed).
config :samen_core, :kms_key_dir, Path.expand("../priv/dev_keystore", __DIR__)

config :pawchart, PawChart.Repo, log: false

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# production has no key unless config/runtime.exs sets one.
config :ash, keyset_signing_secret: "pawchart_local_dogfood_keyset_signing_secret_at_least_32_bytes"
