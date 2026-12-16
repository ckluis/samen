defmodule Samen.Identity.AccountBoot do
  @moduledoc """
  What a server command that makes an account needs running, and nothing else.

  The command needs the repo and the key store. It does not need the application's supervision tree: no endpoint, no
  PubSub, no Oban instance (so no job queue starts), no observability reporters. This follows ADR-054 and the
  generated `Release.migrate`, which also load the app and start only the repo, so a command run beside a serving
  instance never takes its port, its single-instance lease or its queues.

  `start!/3` loads the host app (its config and modules), refuses where the server would refuse
  (`Samen.Kms.assert_prod_adapter_ready!/2`: an unimplemented key-store adapter, or a key directory the check
  rejects, in a production environment; a no-op elsewhere), starts the kernel's own application and the database
  drivers it depends on, and starts `repo` with a small pool. The host application itself is not started.
  `opts[:env_reader]` (default `&Mix.env/0`) is the test seam of that check.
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
      {:error, reason} -> raise "#{inspect(repo)} could not start for the account command: #{inspect(reason)}"
    end
  end

  @doc """
  Run one account command from a packaged release (`bin/<app> eval`): `command` is a zero-arity function returning the
  command's exit code. Only a one-off `eval` runs it: `start!/3` first, then the command; an exit code other than 0 ends
  the VM with that code (`opts[:halt]`, default `&System.halt/1`, is the test seam).

  When the host application is already started in this VM (the call arrived through `bin/<app> remote` or `rpc` on the
  serving node) nothing is started, nothing runs and the VM is never halted: a refusal naming the cause goes to standard
  error (`opts[:err]`, default `&IO.puts(:stderr, &1)`) and `{:error, :server_running}` is returned.
  """
  @spec run_command!(atom(), module(), (-> non_neg_integer()), keyword()) :: :ok | {:error, :server_running}
  def run_command!(otp_app, repo, command, opts \\ []) when is_atom(otp_app) and is_function(command, 0) do
    if List.keymember?(Application.started_applications(), otp_app, 0) do
      Keyword.get(opts, :err, &IO.puts(:stderr, &1)).(
        "error: #{otp_app} is running in this VM, so an account command is not run here (it would stop the server on a " <>
          "failure). Run it as a one-off: bin/#{otp_app} eval '<App>.Release.<command>([...])'."
      )

      {:error, :server_running}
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
