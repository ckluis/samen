defmodule Mix.Tasks.Samen.Kms.Import do
  @shortdoc "Move the keys of the app from its key directory into the managed key store."

  @moduledoc """
  Move the keys of the app from its key directory into the managed key store (`Samen.Kms.Import`, ADR-057 §8). Run it on the server,
  in the app's checkout with the production environment, configured for `Samen.Kms.DatabaseBacked` and able to read the key
  directory. `docs/upgrade/from-v0.1.0.md` step D42 is the whole order.

      mix samen.kms.import
      mix samen.kms.import --count 120 --set 3f2a9c1b7d40
      mix samen.kms.import close --folder-destroyed

  Without `--count` it changes nothing, opens every key and prints the line that imports them. The import needs a stopped app and
  only reads the directory, which is `--from DIR` or `SAMEN_KMS_KEY_DIR`. `close` puts on record that the directory is destroyed;
  until then `mix samen.kms.export` is the way back.
  """
  use Mix.Task

  alias Samen.Kms.Reconcile

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config")
    app = Mix.Project.config()[:app]
    repo = Application.get_env(:samen_core, :vault_repo) || Mix.raise("samen.kms.import: set `config :samen_core, :vault_repo` to the app's repo")
    Samen.Identity.AccountBoot.start!(app, repo, binding: :report)

    case Reconcile.command(:import, args, Reconcile.stdio(), repo: repo, app: to_string(app)) do
      0 -> :ok
      code -> exit({:shutdown, code})
    end
  end
end
