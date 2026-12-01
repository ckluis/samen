import Config

config :samen_core, SamenCore.TestRepo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "samen_core_dev",
  pool_size: 10

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# production has no key unless config/runtime.exs sets one.
config :ash, keyset_signing_secret: "samen_core_local_dogfood_keyset_signing_secret_at_least_32_bytes"
