defmodule Mix.Tasks.Samen.Kms.Rotation do
  @shortdoc "Change the master key of the managed key store, and retire the old one."

  @moduledoc """
  Change the master key of the managed key store (`Samen.Kms.Rotation`, ADR-057 §7). Run it on the server, in the app's checkout
  with the production environment. `docs/runbooks/secrets-rotation.md` section 5 is the order of a whole rotation.

      mix samen.kms.rotation status
      mix samen.kms.rotation rotate --to k2
      mix samen.kms.rotation verify
      mix samen.kms.rotation confirm k2 --keeper 1 --stored
      mix samen.kms.rotation confirm k1 --keeper 1 --destroyed
      mix samen.kms.rotation retire k1 --every-copy-destroyed

  `status` prints every master key by name, how many keys it wraps, what the two keepers said about their copies, and what to do
  next. `rotate` wraps every live key under the current master key while the app serves; it can be stopped and run again. `verify`
  opens every key and changes nothing. `confirm --stored` reads the keeper's copy (`k2:<key>`) from standard input and checks that it
  is the right one; the copy is stored nowhere. `confirm --destroyed` and `retire` are refused while anything still needs the master
  key, and name what.

  For a master key that leaked, `--before-backups-expire --reason TEXT` on both waives the wait for the backups: every backup that
  needs the key is then unreadable for everybody.

  The exit code is 1 when nothing was changed or something is left to do. Only the repo and the key store are started.
  """
  use Mix.Task

  alias Samen.Kms.Reconcile

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config")
    app = Mix.Project.config()[:app]
    repo = Application.get_env(:samen_core, :vault_repo) || Mix.raise("samen.kms.rotation: set `config :samen_core, :vault_repo` to the app's repo")
    Samen.Identity.AccountBoot.start!(app, repo, binding: :report)

    case Reconcile.command(:rotation, args, Reconcile.stdio(), repo: repo, app: to_string(app)) do
      0 -> :ok
      code -> exit({:shutdown, code})
    end
  end
end
