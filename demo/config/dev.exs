import Config

config :demo, Demo.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "demo_dev"

config :logger, level: :debug

# Mail in development: the delivery adapter is the local sink, which keeps what a send carries in memory and
# delivers nothing. A production build refuses to start with it (`Samen.Delivery.ProdGuard`), so it appears in this
# file only.
config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Samen.Delivery.LocalSink

# Local dev KMS key store (file-backed) — the vault needs a keystore to boot.
config :samen_core, :kms_key_dir, Path.expand("../priv/dev_keystore", __DIR__)

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# in production a web app's config/runtime.exs derives the key from SECRET_KEY_BASE, and a headless app has none.
config :ash, keyset_signing_secret: "demo_local_dogfood_keyset_signing_secret_at_least_32_bytes"
