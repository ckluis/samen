defmodule Samen.Auth.TokenMint do
  @moduledoc """
  ADR-035 §4.2 — the mint half of the shared emailed-token discipline (paired
  with `Samen.Auth.TokenConsume`): 32 random bytes, URL-safe base64 (the RAW
  token — appears only in the caller's return value / the eventual email
  body, never persisted, never logged); at rest ONLY the SHA-256 digest.

  `Samen.Identity.Register` (A1/T02) mints its own `:email_verify` token
  inline (it must run inside A1's single atomic transaction); this module is
  for every OTHER mint — A2 resend, A3 password-reset request — which run
  outside any such transaction.
  """

  # The confirmation code: 6 decimal digits. A random 32-bit number is kept only when it falls below the largest
  # multiple of 10^6 that fits in 32 bits, so every one of the 10^6 codes is equally likely (no modulo bias).
  @code_modulus 1_000_000
  @code_limit div(4_294_967_296, @code_modulus) * @code_modulus

  @doc "SHA-256 hex digest of a raw token (the ONLY thing ever persisted)."
  @spec digest(String.t()) :: String.t()
  def digest(raw_token) when is_binary(raw_token) do
    :crypto.hash(:sha256, raw_token) |> Base.encode16(case: :lower)
  end

  @doc """
  Mint a fresh `AuthToken` row for `credential_id`/`context`, bound to
  `sent_to_bidx`, expiring `ttl_seconds` from now. Returns `{:ok, auth_token,
  raw_token}` — the RAW token is handed back to the caller ONCE; only its
  digest is persisted.
  """
  @spec mint(module(), String.t(), atom(), String.t() | nil, non_neg_integer()) ::
          {:ok, term(), String.t()} | {:error, term()}
  def mint(auth_token_mod, credential_id, context, sent_to_bidx, ttl_seconds)
      when is_binary(credential_id) and is_atom(context) and is_integer(ttl_seconds) do
    raw_token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    case insert(auth_token_mod, credential_id, digest(raw_token), context, sent_to_bidx, ttl_seconds) do
      {:ok, auth_token} -> {:ok, auth_token, raw_token}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The confirmation code a 4-byte random value stands for: `{:ok, code}` (six decimal digits, leading zeros kept) when
  the value is below the largest multiple of 10^6 that fits in 32 bits, `:reject` otherwise. Rejecting the remainder
  is what makes every code equally likely.
  """
  @spec code_from_bytes(binary()) :: {:ok, String.t()} | :reject
  def code_from_bytes(<<n::unsigned-32>>) when n < @code_limit do
    {:ok, n |> rem(@code_modulus) |> Integer.to_string() |> String.pad_leading(6, "0")}
  end

  def code_from_bytes(<<_::unsigned-32>>), do: :reject

  @doc "A fresh confirmation code from the system's cryptographic random source: six decimal digits."
  @spec generate_code() :: String.t()
  def generate_code do
    case code_from_bytes(:crypto.strong_rand_bytes(4)) do
      {:ok, code} -> code
      :reject -> generate_code()
    end
  end

  @doc """
  The digest a confirmation code is stored under: SHA-256 of the credential id and the code together, so a stored
  digest only ever matches that credential's code, whichever credential holds the same six digits.
  """
  @spec code_digest(String.t(), String.t()) :: String.t()
  def code_digest(credential_id, code) when is_binary(credential_id) and is_binary(code),
    do: digest("#{credential_id}:#{code}")

  @doc """
  Mint a fresh `:confirm_code` `AuthToken` row for `credential_id`, bound to `sent_to_bidx`, expiring `ttl_seconds`
  from now. Returns `{:ok, auth_token, code}`: the code is handed back ONCE; only its credential-bound digest is
  persisted. A code whose digest a row of this credential already holds (the digest is unique) is refused by the
  database and replaced by a fresh one, up to 3 times.
  """
  @spec mint_code(module(), String.t(), String.t() | nil, non_neg_integer()) ::
          {:ok, term(), String.t()} | {:error, term()}
  def mint_code(auth_token_mod, credential_id, sent_to_bidx, ttl_seconds)
      when is_binary(credential_id) and is_integer(ttl_seconds) do
    mint_code(auth_token_mod, credential_id, sent_to_bidx, ttl_seconds, 3)
  end

  defp mint_code(auth_token_mod, credential_id, sent_to_bidx, ttl_seconds, attempts_left) do
    code = generate_code()

    case insert(auth_token_mod, credential_id, code_digest(credential_id, code), :confirm_code, sent_to_bidx, ttl_seconds) do
      {:ok, auth_token} -> {:ok, auth_token, code}
      {:error, _} when attempts_left > 1 -> mint_code(auth_token_mod, credential_id, sent_to_bidx, ttl_seconds, attempts_left - 1)
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert(auth_token_mod, credential_id, digest, context, sent_to_bidx, ttl_seconds) do
    expires_at = DateTime.utc_now() |> DateTime.add(ttl_seconds, :second)

    auth_token_mod
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:token_digest, digest)
    |> Ash.Changeset.force_change_attribute(:context, context)
    |> Ash.Changeset.force_change_attribute(:sent_to_bidx, sent_to_bidx)
    |> Ash.Changeset.force_change_attribute(:expires_at, expires_at)
    |> Ash.Changeset.force_change_attribute(:consumed_at, nil)
    |> Ash.create()
  end
end
