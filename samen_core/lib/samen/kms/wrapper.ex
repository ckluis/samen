defmodule Samen.Kms.Wrapper do
  @moduledoc """
  What holds the master keys of the managed key store (ADR-057): it wraps a subject's key and opens it again. The store keeps
  the wrapped keys in the database; a wrapper keeps the master keys outside it.

  `Samen.Kms.Wrapper.Local` reads them from the environment (`Samen.Kms.Keyring`). A key service is another module with this
  behaviour, named by `config :samen_core, :kms_wrapper`.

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

  @optional_callbacks unwrap_with_copy: 4

  @doc "Whether people keep copies of the master keys of the wrapper in use (`c:unwrap_with_copy/4`)."
  @spec copies_kept?() :: boolean()
  def copies_kept? do
    wrapper = configured()
    Code.ensure_loaded?(wrapper) and function_exported?(wrapper, :unwrap_with_copy, 4)
  end

  @doc "The wrapper in use: `config :samen_core, :kms_wrapper`, else `Samen.Kms.Wrapper.Local`."
  @spec configured() :: module()
  def configured, do: Application.get_env(:samen_core, :kms_wrapper, Samen.Kms.Wrapper.Local)
end
