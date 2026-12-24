defmodule Samen.Identity.AccountBoot do
  @moduledoc """
  What a server command needs running (an account command, or a key store command of `Samen.Kms.Reconcile`), and nothing else.

  The command needs the repo and the key store. It does not need the application's supervision tree: no endpoint, no
  PubSub, no Oban instance (so no job queue starts), no observability reporters. This follows ADR-054 and the
  generated `Release.migrate`, which also load the app and start only the repo, so a command run beside a serving
  instance never takes its port, its single-instance lease or its queues.

  `start!/3` loads the host app (its config and modules), refuses where the server would refuse
  (`Samen.Kms.assert_prod_adapter_ready!/2`: an unimplemented key-store adapter, or a key directory the check
  rejects, in a production environment; a no-op elsewhere), starts the kernel's own application and the database
  drivers it depends on, and starts `repo` with a small pool. The host application itself is not started.
  `opts[:env_reader]` (default `&Mix.env/0`) is the test seam of that check. After the repo starts, in a production environment
  it also refuses a key directory that is the store of another database (`Samen.Kms.Binding.assert_matches!/2`), except for the
  key store commands, which pass `binding: :report` and say it in their report. The same goes, in every environment, for a key
  store that says the app cannot start on it (`Samen.Kms.start_check!/1`).
  """

  @apps [:samen_core, :ecto_sql, :postgrex, :ash_postgres]
  @pool_size 2

  @doc "Start what an account command needs. `:ok`, or it raises naming what failed."
  @spec start!(atom(), module(), keyword()) :: :ok
  def start!(otp_app, repo, opts \\ []) when is_atom(otp_app) and is_atom(repo) do
    :ok = Application.ensure_loaded(otp_app) |> loaded!(otp_app)
    # the refusal the server's boot makes, before anything is started or written
    :ok = Samen.Kms.assert_prod_adapter_ready!(Keyword.get(opts, :env_reader, &Mix.env/0))
    for app <- @apps, do: {:ok, _} = Application.ensure_all_started(app)

    case repo.start_link(pool_size: @pool_size) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> raise "#{inspect(repo)} could not start for the server command: #{inspect(reason)}"
    end

    # a key directory that is the store of another database is refused in production, as the server's boot refuses it; the
    # key store commands (`binding: :report`) say it themselves, in their report
    if Keyword.get(opts, :binding, :enforce) == :enforce do
      Samen.Kms.Binding.assert_matches!(repo, Keyword.take(opts, [:env_reader]))
      Samen.Kms.start_check!(Keyword.take(opts, [:env_reader]))
    end

    :ok
  end

  @doc """
  Run one server command (an account command or a key store command) from a packaged release: `command` is a zero-arity function returning the command's exit
  code. Only a one-off `bin/<app> eval` runs it (`RELEASE_COMMAND` is `eval`, `opts[:one_off?]` is the test seam): it
  calls `start!/3`, runs the command, and ends the VM with the exit code (`opts[:halt]`, default `&System.halt/1`) when
  that is not 0.

  Called any other way, or when the host application is already started in this VM (a call through `bin/<app> remote`
  or `rpc` on a node that serves or is still starting), nothing is started, nothing runs and the VM is never halted:
  the refusal is written through the caller's group leader (`IO.puts/1`, so `rpc` prints it) and raised, which ends
  only the calling process and makes `rpc` exit non-zero.
  """
  @spec run_command!(atom(), module(), (-> non_neg_integer()), keyword()) :: :ok
  def run_command!(otp_app, repo, command, opts \\ []) when is_atom(otp_app) and is_function(command, 0) do
    one_off? = Keyword.get_lazy(opts, :one_off?, fn -> System.get_env("RELEASE_COMMAND") == "eval" end)

    if not one_off? or List.keymember?(Application.started_applications(), otp_app, 0) do
      message =
        "#{otp_app} is running in this VM (or this is not a one-off eval), so an account command is not run here: " <>
          "a failure would stop the node. Run it as a one-off: bin/#{otp_app} eval '<App>.Release.<command>([...])'."

      IO.puts("error: " <> message)
      raise message
    else
      :ok = start!(otp_app, repo, opts)

      case command.() do
        0 -> :ok
        code -> Keyword.get(opts, :halt, &System.halt/1).(code)
      end
    end
  end

  @doc "The applications `start!/3` starts besides the repo (a test asserts the host application is not among them)."
  @spec applications() :: [atom()]
  def applications, do: @apps

  defp loaded!(:ok, _app), do: :ok
  defp loaded!({:error, reason}, app), do: raise("#{inspect(app)} could not be loaded: #{inspect(reason)}")
end
