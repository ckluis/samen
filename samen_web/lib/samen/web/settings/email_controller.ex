defmodule Samen.Web.Settings.EmailController do
  @moduledoc false
  # `POST <settings>/security/email`: the one write of `Samen.Web.Settings.EmailLive`, with and without JavaScript.
  #
  # The credential is the caller's own signed-in session's (`Samen.Web.Auth.Reauth.principal/2`), never a posted field. The answer is a
  # redirect with a fixed `status` code that the page words. It is the same whether the new address has an account or not. The operator
  # plane gets 403.
  use Phoenix.Controller, formats: []

  import Plug.Conn

  alias Samen.Identity.EmailChange
  alias Samen.Web.Auth.Reauth
  alias Samen.Web.{Mount, Outcome, RateLimit}
  alias Samen.Web.Settings.EmailLive

  def update(conn, params) do
    mount = conn.private.samen_mount

    if Samen.Web.Settings.Live.operator_plane?(mount) do
      conn |> put_status(403) |> text(EmailLive.message("operator_plane"))
    else
      case Reauth.principal(conn, mount) do
        {:ok, %{credential_id: id}} -> redirect(conn, to: "#{EmailLive.path(mount)}?#{URI.encode_query(Outcome.query(conn, :email, nil, ask(conn, mount, id, params["email"])))}")
        :error -> redirect(conn, to: Mount.label(mount, :login_path, "/login"))
      end
    end
  end

  defp ask(conn, mount, id, %{} = form) do
    mods = conn |> Reauth.mods(mount, id) |> Map.put(:membership, Mount.resource(mount, Membership))
    address = Reauth.text(form["new"])

    with :ok <- if(Samen.Delivery.MailDeclaredNone.declared?(), do: {:error, :no_mail}, else: :ok),
         {:ok, question} <- Reauth.run(conn, mount, id, form["proof"], "email_change_failed", &question(mods, &1, address)) do
      EmailChange.asked(mods, id, question, exists_mail?: fn -> notice_allowed?(address) end)
      "sent"
    else
      {:error, reason} -> code(reason)
    end
  end

  defp ask(_conn, _mount, _id, _form), do: "invalid_address"

  # Counted once the person has proved that it is them: a mistyped password uses up no mail.
  defp question(mods, credential, address),
    do: with(:ok <- RateLimit.check(:email_change_credential, :credential, to_string(credential.id)), do: EmailChange.ask(mods, credential, address))

  # An address with an account is told so at most as often as when somebody signs up with it.
  defp notice_allowed?(address) do
    case Samen.Auth.BlindIndex.compute(String.trim(address)) do
      {:ok, bidx} -> RateLimit.check(:account_exists_notice, :email_bidx, bidx) == :ok
      _ -> false
    end
  end

  @codes ~w(invalid_address same_address rate_limited wrong_password wrong_code no_password no_mail)a
  defp code(reason) when reason in @codes, do: Atom.to_string(reason)

  defp code(reason) do
    Samen.Web.Reads.Guard.report(:settings_email_change, nil, reason)
    "unavailable"
  end
end
