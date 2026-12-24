defmodule Mix.Tasks.Samen.Kms.Export do
  @shortdoc "Move the keys back from the managed key store to the key directory they came from."

  @moduledoc """
  Move the keys back from the managed key store to the key directory they were imported from (`Samen.Kms.Export`, ADR-057 §8). Run it
  on the server, in the app's checkout with the production environment, with the managed store still configured and the key
  directory writable. `docs/upgrade/from-v0.1.0.md` step D43 is the whole order.

      mix samen.kms.export
      mix samen.kms.export --count 4 --set 3f2a9c1b7d40

  Without `--count` it changes nothing, opens every key and prints the line that moves them. The move needs a stopped app. The
  directory is the one of the import, or `--to DIR` when it is mounted at another path. Backups of the database made since the
  import hold the wrapped keys until they expire.
  """
  use Mix.Task

  alias Samen.Kms.Reconcile

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config")
    app = Mix.Project.config()[:app]
    repo = Application.get_env(:samen_core, :vault_repo) || Mix.raise("samen.kms.export: set `config :samen_core, :vault_repo` to the app's repo")
    Samen.Identity.AccountBoot.start!(app, repo, binding: :report)

    case Reconcile.command(:export, args, Reconcile.stdio(), repo: repo, app: to_string(app)) do
      0 -> :ok
      code -> exit({:shutdown, code})
    end
  end
end
