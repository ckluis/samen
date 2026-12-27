defmodule Samen.MaskingCaseCursorsTest do
  @moduledoc """
  Self-test for `Samen.MaskingCase.refute_token_in_cursors!/1`: the scan of a JSON:API body's pagination links is
  refutable, in every cursor format. A body whose cursors hold clear values passes; a body built from a cursor that
  holds a vault-shaped value, or a masked value, IS detected (the twin), in the JSON form and in the signed form.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  @id "6f1c2c1e-6b1d-4f3a-9a53-0d9b8f2a4e11"

  defp json_cursor(values), do: Base.encode64(Jason.encode!(values))

  defp signed_cursor(values) do
    bytes = :erlang.term_to_binary(values)
    Base.encode64(:crypto.mac(:hmac, :sha256, "a signing key of at least thirty-two bytes", bytes) <> bytes)
  end

  defp body(cursor) do
    url = "http://example.test/api/v1/things?page[after]=" <> URI.encode_www_form(cursor) <> "&page[limit]=2"
    %{"data" => [], "links" => %{"self" => "http://example.test/api/v1/things", "next" => url, "prev" => nil}}
  end

  describe "refute_token_in_cursors!/1" do
    test "passes a body whose cursors hold clear values, in both formats" do
      assert refute_token_in_cursors!(body(json_cursor(["Alpha", @id])))
      assert refute_token_in_cursors!(body(signed_cursor(["Alpha", ~D[2026-01-02], @id])))
    end

    test "passes a body without pagination links" do
      assert refute_token_in_cursors!(%{"data" => []})
      assert refute_token_in_cursors!(%{"data" => [], "links" => %{"self" => "http://example.test/api/v1/things"}})
    end

    test "fails on a cursor that decodes in neither format instead of passing over it" do
      assert_raise ExUnit.AssertionError, fn -> refute_token_in_cursors!(body("bm90IGEgY3Vyc29y")) end
    end
  end

  describe "the twin: a leaking body is detected" do
    test "a vault-shaped value in a JSON cursor" do
      leaking = body(json_cursor([Samen.Vault.generate_token(), @id]))
      assert assert_cursor_leak_detected!(leaking)
      assert_raise ExUnit.AssertionError, fn -> refute_token_in_cursors!(leaking) end
    end

    test "a vault-shaped value in a signed cursor" do
      leaking = body(signed_cursor([Samen.Vault.generate_token(), @id]))
      assert assert_cursor_leak_detected!(leaking)
      assert_raise ExUnit.AssertionError, fn -> refute_token_in_cursors!(leaking) end
    end

    test "a vault-shaped value in an encrypted cursor" do
      secret = "a signing key of at least thirty-two bytes"
      previous = Application.fetch_env(:ash, :keyset_signing_secret)
      Application.put_env(:ash, :keyset_signing_secret, secret)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:ash, :keyset_signing_secret, value)
          :error -> Application.delete_env(:ash, :keyset_signing_secret)
        end
      end)

      key = :crypto.mac(:hmac, :sha256, secret, "ash keyset encryption")
      nonce = :crypto.strong_rand_bytes(12)
      term = :erlang.term_to_binary([Samen.Vault.generate_token(), @id])
      {encrypted, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, term, "ash keyset", true)
      assert assert_cursor_leak_detected!(body(Base.encode64("AKE1" <> nonce <> tag <> encrypted)))
    end

    test "a masked value in a signed cursor" do
      leaking = body(signed_cursor([%Samen.Masked{token: Samen.Vault.generate_token(), label: :dob}, @id]))
      assert assert_cursor_leak_detected!(leaking)
    end

    test "a clean body is not a leak, so the twin is refutable" do
      assert_raise ExUnit.AssertionError, fn -> assert_cursor_leak_detected!(body(json_cursor(["Alpha", @id]))) end
    end
  end
end
