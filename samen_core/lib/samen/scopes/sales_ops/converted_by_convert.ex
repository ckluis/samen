defmodule Samen.Scopes.SalesOps.ConvertedByConvert do
  @moduledoc false
  # A lead's status is `:converted` when `Lead.convert` made it so, and stays it.
  #
  # As a change of every create and update: no other action sets `:converted` or takes a converted lead out of it. The other statuses
  # are a person's choice. The stored row decides, read under a lock in the write's own transaction, so a record loaded earlier does not.
  #
  # `once/1` is the same reading for the convert action: of two conversions of one lead, the second is refused.
  use Ash.Resource.Change

  alias Ash.Changeset

  @impl true
  def change(%{action: %{name: :convert}} = changeset, _opts, _context), do: changeset

  def change(changeset, _opts, _context) do
    cond do
      not Changeset.changing_attribute?(changeset, :status) -> changeset
      Changeset.get_attribute(changeset, :status) == :converted -> refuse(changeset, "is set to converted by the convert action")
      changeset.action_type == :create -> changeset
      true -> Changeset.before_action(changeset, &keep/1)
    end
  end

  @doc "Refuses the convert action on a lead whose stored status is already `:converted`."
  @spec once(Changeset.t()) :: Changeset.t()
  def once(changeset), do: if(converted?(changeset), do: refuse(changeset, "lead is already converted"), else: changeset)

  defp keep(changeset), do: if(converted?(changeset), do: refuse(changeset, "a converted lead stays converted"), else: changeset)

  defp converted?(changeset), do: Samen.Policy.StoredRow.lock(changeset, [:status]).status == :converted

  defp refuse(changeset, message), do: Changeset.add_error(changeset, field: :status, message: message)
end
