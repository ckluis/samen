defmodule Samen.WebTest.TwoFactorPost do
  @moduledoc """
  The three POSTs of the two-factor page, made at `Samen.Web.Auth.TotpEnrollController` by a person with a real session
  of their own (`Samen.Auth.SessionCreate`), for tests that hold a credential and no browser.
  """
  import Plug.Conn

  alias Samen.Web.Auth
  alias Samen.Web.Auth.{TotpEnrollController, TotpPending}
  alias Samen.Scopes.Identity

  @secret_key_base String.duplicate("a", 64)

  @doc "POST `action` (`:confirm`, `:regenerate`, `:disable`) as `credential_id` with `params`; the answer."
  def post(mount, credential_id, action, params) do
    {:ok, _row, raw} =
      Samen.Auth.SessionCreate.create(%{session: Identity.Session, org: Identity.Org, membership: Identity.Membership, user: Identity.User}, credential_id)

    opts = Plug.Session.init(store: :cookie, key: "_test", signing_salt: "test", secret_key_base: @secret_key_base)

    conn =
      Plug.Test.conn(:post, "/settings/security/2fa")
      |> Map.put(:secret_key_base, @secret_key_base)
      |> Plug.Session.call(opts)
      |> fetch_session()
      |> Phoenix.Controller.fetch_flash()
      |> put_private(:samen_mount, mount)
      |> put_session(Auth.session_token_key(), raw)

    apply(TotpEnrollController, action, [conn, params])
  end

  @doc "Enroll as the page does: the page's pending secret, its current code, and the password."
  def enroll(mount, credential_id, password, changes \\ %{}) do
    secret = TotpPending.fetch_or_create(credential_id)

    params = %{
      "totp_secret" => Base.encode32(secret, padding: false),
      "totp_enroll" => %{"code" => NimbleTOTP.verification_code(secret)},
      "confirmation" => password
    }

    post(mount, credential_id, :confirm, Map.merge(params, changes))
  end

  @doc "The query of the redirect `conn` answers with."
  def query(conn) do
    [location] = get_resp_header(conn, "location")
    location |> URI.parse() |> Map.get(:query) |> URI.decode_query()
  end

  @doc "The recovery codes `conn` hands to the landing."
  def codes(conn), do: conn.assigns.flash |> Phoenix.Flash.get(:totp_recovery_codes) |> String.split("\n")
end
