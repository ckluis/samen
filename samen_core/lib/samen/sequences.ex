defmodule Samen.Sequences do
  @moduledoc """
  The Outreach engine's shared logic (spec §I2, T75) — resource-module-agnostic
  (every host materializes its OWN `Sequence`/`Enrollment`/`StepSend` modules via
  `Samen.Scopes.Outreach`; this module operates on whatever struct/module it is
  handed, mirroring `Samen.Automation.ReminderFire`'s reload-by-id discipline).

  ## The due scan (`handle_due/3`)

  Driven by `Enrollment`'s AshOban `:sequence_step_due` trigger (its `:advance_due` action), which holds the enrollment's row:

    1. **Reply check** (`Samen.Sequences.ReplyCheck`): a contact who replied since the enrollment began pauses it. A check that cannot answer
       sends nothing; it is asked again after a short wait. The worker asks once more when it takes the email.
    2. **The email of the step**: one `StepSend` row and its job (`Samen.Sequences.SendWorker`), written in the same transaction. What is
       already there decides: a delivered row leads on to the next step, one that waits is queued again under its own id, one that is
       being sent is left to its job, and one whose fate is not known asks a person (`ask/1`). It is never sent again by itself.

  `next_send_at` is never empty while an email is on its way, so an enrollment whose job was lost comes up again.

  ## What follows an email

  The worker stores the provider's answer and calls one of these in the same transaction: `advance/2`, `refused/2`, `blocked/1`, `later/2`
  or `ask/1`. An enrollment that was paused or stopped in the meantime stays so.

  ## The status of the sequence

  A contact is enrolled in an active sequence only (`not_active/1`). A sequence that is archived sends nothing more: the scan, or the worker that
  takes the next email, pauses the enrollment as a person's pause would (`archive_pause/1`), at the step it has reached. An email the provider already
  has is counted first. When the sequence is active again, a person resumes each enrollment; until then `:resume` and `:send_again` are
  refused. A sequence that goes back to draft goes on for the contacts it has. The status of a sequence with a workflow says who may start the
  workflow, so the enrollments it still has end by themselves.
  """

  import Ecto.Query, only: [from: 2]
  require Ash.Query
  require Logger

  alias Samen.Sequences.ReplyCheck

  @retry_backoff_seconds 300

  # While an email is on its way the enrollment is due again after this long, so a lost job never leaves it standing.
  @in_flight_watchdog_seconds 600

  @doc "The retry backoff (seconds) after a reply-check-unavailable or blocked/failed send."
  def retry_backoff_seconds, do: @retry_backoff_seconds

  @doc "The in-flight watchdog window (seconds) — while an email is on its way."
  def in_flight_watchdog_seconds, do: @in_flight_watchdog_seconds

  # ---------------------------------------------------------------------------
  # Enrollment initial state (called from Enrollment's :enroll action)

  @doc """
  Compute the `Enrollment` create attrs from a loaded `Sequence`. A sequence with
  NO steps enrolls straight to `:completed` (honest: there was nothing to send)
  rather than sitting `:active` with nothing ever due.
  """
  @spec initial_state(struct()) :: map()
  def initial_state(%{steps: steps}) when is_list(steps) and steps != [] do
    delay = steps |> List.first() |> Map.get("delay_hours", 0)
    ts = DateTime.utc_now()

    %{
      status: :active,
      current_step: 0,
      next_send_at: in_future(delay, :hours),
      enrolled_at: ts,
      completed_at: nil,
      # MED-4: the reply-detection cutoff starts equal to enrolled_at; :resume
      # is the ONLY thing that ever bumps it afterward.
      reply_cutoff_at: ts
    }
  end

  def initial_state(_no_steps) do
    ts = DateTime.utc_now()

    %{
      status: :completed,
      current_step: 0,
      next_send_at: nil,
      enrolled_at: ts,
      completed_at: DateTime.truncate(ts, :second),
      reply_cutoff_at: ts
    }
  end

  @doc "Why `sequence` takes no new contact, as a sentence; `nil` when it takes one."
  @spec not_active(struct()) :: String.t() | nil
  def not_active(%{status: :active}), do: nil
  def not_active(%{status: :archived}), do: "This sequence is archived, so it takes no new contacts. Set it to active first."
  def not_active(_draft), do: "This sequence is a draft, so it takes no contacts yet. Set it to active first."

  @doc "Does `sequence` send nothing because it is archived? One with a workflow is a door, and its status is about who may start the workflow."
  @spec archived?(struct()) :: boolean()
  def archived?(%{status: :archived, workflow_id: nil}), do: true
  def archived?(_sequence), do: false

  @doc "What a person is told who resumes, or sends again, in an archived sequence."
  @spec archived_message() :: String.t()
  def archived_message, do: "This sequence is archived, so it sends no emails. Set it to active first."

  @doc "Refuse a change of an enrollment that would let an archived sequence go on. `sequence_mod` is the resource of the sequence."
  @spec unless_archived(Ash.Changeset.t(), module()) :: Ash.Changeset.t()
  def unless_archived(changeset, sequence_mod) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      with {:ok, enrollment} <- fetch_by_id(changeset.resource, changeset.data.id),
           {:ok, sequence} <- fetch(sequence_mod, enrollment.sequence_id, enrollment.org_id) do
        if archived?(sequence), do: Ash.Changeset.add_error(changeset, field: :status, message: archived_message()), else: changeset
      else
        {:error, _reason} -> Ash.Changeset.add_error(changeset, field: :status, message: "The sequence could not be read. Nothing was changed.")
      end
    end)
  end

  @doc "Fetch a same-org resource row by id, `authorize?: false` (system-context read)."
  @spec fetch(module(), String.t() | nil, String.t() | nil) :: {:ok, struct()} | {:error, term()}
  def fetch(_resource, nil, _org_id), do: {:error, :missing_id}

  def fetch(resource, id, org_id) do
    resource
    |> Ash.Query.new()
    |> Ash.Query.filter(id == ^id and org_id == ^org_id)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  Fetch a resource row by its primary key ONLY, `authorize?: false`
  (system-context read; used by `Samen.Sequences.SendWorker`, which loads a
  `StepSend` before it even knows which org it belongs to). Safe: a primary-key
  lookup selects at most one row regardless of org.

  `org_id` is force-selected: `Samen.Transformers.CoreAttributes` injects it
  with `always_select?: false` (the SAME reason `Samen.Automation.ReminderFire`/
  `ScheduleAdvance` reload their own scan rows explicitly), so a bare `Ash.get/3`
  would otherwise hand the caller `%Ash.NotLoaded{}` for `org_id` — exactly the
  field `Samen.Sequences.SendWorker` needs to build the outbound `Message`.
  """
  @spec fetch_by_id(module(), String.t() | nil) :: {:ok, struct()} | {:error, term()}
  def fetch_by_id(_resource, nil), do: {:error, :missing_id}

  def fetch_by_id(resource, id) do
    resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  rescue
    # T75 fix round MED-2: LOG LOUDLY (never a silent swallow) — a transient
    # DB blip here previously turned into a bare {:error, _} indistinguishable
    # from "row genuinely absent", and `Samen.Sequences.SendWorker.perform/1`
    # used to turn EITHER into a permanent `{:discard, _}` (see that module's
    # own MED-2 fix: the fetch-chain failure is now retriable, not discarded).
    e ->
      Logger.error(
        "[Samen.Sequences] fetch_by_id RAISED resource=#{inspect(resource)} id=#{inspect(id)}: " <>
          Exception.message(e)
      )

      {:error, Exception.message(e)}
  end

  # ---------------------------------------------------------------------------
  # The due-scan pipeline

  @spec handle_due(struct(), module(), module()) :: :ok
  def handle_due(enrollment, sequence_mod, step_send_mod) do
    case replied?(enrollment) do
      {:ok, true} ->
        transition(enrollment, %{status: :paused, paused_reason: :replied, next_send_at: nil})

      {:ok, false} ->
        queue_step_send(enrollment, sequence_mod, step_send_mod)

      {:error, reason} ->
        Logger.warning(
          "[Samen.Sequences] reply check unavailable enrollment_id=#{enrollment.id} " <>
            "reason=#{inspect(reason)} — NOT sending this cycle, retrying later"
        )

        later(enrollment)
    end

    :ok
  end

  @doc """
  Whether the contact replied since the enrollment began, or was last resumed. A reply counts when we learned of it after
  `reply_cutoff_at` (our clock) and it was sent after `enrolled_at` (the provider's clock, a coarse floor that keeps a backfill of old
  mail from pausing a fresh enrollment).
  """
  @spec replied?(struct()) :: {:ok, boolean()} | {:error, term()}
  def replied?(enrollment) do
    # `reply_cutoff_at` is empty on a row that is older than the column
    cutoff = enrollment.reply_cutoff_at || enrollment.enrolled_at
    ReplyCheck.replied_since?(enrollment.org_id, enrollment.person_id, cutoff, enrollment.enrolled_at || cutoff)
  end

  defp queue_step_send(enrollment, sequence_mod, step_send_mod) do
    with {:ok, sequence} <- fetch(sequence_mod, enrollment.sequence_id, enrollment.org_id),
         {:ok, rows} <- step_sends(step_send_mod, enrollment) do
      cond do
        # The sequence became shorter than where this enrollment stands.
        is_nil(Enum.at(sequence.steps || [], enrollment.current_step)) -> transition(enrollment, %{status: :completed, next_send_at: nil, completed_at: now()})
        find(rows, [:delivered]) -> advance(enrollment, sequence)
        row = find(rows, [:handed_to_provider]) -> enqueue(enrollment, {:ok, row})
        undecided?(rows) -> ask(enrollment)
        archived?(sequence) -> archive_pause(enrollment)
        row = find(rows, [:queued, :blocked]) -> enqueue(enrollment, requeue_step_send(row))
        true -> enqueue(enrollment, create_step_send(step_send_mod, enrollment))
      end
    else
      {:error, reason} -> failed_to_queue(enrollment, reason)
    end
  end

  @doc "Do these rows of one step hold an email whose fate is not known, and none that was sent or will be?"
  @spec undecided?([struct()]) :: boolean()
  def undecided?(rows), do: Enum.any?(rows, &(&1.status == :failed)) and is_nil(find(rows, [:queued, :handed_to_provider, :blocked, :delivered]))

  defp find(rows, states), do: Enum.find(rows, &(&1.status in states))

  # The wait is written before the job, so an enrollment whose job is lost is due again.
  defp enqueue(enrollment, {:ok, row}) do
    transition(enrollment, %{next_send_at: in_future(@in_flight_watchdog_seconds, :seconds)})

    case Samen.Sequences.SendWorker.enqueue(row, enrollment.org_id) do
      {:ok, _job} -> :ok
      {:error, reason} -> Logger.error("[Samen.Sequences] the job of an email was not written enrollment_id=#{enrollment.id} step_send_id=#{row.id} reason=#{inspect(reason)}; the scan tries again")
    end
  end

  defp enqueue(enrollment, {:error, reason}), do: failed_to_queue(enrollment, reason)

  defp failed_to_queue(enrollment, reason) do
    Logger.warning("[Samen.Sequences] an email was not queued enrollment_id=#{enrollment.id} reason=#{inspect(reason)}; trying again later")
    later(enrollment)
  end

  @doc "Every row of the step the enrollment is at. There is one, or a second one a person asked for."
  @spec step_sends(module(), struct()) :: {:ok, [struct()]} | {:error, term()}
  def step_sends(step_send_mod, enrollment) do
    step_send_mod
    |> Ash.Query.filter(enrollment_id == ^enrollment.id and org_id == ^enrollment.org_id and step_index == ^enrollment.current_step)
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.Query.sort(queued_at: :desc)
    # authz-scope: the framework's own job; the rows of one enrollment, bounded to its organization
    |> Ash.read(authorize?: false)
  end

  defp requeue_step_send(row) do
    row
    |> Ash.Changeset.for_update(:requeue, %{}, authorize?: false)
    |> Ash.update()
  end

  @doc "Queue the email of the step the enrollment is at, as a new row."
  @spec create_step_send(module(), struct()) :: {:ok, struct()} | {:error, term()}
  def create_step_send(step_send_mod, enrollment) do
    step_send_mod
    |> Ash.Changeset.for_create(
      :queue,
      %{org_id: enrollment.org_id, enrollment_id: enrollment.id, step_index: enrollment.current_step},
      authorize?: false
    )
    |> Ash.create()
  end

  # ---------------------------------------------------------------------------
  # What follows an email. Each is called with the enrollment's row held (`lock/3`), or by the scan, which holds it.

  @doc "The enrollment `id` of `org_id`, its row locked until the transaction ends; `nil` when it is gone."
  @spec lock(Samen.Sequences.Mount.t(), String.t(), String.t()) :: struct() | nil
  def lock(mount, id, org_id) do
    mount.repo.one(from(e in mount.enrollment, where: e.id == ^id and e.org_id == ^org_id, lock: "FOR UPDATE"))
  end

  @doc "The step was sent: on to the next one, or the enrollment is completed. `sequence` is the row or its resource."
  @spec advance(struct(), struct() | module()) :: struct()
  def advance(enrollment, resource) when is_atom(resource) do
    {:ok, sequence} = fetch(resource, enrollment.sequence_id, enrollment.org_id)
    advance(enrollment, sequence)
  end

  def advance(enrollment, sequence), do: transition!(enrollment, next(enrollment, sequence))

  @doc "`advance/2` for an enrollment that waits for a decision the provider has now made."
  @spec advance_paused(struct(), module()) :: struct()
  def advance_paused(%{paused_reason: nil} = enrollment, resource) do
    {:ok, sequence} = fetch(resource, enrollment.sequence_id, enrollment.org_id)
    transition!(enrollment, next(%{enrollment | status: :active}, sequence))
  end

  def advance_paused(enrollment, resource), do: advance(enrollment, resource)

  @doc "What the enrollment becomes when it leaves the step it stands at. One that was paused or stopped in the meantime stays so."
  @spec next(struct(), struct()) :: map()
  def next(enrollment, sequence) do
    next = enrollment.current_step + 1
    step = Enum.at(sequence.steps || [], next)

    cond do
      enrollment.status == :stopped -> %{current_step: next}
      is_nil(step) -> %{current_step: next, status: :completed, paused_reason: nil, next_send_at: nil, completed_at: now()}
      enrollment.status == :paused -> %{current_step: next}
      true -> %{current_step: next, status: :active, next_send_at: in_future(Map.get(step, "delay_hours", 0), :hours)}
    end
  end

  @doc "The contact may not be mailed: the enrollment ends. The step it stands at was not sent."
  @spec refused(struct(), atom()) :: struct()
  def refused(enrollment, reason) do
    transition!(enrollment, %{status: :stopped, paused_reason: if(reason == :suppression_list, do: :suppressed), next_send_at: nil})
  end

  @doc "No email can be sent now, for a reason somebody has to remove. The enrollment says so and is tried again."
  @spec blocked(struct()) :: struct()
  def blocked(enrollment), do: if(open?(enrollment), do: transition!(enrollment, %{status: :blocked, next_send_at: in_future(@retry_backoff_seconds, :seconds)}), else: enrollment)

  @reasons [
    :mail_not_configured,
    :provider_without_headers,
    :unsubscribe_not_set_up,
    :sender_not_verified,
    :sender_invalid,
    :no_contact_resource,
    :suppression_list,
    :contact_removed,
    :no_address,
    :provider_error,
    :interrupted
  ]

  @doc "Why an email of a sequence can be blocked, refused or of unknown fate."
  @spec reasons() :: [atom()]
  def reasons, do: @reasons

  @doc "Nothing left; try again in `seconds`."
  @spec later(struct(), pos_integer()) :: struct()
  def later(enrollment, seconds \\ @retry_backoff_seconds), do: if(open?(enrollment), do: transition!(enrollment, %{next_send_at: in_future(seconds, :seconds)}), else: enrollment)

  @doc "The sequence was archived: the enrollment waits, as after a person's pause, and nothing is due."
  @spec archive_pause(struct()) :: struct()
  def archive_pause(enrollment), do: transition!(enrollment, %{status: :paused, paused_reason: :manual, next_send_at: nil})

  @doc "Whether the email arrived is not known. The enrollment waits for a person: `:go_on` or `:send_again`."
  @spec ask(struct()) :: struct()
  def ask(enrollment), do: if(open?(enrollment), do: transition!(enrollment, %{status: :paused, paused_reason: nil, next_send_at: nil}), else: enrollment)

  defp open?(%{status: status}), do: status in [:active, :blocked]

  @doc "`transition/2` inside a transaction that has to fail with it."
  @spec transition!(struct(), map()) :: struct()
  def transition!(enrollment, attrs) do
    enrollment
    |> Ash.Changeset.for_update(:system_advance, attrs, authorize?: false)
    |> Ash.update!()
  end

  @doc false
  @spec transition(struct(), map()) :: {:ok, struct()} | {:error, term()}
  def transition(enrollment, attrs) do
    enrollment
    |> Ash.Changeset.for_update(:system_advance, attrs, authorize?: false)
    |> Ash.update()
  rescue
    e ->
      Logger.warning(
        "[Samen.Sequences] transition raised enrollment_id=#{Map.get(enrollment, :id)}: " <>
          Exception.message(e)
      )

      {:error, e}
  end

  defp in_future(n, :hours), do: DateTime.utc_now() |> DateTime.add(n * 3600, :second) |> DateTime.truncate(:second)
  defp in_future(n, :seconds), do: DateTime.utc_now() |> DateTime.add(n, :second) |> DateTime.truncate(:second)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
