defmodule Samen.Web.NameRenderingMaskingTest do
  @moduledoc """
  A person's name is a vault-routed field. Every surface that renders a resolved `full_name` shares one strict
  reading of it (`Samen.Web.Settings.Profile.name_text/1`): the clear `"First Last"` where the plane resolved it, the
  plane's own mask (`%Samen.Masked{}` -> `••••`) where it did not, and a name that came back UNRESOLVED (the vault
  token itself, as a plain string) is no name at all: it renders the surface's own "no name" text, never the token.

  The three proofs (`Samen.MaskingCase`) per surface: green (a resolved name renders), red (a masked name renders
  `••••`, an unresolved one renders no vault token) and the sabotage twin (a render of the raw value IS caught by
  the same scan, so the assertion is refutable).
  """
  use ExUnit.Case, async: true
  use Samen.MaskingCase

  alias Samen.Masked
  alias Samen.Web.ObjectRef.FieldValue
  alias Samen.Web.Operator.Live, as: OperatorLive
  alias Samen.Web.Settings.Profile

  @json ~s({"first":"Ada","last":"Lovelace"})

  defp unresolved, do: Samen.Vault.generate_token()
  defp masked, do: %Masked{token: "vt_masked", label: :full_name}

  describe "Profile.name_text/1 and display_name/1" do
    test "a resolved name reads as First Last; an unresolved token is no name" do
      assert Profile.name_text(@json) == "Ada Lovelace"
      assert Profile.name_text(%Samen.Type.FullName{first: "Ada", last: "Lovelace"}) == "Ada Lovelace"
      assert Profile.name_text(unresolved()) == nil
      assert Profile.name_text(nil) == nil
      assert Profile.display_name(%{full_name: unresolved()}) == nil
      assert Profile.display_name(%{full_name: @json}) == "Ada Lovelace"
    end
  end

  describe "FieldValue.full_name/2" do
    test "FieldValue.full_name renders a resolved name in the clear" do
      assert_plane_clear!(FieldValue.full_name(@json), "Ada Lovelace")
    end

    test "FieldValue.full_name renders a masked name as the mask, never the name" do
      assert_plane_masked!(FieldValue.full_name(masked()), "Ada Lovelace")
    end

    test "FieldValue.full_name renders no vault token for a name that came back unresolved" do
      token = unresolved()
      out = FieldValue.full_name(token)

      Samen.VaultTokenAssert.refute_vault_token(to_string(out))
      assert out == "—"
      assert FieldValue.full_name(token, "Display Name") == "Display Name"
    end

    test "FieldValue.full_name sabotage twin: a render of the raw unresolved value is detected by the same scan" do
      token = unresolved()
      assert_leak_detected!("<td>#{token}</td>", token)
      assert Samen.Vault.tokens_in("<td>#{token}</td>") == [token]
    end
  end

  describe "Operator.Live.render_name/1" do
    test "Operator.Live.render_name renders a resolved name in the clear" do
      assert_plane_clear!(OperatorLive.render_name(@json), "Ada Lovelace")
    end

    test "Operator.Live.render_name renders a masked name as the mask, never the name" do
      assert_plane_masked!(OperatorLive.render_name(masked()), "Ada Lovelace")
    end

    test "Operator.Live.render_name renders no vault token for a name that came back unresolved" do
      out = OperatorLive.render_name(unresolved())

      Samen.VaultTokenAssert.refute_vault_token(to_string(out))
      assert out == "—"
    end

    test "Operator.Live.render_name sabotage twin: a render of the raw unresolved value is detected by the same scan" do
      token = unresolved()
      assert_leak_detected!("<td>#{token}</td>", token)
    end
  end
end
