defmodule SamenKmsAws.TogetherTest do
  @moduledoc "Amazon's keys beside the master keys two people keep: one key is wrapped under both, whichever of the two is current."
  use SamenKmsAws.Case, async: false

  alias Samen.Kms.{Keyring, Wrapper}

  @dek :crypto.hash(:sha256, "one subject's key")

  setup do
    Keyring.forget()
    System.put_env(Keyring.variable(), Keyring.generate_entry("k1"))

    on_exit(fn ->
      System.delete_env(Keyring.variable())
      Keyring.forget()
      Application.delete_env(:samen_core, :kms_wrapper)
    end)
  end

  defp current(wrappers), do: Application.put_env(:samen_core, :kms_wrapper, wrappers)

  test "an app moves from its keepers to Amazon and back, and the key stays the same" do
    current([Wrapper.Local])
    {:ok, "k1", by_people} = Wrapper.configured().wrap("subject-a", @dek)

    current([SamenKmsAws.Wrapper, Wrapper.Local])
    assert {:ok, ["aws2", "aws1", "k1"]} = Wrapper.configured().versions()
    assert :ok = Wrapper.configured().readiness([])
    assert {:ok, @dek} = Wrapper.configured().unwrap("subject-a", "k1", by_people)
    assert {:ok, "aws2", by_amazon} = Wrapper.configured().wrap("subject-a", @dek)
    assert {:ok, @dek} = Wrapper.configured().unwrap("subject-a", "aws2", by_amazon)

    current([Wrapper.Local, SamenKmsAws.Wrapper])
    assert {:ok, ["k1", "aws2", "aws1"]} = Wrapper.configured().versions()
    assert {:ok, @dek} = Wrapper.configured().unwrap("subject-a", "aws2", by_amazon)
    assert {:ok, "k1", _} = Wrapper.configured().wrap("subject-a", @dek)
  end

  test "nobody keeps a copy of Amazon's key, also after the app has stopped using Amazon" do
    current([SamenKmsAws.Wrapper, Wrapper.Local])
    {:ok, "aws2", by_amazon} = Wrapper.configured().wrap("subject-a", @dek)
    {:ok, "k1", by_people} = Wrapper.Local.wrap("subject-a", @dek)
    assert Wrapper.kept_by("aws2") == :service
    assert Wrapper.kept_by("k1") == :people

    current([Wrapper.Local])
    assert Wrapper.kept_by("aws2", by_amazon) == :service
    current([SamenKmsAws.Wrapper])
    assert Wrapper.kept_by("k1", by_people) == :people
  end

  test "what is wrong at Amazon is said in words, also beside the keepers" do
    current([Wrapper.Local, SamenKmsAws.Wrapper])
    assert Wrapper.describe(:aws_access_denied) =~ "kms:Encrypt and kms:Decrypt"
    System.delete_env("SAMEN_KMS_AWS_KEYS")
    assert {:error, :not_configured, message} = Wrapper.configured().readiness([])
    assert message =~ "SAMEN_KMS_AWS_KEYS"
  end
end
