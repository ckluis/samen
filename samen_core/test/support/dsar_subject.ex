defmodule SamenCore.Support.DsarSubject do
  @moduledoc """
  A record for the subject-export tests to export: a `Clinical.Staff` row (a registered domain, so the export finds it with
  no options) in the given organisation, without vaulted fields of its own. A test stores the vault rows it needs under the
  returned id.
  """

  @doc "Insert the record in `org_id` and return its id, the vault subject."
  @spec insert!(String.t()) :: String.t()
  def insert!(org_id) do
    SamenCore.Support.Clinical.Staff
    |> Ash.Changeset.for_create(:create, %{org_id: org_id})
    |> Ash.create!(authorize?: false)
    |> Map.fetch!(:id)
  end
end
