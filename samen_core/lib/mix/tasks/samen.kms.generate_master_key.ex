defmodule Mix.Tasks.Samen.Kms.GenerateMasterKey do
  @shortdoc "Make a master key for the managed key store and print it once."

  @moduledoc """
  `mix samen.kms.generate_master_key [--name k2]`

  Prints one entry for `SAMEN_KMS_MASTER_KEYS` (`Samen.Kms.Keyring`): the name of the version (`k1` unless `--name` gives
  another), a colon and a new random key. It is printed once and written nowhere. Keep a copy outside the database and its
  backups: without the key every protected field of the store is lost.

  The task starts no application and reads no configuration.
  """

  use Mix.Task

  alias Samen.Kms.Keyring

  @impl Mix.Task
  def run(argv) do
    flags = Samen.Gen.Args.parse!("samen.kms.generate_master_key", argv, name: :string)
    Mix.shell().info(Keyring.generate_entry(flags[:name] || "k1"))
  rescue
    e in ArgumentError -> Mix.raise("mix samen.kms.generate_master_key: " <> Exception.message(e))
  end
end
