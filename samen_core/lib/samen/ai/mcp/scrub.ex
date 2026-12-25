defmodule Samen.AI.Mcp.Scrub do
  @moduledoc false
  # What a generated MCP tool does about a vault token in a value it is about to serve.
  #
  # A token is recognised by the vault's own grammar and by nothing else: `Samen.Vault.tokens_in/1` (`"vt_"` plus 32
  # lowercase hex). A string that merely contains `vt_` (an `evt_123` event id) is not a token and is served as it is.
  #
  #   * `clear/1` masks a value that carries a token: a string, a list element or a map value whole, and a map with a
  #     string key that carries one, whole. It returns the wire value and how many were masked.
  #   * `belt/1` is the view of the finished result that the chokepoint's final scrub reads. That scrub refuses the bare
  #     `vt_` marker anywhere (it is shared with every other egress), so a `vt_` that is not part of a token is written
  #     `vt-` in this view only; a real token is left as it is, and the scrub refuses it.

  @mask Samen.Masked.mask()

  @doc "The wire value of `value` with every token-carrying string masked, and the number of strings masked."
  @spec clear(term()) :: {term(), non_neg_integer()}
  def clear(value) when is_binary(value) do
    if token?(value), do: {@mask, 1}, else: {value, 0}
  end

  def clear(list) when is_list(list), do: Enum.map_reduce(list, 0, fn item, n -> with {wire, m} <- clear(item), do: {wire, n + m} end)

  def clear(map) when is_map(map) and not is_struct(map) do
    if Enum.any?(Map.keys(map), &(is_binary(&1) and token?(&1))) do
      {@mask, 1}
    else
      {pairs, found} = Enum.map_reduce(map, 0, fn {k, v}, n -> with {wire, m} <- clear(v), do: {{k, wire}, n + m} end)
      {Map.new(pairs), found}
    end
  end

  def clear(other), do: {other, 0}

  @doc "The result as the final scrub should read it (see the moduledoc)."
  @spec belt(term()) :: term()
  def belt(value) when is_binary(value), do: if(token?(value), do: value, else: String.replace(value, "vt_", "vt-"))
  def belt(list) when is_list(list), do: Enum.map(list, &belt/1)
  def belt(map) when is_map(map) and not is_struct(map), do: Map.new(map, fn {k, v} -> {belt(k), belt(v)} end)
  def belt(other), do: other

  defp token?(string), do: Samen.Vault.tokens_in(string) != []
end
