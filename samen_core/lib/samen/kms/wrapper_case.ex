defmodule Samen.Kms.WrapperCase do
  @moduledoc """
  The contract every `Samen.Kms.Wrapper` holds, as tests (ADR-057):

      defmodule MyWrapperTest do
        use ExUnit.Case, async: false
        use Samen.Kms.WrapperCase, wrapper: MyWrapper

        setup do
          # MyWrapper holds two versions, "k2" (the current one) and "k1"
        end
      end

  The module that uses it sets the wrapper up with the versions `"k2"`, current, and `"k1"`. A wrapper that names its versions
  otherwise gives the two, the current one first: `versions: ["aws2", "aws1"]`. `@contract_dek` is the key the tests wrap.
  """

  defmacro __using__(opts) do
    wrapper = Keyword.fetch!(opts, :wrapper)
    [current, older] = Keyword.get(opts, :versions, ["k2", "k1"])

    quote do
      @contract_dek :crypto.hash(:sha256, "a subject key of the wrapper contract")

      describe "the Samen.Kms.Wrapper contract" do
        test "it holds the two versions, the current one first, and is ready" do
          assert {:ok, [unquote(current), unquote(older)]} = unquote(wrapper).versions()
          assert :ok = unquote(wrapper).readiness([])
        end

        test "a key wrapped under the current version opens again, and is not in the wrapped bytes" do
          assert {:ok, unquote(current), wrapped} = unquote(wrapper).wrap("subject-a", @contract_dek)
          assert {:ok, @contract_dek} = unquote(wrapper).unwrap("subject-a", unquote(current), wrapped)
          assert :binary.match(wrapped, @contract_dek) == :nomatch
        end

        test "a wrapped key moved to another subject or another version does not open" do
          {:ok, unquote(current), wrapped} = unquote(wrapper).wrap("subject-a", @contract_dek)
          assert {:error, :decrypt_failed} = unquote(wrapper).unwrap("subject-b", unquote(current), wrapped)
          assert {:error, :decrypt_failed} = unquote(wrapper).unwrap("subject-a", unquote(older), wrapped)
          assert {:ok, @contract_dek} = unquote(wrapper).unwrap("subject-a", unquote(current), wrapped)
        end

        test "a version it does not hold is unknown, and changed bytes do not open" do
          {:ok, unquote(current), wrapped} = unquote(wrapper).wrap("subject-a", @contract_dek)
          assert {:error, :unknown_version} = unquote(wrapper).unwrap("subject-a", "k999999", wrapped)

          last = byte_size(wrapped) - 1
          changed = binary_part(wrapped, 0, last) <> <<Bitwise.bxor(:binary.at(wrapped, last), 1)>>
          assert {:error, :decrypt_failed} = unquote(wrapper).unwrap("subject-a", unquote(current), changed)
          assert {:ok, @contract_dek} = unquote(wrapper).unwrap("subject-a", unquote(current), wrapped)
        end
      end
    end
  end
end
