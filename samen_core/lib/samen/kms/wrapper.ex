defmodule Samen.Kms.Wrapper do
  @moduledoc """
  What holds the master keys of the managed key store (ADR-057): it wraps a subject's key and opens it again. The store keeps
  the wrapped keys in the database; a wrapper keeps the master keys outside it.

  `Samen.Kms.Wrapper.Local` reads them from the environment (`Samen.Kms.Keyring`): the normal path, with two people who each keep
  a copy. A key service is another module with this behaviour, named by `config :samen_core, :kms_wrapper`; `SamenKmsAws.Wrapper`
  (the package `samen_kms_aws`) is Amazon's. A list names several at once, the one that wraps new keys first
  (`Samen.Kms.Wrapper.Together`), so an app can move from one to the other by a rotation, and back.

  The rules every wrapper keeps, proven by `Samen.Kms.WrapperCase`:

    * a wrapped key opens only for the subject and the version it was wrapped for;
    * `wrap/2` uses the current version and says which one that was;
    * a version it does not hold is `{:error, :unknown_version}`, a blob that does not open is `{:error, :decrypt_failed}`,
      and a wrapper that cannot be used answers its cause, an atom. No answer carries a key, or a part of one, in an error.
  """

  @typedoc "The name of a master key version, for example `\"k2\"`."
  @type version :: String.t()

  @doc "Wrap `dek` (32 bytes) for `subject_id` under the current version."
  @callback wrap(subject_id :: String.t(), dek :: binary()) :: {:ok, version(), wrapped :: binary()} | {:error, atom()}

  @doc "Open what `wrap/2` made for `subject_id` under `version`."
  @callback unwrap(subject_id :: String.t(), version(), wrapped :: binary()) ::
              {:ok, dek :: binary()} | {:error, :unknown_version | :decrypt_failed | atom()}

  @doc "The versions it holds, the current one first."
  @callback versions() :: {:ok, [version(), ...]} | {:error, atom()}

  @doc """
  Whether it can be used: `:ok`, or the cause and a message for the operator that names what to set and shows no key.
  Option `:env_reader` is the `Samen.Kms.prod?/1` seam.
  """
  @callback readiness(keyword()) :: :ok | {:error, atom(), String.t()}

  @doc """
  Open what `wrap/2` made with `copy`, a copy of the master key named `version` that a person keeps, instead of the one it holds.
  `{:error, :not_a_copy}` when `copy` is not one entry of that name. OPTIONAL: for a wrapper whose master keys people keep. A
  rotation then asks for the confirmation of two keepers (`Samen.Kms.Rotation`); a key service has no copy to keep.
  """
  @callback unwrap_with_copy(copy :: String.t(), subject_id :: String.t(), version(), wrapped :: binary()) ::
              {:ok, binary()} | {:error, :not_a_copy | :decrypt_failed}

  @doc "What a cause of this wrapper's means, for the operator: one sentence without a key in it. OPTIONAL."
  @callback describe(cause :: atom()) :: String.t()

  @optional_callbacks unwrap_with_copy: 4, describe: 1

  @doc "The wrapper in use: `config :samen_core, :kms_wrapper`, else `Samen.Kms.Wrapper.Local`."
  @spec configured() :: module()
  def configured do
    case Application.get_env(:samen_core, :kms_wrapper, Samen.Kms.Wrapper.Local) do
      [wrapper] -> wrapper
      wrappers when is_list(wrappers) -> Samen.Kms.Wrapper.Together
      wrapper -> wrapper
    end
  end

  @doc "The wrappers in use, the one that wraps new keys first."
  @spec in_use() :: [module()]
  def in_use, do: :samen_core |> Application.get_env(:kms_wrapper, Samen.Kms.Wrapper.Local) |> List.wrap()

  @doc """
  Who keeps the master key named `version`: `:people`, who each hold a copy of it (`c:unwrap_with_copy/4`), or `:service`, which
  gives it to nobody. The wrapper that holds the version says so. For a version no wrapper holds any more, `check` does, the check
  value recorded under it: only a master key of `Samen.Kms.Keyring` makes wrap format 2.
  """
  @spec kept_by(version(), binary() | nil) :: :people | :service
  def kept_by(version, check \\ nil) do
    people? =
      case Enum.find(in_use(), &holds?(&1, version)) do
        nil -> check != nil and Samen.Kms.Crypto.bound?(check)
        wrapper -> takes_copies?(wrapper)
      end

    if people?, do: :people, else: :service
  end

  @doc "Open `wrapped` with a copy a person keeps (`c:unwrap_with_copy/4`), whether or not the app still holds that version."
  @spec open_with_copy(String.t(), String.t(), version(), binary()) :: {:ok, binary()} | {:error, :not_a_copy | :decrypt_failed}
  def open_with_copy(copy, subject_id, version, wrapped) do
    wrapper = Enum.find(in_use(), Samen.Kms.Wrapper.Local, &(takes_copies?(&1) and holds?(&1, version)))
    wrapper.unwrap_with_copy(copy, subject_id, version, wrapped)
  end

  @doc "What `cause` means, in the words of the wrapper in use that has some for it."
  @spec describe(atom()) :: String.t()
  def describe(cause) do
    case Enum.find(in_use(), &(Code.ensure_loaded?(&1) and function_exported?(&1, :describe, 1))) do
      nil -> "The master keys of the managed key store could not be used (#{cause})."
      wrapper -> wrapper.describe(cause)
    end
  end

  defp holds?(wrapper, version) do
    case wrapper.versions() do
      {:ok, versions} -> version in versions
      {:error, _cause} -> false
    end
  end

  defp takes_copies?(wrapper), do: Code.ensure_loaded?(wrapper) and function_exported?(wrapper, :unwrap_with_copy, 4)
end
