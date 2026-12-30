defmodule Samen.RowSecurity.Owner do
  @moduledoc """
  The two users of a database with the second lock (ADR-066): the owner of the tables migrates, and the app serves with
  another one, `DATABASE_URL`, which the policies bind.

      def migrate do
        Samen.RowSecurity.Owner.run(MyApp.Repo, fn ->
          {:ok, _, _} = Ecto.Migrator.with_repo(MyApp.Repo, &Ecto.Migrator.run(&1, :up, all: true))
        end)
      end

  With `DATABASE_OWNER_URL` set, `run/2` connects as the owner while the function runs, and then gives the user of
  `DATABASE_URL` the rights it needs (`Samen.RowSecurity.Migration.grant/2`), also on what the migrations just made. Without
  it the function runs as it is. It is for a process of its own (`bin/my_app eval`), not for a node that serves.
  """

  alias Samen.RowSecurity.Migration

  @variable "DATABASE_OWNER_URL"

  @doc "Run `fun` as the owner of the tables, and then grant the serving user its rights."
  @spec run(module(), (-> result), (String.t() -> String.t() | nil)) :: result when result: term()
  def run(repo, fun, getenv \\ &System.get_env/1) do
    case getenv.(@variable) do
      url when url in [nil, ""] -> fun.()
      url -> as_owner(repo, url, fun)
    end
  end

  defp as_owner(repo, url, fun) do
    otp_app = repo.config()[:otp_app]
    config = Application.get_env(otp_app, repo, [])
    user = serving_user!(config)

    # what the URL of the serving user said about it does not go for the owner
    audit_role = Application.get_env(otp_app, :aud_event_app_role)
    Application.put_env(otp_app, repo, config |> Keyword.drop([:username, :password]) |> Keyword.merge(url: url) |> with_tls(url))
    # the migrations take rights on the audit trail away from the user the app serves with, not from the one that migrates
    Application.put_env(otp_app, :aud_event_app_role, audit_role || user)

    try do
      result = fun.()
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Migration.grant(&1, user))
      result
    after
      Application.put_env(otp_app, repo, config)
      Application.put_env(otp_app, :aud_event_app_role, audit_role)
    end
  end

  defp with_tls(config, url), do: if(config[:ssl], do: Keyword.put(config, :ssl, Samen.Deploy.db_ssl_opts([{@variable, url}])), else: config)

  defp serving_user!(config) do
    user = config[:username] || user_of(config[:url])
    if user in [nil, ""], do: raise(ArgumentError, "#{@variable} is set, but the repo names no user to serve with: set DATABASE_URL to the address with that user")
    user
  end

  defp user_of(url) when is_binary(url) do
    with %URI{userinfo: info} when is_binary(info) <- URI.parse(url), do: info |> String.split(":") |> hd() |> URI.decode()
  end

  defp user_of(_), do: nil
end
