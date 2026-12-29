defmodule Samen.Web.Settings.DeleteAccountController do
  @moduledoc false
  # `POST <settings>/security/delete-account`: the one write of `Samen.Web.Settings.DeleteAccountLive`, with and without JavaScript. The
  # credential is the caller's own signed-in session's, never a posted field. The operator plane gets 403.
  use Phoenix.Controller, formats: []

  import Plug.Conn

  alias Samen.Identity.AccountDelete
  alias Samen.Web.Auth
  alias Samen.Web.Auth.Reauth
  alias Samen.Web.{Mount, Outcome}
  alias Samen.Web.Settings.{AccountDeletedLive, DeleteAccountLive}

  def delete(conn, params) do
    mount = conn.private.samen_mount

    if Samen.Web.Settings.Live.operator_plane?(mount) do
      conn |> put_status(403) |> text(DeleteAccountLive.message("operator_plane"))
    else
      case Reauth.principal(conn, mount) do
        {:ok, %{credential_id: id}} -> answer(conn, mount, run(conn, mount, id, params["account"]))
        :error -> redirect(conn, to: Mount.label(mount, :login_path, "/login"))
      end
    end
  end

  defp answer(conn, mount, :deleted), do: conn |> Auth.log_out() |> configure_session(renew: true) |> redirect(to: AccountDeletedLive.path(mount))

  defp answer(conn, mount, code),
    do: redirect(conn, to: "#{DeleteAccountLive.path(mount)}?#{URI.encode_query(Outcome.query(conn, :delete_account, nil, code))}")

  defp run(conn, mount, id, %{"sure" => "yes"} = form) do
    mods = Map.merge(DeleteAccountLive.mods(mount, router_module(conn)), Reauth.mods(conn, mount, id))

    with {:ok, asked} <- Reauth.status(mount, id),
         :ok <- if(asked.asks == :password, do: Reauth.limit_password(id), else: :ok),
         {:ok, _places} <- mods |> AccountDelete.run(id, Reauth.text(form["proof"])) |> Reauth.record(mount, id, "account_delete_failed") do
      :deleted
    else
      {:error, reason} -> code(reason)
    end
  end

  defp run(_conn, _mount, _id, _form), do: "not_ticked"

  @codes ~w(rate_limited wrong_password wrong_code no_password last_owner operator_only subscribed changed)a
  defp code(reason) when reason in @codes, do: Atom.to_string(reason)

  defp code(reason) do
    Samen.Web.Reads.Guard.report(:settings_account_delete, nil, reason)
    "unavailable"
  end
end
