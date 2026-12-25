defmodule Samen.Sequences.Convert do
  @moduledoc """
  Makes a workflow of each sequence of an Outreach mount (ADR-061 §9). `mix samen.sequences.convert` runs it.

  Each email becomes an `email` step, and its delay a wait before it, which ends when the contact replies. A step for a person follows an email
  of which it is not known whether it arrived: go on without it, or send it again. A reply, and a contact who may not be mailed, end the run.

  The workflow belongs to the organization's longest-standing active owner and is started by hand; the sequence stays as the door through
  which members enroll contacts (`Samen.Sequences.Door`). **Enrollments are not converted.** Those that are open get the rest of their emails from the
  sequence; from the conversion on, a contact who is enrolled starts a run. `open/1` counts what is still open.

  A sequence that cannot be converted stays as it is and is listed with the reason: `apply/1` can be run again.
  """

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.{Emails, Steps}
  alias Samen.Identity.ActiveMember
  alias Samen.Sequences.{Door, Mount}

  @open [:active, :blocked, :paused]

  @type row :: %{id: String.t(), org_id: String.t(), emails: non_neg_integer(), open: non_neg_integer(), state: :converts | :converted | :stays, reason: String.t() | nil, owner_id: String.t() | nil}

  @doc "What `apply/1` would do. Changes nothing."
  @spec dry_run(module()) :: {:ok, [row()]} | {:error, :unknown_mount | :no_automation_module}
  def dry_run(domain) do
    with {:ok, mount} <- mount(domain), do: {:ok, for(sequence <- sequences(mount), do: judge(mount, sequence))}
  end

  @doc "Convert every sequence that can be. `converts` in the answer are the ones this call converted."
  @spec apply(module()) :: {:ok, [row()]} | {:error, :unknown_mount | :no_automation_module}
  def apply(domain) do
    with {:ok, mount} <- mount(domain), do: {:ok, for(sequence <- sequences(mount), do: convert(mount, sequence))}
  end

  @doc "How many enrollments the sequences still have to finish. The sequence engine is needed until this is 0."
  @spec open(module()) :: {:ok, non_neg_integer()} | {:error, :unknown_mount}
  def open(domain) do
    with {:ok, mount} <- Mount.fetch(domain), do: {:ok, mount.repo.aggregate(from(e in mount.enrollment, where: e.status in ^@open), :count)}
  end

  defp mount(domain) do
    with {:ok, mount} <- Mount.fetch(domain), do: if(Automation.workflow_module(), do: {:ok, mount}, else: {:error, :no_automation_module})
  end

  # authz-scope: an operator's command over every organization; what it prints are ids, counts and reasons
  defp sequences(mount), do: mount.repo.all(from(s in mount.sequence, order_by: [s.org_id, s.inserted_at, s.id]))

  # The row is held while its workflow is made, so two commands at once make one.
  defp convert(mount, sequence) do
    {:ok, row} =
      mount.repo.transaction(fn ->
        sequence = mount.repo.one!(from(s in mount.sequence, where: s.id == ^sequence.id, lock: "FOR UPDATE"))
        row = judge(mount, sequence)
        if row.state == :converts, do: make(mount, sequence, row.owner_id)
        row
      end)

    row
  rescue
    e ->
      # by name and module only: the message of an exception can carry the values of the query
      Samen.Observability.Failure.report_write(:sequence_convert, sequence.org_id, e)
      %{row(mount, sequence) | state: :stays, reason: "it could not be written; run the command again"}
  end

  defp make(mount, sequence, owner_id) do
    attrs = %{
      org_id: sequence.org_id,
      name: sequence.name,
      status: sequence.status,
      trigger_kind: :manual,
      resource_key: inspect(mount.contact),
      steps: steps(sequence.steps),
      owner_id: owner_id
    }

    workflow = Automation.workflow_module() |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
    {:ok, _door} = Door.hand_over(sequence, workflow.id)

    {:ok, _event} =
      Samen.AuditEvent.insert(mount.repo, %{
        event_type: "system",
        subject_id: sequence.id,
        actor_id: nil,
        correlation_id: sequence.org_id,
        detail: "outreach.sequence.converted workflow=#{workflow.id} owner=#{owner_id}"
      })
  end

  defp row(mount, sequence) do
    open = mount.repo.aggregate(from(e in mount.enrollment, where: e.sequence_id == ^sequence.id and e.status in ^@open), :count)
    %{id: sequence.id, org_id: sequence.org_id, emails: length(sequence.steps || []), open: open, state: :converts, reason: nil, owner_id: nil}
  end

  defp judge(mount, sequence) do
    row = row(mount, sequence)

    with :ok <- if(sequence.workflow_id, do: :converted, else: :ok),
         :ok <- possible(mount, sequence),
         {:ok, owner_id} <- owner(sequence.org_id) do
      %{row | owner_id: owner_id}
    else
      :converted -> %{row | state: :converted}
      {:error, reason} -> %{row | state: :stays, reason: reason}
    end
  end

  defp possible(mount, sequence) do
    cond do
      sequence.status == :archived -> {:error, "it is archived"}
      sequence.steps in [nil, []] -> {:error, "it has no emails"}
      Emails.mount_of(inspect(mount.contact)) == nil -> {:error, "the Outreach mount names no contacts (`contact:`), or is not among the host domains"}
      problem = refused(sequence.steps, inspect(mount.contact)) -> {:error, problem}
      true -> :ok
    end
  end

  # The words of a refusal name the email a person knows, and not the step it would become.
  defp refused(emails, resource_key) do
    with {:error, [%{step: position, reason: reason} | _]} <- Steps.Validate.check(steps(emails), resource_key) do
      case position && emails |> steps() |> Enum.at(position - 1) do
        %{"title" => title} -> "#{String.downcase(title)}: #{words(reason)}"
        nil -> words(reason)
      end
    else
      :ok -> nil
    end
  end

  defp words(:too_many_steps), do: "it has more emails than a workflow can hold (25)"
  defp words(:invalid_subject), do: "the subject is empty or has a line break"
  defp words(:invalid_text), do: "the text is empty"
  defp words(:wait_too_long), do: "the wait is longer than a year"
  defp words(reason), do: to_string(reason)

  # An active member with the role of owner; the one who has been there longest.
  defp owner(org_id) do
    case ActiveMember.seam() do
      membership when is_atom(membership) and not is_nil(membership) ->
        membership
        |> Ash.Query.filter(org_id == ^org_id and role == :owner and status == "active")
        |> Ash.Query.ensure_selected([:user_id])
        |> Ash.Query.sort(inserted_at: :asc, id: :asc)
        # authz-scope: the owners of the sequence's own organization
        |> Ash.read!(authorize?: false)
        |> Enum.map(&to_string(&1.user_id))
        |> Enum.find(&match?({:ok, _member}, ActiveMember.resolve(&1, to_string(org_id))))
        |> then(&if(&1, do: {:ok, &1}, else: {:error, "its organization has no active owner"}))

      _function_or_none ->
        {:error, "the app names no membership resource (`Samen.Identity.ActiveMember`), so the owner of the workflow is not known"}
    end
  end

  @doc "The steps a list of emails becomes."
  @spec steps([map()]) :: [Steps.step()]
  def steps(emails), do: emails |> Enum.with_index(1) |> Enum.flat_map(fn {email, n} -> wait(email, n) ++ of_email(email, n, Enum.at(emails, n)) end)

  defp of_email(email, n, next) do
    onward = if next, do: first_key(next, n + 1), else: "end"

    [
      step("email_#{n}", "email", "Email #{n}", %{"subject" => email["subject"], "text" => email["body"]}, [
        {"sent", nil, onward},
        {"replied", nil, "end"},
        {"refused", nil, "end"},
        {"unknown", nil, "ask_#{n}"}
      ]),
      step("ask_#{n}", "person", "Did email #{n} arrive?", %{"role" => "member"}, [{"go_on", "Go on without it", onward}, {"again", "Send it again", "email_#{n}"}])
    ]
  end

  # Where the way to an email begins. A delay of no time is no step.
  defp first_key(email, n), do: if(hours(email) > 0, do: "before_#{n}", else: "email_#{n}")

  defp wait(email, n) do
    minutes = hours(email) * 60

    cond do
      minutes == 0 ->
        []

      Emails.replies?() ->
        config = %{"mode" => "event", "event" => "replied", "timeout_minutes" => minutes}
        [step("before_#{n}", "wait", "Wait before email #{n}", config, [{"done", nil, "end"}, {"timeout", nil, "email_#{n}"}])]

      true ->
        [step("before_#{n}", "wait", "Wait before email #{n}", %{"mode" => "for", "minutes" => minutes}, [{"done", nil, "email_#{n}"}])]
    end
  end

  defp hours(email), do: email["delay_hours"] || 0

  defp step(key, kind, title, config, outcomes),
    do: %{"key" => key, "kind" => kind, "title" => title, "config" => config, "outcomes" => for({outcome, label, to} <- outcomes, do: %{"key" => outcome, "label" => label, "to" => to})}
end
