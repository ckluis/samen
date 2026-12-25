defmodule Samen.Delivery.Senders do
  @moduledoc """
  Whose name an email of an organization may carry (ADR-014 §7).

  A template names a sender. Its address is used when it is the address the mail provider is configured with, or when the app
  says that this organization has it verified at the provider:

      config :samen_core, Samen.Delivery.Senders,
        verified: %{"<organization id>" => ["news@acme.example", "@acme.example"]}

  An entry with an `@` in front stands for every address of that domain. The list is per organization, so no organization sends with
  the address of another. Any other address is `{:error, :sender_not_verified}`: the email is not sent with a different sender instead.
  """

  @address ~r/\A[^\s@<>"(),;:\\\[\]]+@[a-z0-9]([a-z0-9.-]*[a-z0-9])?\z/i

  @doc """
  The sender for `template` (`from_name` and `from_address`) of `org_id` over a provider with `config`. `{:ok, nil}` says that the
  provider's own sender is used as it is configured.
  """
  @spec sender(String.t(), map(), map()) :: {:ok, String.t() | nil} | {:error, :sender_not_verified | :sender_invalid}
  def sender(org_id, template, config) do
    name = given(Map.get(template, :from_name))
    own = own_address(config)

    case {name, given(Map.get(template, :from_address))} do
      {nil, nil} ->
        {:ok, nil}

      # a name alone goes with the provider's address, where it has one (the local mailbox has none)
      {name, nil} ->
        if own, do: write(name, own), else: {:ok, nil}

      {name, address} ->
        cond do
          not Regex.match?(@address, address) -> {:error, :sender_invalid}
          same?(address, own) or verified?(org_id, address) -> write(name, address)
          true -> {:error, :sender_not_verified}
        end
    end
  end

  defp given(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))
  defp given(_none), do: nil

  # `news@acme.example` or `Acme <news@acme.example>`
  defp own_address(%{from: from}) when is_binary(from) do
    address = case(Regex.run(~r/<([^<>]+)>\s*\z/, from), do: ([_, address] -> address; nil -> String.trim(from)))
    if Regex.match?(@address, address), do: address
  end

  defp own_address(_config), do: nil

  defp same?(_address, nil), do: false
  defp same?(a, b), do: String.downcase(a) == String.downcase(b)

  defp verified?(org_id, address) do
    address = String.downcase(address)
    [_, domain] = String.split(address, "@")
    entries = :samen_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:verified, %{}) |> Map.get(org_id, [])
    Enum.any?(entries, &(String.downcase(&1) in [address, "@" <> domain]))
  end

  # A line break in a name would start a header of its own.
  defp write(nil, address), do: {:ok, address}

  defp write(name, address) do
    if String.valid?(name) and not Regex.match?(~r/[[:cntrl:]\x{2028}\x{2029}]/u, name),
      do: {:ok, ~s("#{String.replace(name, ["\\", "\""], &("\\" <> &1))}" <#{address}>)},
      else: {:error, :sender_invalid}
  end
end
