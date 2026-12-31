defmodule Samen.RowSecurity.Jobs do
  @moduledoc """
  Whose rows a job works on, for the second lock (ADR-066): those of the organization in its arguments (`"org_id"`). A
  job without one starts with no rows, whatever the process did before, and names them itself: `Samen.RowSecurity.across/2`
  for a sweep over every organization, `with_org/2` for each one it goes through. The jobs AshOban makes for a trigger work
  across organizations: they look for the rows that are due, and then for one of them by its key.

  Oban tells it of the start and the end of a job in the process that runs it. If the handler were gone, a job would find
  no rows; it would not find more.
  """

  alias Samen.RowSecurity

  @events [[:oban, :job, :start], [:oban, :job, :stop], [:oban, :job, :exception]]
  @before {__MODULE__, :before}
  @triggers {__MODULE__, :triggers}

  @doc false
  def attach do
    case :telemetry.attach_many(__MODULE__, @events, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  def handle_event([:oban, :job, :start], _measured, %{job: job}, _config) do
    if RowSecurity.enabled?() do
      Process.put(@before, {:was, RowSecurity.named()})
      name(job)
    end

    :ok
  end

  def handle_event([:oban, :job, _ended], _measured, _meta, _config) do
    with {:was, rows} <- Process.delete(@before), do: RowSecurity.give_back(rows)
    :ok
  end

  @doc false
  def in_a_job?, do: Process.get(@before) != nil

  defp name(%{args: %{"org_id" => org_id}}) when is_binary(org_id), do: RowSecurity.put_org(org_id)
  defp name(%{worker: worker}), do: if(trigger?(worker), do: RowSecurity.put_across("a trigger"), else: RowSecurity.put_org(nil))

  # A module AshOban made for the trigger of a resource, or for its scheduler: inside the resource, unless the trigger gives
  # it another name. A handler that raised would be taken off for every job after it, so where this cannot be read the job
  # names no rows.
  defp trigger?(worker) do
    made = :persistent_term.get(@triggers, MapSet.new())
    MapSet.member?(made, worker) or in_its_resource?(worker) or MapSet.member?(find_triggers(), worker)
  rescue
    error ->
      Samen.Observability.Failure.report(:row_security_triggers, nil, error)
      false
  end

  defp in_its_resource?(worker) do
    resource = worker |> String.split(".") |> Enum.drop(-1) |> Module.concat()
    Code.ensure_loaded?(resource) and Spark.Dsl.is?(resource, Ash.Resource) and MapSet.member?(made_for(resource), worker)
  end

  defp find_triggers do
    listed = for {app, _, _} <- Application.loaded_applications(), domain <- Application.get_env(app, :ash_domains, []), do: domain

    made =
      for resource <- Samen.Erasure.Completeness.resources(domains: Enum.uniq(listed ++ Samen.HostDomains.registry())),
          module <- made_for(resource),
          into: MapSet.new(),
          do: module

    :persistent_term.put(@triggers, made)
    made
  end

  defp made_for(resource) do
    for trigger <- AshOban.Info.oban_triggers_and_scheduled_actions(resource),
        module <- [Map.get(trigger, :worker), Map.get(trigger, :scheduler)],
        module != nil,
        into: MapSet.new(),
        do: inspect(module)
  end
end
