defmodule Samen.Web.Settings.PasswordController do
  @moduledoc false
  # `POST <settings>/security/password` (`samen_settings_routes` with `spine_sessions: true`): the one write of
  # `Samen.Web.Settings.PasswordLive`, with and without JavaScript. The passwords ride the body of a plain form; the
  # host's `:browser` pipeline checks the CSRF token.
  #
  # The credential and the session are the caller's own signed-in session's (`Samen.Web.Auth.Reauth.principal/2`), never a
  # posted field. The answer is a redirect with a fixed `status` code that the page words. The operator plane gets 403.
  use Phoenix.Controller, formats: []

  import Plug.Conn

  alias Samen.Identity.PasswordChange
  alias Samen.Web.Auth.Reauth
  alias Samen.Web.Mount
  alias Samen.Web.Settings.PasswordLive

  def update(conn, params) do
    mount = conn.private.samen_mount

    if Samen.Web.Settings.Live.operator_plane?(mount) do
      conn |> put_status(403) |> text(PasswordLive.message("operator_plane"))
    else
      case Reauth.principal(conn, mount) do
        {:ok, principal} -> redirect(conn, to: "#{PasswordLive.path(mount)}?#{URI.encode_query(Samen.Web.Outcome.query(conn, :password, nil, change(conn, mount, principal, params["password"])))}")
        :error -> redirect(conn, to: Mount.label(mount, :login_path, "/login"))
      end
    end
  end

  defp change(conn, mount, %{credential_id: id, session_id: session_id}, %{} = form) do
    input = %{current: Reauth.text(form["current"]), new: Reauth.text(form["new"]), code: Reauth.text(form["code"])}

    with :ok <- typed_twice(input.new, form["again"]),
         :ok <- Reauth.limit_password(id),
         {:ok, :changed} <-
           conn
           |> Reauth.mods(mount, id)
           |> PasswordChange.run(id, session_id, input)
           |> with_result()
           |> Reauth.record(mount, id, "password_change_failed") do
      "changed"
    else
      {:error, reason} -> code(reason)
    end
  end

  defp change(_conn, _mount, _principal, _form), do: "wrong_password"

  defp typed_twice(new, new), do: :ok
  defp typed_twice(_new, _again), do: {:error, :mismatch}

  defp with_result({:ok, proof}), do: {:ok, proof, :changed}
  defp with_result({:error, reason}), do: {:error, reason}

  @codes ~w(mismatch rate_limited wrong_password weak_password same_password wrong_code no_password)a
  defp code(reason) when reason in @codes, do: Atom.to_string(reason)

  defp code(reason) do
    Samen.Web.Reads.Guard.report(:settings_password_change, nil, reason)
    "unavailable"
  end
end
