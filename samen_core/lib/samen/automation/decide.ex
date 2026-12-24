defmodule Samen.Automation.Decide do
  @moduledoc """
  A person takes the decision a workflow run waits for (ADR-061 §6).

  `decide/5` is what a page calls. Who asks is a person of the organisation; what they may do is not taken from their request
  but looked up when they decide (`Samen.Identity.ActiveMember`): an active member who is the named person, or whose role is at
  least the named one. Somebody else is refused and the run goes on waiting. The operator plane, an impersonation and an API key
  decide nothing.

  The decision picks a path. What follows runs as the workflow's owner, never as the person who decided.

  ## A second person

  A choice with `"second_person" => true` takes two. The first click opens an approval of the kind `workflow_decision`
  (`Samen.Approvals`) and the run goes on waiting; the same choice by somebody else confirms it and moves the run, in the
  transaction of the approval. That the two differ is the rule of `Samen.Approvals`, in its policy and in the database. Both must
  hold the role when the second one confirms: when the first no longer does, the second click opens a new approval of its own.
  The approval ends with the step, whatever ends it.

  ## The note

  A note says why. It is stored in the vault, on the history row of the move, so it belongs to the click that moves the run: a first
  click of two takes none. It is in no log, no job and no audit entry.
  """

  @behaviour Samen.Approvals.Handler

  alias Samen.{Approvals, Automation}
  alias Samen.Automation.{Engine, Runs, Steps}
  alias Samen.Identity.ActiveMember
  alias Samen.Scope.Role

  @kind "workflow_decision"
  @longest_note 2_000
  @roles %{"member" => :member, "admin" => :admin, "owner" => :owner}

  @type refusal ::
          :forbidden
          | :not_found
          | :already_decided
          | :unknown_choice
          | :too_late
          | :held
          | :second_person
          | :note_too_early
          | :invalid_note
          | :not_configured
          | :unavailable

  @doc "The kind of the approval a choice that needs two persons opens."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc """
  The person of `scope` takes `choice`, the key of an outcome, at move number `seq` of the run: the number their page showed.

  `{:ok, :decided}` when the run has gone on, `{:ok, :second_person_needed}` when the choice now waits for somebody else to confirm
  it. `note:` says why (at most 2,000 characters). Otherwise nothing has changed, and `{:error, reason}` says why:

    * `:forbidden` - this person may not take the decision.
    * `:not_found` - the person's organisation has no such run.
    * `:already_decided` - the run is no longer at that step: somebody else decided, its time ran out, or it was cancelled.
    * `:unknown_choice` - the step has no such choice.
    * `:too_late` - the time limit has passed; the run takes its `timeout`.
    * `:held` - the workflow is stopped, or the run is held.
    * `:second_person` - you made this choice already; somebody else confirms it.
    * `:note_too_early` - the first of two gives no note.
    * `:invalid_note` - the note is no text, or too long.
    * `:not_configured` - the app has no run log, or no approvals for a choice of two.
    * `:unavailable` - a read or a write failed; it is reported by name.
  """
  @spec decide(term(), String.t(), non_neg_integer(), String.t(), keyword()) :: {:ok, :decided | :second_person_needed} | {:error, refusal()}
  def decide(scope, run_id, seq, choice, opts \\ []) when is_integer(seq) and is_binary(choice) do
    with {:ok, person} <- person(scope),
         {:ok, note} <- note(opts[:note]),
         {:ok, run} <- Runs.find(Automation.run_module(), run_id, scope),
         {:ok, run, step} <- open_step(run, seq),
         :ok <- entitled(step, person, run.org_id),
         {:ok, outcome} <- choice(step, choice) do
      if outcome["second_person"],
        do: with_second(run, step, person, choice, note),
        else: move(run, choice, person, note)
    end
  end

  @type question :: %{
          seq: non_neg_integer(),
          step: String.t(),
          title: String.t() | nil,
          until: DateTime.t() | nil,
          choices: [%{key: String.t(), label: String.t() | nil, second_person: boolean(), first: String.t() | nil}]
        }

  @doc """
  What the person of `scope` can decide in the run now: the move number to give to `decide/5`, the step, its time limit and its
  choices. `first` is the person who has made a choice of two already. The refusals are those of `decide/5`; `:already_decided`
  also says that the run waits for nobody. Asking changes nothing.
  """
  @spec question(term(), String.t()) :: {:ok, question()} | {:error, refusal()}
  def question(scope, run_id) do
    with {:ok, person} <- person(scope),
         {:ok, run} <- Runs.find(Automation.run_module(), run_id, scope),
         {:ok, run, step} <- open_step(run, run.step_seq),
         :ok <- entitled(step, person, run.org_id),
         {:ok, choices} <- choices(run, step) do
      {:ok, %{seq: run.step_seq, step: step["key"], title: step["title"], until: run.wake_at, choices: choices}}
    end
  end

  defp choices(run, step) do
    step["outcomes"]
    |> Enum.reject(&(&1["key"] == "timeout"))
    |> Enum.reduce_while({:ok, []}, fn outcome, {:ok, choices} ->
      choice = %{key: outcome["key"], label: outcome["label"], second_person: outcome["second_person"] == true, first: nil}

      case choice.second_person && Approvals.pending_for(run.org_id, @kind, ref(run, choice.key), wiring()) do
        {:ok, approval} -> {:cont, {:ok, choices ++ [%{choice | first: approval.requested_by}]}}
        none when none in [false, :none, {:error, :no_approvals_module}] -> {:cont, {:ok, choices ++ [choice]}}
        {:error, reason} -> {:halt, refused(reason)}
      end
    end)
  end

  @doc "The roles a step can ask for that somebody with `role` answers to: a step that asks for a member is answered by an admin as well."
  @spec answers_to(atom() | nil) :: [atom()]
  def answers_to(role), do: for({_name, asked} <- @roles, Role.rank(role) >= Role.rank(asked), do: asked)

  # ── who ─────────────────────────────────────────────────────────────────────────────────────────────────────────

  # A person signed in to their own organisation. The operator plane marks its scopes, and so does an API key.
  defp person(%{actor: %{} = actor}) do
    marked? = Enum.any?([:impersonation, :api_key, :read_only], &Map.get(actor, &1)) or :operator in [Map.get(actor, :kind), Map.get(actor, :plane)]

    case Ecto.UUID.cast(Map.get(actor, :id)) do
      {:ok, id} when not marked? -> {:ok, id}
      _no_person -> {:error, :forbidden}
    end
  end

  defp person(_nobody), do: {:error, :forbidden}

  defp entitled(%{"config" => config}, person, org_id) do
    case ActiveMember.resolve(person, to_string(org_id)) do
      {:ok, %{actor: %{role: role}}} -> if asked?(config, person, role), do: :ok, else: {:error, :forbidden}
      {:error, :not_authorized} -> {:error, :forbidden}
      {:error, _unresolvable} -> {:error, :unavailable}
    end
  end

  defp asked?(%{"user_id" => id}, person, _role), do: Ecto.UUID.cast(id) == {:ok, person}
  defp asked?(%{"role" => role}, _person, held), do: is_map_key(@roles, role) and Role.rank(held) >= Role.rank(role)

  # ── what ────────────────────────────────────────────────────────────────────────────────────────────────────────

  defp note(nil), do: {:ok, nil}

  defp note(note) when is_binary(note) do
    cond do
      not String.valid?(note) or String.length(note) > @longest_note -> {:error, :invalid_note}
      String.trim(note) == "" -> {:ok, nil}
      true -> {:ok, String.trim(note)}
    end
  end

  defp note(_no_text), do: {:error, :invalid_note}

  # The step the run waits at, when a person can still decide there.
  defp open_step(run, seq) do
    with {:ok, run} <- whole(run),
         :ok <- if(run.state == :waiting and run.step_seq == seq, do: :ok, else: {:error, :already_decided}),
         {:ok, steps} <- steps(run),
         %{"kind" => "person"} = step <- Enum.find(steps, &(&1["key"] == run.current_step)),
         :ok <- if(run.held_at, do: {:error, :held}, else: Engine.may_go_on(run)) do
      if run.wake_at && DateTime.compare(run.wake_at, DateTime.utc_now()) != :gt, do: {:error, :too_late}, else: {:ok, run, step}
    else
      {:error, reason} -> {:error, reason}
      _no_person_is_asked -> {:error, :unknown_choice}
    end
  end

  defp whole(run) do
    # authz-scope: the run the person was found to read, or the approval's own, by its id
    case Ash.load(run, [:org_id, :definition, :outcome], reuse_values?: true, authorize?: false) do
      {:ok, run} ->
        {:ok, run}

      {:error, reason} ->
        Samen.Observability.Failure.report(:automation_decide_run, nil, reason)
        {:error, :unavailable}
    end
  end

  defp steps(run), do: with({:error, :invalid_definition} <- Steps.of_definition(run.definition), do: {:error, :unknown_choice})

  # A time limit is an outcome of the step, and no choice.
  defp choice(_step, "timeout"), do: {:error, :unknown_choice}

  defp choice(step, key) do
    case Enum.find(step["outcomes"], &(&1["key"] == key)) do
      nil -> {:error, :unknown_choice}
      outcome -> {:ok, outcome}
    end
  end

  defp move(run, choice, person, note) do
    case Engine.click(run, choice, actor_id: person, note: note) do
      {:ok, _moved} -> {:ok, :decided}
      {:error, reason} when reason in [:stale_step, :finished] -> {:error, :already_decided}
      {:error, :not_configured} -> {:error, :not_configured}
      {:error, _reported} -> {:error, :unavailable}
    end
  end

  # ── a second person ─────────────────────────────────────────────────────────────────────────────────────────────

  defp with_second(run, step, person, choice, note) do
    case Approvals.pending_for(run.org_id, @kind, ref(run, choice), wiring()) do
      {:ok, approval} -> confirm(approval, run, step, person, choice, note)
      :none -> propose(run, step, person, choice, note)
      {:error, reason} -> refused(reason)
    end
  end

  defp propose(_run, _step, _person, _choice, note) when is_binary(note), do: {:error, :note_too_early}

  defp propose(run, step, person, choice, nil) do
    asked = %{org_id: run.org_id, kind: @kind, subject_ref: ref(run, choice), requested_by: person, deadline_at: run.wake_at}

    case Approvals.request(asked, wiring()) do
      {:ok, %{requested_by: ^person}} -> {:ok, :second_person_needed}
      # Somebody else made the choice at the same moment, so this click is the second one.
      {:ok, approval} -> confirm(approval, run, step, person, choice, nil)
      {:error, reason} -> refused(reason)
    end
  end

  defp confirm(approval, run, step, person, choice, note) do
    case Approvals.approve(approval.id, person, [note: note] ++ wiring()) do
      {:ok, _approval, _meta} ->
        {:ok, :decided}

      {:error, :first_person_left} ->
        with {:ok, _cancelled} <- Approvals.cancel(approval.id, person, wiring()) do
          propose(run, step, person, choice, note)
        else
          {:error, reason} -> refused(reason)
        end

      {:error, reason} ->
        refused(reason)
    end
  end

  @own [:forbidden, :already_decided, :unknown_choice, :too_late, :held, :not_configured, :unavailable]

  defp refused(:self_approval), do: {:error, :second_person}
  defp refused(:expired), do: {:error, :too_late}
  defp refused(gone) when gone in [:not_pending, :not_found], do: {:error, :already_decided}
  defp refused(:no_approvals_module), do: {:error, :not_configured}
  defp refused(reason) when reason in @own, do: {:error, reason}

  defp refused(reason) do
    Samen.Observability.Failure.report_write(:automation_decide_second_person, nil, reason)
    {:error, :unavailable}
  end

  # The kind is the engine's own, so an app does not list it.
  defp wiring, do: [kinds: %{@kind => {:tenant, __MODULE__}}]

  defp ref(run, choice), do: "samen:workflow_run:#{run.id}:#{run.step_seq}:#{choice}"

  @doc """
  The second person confirms, in the transaction of the approval. Everything is looked up again: the run, its step, the choice, and
  the rights of both.
  """
  @impl Approvals.Handler
  def on_approve(approval, %{actor: second, opts: opts}) do
    with "samen:workflow_run:" <> of_run <- approval.subject_ref,
         [run_id, seq, choice] <- String.split(of_run, ":"),
         {seq, ""} <- Integer.parse(seq),
         {:ok, run} <- Runs.find_own(run_id, approval.org_id),
         {:ok, run, step} <- open_step(run, seq),
         {:ok, second} <- person(%{actor: %{id: second}}),
         :ok <- if(Ecto.UUID.cast(approval.requested_by) == {:ok, second}, do: {:error, :self_approval}, else: :ok),
         :ok <- entitled(step, second, run.org_id),
         :ok <- first(entitled(step, approval.requested_by, run.org_id)),
         {:ok, _outcome} <- choice(step, choice),
         {:ok, note} <- note(opts[:note]),
         {:ok, :decided} <- move(run, choice, second, note) do
      {:ok, %{run_id: run.id, seq: seq}}
    else
      {:error, reason} -> {:error, reason}
      _no_reference -> {:error, :not_found}
    end
  end

  defp first({:error, :forbidden}), do: {:error, :first_person_left}
  defp first(answer), do: answer

  @doc false
  # The run leaves the step it waits at (`Samen.Automation.Advance`, in the transaction of the move): a choice somebody made there
  # that nobody confirmed is withdrawn.
  @spec withdraw(struct(), term()) :: :ok | {:error, term()}
  def withdraw(%{state: :waiting} = run, actor_id) do
    with {:ok, steps} <- Steps.of_definition(run.definition), %{"kind" => "person"} = step <- Enum.find(steps, &(&1["key"] == run.current_step)) do
      step["outcomes"]
      |> Enum.filter(& &1["second_person"])
      |> Enum.reduce_while(:ok, fn outcome, :ok ->
        case withdraw_choice(run, outcome["key"], actor_id || "automation") do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    else
      _nobody_was_asked -> :ok
    end
  end

  def withdraw(_run, _actor_id), do: :ok

  defp withdraw_choice(run, choice, actor_id) do
    with {:ok, approval} <- Approvals.pending_for(run.org_id, @kind, ref(run, choice), wiring()),
         {:ok, _cancelled} <- Approvals.cancel(approval.id, actor_id, wiring()) do
      :ok
    else
      none when none in [:none, {:error, :no_approvals_module}] -> :ok
      error -> error
    end
  end
end
