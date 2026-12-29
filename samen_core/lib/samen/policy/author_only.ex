defmodule Samen.Policy.AuthorOnly do
  @moduledoc """
  The person who wrote a row reads it: `Samen.Policy.OwnerOnly` for a resource whose people are named by `author_id`. Stacked with
  `Samen.Policy.OrgScope` the two filters are both asked. An actor whose `id` is no UUID names no person and matches no row.

  With `operator_reads: true` an operator who acts in the organization reads every row of it, as in `Samen.Policy.RecipientOnly`; the text
  stays masked for them. That is an actor of the operator plane: `kind: :operator`, or `plane: :operator` as `Samen.Impersonation.scope/2` builds it.
  """
  use Ash.Policy.FilterCheck

  @impl true
  def describe(_opts), do: "record.author_id == actor.id"

  @impl true
  def filter(actor, _context, opts) do
    cond do
      operator?(actor, opts) -> expr(true)
      id = uuid(actor) -> expr(author_id == ^id)
      true -> expr(false)
    end
  end

  @impl true
  def reject(actor, _context, opts) do
    cond do
      operator?(actor, opts) -> expr(false)
      id = uuid(actor) -> expr(author_id != ^id or is_nil(author_id))
      true -> expr(true)
    end
  end

  defp operator?(actor, opts), do: opts[:operator_reads] == true and is_map(actor) and :operator in [Map.get(actor, :kind), Map.get(actor, :plane)]

  defp uuid(%{id: id}) when is_binary(id), do: with({:ok, uuid} <- Ecto.UUID.cast(id), do: uuid, else: (:error -> nil))
  defp uuid(_actor), do: nil
end
