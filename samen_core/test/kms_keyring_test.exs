defmodule Samen.KmsKeyringTest do
  @moduledoc """
  `Samen.Kms.Keyring` (ADR-057): the master keys of the managed key store, read once from `SAMEN_KMS_MASTER_KEYS`.

  Every malformed keyring is refused without a byte of it in the message; the keys appear in no inspect output; the variable
  leaves the environment once it is read. Each refusal is paired with the good keyring it differs from by one thing.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Samen.Kms.GenerateMasterKey
  alias Samen.Kms.Keyring

  @variable "SAMEN_KMS_MASTER_KEYS"
  @a :binary.copy(<<0xA1>>, 32)
  @b :binary.copy(<<0xB2>>, 32)

  setup do
    clean = fn ->
      System.delete_env(@variable)
      Keyring.forget()
    end

    clean.()
    on_exit(clean)
  end

  defp entry(name, key), do: name <> ":" <> Base.url_encode64(key, padding: false)
  defp prod, do: [env_reader: fn -> :prod end]

  describe "parse/2" do
    test "the first entry is the current version, and each name opens its own key" do
      assert {:ok, ring} = Keyring.parse(entry("k2", @b) <> "," <> entry("k1", @a))
      assert Keyring.versions(ring) == ["k2", "k1"]
      assert {:ok, @b} = Keyring.key(ring, "k2")
      assert {:ok, @a} = Keyring.key(ring, "k1")
      assert :error = Keyring.key(ring, "k3")
    end

    test "space around the entries, a line end and base64 padding are accepted" do
      padded = "k1:" <> Base.url_encode64(@a)
      assert {:ok, ring} = Keyring.parse(" " <> entry("k123456", @b) <> " , " <> padded <> "\n")
      assert Keyring.versions(ring) == ["k123456", "k1"]
      assert {:ok, @a} = Keyring.key(ring, "k1")
    end

    test "each malformed keyring is refused by its cause, naming the variable and the command and no byte of the keyring" do
      good = entry("k1", @a)
      secret = Base.url_encode64(@b, padding: false)

      refused = [
        {:master_keys_missing, ""},
        {:master_keys_missing, "  \n"},
        {:master_keys_malformed, secret},
        {:master_keys_malformed, good <> "," <> secret},
        {:master_keys_malformed, good <> ","},
        {:master_keys_malformed, "K2:" <> secret},
        {:master_keys_malformed, "k:" <> secret},
        {:master_keys_malformed, "k1234567:" <> secret},
        {:master_keys_malformed, "k2x:" <> secret},
        {:master_keys_malformed, "k2\n:" <> secret},
        {:master_keys_malformed, secret <> ":k2"},
        {:master_keys_malformed, "k2:" <> binary_part(secret, 0, 42) <> "!"},
        {:master_key_wrong_length, "k2:" <> Base.url_encode64(binary_part(@b, 0, 31), padding: false)},
        {:master_key_wrong_length, "k2:" <> Base.url_encode64(@b <> "x", padding: false)},
        {:master_key_wrong_length, "k2:"},
        {:master_key_duplicate, good <> "," <> entry("k1", @b)},
        {:master_key_duplicate, good <> "," <> entry("k2", @a)}
      ]

      for {cause, text} <- refused do
        assert {:error, ^cause, message} = Keyring.parse(text)
        assert message =~ @variable
        assert message =~ "mix samen.kms.generate_master_key"
        for part <- parts(text), do: refute(message =~ part)
      end

      assert {:ok, _} = Keyring.parse(good)
      assert {:ok, _} = Keyring.parse(good <> "," <> entry("k2", @b))
    end

    test "the message says which entry is wrong" do
      assert {:error, :master_key_wrong_length, message} = Keyring.parse(entry("k1", @a) <> ",k2:AAAA")
      assert message =~ "entry 2"
    end
  end

  # every run of 8 characters of the keyring: a message that quotes any part of a key holds one of them
  defp parts(text) do
    for start <- 0..max(byte_size(text) - 8, 0), byte_size(text) >= 8, do: binary_part(text, start, 8)
  end

  describe "what shows a key" do
    test "inspect shows the names and no key, for the keyring and for what holds it" do
      {:ok, ring} = Keyring.parse(entry("k1", @a))
      shown = inspect(ring, limit: :infinity, structs: false) <> inspect(ring) <> inspect(%{state: [ring]}, limit: :infinity)

      assert inspect(ring) =~ "k1"
      for form <- [@a, inspect(@a), Base.url_encode64(@a, padding: false), Base.encode16(@a), inspect(:binary.bin_to_list(@a))] do
        refute shown =~ form
      end
    end

    test "the variable leaves the environment when it has been read, and the keyring stays" do
      System.put_env(@variable, entry("k1", @a))
      assert {:ok, ring} = Keyring.load()
      assert System.get_env(@variable) == nil
      assert {:ok, @a} = Keyring.key(ring, "k1")

      assert {:ok, again} = Keyring.load(prod())
      assert {:ok, @a} = Keyring.key(again, "k1")
    end

    test "a refused variable stays, so that every later read is refused for the same cause" do
      System.put_env(@variable, "k1:AAAA")
      assert {:error, :master_key_wrong_length, _} = Keyring.load()
      assert {:error, :master_key_wrong_length, _} = Keyring.load()
    end

    test "callers that load at the same moment all get the configured key" do
      for _ <- 1..20 do
        Keyring.forget()
        System.put_env(@variable, entry("k1", @a))

        keys = 1..8 |> Enum.map(fn _ -> Task.async(fn -> with {:ok, ring} <- Keyring.load(), do: Keyring.key(ring, "k1") end) end) |> Task.await_many()
        assert Enum.uniq(keys) == [{:ok, @a}]
      end
    end
  end

  describe "the development key" do
    test "outside production an unset variable reads as the published development key" do
      assert {:ok, ring} = Keyring.load()
      assert Keyring.versions(ring) == ["k1"]
      {:ok, key} = Keyring.key(ring, "k1")
      assert byte_size(key) == 32
      Keyring.forget()
      assert {:ok, ^key} = Keyring.key(elem(Keyring.load(), 1), "k1")
    end

    test "production refuses an unset variable, and refuses the development key under any name" do
      assert {:error, :master_keys_missing, message} = Keyring.load(prod())
      assert message =~ @variable

      {:ok, ring} = Keyring.load()
      {:ok, development} = Keyring.key(ring, "k1")

      # the keyring a development build held is not taken over by a production read either
      assert {:error, :master_key_development, _} = Keyring.load(prod())

      Keyring.forget()
      System.put_env(@variable, entry("k2", @a) <> "," <> entry("k7", development))
      assert {:error, :master_key_development, message} = Keyring.load(prod())
      refute message =~ Base.url_encode64(development, padding: false)
      assert {:ok, _} = Keyring.load()

      Keyring.forget()
      System.put_env(@variable, entry("k2", @a))
      assert {:ok, _} = Keyring.load(prod())
    end
  end

  describe "mix samen.kms.generate_master_key" do
    test "prints one entry the keyring accepts, a new key each time" do
      [one, two] = for _ <- 1..2, do: capture_io(fn -> GenerateMasterKey.run([]) end) |> String.trim()
      assert one != two
      for text <- [one, two], do: assert({:ok, _} = Keyring.parse(text, prod()))
      # 32 bytes in URL-safe base64 without padding, as the guide shows the variable
      assert one =~ ~r/\Ak1:[A-Za-z0-9_-]{43}\z/
    end

    test "--name names the version, and a name the keyring refuses is refused" do
      assert "k7:" <> _ = capture_io(fn -> GenerateMasterKey.run(["--name", "k7"]) end)
      error = assert_raise Mix.Error, fn -> GenerateMasterKey.run(["--name", "seven"]) end
      assert error.message =~ "k1"
      assert_raise Mix.Error, fn -> GenerateMasterKey.run(["--nome", "k7"]) end
    end
  end
end
