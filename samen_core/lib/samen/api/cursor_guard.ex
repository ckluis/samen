defmodule Samen.Api.CursorGuard do
  @moduledoc """
  A read preparation, on every resource exposed over JSON:API, that checks the pagination cursors of a page: a cursor
  holds only values stored in clear.

  Lists sort and filter by fields stored in clear, and a vault-routed field is never a sort key (`sortable?: false` on the
  attribute, set by `Samen.Transformers.MaterializePii`). That is the control. This is a check of the VALUE, a different
  kind of check: no cursor on a page holds a `%Samen.Masked{}` or a string shaped like a vault token
  (`Samen.Vault.token?/1`, the exact `"vt_"` + 32 lowercase hex grammar, not the bare prefix).

  Both cursor formats are read. With `config :ash, :keyset_signing_secret` set the cursor is base64 of a 32-byte MAC
  followed by an Erlang term (read here with `:safe`); without it, base64 of a JSON list. A cursor that decodes in
  neither form cannot be shown clean and is refused.

  A page that fails the check answers `Ash.Error.Query.UnsortableField` (a 400 `invalid_sort` on the API) and is reported
  through `Samen.Observability.Failure`, which records the operation and the error module and never a value.
  """
  use Ash.Resource.Preparation

  alias Samen.Masked

  @mac_bytes 32

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def prepare(query, _opts, context) do
    Ash.Query.after_action(query, fn _query, records ->
      case check(records) do
        :ok ->
          {:ok, records}

        {:error, error} ->
          Samen.Observability.Failure.report(:api_cursor_guard, context.actor, error)
          {:error, error}
      end
    end)
  end

  @doc """
  `:ok` when no record's keyset holds a vault-routed value, else `{:error, error}` (an `Ash.Error.Query.UnsortableField`
  that names no field and no value). A keyset that cannot be read in either format cannot be shown clean, so it is
  refused too.
  """
  @spec check([struct()]) :: :ok | {:error, Exception.t()}
  def check(records) when is_list(records) do
    if Enum.any?(records, &leaks?/1) do
      {:error, Ash.Error.Query.UnsortableField.exception(field: :keyset, resource: resource_of(records))}
    else
      :ok
    end
  end

  defp resource_of([%{__struct__: resource} | _]), do: resource

  defp leaks?(%{__metadata__: %{keyset: keyset}}) when is_binary(keyset) do
    case decode(keyset) do
      {:ok, values} -> Enum.any?(values, &vault_value?/1)
      :undecodable -> true
    end
  end

  defp leaks?(_record), do: false

  # Every leaf of the cursor's values in either format, or `:undecodable`.
  defp decode(keyset) do
    with {:ok, raw} <- Base.decode64(keyset),
         {:ok, values} <- decode_json(raw) || decode_signed(raw) do
      {:ok, leaves(values)}
    else
      _ -> :undecodable
    end
  end

  defp decode_json(<<"[", _::binary>> = raw) do
    case Jason.decode(raw) do
      {:ok, values} when is_list(values) -> {:ok, values}
      _ -> nil
    end
  end

  defp decode_json(_raw), do: nil

  defp decode_signed(<<_mac::binary-size(@mac_bytes), term::binary>>) do
    {:ok, :erlang.binary_to_term(term, [:safe])}
  rescue
    error ->
      Samen.Observability.Failure.report(:api_cursor_guard, nil, error)
      :undecodable
  end

  defp decode_signed(_raw), do: :undecodable

  defp leaves(value) when is_list(value), do: Enum.flat_map(value, &leaves/1)
  defp leaves(%Masked{} = masked), do: [masked]
  defp leaves(value) when is_struct(value), do: [value]
  defp leaves(value) when is_map(value), do: value |> Map.values() |> leaves()
  defp leaves(value) when is_tuple(value), do: value |> Tuple.to_list() |> leaves()
  defp leaves(value), do: [value]

  defp vault_value?(%Masked{}), do: true
  defp vault_value?(value), do: Samen.Vault.token?(value)
end
