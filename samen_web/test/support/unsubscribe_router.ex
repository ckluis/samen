defmodule Samen.WebTest.UnsubscribeRouter do
  @moduledoc "A host's router with the page to unsubscribe, in a scope without a pipeline as `samen_unsubscribe_routes/2` asks."
  use Phoenix.Router

  import Samen.Web.Router

  scope "/" do
    samen_unsubscribe_routes(Samen.WebTest.Marketing)
    samen_unsubscribe_routes(Samen.WebTest.Fleet, path: "/no-marketing", labels: %{title: "<Acme>"})
  end
end
