defmodule Samen.Pii.Lookup.Forget do
  @moduledoc false
  # A record that is deleted for good takes its fingerprints along, in the same transaction (`Samen.Pii.Lookup`). One that goes to the
  # archive keeps them. `atomic/3` for the reason given in `Samen.Audit.ImpersonationWrite`.
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context), do: attach(changeset)

  @impl true
  def atomic(changeset, _opts, _context), do: {:ok, attach(changeset)}

  defp attach(%{action: %{soft?: true}} = changeset), do: changeset

  defp attach(changeset) do
    Ash.Changeset.after_action(changeset, fn cs, record ->
      :ok = Samen.Pii.Lookup.forget(cs.resource, record.id)
      {:ok, record}
    end)
  end
end
