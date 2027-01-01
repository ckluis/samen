defmodule Samen.Web.Auth.LoginLinksTest do
  @moduledoc """
  A person who has no account, or forgot the password, gets on from the sign-in page: the links lead to pages that are there,
  follow the paths the host chose, and are not offered where they cannot work.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  alias Samen.Web.Auth.{LoginLive, Oidc, RegistrationLive, ResetRequestLive}
  alias Samen.Web.Mount

  @endpoint Samen.WebTest.HomeEndpoint

  defmodule OidcRouter do
    @moduledoc false
    use Phoenix.Router
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    scope "/" do
      samen_auth_routes(namespace: Samen.WebTest.Operator, repo: Samen.WebTest.Repo, oidc: [:google, :azure_ad], oidc_path: "/sso")
    end
  end

  setup do
    prev = Application.get_env(:samen_core, :mail_declared_none)
    prev_oidc = Application.get_env(:samen_web, Oidc)

    on_exit(fn ->
      if is_nil(prev), do: Application.delete_env(:samen_core, :mail_declared_none), else: Application.put_env(:samen_core, :mail_declared_none, prev)
      if is_nil(prev_oidc), do: Application.delete_env(:samen_web, Oidc), else: Application.put_env(:samen_web, Oidc, prev_oidc)
    end)
  end

  defp href(html, id) do
    [tag] = Regex.run(~r/<a[^>]*id="#{id}"[^>]*>/, html)
    [_, href] = Regex.run(~r/href="([^"]+)"/, tag)
    href
  end

  # The mount the router really hands the sign-in page, through the session as a request would.
  defp routed_mount(router) do
    route = Enum.find(Phoenix.Router.routes(router), &(&1.path == "/login" and &1.verb == :get))
    {_view, _action, _opts, live_session} = route.metadata.phoenix_live_view
    {_m, _f, [%{"samen_mount" => raw}]} = live_session.extra.session
    Mount.from_session(raw)
  end

  test "LOGINLINKS the sign-in page leads to the reset page and the sign-up page, and both lead back" do
    login = build_conn() |> get("/login") |> html_response(200)

    for {id, form, back} <- [{"login-forgot", "reset-request-form", "reset-login"}, {"login-signup", "registration-form", "registration-login"}] do
      page = build_conn() |> get(href(login, id)) |> html_response(200)
      assert page =~ ~s(id="#{form}")
      assert (build_conn() |> get(href(page, back)) |> html_response(200)) =~ ~s(id="login-form")
    end
  end

  test "the links follow the paths of the host" do
    mount = Mount.new(:auth, Samen.WebTest.Operator, Repo, labels: %{login_path: "/in", reset_path: "/forgot", signup_path: "/join"})
    html = mount_smoke(LoginLive, mount)
    assert href(html, "login-forgot") == "/forgot"
    assert href(html, "login-signup") == "/join"
    assert href(mount_smoke(ResetRequestLive, mount), "reset-login") == "/in"
    assert href(mount_smoke(RegistrationLive, mount), "registration-login") == "/in"
  end

  test "LOGINNOMAIL where no mail is sent, the page says who sets accounts and offers no link that ends there" do
    Application.put_env(:samen_core, :mail_declared_none, true)
    html = build_conn() |> get("/login") |> html_response(200)
    assert html =~ Samen.Delivery.MailDeclaredNone.notice()
    refute html =~ "login-forgot"
    refute html =~ "login-signup"
    assert html =~ ~s(id="login-form")
  end

  test "LOGINPROVIDERS a mounted provider is offered once it has its credentials, never before" do
    mount = routed_mount(OidcRouter)
    Application.put_env(:samen_web, Oidc, providers: %{})
    refute mount_smoke(LoginLive, mount) =~ "Continue with"

    Application.put_env(:samen_web, Oidc, providers: %{google: [client_id: "id", client_secret: "s3cret"], azure_ad: [client_id: "id"]})
    html = mount_smoke(LoginLive, mount)
    assert html =~ ~s(href="/sso/google")
    assert html =~ "Continue with Google"
    refute html =~ "/sso/azure_ad"
    refute html =~ "s3cret"

    # the page that was asked for goes along
    assert mount_smoke(LoginLive, mount, %{"return_to" => "/plan?x=1"}) =~ ~s(href="/sso/google?return_to=%2Fplan%3Fx%3D1")

    # a host that mounted no provider offers none, whatever is configured
    refute mount_smoke(LoginLive, build_mount(:auth)) =~ "Continue with"
  end

  test "LOGINOIDCWORDS a failed identity provider is not called a wrong password" do
    for {code, words} <- [{"oidc_not_configured", "not set up here"}, {"oidc_failed", "did not work"}] do
      html = mount_smoke(LoginLive, build_mount(:auth), %{"error" => code})
      assert html =~ words
      refute html =~ "Invalid email or password."
    end
  end
end
