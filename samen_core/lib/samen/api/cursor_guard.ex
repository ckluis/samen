defmodule Samen.Api.CursorGuard do
  @moduledoc """
  A read preparation, on every resource exposed over JSON:API, that checks the pagination cursors of a page: a cursor
  holds only values stored in clear.

  Lists sort and filter by fields stored in clear, and a vault-routed field is never a sort key (`sortable?: false` on the
  attribute, set by `Samen.Transformers.MaterializePii`). That is the control. This is a check of the VALUE, a different
  kind of check, made on the page the read produced:

    * a `%Samen.Masked{}` at any depth of a cursor value (a list, a tuple, a map value or key, another struct) is refused;
    * a string in the exact vault-token grammar (`Samen.Vault.token?/1`, `"vt_"` + 32 lowercase hex, not the bare prefix)
      is refused at a position of the sort that is not a stored attribute without vault routing: a calculation, an
      aggregate, a vault-routed attribute or a field the resource does not know. At a stored attribute or a primary key a
      raw string is plaintext, an ordinary value like any other.

  Every cursor format of Ash is read. With `config :ash, :keyset_signing_secret` set the cursor is base64 of an Erlang term
  (read here with `:safe`), after a 32-byte MAC up to Ash 3.42 and encrypted from Ash 3.43 on; without the secret it is base64
  of a JSON list. From Ash 3.43 on a cursor can name its record in place of the sort values: it then holds the primary key,
  which is stored in clear. The values of any other cursor are aligned, by position, with the sort of the query the page was read with, which already ends in the stable primary-key
  tail Ash appends for pagination. A cursor that cannot be aligned (a different number of values than the sort has) or that
  decodes in no format cannot be shown clean and is refused.

  A refused page answers `Samen.Api.PageRefused` (a 400 `page_refused` on the API) and is reported through
  `Samen.Observability.Failure`, which records the operation and the error module and never a value.
  """
  use Ash.Resource.Preparation

  alias Samen.Api.PageRefused
  alias Samen.Masked

  @mac_bytes 32

  # The encrypted cursor of Ash 3.43 (`Ash.Page.Keyset`): this prefix, a 12-byte nonce, a 16-byte tag and the encrypted term.
  @encrypted_prefix "AKE1"
  @encryption_aad "ash keyset"

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def prepare(query, _opts, context) do
    Ash.Query.after_action(query, fn query, records ->
      case check(query, records) do
        :ok ->
          {:ok, records}

        {:error, error} ->
          Samen.Observability.Failure.report(:api_cursor_guard, context.actor, error)
          {:error, error}
      end
    end)
  end

  @doc """
  `:ok` when no record's cursor holds a value the rule above refuses, else `{:error, %Samen.Api.PageRefused{}}`.
  `query` is the query the page was read with (its `sort` is what the cursors are aligned to).
  """
  @spec check(Ash.Query.t(), [struct()]) :: :ok | {:error, Exception.t()}
  def check(%{resource: resource, sort: sort}, records) when is_list(records) do
    positions = Enum.map(List.wrap(sort), &position(resource, &1))

    if Enum.all?(records, &clean?(&1, positions)) do
      :ok
    else
      {:error, PageRefused.exception(resource: resource)}
    end
  end

  # What a sort entry is: `:clear` for a stored attribute without vault routing (a raw string there is plaintext),
  # `:derived` for anything else.
  defp position(resource, {field, _direction}) when is_atom(field) or is_binary(field) do
    case Ash.Resource.Info.attribute(resource, field) do
      %{type: Samen.Type.VaultField} -> :derived
      %{name: name} -> if Samen.Pii.Info.vault_routed?(resource, name), do: :derived, else: :clear
      nil -> :derived
    end
  end

  defp position(_resource, _entry), do: :derived

  defp clean?(%{__metadata__: %{keyset: keyset}}, positions) when is_binary(keyset) do
    case decode(keyset) do
      {:ok, {:ref, primary_key}} ->
        Enum.all?(primary_key, &value_clean?(&1, :clear))

      {:ok, values} when length(values) == length(positions) ->
        values
        |> Enum.zip(positions)
        |> Enum.all?(fn {value, position} -> value_clean?(value, position) end)

      _ ->
        false
    end
  end

  defp clean?(_record, _positions), do: true

  defp value_clean?(value, position) do
    leaves = leaves(value)
    not Enum.any?(leaves, &match?(%Masked{}, &1)) and (position == :clear or not Enum.any?(leaves, &Samen.Vault.token?/1))
  end

  # The values of the cursor, or `{:ref, primary_key}` for one that names its record, or `{:undecodable, reason}`.
  # `Samen.MaskingCase` reads the cursors of a response with it.
  @doc false
  def decode(keyset) do
    with {:ok, raw} <- Base.decode64(keyset),
         {:ok, cursor} <- decode_json(raw) || decode_encrypted(raw) || decode_signed(raw) do
      shape(cursor)
    else
      {:undecodable, reason} -> {:undecodable, reason}
      _ -> {:undecodable, :not_a_cursor}
    end
  end

  defp shape(values) when is_list(values), do: {:ok, values}
  defp shape({:ref, primary_key}) when is_list(primary_key), do: {:ok, {:ref, primary_key}}
  defp shape(_cursor), do: {:undecodable, :not_a_cursor}

  defp decode_json(<<first, _::binary>> = raw) when first in [?[, ?{] do
    case Jason.decode(raw) do
      {:ok, %{"ref" => primary_key} = cursor} when map_size(cursor) == 1 -> {:ok, {:ref, primary_key}}
      {:ok, values} -> {:ok, values}
      _ -> nil
    end
  end

  defp decode_json(_raw), do: nil

  # `nil` when it is not an encrypted cursor made with the secret of this app; it is then read as a signed one.
  defp decode_encrypted(<<@encrypted_prefix, nonce::binary-size(12), tag::binary-size(16), encrypted::binary>>) do
    with secret when is_binary(secret) <- Application.get_env(:ash, :keyset_signing_secret),
         key = :crypto.mac(:hmac, :sha256, secret, "ash keyset encryption"),
         term when is_binary(term) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, encrypted, @encryption_aad, tag, false) do
      {:ok, :erlang.binary_to_term(term, [:safe])}
    else
      _ -> nil
    end
  end

  defp decode_encrypted(_raw), do: nil

  # A term that cannot be read is not swallowed: the rescue returns the exception as the reason of an undecodable cursor, which
  # `clean?/2` turns into a refusal of the page; `prepare/3` reports that refusal once, as `Samen.Api.PageRefused`.
  defp decode_signed(<<_mac::binary-size(@mac_bytes), term::binary>>) do
    {:ok, :erlang.binary_to_term(term, [:safe])}
  rescue
    error -> {:undecodable, error}
  end

  defp decode_signed(_raw), do: {:undecodable, :no_signed_term}

  # Every leaf of a value, map keys included; a struct is a leaf itself unless it is a Masked one or carries a Masked field.
  defp leaves(%Masked{} = masked), do: [masked]
  defp leaves(value) when is_list(value), do: Enum.flat_map(value, &leaves/1)
  defp leaves(value) when is_tuple(value), do: value |> Tuple.to_list() |> leaves()

  defp leaves(%{__struct__: _} = value) do
    fields = value |> Map.from_struct() |> Enum.flat_map(fn {key, field} -> leaves(key) ++ leaves(field) end)
    [value | fields]
  end

  defp leaves(value) when is_map(value), do: Enum.flat_map(value, fn {key, field} -> leaves(key) ++ leaves(field) end)
  defp leaves(value), do: [value]
end
