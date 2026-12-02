defmodule Mix.Tasks.Samen.Kms.CreateMasterKey do
  @shortdoc "Create the master key of a production key directory, once."

  @moduledoc """
  `MIX_ENV=prod mix samen.kms.create_master_key --dir /path`

  A production build keeps its master key in a directory you configure, and refuses to start without it. This
  command creates that key for a new deployment: it makes `subjects/` and a fresh 32-byte `master.key` (mode 0600)
  in the prepared directory (absolute path on durable storage, owned by the user the app runs as, mode 0700).

  The directory is `--dir`, else `SAMEN_KMS_KEY_DIR`. The key file is created exclusively: an existing `master.key`
  is never replaced, and a second run refuses. The task loads no application config and starts nothing. A release
  runs the same function: `bin/<app> eval 'Samen.Kms.KeyDir.create_master_key!("/path")'`.
  """

  use Mix.Task

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!("samen.kms.create_master_key", argv, dir: :string)
    dir = opts[:dir] || System.get_env("SAMEN_KMS_KEY_DIR")

    case Samen.Kms.KeyDir.create_master_key(dir) do
      :ok -> Mix.shell().info("Created #{Path.join(dir, "master.key")} (32 bytes, mode 0600).")
      {:error, _rule, message} -> Mix.raise(message)
    end
  end
end
