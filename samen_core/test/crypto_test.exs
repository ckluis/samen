defmodule Samen.KmsCryptoTest do
  @moduledoc """
  Unit tests for `Samen.Kms.Crypto` — the envelope-crypto primitives (T1.4).

  Tests:
  - AES-256-GCM encrypt/decrypt round-trip.
  - Wrap/unwrap round-trip (DEK envelope).
  - Tampered ciphertext fails the GCM tag check and returns {:error, :decrypt_failed}
    (never garbage plaintext — fail-closed).
  - Wrong key fails the tag check.
  - Pseudonym derivation: same input → same output; different subjects → different;
    different DEKs → different; hex-encoded 64-char output.
  """
  use ExUnit.Case, async: true

  alias Samen.Kms.Crypto

  @master_key :crypto.strong_rand_bytes(32)

  describe "generate_dek/0" do
    test "generates 32 random bytes" do
      dek = Crypto.generate_dek()
      assert byte_size(dek) == 32
    end

    test "two DEKs are not equal (with overwhelming probability)" do
      refute Crypto.generate_dek() == Crypto.generate_dek()
    end
  end

  describe "wrap/unwrap round-trip" do
    test "unwrap recovers the original DEK" do
      dek = Crypto.generate_dek()
      wrapped = Crypto.wrap(@master_key, dek)
      assert {:ok, ^dek} = Crypto.unwrap(@master_key, wrapped)
    end

    test "wrong master key fails the tag check" do
      dek = Crypto.generate_dek()
      wrapped = Crypto.wrap(@master_key, dek)
      wrong_master = :crypto.strong_rand_bytes(32)
      assert {:error, :decrypt_failed} = Crypto.unwrap(wrong_master, wrapped)
    end

    test "tampered wrapped blob fails the tag check" do
      dek = Crypto.generate_dek()
      wrapped = Crypto.wrap(@master_key, dek)
      # Flip one byte in the ciphertext portion (after iv + tag).
      <<iv_tag::binary-size(28), rest::binary>> = wrapped
      tampered = iv_tag <> flip_byte(rest)
      assert {:error, :decrypt_failed} = Crypto.unwrap(@master_key, tampered)
    end
  end

  describe "wrap_bound/unwrap_bound (wrap format 2: the wrapped key names its subject and its version)" do
    test "bound?/1 knows the form, whichever master key made it, and nothing else" do
      wrapped = Crypto.wrap_bound(@master_key, Crypto.generate_dek(), "subject-a", "k1")
      assert Crypto.bound?(wrapped)
      assert Crypto.bound?(Crypto.wrap_bound(Crypto.generate_dek(), Crypto.generate_dek(), "subject-b", "k9"))
      <<2, sealed::binary>> = wrapped
      for other <- ["", <<2>>, sealed, <<1>> <> sealed, wrapped <> "x", binary_part(wrapped, 0, byte_size(wrapped) - 1)], do: refute(Crypto.bound?(other))
    end

    setup do
      dek = Crypto.generate_dek()
      {:ok, dek: dek, wrapped: Crypto.wrap_bound(@master_key, dek, "subject-a", "k1")}
    end

    test "it opens for the subject and the version it was wrapped for", %{dek: dek, wrapped: wrapped} do
      assert {:ok, ^dek} = Crypto.unwrap_bound(@master_key, wrapped, "subject-a", "k1")
      # the format byte, the IV, the tag and the 32 bytes of the key
      assert <<2, _::binary-size(12 + 16 + 32)>> = wrapped
      refute Crypto.wrap_bound(@master_key, dek, "subject-a", "k1") == wrapped
    end

    test "moved to another subject or another version it does not open", %{dek: dek, wrapped: wrapped} do
      assert {:error, :decrypt_failed} = Crypto.unwrap_bound(@master_key, wrapped, "subject-b", "k1")
      assert {:error, :decrypt_failed} = Crypto.unwrap_bound(@master_key, wrapped, "subject-a", "k2")
      # the boundary between the two names is part of what is authenticated
      assert {:error, :decrypt_failed} = Crypto.unwrap_bound(@master_key, Crypto.wrap_bound(@master_key, dek, "1a", "k"), "a", "k1")
      assert {:ok, ^dek} = Crypto.unwrap_bound(@master_key, wrapped, "subject-a", "k1")
    end

    test "another master key, a changed byte, a cut blob and another format are refused", %{dek: dek, wrapped: wrapped} do
      <<format, rest::binary>> = wrapped

      for refused <- [
            <<format>> <> flip_byte(rest),
            binary_part(wrapped, 0, byte_size(wrapped) - 1),
            <<1>> <> rest,
            "",
            <<2>>,
            Crypto.wrap(@master_key, dek)
          ] do
        assert {:error, :decrypt_failed} = Crypto.unwrap_bound(@master_key, refused, "subject-a", "k1")
      end

      assert {:error, :decrypt_failed} = Crypto.unwrap_bound(:crypto.strong_rand_bytes(32), wrapped, "subject-a", "k1")
      # a format 2 key does not open as format 1 either
      assert {:error, :decrypt_failed} = Crypto.unwrap(@master_key, rest)
      assert {:ok, ^dek} = Crypto.unwrap_bound(@master_key, wrapped, "subject-a", "k1")
    end
  end

  describe "encrypt/decrypt round-trip" do
    test "decrypt recovers the original plaintext" do
      dek = Crypto.generate_dek()
      plaintext = "test@example.com"
      blob = Crypto.encrypt(dek, plaintext)
      assert {:ok, ^plaintext} = Crypto.decrypt(dek, blob)
    end

    test "wrong key fails — never returns garbage plaintext (fail-closed)" do
      dek = Crypto.generate_dek()
      blob = Crypto.encrypt(dek, "secret@example.com")
      wrong_dek = Crypto.generate_dek()
      assert {:error, :decrypt_failed} = Crypto.decrypt(wrong_dek, blob)
    end

    test "tampered ciphertext fails the tag check" do
      dek = Crypto.generate_dek()
      blob = Crypto.encrypt(dek, "secret")
      # Flip a byte in the ciphertext portion.
      <<iv_tag::binary-size(28), rest::binary>> = blob
      tampered = iv_tag <> flip_byte(rest)
      assert {:error, :decrypt_failed} = Crypto.decrypt(dek, tampered)
    end

    test "encrypt produces unique blobs (random IV)" do
      dek = Crypto.generate_dek()
      blob1 = Crypto.encrypt(dek, "same plaintext")
      blob2 = Crypto.encrypt(dek, "same plaintext")
      refute blob1 == blob2
    end
  end

  describe "pseudonym/2" do
    setup do
      {:ok, dek: Crypto.generate_dek()}
    end

    test "same DEK + same subject_id → same pseudonym", %{dek: dek} do
      p1 = Crypto.pseudonym(dek, "subj-aaa")
      p2 = Crypto.pseudonym(dek, "subj-aaa")
      assert p1 == p2
    end

    test "same DEK + different subject_ids → different pseudonyms", %{dek: dek} do
      p1 = Crypto.pseudonym(dek, "subj-aaa")
      p2 = Crypto.pseudonym(dek, "subj-bbb")
      refute p1 == p2
    end

    test "different DEKs → different pseudonyms for same subject" do
      dek1 = Crypto.generate_dek()
      dek2 = Crypto.generate_dek()
      p1 = Crypto.pseudonym(dek1, "subj-aaa")
      p2 = Crypto.pseudonym(dek2, "subj-aaa")
      refute p1 == p2
    end

    test "pseudonym is 64-char lowercase hex", %{dek: dek} do
      p = Crypto.pseudonym(dek, "subj-aaa")
      assert String.length(p) == 64
      assert p =~ ~r/\A[0-9a-f]+\z/
    end
  end

  # Flip the first byte to produce a tampered blob.
  defp flip_byte(<<b, rest::binary>>), do: <<Bitwise.bxor(b, 0xFF), rest::binary>>
  defp flip_byte(<<>>), do: <<0xFF>>
end
