defmodule Samen.Backup.Restore.RestoredDatabase do
  @moduledoc """
  The restore target for a database that is restored already: a branch of a hosted Postgres at a point in time, or a dump that
  a person loaded somewhere. This module restores nothing itself. It connects, and `Samen.Backup.Verification` compares what is
  there with the manifest of the primary.

  Config (a map):

    * `:url` - the address of the restored database, as in `DATABASE_URL`. Without it the target is not configured.
    * `:ssl` - what `Postgrex` takes, usually `Samen.Deploy.db_ssl_opts([url])`. Left out, the connection has no TLS.
    * `:primary` - the repo of the primary. Left out, the app's repo (`config :samen_core, :repo`).
    * `:timeout` - of one statement, in milliseconds. One hour when left out: a table is read whole.

  A database that is the primary itself is refused with `{:error, :same_as_primary}`: compared with itself it would always
  match. The two are the same when host, port and database are; the pooled and the direct address of one Neon branch count as
  one host. A repo that is reached by another name of the same server is not recognised.

  The connection is read only, and the cleanup closes it. Deleting the branch is left to the person or the script that made it.
  """
  @behaviour Samen.Backup.Restore

  @impl true
  def configured?(config), do: is_map(config) and is_binary(config[:url]) and config[:url] != ""

  @impl true
  def restore(config, _scratch) do
    with {:ok, target} <- parse(config[:url]),
         :ok <- not_the_primary(target, config[:primary] || Samen.Repo.configured([])) do
      connect(target, config)
    end
  end

  # the address holds the password, so no error carries it
  defp parse(url) do
    {:ok, Ecto.Repo.Supervisor.parse_url(url)}
  rescue
    [ArgumentError, Ecto.InvalidURLError, URI.Error] -> {:error, :invalid_url}
  end

  defp not_the_primary(_target, nil), do: {:error, :primary_unknown}

  defp not_the_primary(target, primary) do
    if place(target) == place(primary.config()), do: {:error, :same_as_primary}, else: :ok
  end

  defp place(opts) do
    host = (opts[:hostname] || "localhost") |> String.downcase() |> String.replace(~r/^([^.]+)-pooler\./, "\\1.")
    {host, opts[:port] || 5432, opts[:database]}
  end

  defp connect(target, config) do
    timeout = config[:timeout] || :timer.hours(1)

    opts =
      target
      |> Keyword.take([:hostname, :port, :username, :password, :database])
      |> Keyword.merge(ssl: config[:ssl] || false, parameters: [timezone: "UTC", default_transaction_read_only: "on"], pool_size: 1)

    {:ok, pid} = Postgrex.start_link(opts)
    query = fn sql, params -> Postgrex.query(pid, sql, params, timeout: timeout) end
    cleanup = fn -> GenServer.stop(pid, :normal, 5_000) end

    # an address that nobody answers is a restore that failed, before the first table is read
    case query.("SELECT 1", []) do
      {:ok, _} ->
        {:ok, %{query: query, cleanup: cleanup}}

      {:error, error} ->
        cleanup.()
        {:error, {:unreachable, error.__struct__}}
    end
  end
end
