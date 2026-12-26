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

  test "a version it holds is kept by people, who can open what was wrapped under it with their copy" do
    [k2, k1] = [Keyring.generate_entry("k2"), Keyring.generate_entry("k1")]
    set([k2, k1])
    assert Wrapper.kept_by("k1") == :people
    {:ok, "k2", wrapped} = Wrapper.Local.wrap("subject-a", @contract_dek)
    assert {:ok, @contract_dek} = Wrapper.open_with_copy(k2, "subject-a", "k2", wrapped)
    assert {:error, :not_a_copy} = Wrapper.open_with_copy(k1, "subject-a", "k2", wrapped)
  end

  test "the wrapper in use is the configured one, the environment's by default" do
    assert Wrapper.configured() == Wrapper.Local
    Application.put_env(:samen_core, :kms_wrapper, SamenCore.Support.FakeWrapper)
    on_exit(fn -> Application.delete_env(:samen_core, :kms_wrapper) end)
    assert Wrapper.configured() == SamenCore.Support.FakeWrapper
    Application.put_env(:samen_core, :kms_wrapper, [SamenCore.Support.FakeWrapper])
    assert Wrapper.configured() == SamenCore.Support.FakeWrapper
    assert Wrapper.in_use() == [SamenCore.Support.FakeWrapper]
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

defmodule Samen.KmsWrapperTogetherTest do
  @moduledoc "The same contract, held by two wrappers of which each has one of the versions, and what is refused when they do not fit together."
  use ExUnit.Case, async: false
  use Samen.Kms.WrapperCase, wrapper: Samen.Kms.Wrapper.Together

  alias Samen.Kms.{Keyring, Wrapper}
  alias SamenCore.Support.FakeWrapper

  defmodule Speaks do
    @moduledoc false
    # a wrapper that has words for its causes, and holds nothing
    def versions, do: {:error, :speechless}
    def describe(cause), do: "It says #{cause}."
  end

  setup do
    start_supervised!({FakeWrapper, ["k2"]})
    keyring([Keyring.generate_entry("k1")])
    Application.put_env(:samen_core, :kms_wrapper, [FakeWrapper, Wrapper.Local])

    on_exit(fn ->
      Application.delete_env(:samen_core, :kms_wrapper)
      System.delete_env(Keyring.variable())
      Keyring.forget()
    end)
  end

  defp keyring(entries) do
    Keyring.forget()
    System.put_env(Keyring.variable(), Enum.join(entries, ","))
  end

  test "the first of the list wraps, each opens its own, and the other order changes only who wraps" do
    assert Wrapper.configured() == Wrapper.Together
    {:ok, "k2", by_service} = Wrapper.Together.wrap("subject-a", @contract_dek)
    Application.put_env(:samen_core, :kms_wrapper, [Wrapper.Local, FakeWrapper])
    assert {:ok, ["k1", "k2"]} = Wrapper.Together.versions()
    {:ok, "k1", by_people} = Wrapper.Together.wrap("subject-a", @contract_dek)
    assert {:ok, @contract_dek} = Wrapper.Together.unwrap("subject-a", "k2", by_service)
    assert {:ok, @contract_dek} = Wrapper.Together.unwrap("subject-a", "k1", by_people)
    assert {:error, :decrypt_failed} = Wrapper.Together.unwrap("subject-a", "k1", by_service)
  end

  test "a name that both hold, a wrapper that cannot say what it holds, and an empty list are refused" do
    keyring([Keyring.generate_entry("k2")])
    assert {:error, :master_key_duplicate} = Wrapper.Together.wrap("subject-a", @contract_dek)
    assert {:error, :master_key_duplicate} = Wrapper.Together.unwrap("subject-a", "k2", "x")
    assert {:error, :master_key_duplicate, message} = Wrapper.Together.readiness([])
    assert message =~ "the same name"

    keyring(["k1:AAAA"])
    assert {:error, :master_key_wrong_length} = Wrapper.Together.versions()
    assert {:error, :master_key_wrong_length} = Wrapper.Together.wrap("subject-a", @contract_dek)
    assert {:error, :master_key_wrong_length, message} = Wrapper.Together.readiness([])
    assert message =~ Keyring.variable()

    Application.put_env(:samen_core, :kms_wrapper, [])
    assert Wrapper.configured() == Wrapper.Together
    assert {:error, :not_configured} = Wrapper.Together.versions()
    assert {:error, :not_configured, message} = Wrapper.Together.readiness([])
    assert message =~ ":kms_wrapper"
  end

  test "who keeps a version is said by the wrapper that holds it, else by what was wrapped under it" do
    {:ok, "k2", by_service} = FakeWrapper.wrap("subject-a", @contract_dek)
    {:ok, "k1", by_people} = Wrapper.Local.wrap("subject-a", @contract_dek)
    assert Wrapper.kept_by("k1", by_service) == :people
    assert Wrapper.kept_by("k2", by_people) == :service
    # held by none
    assert Wrapper.kept_by("k9", by_people) == :people
    assert Wrapper.kept_by("k9", by_service) == :service
    assert Wrapper.kept_by("k9") == :service
    # the wrapper that held it is gone from the list, or cannot say what it holds
    Application.put_env(:samen_core, :kms_wrapper, [FakeWrapper])
    assert Wrapper.kept_by("k1", by_people) == :people
    Application.put_env(:samen_core, :kms_wrapper, [Speaks])
    assert Wrapper.kept_by("k1", by_people) == :people
    assert Wrapper.kept_by("k1", by_service) == :service
  end

  test "a copy opens what people's master key wrapped, also when the app no longer holds that key" do
    entry = Keyring.generate_entry("k1")
    keyring([entry])
    {:ok, "k1", wrapped} = Wrapper.Local.wrap("subject-a", @contract_dek)
    assert {:ok, @contract_dek} = Wrapper.open_with_copy(entry, "subject-a", "k1", wrapped)
    Application.put_env(:samen_core, :kms_wrapper, [FakeWrapper])
    assert {:ok, @contract_dek} = Wrapper.open_with_copy(entry, "subject-a", "k1", wrapped)
    assert {:error, :decrypt_failed} = Wrapper.open_with_copy(Keyring.generate_entry("k1"), "subject-a", "k1", wrapped)
  end

  test "a copy opens what people's master key wrapped, also when a key service now has a version of the same name" do
    entry = Keyring.generate_entry("k2")
    keyring([entry])
    {:ok, "k2", wrapped} = Wrapper.Local.wrap("subject-a", @contract_dek)
    keyring([Keyring.generate_entry("k1")])
    # the service holds k2 and takes no copies; the keyring takes copies and no longer holds k2
    assert {:ok, ["k2", "k1"]} = Wrapper.Together.versions()
    assert {:ok, @contract_dek} = Wrapper.open_with_copy(entry, "subject-a", "k2", wrapped)
  end

  test "a cause is described in the words of the wrapper that has some" do
    assert Wrapper.describe(:some_cause) == "The master keys of the managed key store could not be used (some_cause)."
    Application.put_env(:samen_core, :kms_wrapper, [FakeWrapper, Speaks])
    assert Wrapper.describe(:some_cause) == "It says some_cause."
  end
end
