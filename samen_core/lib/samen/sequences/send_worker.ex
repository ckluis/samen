defmodule Samen.Sequences.SendWorker do
  @moduledoc """
  Sends one email of a sequence (ADR-014 §8). The due scan writes the email's row and this job in one transaction
  (`Samen.Sequences.handle_due/3`); the arguments are ids and the name of the host's Outreach domain, never an address.

  ## At most once

  The row is taken before the provider is called (`Samen.Delivery.Claim`). In that transaction the enrollment is held, and everything is
  read that decides whether the email may go: the enrollment is open and still at this step, its sequence is not archived, nobody replied, the contact may be mailed.
  What the provider answers is stored together with the enrollment's next step. So a job that runs twice, or two jobs for the same row,
  send one email, and a worker that dies leaves a row whose state says what is known.

  ## How it ends

    * The provider accepted it: `:delivered`, and the enrollment goes to its next step. Nothing else makes a row `:delivered`.
    * It cannot be sent as it should be (no provider, one without headers, no link to unsubscribe, no `contact:`): `:blocked` with the
      reason, and tried again every few minutes. The enrollment does not pass the step.
    * The contact may not be mailed: `:suppressed`, and the enrollment ends.
    * A reply, a list or an address that cannot be read, or a provider that asks to wait: nothing left, so it is tried again later.
    * Anything else, and a worker that died after it took the row: `:failed`. Whether the email arrived is not known, so it is not sent
      again. The enrollment is paused until a person decides (`:go_on` or `:send_again`).

  When the last ten emails of an organization all failed at the provider, the next ones wait a quarter of an hour, so that an outage does not
  leave a person with a decision for everybody.

  While Outreach is off (`Samen.Suites`) the job ends before it reads anything, and the row waits. When Outreach is on again, the due scan
  finds the enrollment and writes a new job.

  ## Configuration

      config :samen_core, Samen.Sequences.SendWorker, adapter: MyApp.SendAdapter, adapter_config: %{...}

  It is the fallback for an app without `config :samen_core, :delivery_provider`. Without either, a test build uses
  `Samen.Delivery.LocalSink` and any other one has no provider. `step_send_resource:` finds the domain for a job of an earlier release,
  which carries only the id of the row.
  """
  # A finished job does not stand in the way of a new one for the same row: a blocked email is queued again.
  use Oban.Worker,
    queue: :automation_timers,
    max_attempts: 20,
    unique: [period: 60, keys: [:send_id], states: :incomplete]

  import Ecto.Query, only: [from: 2]

  alias Samen.Delivery.Claim
  alias Samen.Marketing.{Campaigns, Email}
  alias Samen.Observability.Failure
  alias Samen.Sequences
  alias Samen.Sequences.{Contact, Mount}

  @compiled_env Mix.env()

  # So many emails of an organization in a row that failed at the provider let the next ones wait.
  @streak 10
  @pause_seconds 900

  @doc "Write the job for `row`, a `StepSend` of the organization `org_id`."
  @spec enqueue(Ash.Resource.Record.t(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(row, org_id) do
    %{"mount" => Mount.name(Mount.of(row.__struct__)), "send_id" => row.id, "org_id" => org_id} |> new() |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"send_id" => id} = args}) do
    with {:on, true} <- {:on, Samen.Suites.on?(:outreach)},
         {:ok, mount} <- mount(args),
         {:ok, row} <- Sequences.fetch_by_id(mount.step_send, id) do
      rows = from(s in mount.step_send, where: s.org_id == ^row.org_id)
      attempt(%{mount: mount, repo: mount.repo, taken: :handed_to_provider, rows: rows, org_id: row.org_id, id: id, enrollment_id: row.enrollment_id}, row)
    else
      {:on, false} -> {:cancel, :suite_off}
      {:error, :unknown_mount} -> {:cancel, :unknown_mount}
      {:error, :not_found} -> :ok
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  defp mount(%{"mount" => name}), do: Mount.fetch(name)

  defp mount(_job_of_an_earlier_release) do
    case Application.get_env(:samen_core, __MODULE__, [])[:step_send_resource] do
      nil -> {:error, :unknown_mount}
      resource -> {:ok, resource |> Samen.Suite.Names.current() |> Mount.of()}
    end
  end

  defp attempt(ref, %{status: status} = row) do
    case status do
      :queued -> prepared(ref)
      :handed_to_provider -> taken(ref, row)
      _ended_or_waiting_for_the_scan -> :ok
    end
  rescue
    e ->
      # By name and module only: the message of an exception can carry the values of the query. A row that was taken stays taken.
      Failure.report_write(:sequence_send, ref.org_id, e)
      {:error, :send_failed}
  end

  defp prepared(ref) do
    case ready(ref.mount, ref.org_id) do
      {:ok, content} -> send_it(ref, content)
      {:stop, reason} -> blocked(ref, reason)
    end
  end

  @doc "What every email of a sequence of `org_id` has in common, or why none can be sent now."
  @spec ready(Mount.t(), String.t()) :: {:ok, map()} | {:stop, atom()}
  def ready(%{contact: nil}, _org_id), do: {:stop, :no_contact_resource}
  def ready(mount, org_id), do: Email.ready(mount.domain, org_id, %{}, provider_opts())

  # Another job has it, or had it and died: then nobody knows whether the email left, and it is not sent again.
  defp taken(ref, row) do
    after_seconds = Campaigns.interrupted_after()

    case DateTime.diff(DateTime.utc_now(), row.taken_at) do
      since when since > after_seconds ->
        before = DateTime.add(DateTime.utc_now(), -after_seconds)

        finish(ref, fn enrollment ->
          if Claim.interrupted(%{ref | rows: from(s in ref.rows, where: s.id == ^ref.id)}, before) == 1, do: Sequences.ask(enrollment)
        end)

      since ->
        {:snooze, after_seconds - since + 1}
    end
  end

  defp send_it(ref, content) do
    case Claim.take(ref, ref.id, &decide(ref, &1), fn -> open(ref) end) do
      {:ok, {:send, {contact, step}}} -> hand_over(ref, contact, Map.merge(content, text(step)))
      {:ok, _refused_or_gone} -> :ok
      {:error, reason} -> stopped(ref, reason)
    end
  end

  # The enrollment is locked before the email's row, here as in the scan and wherever an answer is stored.
  defp open(ref), do: if(Sequences.lock(ref.mount, ref.enrollment_id, ref.org_id), do: :ok, else: :not_open)

  defp decide(ref, row) do
    enrollment = Sequences.lock(ref.mount, ref.enrollment_id, ref.org_id)

    with :ok <- at_this_step(enrollment, row),
         :ok <- the_only_one(ref, row),
         {:ok, step} <- step(ref, enrollment),
         :ok <- no_reply(enrollment),
         :ok <- provider_works(ref),
         {:ok, contact} <- Contact.mailable(ref.mount, ref.org_id, enrollment.person_id) do
      {:send, {contact, step}}
    else
      {:refuse, reason} ->
        # in the transaction that ends the row
        Sequences.refused(enrollment, reason)
        {:refuse, reason}

      {:error, :unavailable} ->
        {:stop, :unreadable}

      stop ->
        stop
    end
  end

  defp at_this_step(%{status: status, current_step: step}, %{step_index: step}) when status in [:active, :blocked], do: :ok
  defp at_this_step(_enrollment, _row), do: {:stop, :not_open}

  # An earlier release could leave a second row for a step. One of them is enough.
  defp the_only_one(ref, row) do
    others = from(s in ref.rows, where: s.enrollment_id == ^ref.enrollment_id and s.step_index == ^row.step_index and s.id != ^row.id and s.status in ^[:handed_to_provider, :delivered])
    if ref.repo.exists?(others), do: {:stop, :not_open}, else: :ok
  end

  defp step(ref, enrollment) do
    case Sequences.fetch(ref.mount.sequence, enrollment.sequence_id, ref.org_id) do
      {:ok, sequence} ->
        cond do
          Sequences.archived?(sequence) -> {:stop, :archived}
          step = Enum.at(sequence.steps || [], enrollment.current_step) -> {:ok, step}
          true -> {:stop, :not_open}
        end

      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp no_reply(enrollment) do
    case Sequences.replied?(enrollment) do
      {:ok, false} -> :ok
      {:ok, true} -> {:stop, :replied}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @doc """
  `{:stop, :provider_failing}` when the last ten emails of the organization all failed at the provider and the last one a short while ago;
  try again after `pause_seconds/0`. `ref` has the `repo` and the `rows` of `Samen.Delivery.Claim`.
  """
  @spec provider_works(map()) :: :ok | {:stop, :provider_failing}
  def provider_works(ref) do
    last = ref.repo.all(from(s in ref.rows, where: not is_nil(s.taken_at) and s.status in ^[:delivered, :failed], order_by: [desc: s.taken_at], limit: @streak))

    if length(last) == @streak and Enum.all?(last, &(&1.reason == :provider_error)) and DateTime.diff(DateTime.utc_now(), hd(last).taken_at) < @pause_seconds,
      do: {:stop, :provider_failing},
      else: :ok
  end

  @doc "How long the next emails wait while the provider fails."
  @spec pause_seconds() :: pos_integer()
  def pause_seconds, do: @pause_seconds

  # Nothing was taken. The scan comes back to an enrollment that is open.
  defp stopped(ref, reason) do
    finish(ref, fn enrollment ->
      case reason do
        :replied ->
          Sequences.transition!(enrollment, %{status: :paused, paused_reason: :replied, next_send_at: nil})
          skip(ref)

        :archived ->
          Sequences.archive_pause(enrollment)
          skip(ref)

        :not_open ->
          skip(ref)

        :provider_failing ->
          Sequences.later(enrollment, @pause_seconds)

        :unreadable ->
          Sequences.later(enrollment)
      end
    end)
  end

  defp hand_over(ref, contact, content), do: settle(ref, answer(ref, contact, content))

  @doc "Give a taken email to the provider. What it answered, `:no_address`, or `:unreadable` when the vault does not tell the address now."
  @spec answer(map(), struct(), map()) :: {:ok, map()} | {:error, term()} | :no_address | :unreadable
  def answer(ref, contact, content) do
    with {:ok, address} <- Contact.address(ref.mount, contact) do
      claims = %{org_id: ref.org_id, kind: :contact, person_id: contact.id, send_id: ref.id}
      Email.hand_over_to(ref.mount.domain, claims, address, content, provider_opts())
    end
  end

  defp settle(ref, answer) do
    finish(ref, fn enrollment ->
      if ref.repo.exists?(from(s in ref.rows, where: s.id == ^ref.id and s.status == ^ref.taken)),
        do: follow(ref, enrollment, written(ref, answer)),
        else: late(ref, enrollment, answer)
    end)
  end

  defp follow(ref, enrollment, result) do
    case result do
      :delivered -> Sequences.advance(enrollment, ref.mount.sequence)
      {:refused, reason} -> Sequences.refused(enrollment, reason)
      {:back, :not_configured} -> block(ref, enrollment, :mail_not_configured)
      {:back, {:wait, seconds}} -> Sequences.later(enrollment, seconds)
      {:back, :unreadable} -> Sequences.later(enrollment)
      {:failed, _reason} -> Sequences.ask(enrollment)
    end
  end

  # The answer came after the email had ended as interrupted. That it was accepted is worth knowing, and it answers the question if nobody
  # has yet; where a person decided in the meantime the enrollment is not moved a second time.
  defp late(ref, enrollment, {:ok, _receipt} = accepted) do
    {:ok, rows} = Sequences.step_sends(ref.mount.step_send, enrollment)
    unanswered = Sequences.undecided?(rows) and Enum.any?(rows, &(&1.id == ref.id))
    Claim.settle(ref, ref.id, accepted)
    if unanswered and enrollment.status == :paused, do: Sequences.advance_paused(enrollment, ref.mount.sequence)
  end

  defp late(_ref, _enrollment, _no_news), do: :ok

  @doc "Write what `answer/3` answered on the email's row: the results of `Samen.Delivery.Claim.settle/3`, and `{:back, :unreadable}`."
  @spec written(map(), term()) :: :delivered | {:refused, atom()} | {:back, term()} | {:failed, atom()}
  def written(ref, answer)
  def written(ref, :no_address), do: Claim.refuse(ref, ref.id, :no_address)
  def written(ref, :unreadable), do: Claim.back(ref, ref.id, :unreadable)
  def written(ref, answer), do: Claim.settle(ref, ref.id, answer)

  defp blocked(ref, reason), do: finish(ref, &block(ref, &1, reason))

  defp block(ref, enrollment, reason) do
    if waiting(ref, status: :blocked, reason: reason) == 1, do: Sequences.blocked(enrollment)
  end

  defp skip(ref), do: waiting(ref, status: :skipped)

  # Only a row that nobody has taken.
  defp waiting(ref, set) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    {count, _} = ref.repo.update_all(from(s in ref.rows, where: s.id == ^ref.id and s.status == ^:queued), set: [updated_at: now] ++ set)
    count
  end

  # What happened to the email and what follows for its enrollment are written together, or not at all.
  defp finish(ref, fun) do
    {:ok, _} =
      ref.repo.transaction(fn ->
        case Sequences.lock(ref.mount, ref.enrollment_id, ref.org_id) do
          nil -> :gone
          enrollment -> fun.(enrollment)
        end
      end)

    :ok
  end

  @doc "The content of an email from the `subject` and the `body` a person of the tenant wrote: the HTML part is that text, escaped."
  @spec text(map()) :: %{subject: String.t(), text_body: String.t(), html_body: String.t()}
  def text(step) do
    body = Map.get(step, "body", "")
    %{subject: Map.get(step, "subject", ""), text_body: body, html_body: Samen.Delivery.Rendering.html_from_text(body)}
  end

  defp provider_opts do
    config = Application.get_env(:samen_core, __MODULE__, [])
    [fallback_adapter: config[:adapter], fallback_config: config[:adapter_config] || %{}, env: env()]
  end

  @doc false
  def env, do: Application.get_env(:samen_core, :delivery_env, @compiled_env)
end
