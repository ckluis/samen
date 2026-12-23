defmodule Samen.WebTest.OperatorMountRouter do
  @moduledoc """
  Framework modules mounted on the OPERATOR plane with the route macros alone: no pipeline gate and no `on_mount` of the
  host's own, so what refuses a visitor here is what the framework attaches (`operator_plane_mount_test.exs`).

  `/desk/*` names the host's operator authority; `/unwired/*` names none.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Samen.Web.Router

  @labels %{otp_app: :samen_web_security_test_host, title: "Desk"}
  @wired Map.put(@labels, :operator_authority, {__MODULE__, :operator_role, []})

  @doc "The host's operator authority: the role the test granted the principal."
  def operator_role(principal_id), do: Application.get_env(:samen_web, :operator_mount_test_roles, %{})[principal_id]

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
  end

  scope "/" do
    pipe_through(:browser)

    samen_module_routes(:crm, Samen.WebTest.Crm, repo: Samen.WebTest.Repo, plane: :operator, path: "/desk/crm", labels: @wired)
    samen_module_routes(:crm, Samen.WebTest.Crm, repo: Samen.WebTest.Repo, plane: :operator, path: "/unwired/crm", labels: @labels)
    samen_csv_routes(:csv, Samen.WebTest.Crm, repo: Samen.WebTest.Repo, plane: :operator, path: "/desk/csv", labels: @wired)
    samen_ai_routes(:ai, Samen.WebTest.Crm, repo: Samen.WebTest.Repo, plane: :operator, path: "/desk/ai", labels: @wired)
    samen_chat_routes(:chat, Samen.WebTest.Chat, repo: Samen.WebTest.Repo, plane: :operator, path: "/desk/chat", labels: @wired)

    samen_notifications_routes(:notifications, Samen.WebTest.Primitives,
      repo: Samen.WebTest.Repo,
      plane: :operator,
      path: "/desk/notifications",
      labels: @wired
    )
  end
end

defmodule Samen.WebTest.OperatorMountEndpoint do
  @moduledoc "The endpoint of `Samen.WebTest.OperatorMountRouter`, driven by `Phoenix.ConnTest` / `Phoenix.LiveViewTest`."
  use Phoenix.Endpoint, otp_app: :samen_web

  socket("/live", Phoenix.LiveView.Socket)
  plug(Plug.Parsers, parsers: [:urlencoded, :multipart], pass: ["*/*"])
  plug(Plug.Session, store: :cookie, key: "_samen_web_operator_mount_test", signing_salt: "op-mount-salt", same_site: "Lax")
  plug(Samen.WebTest.OperatorMountRouter)
end
