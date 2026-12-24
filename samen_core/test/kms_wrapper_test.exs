defmodule Samen.KmsWrapperLocalTest do
  @moduledoc "`Samen.Kms.Wrapper.Local`: the wrapper contract over the master keys of the environment."
  use ExUnit.Case, async: false
  use Samen.Kms.WrapperCase, wrapper: Samen.Kms.Wrapper.Local

  alias Samen.Kms.{Keyring, Wrapper}

  @variable "SAMEN_KMS_MASTER_KEYS"

  setup do
    on_exit(fn ->
      System.delete_env(@variable)
      Keyring.forget()
    end)

    set([Keyring.generate_entry("k2"), Keyring.generate_entry("k1")])
  end

  defp set(entries) do
    Keyring.forget()
    System.put_env(@variable, Enum.join(entries, ","))
  end

  test "a version that is not in the keyring is named as such, and the other keys still open" do
    {:ok, "k2", wrapped} = Wrapper.Local.wrap("subject-a", @contract_dek)
    assert {:error, :unknown_version} = Wrapper.Local.unwrap("subject-a", "k3", wrapped)
    assert {:ok, @contract_dek} = Wrapper.Local.unwrap("subject-a", "k2", wrapped)
  end

  test "a keyring that is refused refuses every call with its cause" do
    set(["k1:AAAA"])
    assert {:error, :master_key_wrong_length} = Wrapper.Local.versions()
    assert {:error, :master_key_wrong_length} = Wrapper.Local.wrap("subject-a", @contract_dek)
    assert {:error, :master_key_wrong_length} = Wrapper.Local.unwrap("subject-a", "k1", "x")
    assert {:error, :master_key_wrong_length, message} = Wrapper.Local.readiness([])
    assert message =~ @variable

    set([Keyring.generate_entry("k1")])
    assert :ok = Wrapper.Local.readiness([])
    assert {:ok, ["k1"]} = Wrapper.Local.versions()
  end

  test "the wrapper in use is the configured one, the environment's by default" do
    assert Wrapper.configured() == Wrapper.Local
    Application.put_env(:samen_core, :kms_wrapper, SamenCore.Support.FakeWrapper)
    on_exit(fn -> Application.delete_env(:samen_core, :kms_wrapper) end)
    assert Wrapper.configured() == SamenCore.Support.FakeWrapper
  end
end

defmodule Samen.KmsWrapperFakeTest do
  @moduledoc "The same contract, held by a wrapper that has nothing in common with the environment's."
  use ExUnit.Case, async: false
  use Samen.Kms.WrapperCase, wrapper: SamenCore.Support.FakeWrapper

  alias SamenCore.Support.FakeWrapper

  setup do
    start_supervised!({FakeWrapper, ["k2", "k1"]})
    :ok
  end

  test "an unreachable service is an error with a cause, never a key" do
    {:ok, version, wrapped} = FakeWrapper.wrap("subject-a", @contract_dek)
    FakeWrapper.outage(true)
    assert {:error, :unavailable} = FakeWrapper.unwrap("subject-a", version, wrapped)
    assert {:error, :unavailable, _} = FakeWrapper.readiness([])
    FakeWrapper.outage(false)
    assert {:ok, @contract_dek} = FakeWrapper.unwrap("subject-a", version, wrapped)
  end
end
