defmodule Samen.Jobs.Overdue do
  @moduledoc """
  What the scans hold because it is more than a day late (`Samen.Jobs.OverdueHold`), and the person's answer to it.

    * `report/1` counts, for each scan, what is due and will run at the next scan, and what is held.
    * `held/2` lists held rows by id, organisation and due time.
    * `release/2` makes them due now; `drop/2` ends them without doing anything (a schedule skips to its next time, a
      reminder or escalation is cancelled, an enrolment stops, an agent run is cancelled).

  These read and write across organisations, for the person who operates the app. No tenant surface calls them. They need
  a database and no running scan, so they answer before the scans have ever run. `mix samen.jobs.overdue` prints them; on a
  release, call the functions in the running app.
  """

  require Ash.Query

  alias Samen.Jobs.{OverdueHold, Triggers}

  @batch 500

  @type row :: %{resource: module(), id: term(), org_id: String.t() | nil, due_at: DateTime.t()}

  @doc "`[%{resource, trigger, due, held}]` for each of `scans` (every scan of the app). Reads only."
  @spec report([Triggers.scan()]) :: [%{resource: module(), trigger: atom(), due: non_neg_integer(), held: non_neg_integer()}]
  def report(scans \\ Triggers.scans()) do
    for scan <- scans do
      all = Ash.count!(matching(scan), authorize?: false)
      held = if OverdueHold.due_attribute(scan.resource), do: Ash.count!(held_query(scan), authorize?: false), else: 0
      %{resource: scan.resource, trigger: scan.trigger, due: all - held, held: held}
    end
  end

  @doc "The held rows of one resource, oldest first, at most `limit`."
  @spec held(module(), pos_integer()) :: [row()]
  def held(resource, limit \\ 100) do
    due = OverdueHold.due_attribute(resource)
    for record <- records(resource, limit), do: row(resource, record, due)
  end

  @doc "Make the held rows `ids` (or `:all`) due now. `{:ok, changed}`, or `{:error, {changed, refused_ids}}`."
  @spec release(module(), [term()] | :all) :: {:ok, non_neg_integer()} | {:error, {non_neg_integer(), [term()]}}
  def release(resource, ids), do: answer(resource, ids, :release_held)

  @doc "End the held rows `ids` (or `:all`) without doing what they were due for. Answers like `release/2`."
  @spec drop(module(), [term()] | :all) :: {:ok, non_neg_integer()} | {:error, {non_neg_integer(), [term()]}}
  def drop(resource, ids), do: answer(resource, ids, :drop_held)

  defp answer(resource, :all, action), do: all_batches(resource, action, 0)

  defp answer(resource, ids, action) when is_list(ids) do
    found = resource |> held_of() |> Ash.Query.filter(id in ^ids) |> read(length(ids) + 1, resource)
    missing = ids -- Enum.map(found, & &1.id)
    {done, refused} = apply_to(found, action)
    result(done, refused ++ missing)
  end

  # A row that was answered is no longer held, so the next batch is new. A batch with a refusal ends the walk.
  defp all_batches(resource, action, total) do
    case records(resource, @batch) do
      [] ->
        {:ok, total}

      records ->
        case apply_to(records, action) do
          {done, []} -> all_batches(resource, action, total + done)
          {done, refused} -> result(total + done, refused)
        end
    end
  end

  defp apply_to(records, action) do
    refused =
      for record <- records, not match?({:ok, _}, write(record, action)), do: record.id

    {length(records) - length(refused), refused}
  end

  defp write(record, action) do
    # authz-scope: the operator's answer to one held row, by its own id; the action refuses a row that is not held
    result = record |> Ash.Changeset.for_update(action, %{}, authorize?: false) |> Ash.update(authorize?: false)
    with {:error, reason} <- result, do: Samen.Observability.Failure.report_write(:overdue_answer, nil, reason)
    result
  end

  defp result(done, []), do: {:ok, done}
  defp result(done, refused), do: {:error, {done, refused}}

  defp records(resource, limit), do: resource |> held_of() |> read(limit, resource)

  defp read(query, limit, resource) do
    query
    |> Ash.Query.ensure_selected([:id, :org_id | times(resource)])
    |> Ash.Query.sort([{OverdueHold.due_attribute(resource), :asc}, {:id, :asc}])
    |> Ash.Query.limit(limit)
    # authz-scope: the operator's list of held rows over every organisation; ids and times only
    |> Ash.read!(authorize?: false)
  end

  # Everything the two actions compare or move.
  defp times(resource), do: for(%{type: Ash.Type.UtcDatetime, name: name} <- Ash.Resource.Info.attributes(resource), do: name)

  # A resource with several scans is held once: a row matches at most one of their conditions.
  defp held_of(resource) do
    if is_nil(OverdueHold.due_attribute(resource)), do: raise(ArgumentError, "#{inspect(resource)} holds nothing")

    resource
    |> Ash.Query.new()
    |> Ash.Query.do_filter(or: Enum.map(AshOban.Info.oban_triggers(resource), & &1.where))
    |> OverdueHold.held(resource)
  end

  defp held_query(scan), do: scan |> matching() |> OverdueHold.held(scan.resource)
  defp matching(scan), do: scan.resource |> Ash.Query.new() |> Ash.Query.do_filter(scan.where)

  defp row(resource, record, due),
    do: %{resource: resource, id: record.id, org_id: Map.get(record, :org_id), due_at: Map.fetch!(record, due)}
end
