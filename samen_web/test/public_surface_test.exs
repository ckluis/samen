defmodule SamenWeb.PublicSurfaceTest do
  @moduledoc "The committed list of this package's public surface allows the code of now (docs/compatibility.md)."
  use ExUnit.Case, async: true

  test "nothing that a release promised is gone" do
    root = Path.expand("..", __DIR__)
    now = Samen.Surface.entries(:samen_web, root)
    assert Enum.any?(now, &String.starts_with?(&1, "module "))
    assert {:ok, _} = Samen.Surface.check(Samen.Surface.read!(root), now, Mix.Project.config()[:version])
  end

  test "the options of the route macros are in the list, read by the macro or by a function it gives them to, and no page is" do
    now = Samen.Surface.entries(:samen_web, Path.expand("..", __DIR__))
    for option <- ~w(repo path labels session_name operator_org_id include_aggregate fleet_cockpit records), do: assert("option samen_operator_routes #{option}:" in now, option)
    for option <- ~w(router key_auth prefix help path), do: assert("option samen_mcp_route #{option}:" in now, option)
    # read by `__plane__/1`
    assert "option samen_chat_routes plane:" in now
    refute Enum.any?(now, &(&1 =~ ~r/^(module|function) \S*[a-z]Live\b/ and not (&1 =~ "Samen.Web.ListLive")))
    assert "function Samen.Web.Settings.Reads.principal_ref/3" in now
    refute "module Samen.Web.Settings.Reads" in now
    assert "function Samen.Web.Auth.AccountController.resend_verification/2" in now
  end

  defmodule KeptRouter do
    use Phoenix.Router
    import Phoenix.LiveView.Router
    import Samen.Web.Router

    samen_auth_routes(namespace: Samen.WebTest.Identity, repo: Samen.WebTest.Repo, oidc: [:google])
    samen_module_routes(:csat, Samen.WebTest.Support, repo: Samen.WebTest.Repo)
    samen_unsubscribe_routes(Samen.WebTest.Marketing)
    samen_webhook_routes()
    samen_mcp_route(router: Some.Host.Api.Router, key_auth: Some.Host.KeyPlug)
    samen_ics_routes(:ics, Samen.WebTest.Calendar, repo: Samen.WebTest.Repo)
  end

  test "the addresses that a mail or another service holds are where the macros put them, and in the list" do
    now = Samen.Surface.entries(:samen_web, Path.expand("..", __DIR__))
    routes = for route <- Phoenix.Router.routes(KeptRouter), do: {route.verb, route.path}

    for {method, path} <- Samen.Web.Addresses.all() do
      assert {method, path} in routes or {:*, path} in routes, "#{method} #{path}"
      assert "address #{method} #{path}" in now
    end

    assert Samen.Delivery.Rendering.auth_link(:invite, "t") == "/invite/t"
  end

  test "every function of the pages that a generated app calls is in the list" do
    now = Samen.Surface.entries(:samen_web, Path.expand("..", __DIR__))
    assert "function Samen.UI.account_footer/1" in now

    files = Path.wildcard(Path.expand("../../samen_core/test/fixtures/templates_golden*/**/*.golden", __DIR__), match_dot: true)
    assert length(files) > 100
    called = files |> Enum.flat_map(&Regex.scan(~r/\b(Samen\.(?:Web|UI)(?:\.[A-Z]\w*)*)\.([a-z]\w*[!?]?)[(\/]/, File.read!(&1), capture: :all_but_first)) |> Enum.uniq()
    missing = for [module, name] <- called, not Enum.any?(now, &String.starts_with?(&1, ["function #{module}.#{name}/", "macro #{module}.#{name}/"])), do: "#{module}.#{name}"
    assert called != []
    assert [] == missing
  end
end
