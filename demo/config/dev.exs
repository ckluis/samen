import Config

config :demo, Demo.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "demo_dev"

config :logger, level: :debug

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# production has no key unless config/runtime.exs sets one.
config :ash, keyset_signing_secret: "demo_local_dogfood_keyset_signing_secret_at_least_32_bytes"
