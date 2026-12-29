defmodule Samen.Web.SettingsDataMapTest do
  @moduledoc """
  What the app stores, for an organization (`/settings/privacy/data-map`): real logins and the real router. The page is made from the code, so what it
  has to show is that no stored value is on it, on either plane.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest
  import Samen.VaultTokenAssert

  alias Samen.Scopes.{Crm, Identity}
  alias Samen.Web.Plane
  alias Samen.Web.Settings.DataMapLive
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.RoleHarness, as: H

  @path "/protected-settings/privacy"

  setup do
    before = Application.fetch_env!(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, [Crm, Identity])
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
    ctx = H.setup_accounts()

    Crm.Person
    |> Ash.Changeset.for_create(:create, %{org_id: ctx.org_id, full_name: %{first: "Zoe", last: "Zander"}, emails: [%{address: "zoe@example.test"}]})
    |> Ash.create!(authorize?: false)

    ctx
  end

  defp page(account, ctx, sub), do: account |> H.log_in() |> Browser.open("#{@path}#{sub}?org=#{ctx.org_id}") |> html_response(200)

  defp shows_no_value(html) do
    for value <- ["Zoe", "Zander", "zoe@example.test"], do: refute(html =~ value)
    refute_vault_token(html)
  end

  test "an owner and an admin see every kind of record with its personal fields first, by one link of the page before it", ctx do
    for account <- [ctx.owner, ctx.admin] do
      assert page(account, ctx, "") =~ ~s(href="#{@path}/data-map?org=#{ctx.org_id}")
      html = page(account, ctx, "/data-map")
      assert html =~ ~s(id="data-map-Samen.Scopes.Crm.Person")
      assert html =~ ~s(data-field="emails")
      {people, _} = :binary.match(html, "data-map-Samen.Scopes.Crm.Person")
      {rest, _} = :binary.match(html, "Everything else")
      assert people < rest
      shows_no_value(html)
    end
  end

  test "the download is the same list as CSV", ctx do
    html = page(ctx.owner, ctx, "/data-map")
    [_, encoded] = Regex.run(~r/data:text\/csv;charset=utf-8;base64,([^"]+)/, html)
    csv = Base.decode64!(encoded)
    assert csv == Samen.DataMap.Organization.csv(Samen.DataMap.Organization.kinds())
    assert csv =~ ~s("emails","yes")
    shows_no_value(csv)
  end

  test "a member and a viewer get nothing of it, and nobody gets it without signing in; CONTROL: the owner does", ctx do
    for account <- [ctx.member, ctx.viewer] do
      html = page(account, ctx, "/data-map")
      assert html =~ "privacy-admin-only"
      refute html =~ "data-map-kind"
    end

    assert Browser.open(%{conn: build_conn()}, "#{@path}/data-map?org=#{ctx.org_id}") |> redirected_to() =~ "/login"
    assert page(ctx.owner, ctx, "/data-map") =~ "data-map-kind"
  end

  test "an operator who looks into the organization sees the same list and no value", ctx do
    socket = H.open_socket(H.log_in(ctx.owner), DataMapLive, @path <> "/data-map", ctx.org_id, %{})
    open_impersonation!("op-1", ctx.org_id)
    ref = {:operator, "op-1"}
    mount = %{socket.assigns.samen_mount | plane: Plane.operator("op-1", ctx.org_id, "sess-1")}
    socket = H.navigate(DataMapLive, Phoenix.Component.assign(socket, samen_mount: mount, samen_principal_ref: ref, samen_authorized_orgs: ref), %{})
    assert socket.assigns.acting_scope.actor.plane == :operator
    html = socket.assigns |> DataMapLive.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
    assert html =~ ~s(id="data-map-Samen.Scopes.Crm.Person")
    shows_no_value(html)
  end

  # Nothing personal is read, so there is nothing to mask. The check itself can fail:
  test "a page that did hold a value would be found" do
    assert_raise ExUnit.AssertionError, fn -> shows_no_value("<td>Zoe Zander</td>") end
  end
end
