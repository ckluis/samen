defmodule Samen.Pii.Lookup.Value do
  @moduledoc false
  # What a record is found by, from the plaintext of a field: the addresses in it, or their domains, normalized.

  alias Samen.Identity.MailRecipient
  alias Samen.Mailbox.Match

  @doc "Every value in the plaintext of a field: one address, a composite, or its JSON."
  @spec all(:address | :domain, term()) :: [String.t()]
  def all(by, plaintext), do: plaintext |> addresses() |> Enum.flat_map(&from_address(by, &1)) |> Enum.uniq()

  @doc "The value somebody asks for. A domain is asked for as a domain."
  @spec one(:address | :domain, term()) :: [String.t()]
  def one(_by, asked), do: normalized(asked)

  defp addresses(list) when is_list(list), do: list |> Jason.encode!() |> MailRecipient.addresses()
  defp addresses(value) when is_binary(value), do: if(String.starts_with?(value, ["{", "["]), do: MailRecipient.addresses(value), else: [value])
  defp addresses(value), do: MailRecipient.addresses(value)

  defp from_address(:address, address), do: normalized(address)
  defp from_address(:domain, address), do: address |> Match.domain() |> List.wrap()

  defp normalized(value) do
    case Match.normalize(value) do
      value when value in [nil, ""] -> []
      value -> [value]
    end
  end
end
