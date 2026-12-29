defmodule Samen.Web.UnsubscribeController do
  @moduledoc """
  The page a marketing email's link to unsubscribe opens (ADR-014 §7), mounted by `Samen.Web.Router.samen_unsubscribe_routes/2`. The
  rules are in `Samen.Web.Marketing.UnsubscribePage`.
  """
  use Phoenix.Controller, formats: [:html]

  alias Samen.Web.Marketing.UnsubscribePage

  # the route has no pipeline
  plug(Samen.Web.Language)

  def show(conn, %{"token" => token}), do: UnsubscribePage.show(conn, token, conn.private.samen_unsubscribe)
  def confirm(conn, %{"token" => token}), do: UnsubscribePage.confirm(conn, token, conn.private.samen_unsubscribe)
end
