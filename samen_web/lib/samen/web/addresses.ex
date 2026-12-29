defmodule Samen.Web.Addresses do
  @moduledoc false
  # The addresses that something outside the app holds: a mail that was sent, the settings of another service, a calendar program. Within 1.x
  # the framework answers at them, at the paths of the route macros without `:path` (docs/compatibility.md). No other address is promised.

  @spec all() :: [{:get | :post, String.t()}]
  def all do
    [
      # mails
      get: "/login",
      get: "/reset",
      get: "/reset/:token",
      get: "/verify/:token",
      get: "/invite/:token",
      get: "/email/:token",
      get: "/support/csat/:token",
      get: "/unsubscribe/:token",
      # what a mail program calls for "unsubscribe" in one click
      post: "/unsubscribe/:token",
      # the settings of a mail or payment service, an identity provider and an AI client
      post: "/webhooks/:provider",
      get: "/auth/oidc/:provider/callback",
      post: "/mcp",
      get: "/calendar.ics"
    ]
  end
end
