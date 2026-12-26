defmodule Samen.Web.Outcome do
  @moduledoc false
  # What a plain POST did, carried to the page it goes back to: `status=<code>` with a signature of the code, the page and the organisation,
  # made by the controller that did it and good for a minute. The page words a code only with its signature, so an address somebody wrote,
  # or one kept from an earlier time, says nothing.
  #
  # It is not a flash: a host's `:browser` pipeline may not fetch one, and the message would be lost there.

  @salt "samen.web.outcome.v1"
  @seconds 60

  @doc "The query of the redirect that says `code` on `page` (a name both sides use), as a keyword list."
  @spec query(Plug.Conn.t(), atom(), String.t() | nil, atom() | String.t()) :: keyword()
  def query(conn, page, org_id, code), do: [status: code, signed: Phoenix.Token.sign(conn, @salt, {page, org_id, to_string(code)})]

  @doc "The code the parameters of `page` carry, or `nil` when no controller has just said it."
  @spec code(Phoenix.LiveView.Socket.t(), atom(), String.t() | nil, map()) :: String.t() | nil
  def code(socket, page, org_id, %{"status" => code, "signed" => signed}) when is_binary(code) and is_binary(signed) do
    case Phoenix.Token.verify(socket, @salt, signed, max_age: @seconds) do
      {:ok, {^page, ^org_id, ^code}} -> code
      _not_said -> nil
    end
  end

  def code(_socket, _page, _org_id, _params), do: nil
end
