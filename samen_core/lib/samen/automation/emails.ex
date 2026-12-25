defmodule Samen.Automation.Emails do
  @moduledoc false
  # What a workflow has to know about the contacts it writes to (ADR-061 §9): whether its record is a contact, whether the contact has replied,
  # and whether they are still enrolled in the sequence the workflow was made of. `Samen.Automation.EmailWorker` sends the emails.
  #
  # A record is a contact when an Outreach mount of the app (`Samen.Scopes.Outreach`) names its resource with `contact:`.

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.{EventWorker, Steps}
  alias Samen.Observability.Failure
  alias Samen.Sequences.{Mount, ReplyCheck}

  @open [:active, :blocked, :paused]

  @doc "The Outreach mount whose contacts are the records under `resource_key`, or `nil`."
  @spec mount_of(term()) :: Mount.t() | nil
  def mount_of(resource_key) do
    with {:ok, resource} <- Samen.Suite.Names.resolve(resource_key) do
      Enum.find_value(Samen.HostDomains.registry(), fn domain ->
        with {:ok, %{contact: ^resource} = mount} <- Mount.fetch(domain), do: mount, else: (_other -> nil)
      end)
    else
      _unknown -> nil
    end
  end

  @doc "Whether this app reads replies (`Samen.Sequences.ReplyCheck`)."
  @spec replies?() :: boolean()
  def replies?, do: Application.get_env(:samen_core, ReplyCheck, [])[:module] != nil

  @doc """
  Whether the contact of `run` replied since it began, or since the run last went on because of a reply. Whoever asks and cannot be told sends
  nothing.
  """
  @spec replied?(struct()) :: {:ok, boolean()} | {:error, :unavailable}
  def replied?(run) do
    person_id = Samen.Automation.Envelope.of_run(run)["record_id"]

    with {:ok, last} <- last_reply(run), {:ok, replied?} <- ReplyCheck.replied_since?(run.org_id, person_id, last || run.inserted_at, run.inserted_at) do
      {:ok, replied?}
    else
      {:error, reason} ->
        # the reason of a host's own check is not repeated: it can carry values
        Failure.report(:automation_reply_check, run.org_id, if(is_struct(reason), do: reason, else: :reply_check_failed))
        {:error, :unavailable}
    end
  end

  # Moves are stored to the second. A reply counts from the second after the one that was already followed.
  defp last_reply(run) do
    waits = with {:ok, steps} <- Steps.of_definition(run.definition), do: for(%{"key" => key, "config" => %{"event" => "replied"}} <- steps, do: key), else: (_none -> [])

    Automation.transition_module()
    |> Ash.Query.filter(org_id == ^run.org_id and run_id == ^run.id and (outcome == "replied" or (cause == :event and from_step in ^waits)))
    |> Ash.Query.ensure_selected([:inserted_at])
    |> Ash.Query.sort(seq: :desc)
    |> Ash.Query.limit(1)
    # authz-scope: the engine's own read of the moves of the run it executes
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:ok, nil}
      {:ok, move} -> {:ok, DateTime.add(move.inserted_at, 1)}
      error -> error
    end
  end

  @doc """
  An inbound message of `person_id` was stored (`Samen.Mailbox.Sync`): the runs that wait for a reply of theirs are told, each by a job. A run
  that misses it finds the reply when its time is up, and before its next email.
  """
  @spec reply_came(String.t(), String.t()) :: :ok
  def reply_came(org_id, person_id) do
    if run_module = Automation.run_module() do
      run_module
      |> Ash.Query.filter(org_id == ^org_id and wait_record_id == ^person_id and state in [:waiting, :running] and is_nil(wait_event))
      |> Ash.Query.select([:id, :step_seq, :state])
      # authz-scope: the framework's own job; the runs of one organization that wait for this contact
      |> Ash.read!(authorize?: false)
      |> Enum.each(fn run ->
        args = %{run_id: run.id, org_id: org_id, seq: run.step_seq, state: run.state, event: "replied", record_id: person_id, depth: 0, chain: []}
        {:ok, _job} = args |> EventWorker.new(queue: :automation_emails) |> Oban.insert()
      end)
    end

    :ok
  rescue
    e ->
      # by name and module only: the message of an exception can carry the values of the query
      Failure.report_write(:automation_reply_came, org_id, e)
      :ok
  end

  @doc "Whether the step a waiting run is at is a wait for a reply."
  @spec awaits_reply?(struct()) :: boolean()
  def awaits_reply?(run) do
    with {:ok, steps} <- Steps.of_definition(run.definition) do
      Enum.any?(steps, &(&1["key"] == run.current_step and &1["config"]["event"] == "replied"))
    else
      _none -> false
    end
  end

  @doc """
  Whether the contact is in the sequence that became this workflow: an enrollment that is open, or one that began after `since`. The release
  before can make one, and its emails are the same emails.
  """
  @spec enrolled?(Mount.t(), String.t(), String.t(), String.t() | nil, DateTime.t() | nil) :: {:ok, boolean()} | {:error, :unavailable}
  def enrolled?(mount, org_id, workflow_id, person_id, since \\ nil)
  def enrolled?(_mount, _org_id, _workflow_id, nil, _since), do: {:ok, false}

  def enrolled?(mount, org_id, workflow_id, person_id, since) do
    enrollments =
      from(e in mount.enrollment,
        join: s in ^mount.sequence,
        on: s.id == e.sequence_id and s.org_id == e.org_id,
        where: e.org_id == ^org_id and e.person_id == ^person_id and s.workflow_id == ^workflow_id
      )

    enrollments = if since, do: from(e in enrollments, where: e.status in ^@open or e.inserted_at >= ^since), else: from(e in enrollments, where: e.status in ^@open)
    {:ok, mount.repo.exists?(enrollments)}
  rescue
    e ->
      Failure.report(:automation_enrolled, org_id, e)
      {:error, :unavailable}
  end
end
