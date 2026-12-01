defmodule Samen.Api.CursorGuardTest do
  @moduledoc """
  A page whose pagination cursor carries a vault-routed value is refused, in both cursor formats: the JSON form (base64
  of a JSON list) and the signed form (base64 of a 32-byte MAC followed by an Erlang term). The check is on the value:
  a `masked()` or a string in the exact vault-token grammar. A clear value, a record without a cursor, and a
  string that only starts with the token prefix are not refused.
  """
  use ExUnit.Case, async: true

  alias Samen.Api.CursorGuard

  @id "6f1c2c1e-6b1d-4f3a-9a53-0d9b8f2a4e11"

  defp json_cursor(values), do: Base.encode64(Jason.encode!(values))

  defp signed_cursor(values) do
    bytes = :erlang.term_to_binary(values)
    Base.encode64(:crypto.mac(:hmac, :sha256, "a signing key of at least thirty-two bytes", bytes) <> bytes)
  end

  defp masked, do: %Samen.Masked{token: Samen.Vault.generate_token(), label: :dob}

  defp record(keyset), do: %{__struct__: SamenCore.Support.Clinical.Patient, __metadata__: %{keyset: keyset}}

  defp refused?(cursor), do: match?({:error, %Ash.Error.Query.UnsortableField{}}, CursorGuard.check([record(cursor)]))

  describe "the JSON cursor form" do
    test "a vault-token-shaped value is refused" do
      assert refused?(json_cursor([Samen.Vault.generate_token(), @id]))
    end

    test "a vault-token-shaped value in any position is refused" do
      assert refused?(json_cursor(["Alpha", Samen.Vault.generate_token(), @id]))
    end

    test "clear values are accepted" do
      assert :ok = CursorGuard.check([record(json_cursor(["Alpha", 3, "2026-01-02", nil, @id]))])
    end

    test "a string that only starts with the token prefix is accepted" do
      assert :ok = CursorGuard.check([record(json_cursor(["vt_alpha", "vt_" <> String.duplicate("a", 31), @id]))])
    end
  end

  describe "the signed cursor form" do
    test "a masked value is refused" do
      assert refused?(signed_cursor([masked(), @id]))
    end

    test "a vault-token-shaped value is refused" do
      assert refused?(signed_cursor([Samen.Vault.generate_token(), @id]))
    end

    test "a masked value nested in a structure is refused" do
      assert refused?(signed_cursor([%{"a" => [masked()]}, @id]))
    end

    test "clear values are accepted" do
      assert :ok = CursorGuard.check([record(signed_cursor(["Alpha", 3, ~D[2026-01-02], nil, @id]))])
    end
  end

  describe "what is not a refusal" do
    test "a record without a cursor is accepted" do
      assert :ok = CursorGuard.check([%{__struct__: SamenCore.Support.Clinical.Patient, __metadata__: %{}}])
      assert :ok = CursorGuard.check([])
    end

    test "a cursor that is in neither form cannot be shown clean and is refused" do
      assert refused?("not base64 at all")
      assert refused?(Base.encode64("short"))
      assert refused?(Base.encode64(String.duplicate("x", 64)))
    end

    test "one refused record among clean ones refuses the page" do
      clean = record(json_cursor(["Alpha", @id]))
      assert {:error, _} = CursorGuard.check([clean, record(json_cursor([Samen.Vault.generate_token(), @id])), clean])
    end

    test "the refusal names no field and carries no value" do
      token = Samen.Vault.generate_token()
      {:error, error} = CursorGuard.check([record(json_cursor([token, @id]))])
      refute inspect(error) =~ token
      refute Exception.message(error) =~ token
    end
  end
end
