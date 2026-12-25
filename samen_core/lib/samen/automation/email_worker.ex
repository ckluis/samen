defmodule Samen.Automation.EmailWorker do
  @moduledoc false
  # Sends the email of an `email` step of a workflow run (ADR-061 §9), under the rule every email that is a row follows: it leaves at most once
  # (`Samen.Delivery.Claim`, ADR-014 §7).
  #
  # The move that takes a run to the step writes the email's row, a `StepSend` of the app's Outreach mount, and this job in the same transaction
  # (`first/1`). The row names the run and the number of that move, and the database holds one for each. The arguments are ids and the name of
  # the mount, never an address.
  #
  # ## What happens
  #
  #   1. The run is still at the step, its workflow runs and its owner is an active member. A stopped workflow holds the run; the email goes
  #      when it is started again.
  #   2. The row is taken. In that transaction, with the run held, everything is read that decides whether the email may go: the run and its
  #      workflow again, whether the contact is still enrolled in the sequence the workflow was made of, whether they replied, and whether they
  #      may be mailed.
  #   3. The provider is called, and its answer is stored on the row.
  #   4. The run moves on by what the row says.
  #
  # | The row | The outcome |
  # |---|---|
  # | `:delivered`: the provider accepted it | `sent` |
  # | `:suppressed`: the contact may not be mailed or has no address | `refused` |
  # | `:failed`: the provider gave an error, or a worker died after it took the row | `unknown`; the email is not sent again by itself |
  # | `:skipped`: the contact replied, or is enrolled in the sequence | `replied`, or `refused` |
  #
  # A worker that dies between two of these leaves a row whose state says what is known, and the job goes on from there. An email that cannot be
  # sent as it should be (no provider, no page to unsubscribe) is `:blocked` with the reason, and tried again every few minutes. A job that is
  # lost is written again when the run is looked at (`next_look/0`).
  #
  # The queue is one the release before does not have (`Samen.Automation.Steps.queue/1`), so that release never takes one of these jobs.
  use Oban.Worker,
    queue: :automation_emails,
    max_attempts: 20,
    # One job for a row while one is unfinished, however long it waits.
    unique: [period: :infinity, keys: [:send_id], states: :incomplete]

  import Ecto.Query, only: [from: 2]

  alias Samen.Automation
  alias Samen.Automation.{Definition, Emails, Engine, Envelope, RunRecord}
  alias Samen.Delivery.Claim
  alias Samen.Marketing.Campaigns
  alias Samen.Observability.Failure
  alias Samen.Sequences.{Contact, Mount, SendWorker}

  @again_seconds 300
  @look_seconds 900

  @doc "When a run at an email is looked at again."
  @spec next_look() :: DateTime.t()
  def next_look, do: DateTime.utc_now() |> DateTime.add(@look_seconds) |> DateTime.truncate(:second)

  @doc """
  The row and the job of the email `run` has just moved to. Called in the transaction of the move, which fails with it.
  """
  @spec first(struct()) :: Ecto.Changeset.t()
  def first(run) do
    definition = Definition.with_steps(run.definition)
    %{step_send: step_send} = mount = Emails.mount_of(Definition.resource_key(definition)) || raise "no Outreach mount has these contacts"
    args = Envelope.of_run(run)
    index = Enum.find_index(definition["steps"], &(&1["key"] == run.current_step))
    of_run = %{org_id: run.org_id, run_id: run.id, visit: run.step_seq, person_id: args["record_id"], step_index: index}
    row = step_send |> Ash.Changeset.for_create(:queue_of_run, of_run, authorize?: false) |> Ash.create!()
    job(mount, row.id, args)
  end

  @doc "Write the job of a run's email again, for one that was lost. It is not written twice."
  @spec again(map(), map()) :: :ok | {:error, :unavailable}
  def again(definition, args) do
    mount = Emails.mount_of(Definition.resource_key(definition))
    id = mount.repo.one!(from(s in mount.step_send, where: s.org_id == ^args["org_id"] and s.run_id == ^args["run_id"] and s.visit == ^args["seq"], select: s.id))
    {:ok, _job} = mount |> job(id, args) |> Oban.insert()
    :ok
  rescue
    e ->
      Failure.report_write(:automation_email_again, args["org_id"], e)
      {:error, :unavailable}
  end

  defp job(mount, id, args), do: new(%{"mount" => Mount.name(mount), "send_id" => id, "org_id" => args["org_id"]})

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mount" => name, "send_id" => id, "org_id" => org_id}}) do
    with {:ok, mount} <- Mount.fetch(name) do
      go(%{mount: mount, repo: mount.repo, taken: :handed_to_provider, rows: from(s in mount.step_send, where: s.org_id == ^org_id), org_id: org_id, id: id})
    else
      {:error, :unknown_mount} -> {:cancel, :unknown_mount}
    end
  end

  # An exception never uses up the job: the run would wait for it until the next look, and an email that was not taken has not left.
  defp go(ref) do
    with %{} = row <- row(ref), {:ok, run} <- RunRecord.fetch(row.run_id, ref.org_id) do
      cond do
        # Parked for an earlier release (`Samen.Automation.Convert`), or held: the run is looked at when it goes on, and gets a job then.
        run && (run.parked_state || run.held_at) -> :ok
        run == nil or run.state != :waiting or run.step_seq != row.visit -> left_behind(ref, row)
        true -> attempt(ref, row, run)
      end
    else
      nil -> :ok
      {:error, :unavailable} -> {:snooze, @again_seconds}
    end
  rescue
    e ->
      # By name and module only: the message of an exception can carry the values of the query. A row that was taken stays taken.
      Failure.report_write(:automation_email, ref.org_id, e)
      {:snooze, @again_seconds}
  end

  defp row(ref), do: ref.repo.one(from(s in ref.rows, where: s.id == ^ref.id))

  # The run was cancelled or ended. An email that nobody took does not go.
  defp left_behind(ref, %{status: status}) when status in [:queued, :blocked], do: skip(ref)
  defp left_behind(ref, %{status: :handed_to_provider} = row), do: with(:over <- since(ref, row), do: :ok)
  defp left_behind(_ref, _ended), do: :ok

  defp attempt(ref, row, run) do
    case row.status do
      waits when waits in [:queued, :blocked] -> prepared(ref, run)
      :handed_to_provider -> with(:over <- since(ref, row), do: follow(ref, run))
      _answered -> follow(ref, run)
    end
  end

  # Another job has it, or had it and died: then nobody knows whether the email left, and it is not sent again.
  defp since(ref, row) do
    after_seconds = Campaigns.interrupted_after()

    case DateTime.diff(DateTime.utc_now(), row.taken_at) do
      since when since > after_seconds ->
        Claim.interrupted(%{ref | rows: from(s in ref.rows, where: s.id == ^ref.id)}, DateTime.add(DateTime.utc_now(), -after_seconds))
        :over

      since ->
        {:snooze, after_seconds - since + 1}
    end
  end

  defp prepared(ref, run) do
    with :ok <- Engine.may_send(run), {:ok, content} <- SendWorker.ready(ref.mount, ref.org_id) do
      waiting(ref, status: :queued, reason: nil)
      send_it(ref, run, content)
    else
      {:stop, reason} -> blocked(ref, reason)
      {:error, reason} -> stopped(ref, run, reason)
    end
  end

  defp send_it(ref, run, content) do
    case Claim.take(ref, ref.id, &decide(ref, &1, run), fn -> open(ref, run) end) do
      {:ok, {:send, {contact, email}}} -> hand_over(ref, run, contact, Map.merge(content, SendWorker.text(email)))
      {:ok, {:refused, _reason}} -> follow(ref, run)
      # Another job has it now. It moves the run.
      {:ok, :gone} -> {:snooze, @again_seconds}
      {:error, reason} -> stopped(ref, run, reason)
    end
  end

  # The run is locked before the email's row, so that nobody cancels it, or decides for it, while the email is taken.
  defp open(ref, run) do
    at_the_step =
      from(r in Automation.run_module(),
        where: r.id == ^run.id and r.org_id == ^ref.org_id and r.state == ^:waiting and r.step_seq == ^run.step_seq and is_nil(r.held_at),
        select: r.id,
        lock: "FOR UPDATE"
      )

    if ref.repo.one(at_the_step), do: :ok, else: :moved_on
  end

  defp decide(ref, row, run) do
    with :ok <- Engine.may_send(run),
         {:ok, false} <- Emails.enrolled?(ref.mount, ref.org_id, run.workflow_id, row.person_id, run.inserted_at),
         {:replied, {:ok, false}} <- {:replied, Emails.replied?(run)},
         :ok <- SendWorker.provider_works(ref),
         {:ok, contact} <- Contact.mailable(ref.mount, ref.org_id, row.person_id) do
      {:send, {contact, email(run)}}
    else
      {:ok, true} -> {:stop, :enrolled}
      {:replied, {:ok, true}} -> {:stop, :replied}
      {:replied, {:error, reason}} -> {:stop, reason}
      {:error, reason} -> {:stop, reason}
      refuse_or_stop -> refuse_or_stop
    end
  end

  defp email(run) do
    %{"steps" => steps} = Definition.with_steps(run.definition)
    %{"config" => config} = Enum.find(steps, &(&1["key"] == run.current_step))
    %{"subject" => config["subject"], "body" => config["text"]}
  end

  # Nothing was taken.
  defp stopped(ref, run, reason) do
    case reason do
      :held -> Engine.hold_email(run)
      :replied -> with(:ok <- moved(run, "replied"), do: skip(ref))
      :enrolled -> with(:ok <- moved(run, "refused"), do: skip(ref))
      # The next attempt sees where the run is.
      :moved_on -> {:snooze, 1}
      :provider_failing -> {:snooze, SendWorker.pause_seconds()}
      _unreadable -> {:snooze, @again_seconds}
    end
  end

  defp hand_over(ref, run, contact, content) do
    answer = SendWorker.answer(ref, contact, content)

    {:ok, result} =
      ref.repo.transaction(fn ->
        case ref.repo.one(from(s in ref.rows, where: s.id == ^ref.id, lock: "FOR UPDATE")) do
          %{status: :handed_to_provider} -> SendWorker.written(ref, answer)
          # The answer came after the email had ended as interrupted. That it was accepted is still worth knowing.
          %{} -> if match?({:ok, _receipt}, answer), do: SendWorker.written(ref, answer), else: :late
        end
      end)

    case result do
      {:back, :not_configured} -> blocked(ref, :mail_not_configured)
      {:back, {:wait, seconds}} -> {:snooze, seconds}
      {:back, _unreadable} -> {:snooze, @again_seconds}
      _the_row_says_it -> follow(ref, run)
    end
  end

  # The run goes on by what is stored. When that move is not written, the next attempt finds the same row and makes it.
  defp follow(ref, run) do
    case row(ref) do
      %{status: :delivered} -> moved(run, "sent")
      %{status: :suppressed} -> moved(run, "refused")
      %{status: :failed} -> moved(run, "unknown")
      _not_ended -> {:snooze, @again_seconds}
    end
  end

  defp moved(run, outcome) do
    case Engine.emailed(run, outcome) do
      {:ok, _moved} -> :ok
      {:error, gone} when gone in [:stale_step, :finished] -> :ok
      {:error, _reported} -> {:snooze, @again_seconds}
    end
  end

  defp blocked(ref, reason) do
    waiting(ref, status: :blocked, reason: reason)
    {:snooze, @again_seconds}
  end

  defp skip(ref) do
    waiting(ref, status: :skipped, reason: nil)
    :ok
  end

  # Only a row that nobody has taken.
  defp waiting(ref, set) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    ref.repo.update_all(from(s in ref.rows, where: s.id == ^ref.id and s.status in ^[:queued, :blocked]), set: [updated_at: now] ++ set)
  end
end
