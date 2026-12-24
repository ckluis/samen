defmodule Samen.Web.HomeMaskingTest do
  @moduledoc """
  The person's name on `/home` is a vault-routed field (`User.full_name`). The three proofs every surface that renders
  one owes (`Samen.MaskingCase`):

    * GREEN: on the tenant plane the page names the person in the clear;
    * RED: on an operator plane (an operator looking at the same organisation without a grant) the name is `••••`,
      never the plaintext and never a `vt_*` token, in the value and in the rendered page;
    * SABOTAGE twin: the two reads differ only by plane, and a render that leaked the plaintext IS caught by the
      same scan, so the mask assertion is refutable.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  alias Samen.Identity.Register
  alias Samen.Web.Home.HomeLive
  alias Samen.Web.Mount
  alias Samen.WebTest.Operator, as: Op
  alias Samen.Scopes.Identity

  @plaintext "Ada Lovelace"

  setup do
    n = System.unique_integer([:positive])

    {:ok, account} =
      Register.register(
        %{
          org_name: "Mask Co #{n}",
          first_name: "Ada",
          last_name: "Lovelace",
          email: "home-mask-#{n}@example.test",
          password: "correct horse battery staple"
        },
        %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Samen.WebTest.Repo}
      )

    %{org_id: account.org.id, user_id: account.user.id}
  end

  defp loaded(mount, ctx) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, mount)
    |> Phoenix.Component.assign(:samen_acting_as, false)
    |> Phoenix.Component.assign(:signed_in?, true)
    |> HomeLive.load(ctx.org_id, ctx.user_id)
  end

  defp tenant_mount, do: Mount.new(:settings, Op, Samen.WebTest.Repo)

  defp operator_mount(ctx),
    do: Mount.new(:settings, Op, Samen.WebTest.Repo, plane: Samen.Web.Plane.operator("op-1", ctx.org_id, "test-session"))

  test "GREEN: the tenant plane names the person in the clear", ctx do
    socket = loaded(tenant_mount(), ctx)

    assert_plane_clear!(socket.assigns.person_name, @plaintext)
    assert render_html(HomeLive, socket.assigns) =~ @plaintext
  end

  test "RED: an operator plane without a grant sees the mask, never the name and never a vault token", ctx do
    socket = loaded(operator_mount(ctx), ctx)

    assert_plane_masked!(socket.assigns.person_name, @plaintext)
    assert_masked_dom!(render_html(HomeLive, socket.assigns), ["Ada", "Lovelace", @plaintext])
  end

  test "SABOTAGE twin: only the plane differs between the two reads, and a leaked render is detected", ctx do
    tenant = loaded(tenant_mount(), ctx)
    operator = loaded(operator_mount(ctx), ctx)

    assert_two_plane!(tenant.assigns.person_name, operator.assigns.person_name, @plaintext)

    leaked = render_html(HomeLive, Map.put(operator.assigns, :person_name, @plaintext))
    assert_leak_detected!(leaked, @plaintext)
  end
end
