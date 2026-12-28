defmodule Samen.Web.Home.RootPage do
  @moduledoc """
  The page at `/` of a generated app: what a person who is not signed in meets first.

  It names the app and offers "Sign in" and "Create account", and carries no data and no list of the app's
  surfaces. A signed-in person who asks for `/` is sent on to their own page (`/home` by default), so `/` is never
  a second landing next to it.

  The generated `PageController.index/2` is one call into `render/2`; the logic lives here, with the framework, so
  the app authors none of it:

      def index(conn, _params), do: Samen.Web.Home.RootPage.render(conn, name: "Acme", namespace: Acme.Operator, repo: Acme.Repo)

  "Signed in" is decided by the one question every tenant surface asks (`Samen.Web.CurrentOrg.principal?/2`): the
  session carries an authenticated principal, a framework session or the legacy key. The page reads no
  organisation and no person, so there is nothing here to mask.

  ## Options

    * `:name`      - REQUIRED. The app's name, as it is shown.
    * `:namespace` - REQUIRED. The app's Identity namespace (the same one `samen_auth_routes/1` is given).
    * `:repo`      - REQUIRED. The app's repo.
    * `:home_path` - where a signed-in person is sent (default `/home`).
    * `:login_path`, `:signup_path` - where the two links point (defaults `/login`, `/signup`).
  """
  import Plug.Conn

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount

  @doc "Serve `/`: the signed-out page, or a redirect to the person's own page when somebody is signed in."
  @spec render(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def render(%Plug.Conn{} = conn, opts) do
    conn = fetch_session(conn)
    mount = Mount.new(:settings, Keyword.fetch!(opts, :namespace), Keyword.fetch!(opts, :repo))

    if CurrentOrg.principal?(mount, get_session(conn)) do
      conn
      |> put_resp_header("location", Keyword.get(opts, :home_path, "/home"))
      |> send_resp(302, "")
    else
      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, page(opts))
    end
  end

  defp page(opts) do
    name = opts |> Keyword.fetch!(:name) |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
    login = opts |> Keyword.get(:login_path, "/login") |> escape()
    signup = opts |> Keyword.get(:signup_path, "/signup") |> escape()

    """
    <!DOCTYPE html>
    <html lang="#{Samen.Web.Language.tag()}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <title>#{name}</title>
    <style>body{font-family:system-ui;max-width:420px;margin:12vh auto;padding:0 20px;text-align:center}
    h1{margin:0 0 28px;font-size:32px}
    a{display:block;margin:10px 0;padding:12px 16px;border-radius:8px;text-decoration:none;border:1px solid #0e7c5a;color:#0e7c5a}
    a.primary{background:#0e7c5a;color:#fff}</style>
    </head>
    <body>
      <h1>#{name}</h1>
      <a class="primary" href="#{login}">Sign in</a>
      <a href="#{signup}">Create account</a>
    </body></html>
    """
  end

  defp escape(value), do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
