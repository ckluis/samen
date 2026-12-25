defmodule Samen.Automation.UnchangedSince do
  @moduledoc false
  # Two people who edit one workflow at the same time (ADR-061 §6): a save that says which version it started from
  # (`based_on`, `Samen.Automation.Definition.version/1`) is refused when the stored workflow is another one by then.
  #
  # The stored row is read again under a lock in the transaction of the save, so of two saves from one version the first is
  # stored and the second changes nothing. Its error names the field `:based_on`. A save without `based_on` is not judged.
  use Ash.Resource.Change

  require Ash.Query

  alias Samen.Automation.Definition

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :based_on) do
      nil -> changeset
      version -> Ash.Changeset.before_action(changeset, &judge(&1, version))
    end
  end

  defp judge(changeset, version) do
    # authz-scope: the one row the save is about, which its author was found to write
    case changeset.resource |> Ash.Query.filter(id == ^changeset.data.id) |> Ash.Query.lock(:for_update) |> Ash.read_one(authorize?: false) do
      {:ok, %{} = stored} ->
        if Definition.version(stored) == version, do: changeset, else: refuse(changeset, "this workflow was changed by somebody else in the meantime")

      {:ok, nil} ->
        refuse(changeset, "this workflow is not there any more")

      {:error, reason} ->
        Samen.Observability.Failure.report_write(:automation_unchanged_since, nil, reason)
        refuse(changeset, "this workflow could not be read again; nothing was saved")
    end
  end

  defp refuse(changeset, message), do: Ash.Changeset.add_error(changeset, field: :based_on, message: message)
end
