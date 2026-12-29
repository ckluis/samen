defmodule Samen.Web.Auth.EmailChangeController do
  @moduledoc false
  # `POST /email/:token`: the holder of the new mailbox makes the change (`Samen.Identity.EmailChange.confirm/2`). The host's `:browser`
  # pipeline checks the CSRF token. A link that is unknown, used, too old or ended is one answer.
  use Phoenix.Controller, formats: []

  alias Samen.Identity.EmailChange
  alias Samen.Web.Auth.EmailChangeLive
  alias Samen.Web.Outcome

  def confirm(conn, %{"token" => token}) do
    mount = conn.private.samen_mount

    code =
      case EmailChange.confirm(EmailChangeLive.mods(mount), token) do
        {:ok, _credential_id} ->
          "changed"

        {:error, reason} when reason in [:invalid_token, :address_taken] ->
          Atom.to_string(reason)

        {:error, reason} ->
          Samen.Web.Reads.Guard.report(:email_change_confirm, nil, reason)
          "unavailable"
      end

    redirect(conn, to: "#{EmailChangeLive.path(mount, token)}?#{URI.encode_query(Outcome.query(conn, :email_change, nil, code))}")
  end
end
