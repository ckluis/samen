import Config

config :demo, Demo.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "demo_dev"

config :logger, level: :debug

# Local dev KMS key store (file-backed) — the vault needs a keystore to boot.
config :samen_core, :kms_key_dir, Path.expand("../priv/dev_keystore", __DIR__)

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# in production a web app's config/runtime.exs derives the key from SECRET_KEY_BASE, and a headless app has none.
config :ash, keyset_signing_secret: "demo_local_dogfood_keyset_signing_secret_at_least_32_bytes"
