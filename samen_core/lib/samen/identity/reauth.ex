defmodule Samen.Identity.Reauth do
  @moduledoc """
  A signed-in person proves again that it is them before their own sign-in is changed: with a current authenticator or
  recovery code when two-factor is on, else with the current password.

  `run/4` is one transaction under the credential's claim lock (`Samen.Identity.Confirm.lock_claim/2`): what is asked is
  read off the locked row, the proof is checked against that row, and the change runs in the same transaction. A change
  that fails takes the proof back with it, so a recovery code is spent only by a change that was made.

  The caller names the credential from its authenticated session, never from a form, and counts the attempts (the web
  layer's `Samen.Web.Auth.Reauth`).

  `mods`: `:credential`, `:repo`, and `:check_code`, a 1-arity function that answers `{:ok, :totp | :recovery}` or
  `{:error, reason}` for a code (`samen_core` does not know the authenticator algorithm).
  """

  alias Samen.Auth.Hasher
  alias Samen.Identity.Confirm

  @type proof :: :password | :totp | :recovery
  @type mods :: %{
          required(:credential) => module(),
          required(:repo) => module(),
          required(:check_code) => (String.t() -> {:ok, :totp | :recovery} | {:error, term()}),
          optional(atom()) => any()
        }

  @doc """
  What `run/4` asks `credential` for: `:code`, `:password`, or `:nothing_to_ask` for a person who only signs in through
  an identity provider. Needs `:totp_enabled_at` and `:password_hash` on the row.
  """
  @spec asks(map()) :: :code | :password | :nothing_to_ask
  def asks(%{totp_enabled_at: at}) when not is_nil(at), do: :code
  def asks(%{password_hash: hash}) when is_binary(hash), do: :password
  def asks(_credential), do: :nothing_to_ask

  @doc """
  Check `answer` for the credential, then run `change` (it gets the locked row and answers `{:ok, result}` or
  `{:error, reason}`). `{:ok, proof, result}`, or `{:error, reason}` with nothing changed: `:wrong_password`,
  `:wrong_code`, `:no_password` (nothing to prove it with), what `:check_code` or `change` answered, or
  `:invalid_token` for an unknown credential.
  """
  @spec run(mods(), String.t(), String.t(), (map() -> {:ok, term()} | {:error, term()})) ::
          {:ok, proof(), term()} | {:error, term()}
  def run(mods, credential_id, answer, change) when is_binary(credential_id) and is_binary(answer) and is_function(change, 1) do
    locked(mods, credential_id, fn credential ->
      with {:ok, proof} <- prove(mods, credential, answer),
           {:ok, result} <- change.(credential) do
        {:ok, {proof, result}}
      end
    end)
    |> case do
      {:ok, {proof, result}} -> {:ok, proof, result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prove(mods, credential, answer) do
    case asks(credential) do
      :code -> code(mods, answer)
      :password -> with :ok <- password(credential, answer), do: {:ok, :password}
      :nothing_to_ask -> {:error, :no_password}
    end
  end

  @doc false
  # The transaction both this module and `Samen.Identity.PasswordChange` run in: `fun` gets the locked credential.
  @spec locked(map(), String.t(), (map() -> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def locked(mods, credential_id, fun) do
    mods.repo.transaction(fn ->
      with {:ok, credential} <- Confirm.lock_claim(mods, credential_id),
           {:ok, done} <- fun.(credential) do
        done
      else
        {:error, reason} -> mods.repo.rollback(reason)
      end
    end)
  end

  @doc false
  @spec password(map(), String.t()) :: :ok | {:error, :wrong_password | :no_password}
  def password(%{password_hash: nil}, _password), do: {:error, :no_password}

  def password(%{password_hash: hash, hash_scheme: scheme}, password),
    do: if(Hasher.verify(password, hash, scheme), do: :ok, else: {:error, :wrong_password})

  @doc false
  @spec code(map(), String.t()) :: {:ok, :totp | :recovery} | {:error, term()}
  def code(mods, code) do
    case String.trim(code) do
      "" -> {:error, :wrong_code}
      code -> mods.check_code.(code)
    end
  end
end
