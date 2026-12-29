defmodule Samen.Erasure.Requests do
  @moduledoc """
  An organisation asks for the erasure of one of its records, and sees how far it is.

  `Samen.Erasure.shred/2` does the erasing. This module decides whether it may be asked for, puts it in the background
  (`Samen.Erasure.RequestWorker`, queue `:erasure`), and reads its state. There is no table of requests: a request is an
  `erasure_requested` event on the organisation's audit chain, written in the transaction that enqueues the job, and it
  ends with the `erasure` event `shred/2` writes or with an `erasure_refused` event of this module. The caller has
  established that the person who asks may (`Samen.Web.Settings.Privacy`: an active owner or admin).

  ## What is refused (`check/3`)

    * `:not_found`: no record with this id belongs to the organisation. A record of another organisation is the same answer.
    * `:owner_unknown`: the record names no organisation, so nothing says this one owns it.
    * `:not_personal`: the record holds sign-in or signing secrets only.
    * `:still_member`: the record is a user with a membership that was not removed. The members page removes it, and applies
      the rules of rank there: an owner, somebody of the same rank and oneself cannot be removed.
    * `:already_requested`: an erasure is waiting or running.
    * `:already_erased`: it was erased, and the vault holds nothing new.

  ## The states (`states/2`)

    * `:waiting`: asked for, and a job is there to do it. `overdue` is true when it has waited more than 15 minutes.
    * `:unfinished`: the erasure started and has not completed (`Samen.Erasure.pending/1`). The key may be gone already.
    * `:stopped`: asked for, and no job is left that would do it. It can be asked for again.
    * `:refused`: it could not be done and a retry cannot help; `reason` names why. It can be asked for again.
    * `:done`: `shred/2` completed. The running app can no longer read the fields. `outcome` is the report's, and `backups`
      is `Samen.Vault.backup_exposure_for/2`: only `:complete` means that no backup can bring the key back.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.AuditChain.{Entry, Writer}
  alias Samen.Dsar.Records
  alias Samen.Erasure.{Report, RequestWorker}
  alias Samen.Vault.VaultRow

  @requested "erasure_requested"
  @refused "erasure_refused"
  @erased "erasure"
  @completed ["shredded", "already_shredded", "absent", "key_lost"]
  @live_job ["available", "scheduled", "executing", "retryable"]
  @overdue_seconds 900
  @page_size 25

  @type refusal :: :not_found | :owner_unknown | :not_personal | :still_member | :already_requested | :already_erased
  @type state :: %{
          subject_id: String.t(),
          seq: non_neg_integer(),
          requested_at: DateTime.t(),
          requested_by: String.t() | nil,
          state: :waiting | :unfinished | :stopped | :refused | :done,
          overdue: boolean(),
          finished_at: DateTime.t() | nil,
          reason: String.t() | nil,
          outcome: String.t() | nil,
          backups: term()
        }

  @doc "May the erasure of `subject_id` be asked for by `org_id`? `opts`: `:repo` (required) and `:domains`."
  @spec check(String.t(), String.t(), keyword()) :: :ok | {:error, refusal()}
  def check(subject_id, org_id, opts) do
    with :ok <- eligible(subject_id, org_id, opts) do
      cond do
        open?(subject_id, org_id, opts[:repo]) -> {:error, :already_requested}
        erased?(subject_id, opts[:repo]) -> {:error, :already_erased}
        true -> :ok
      end
    end
  end

  @doc """
  The rules about the record itself: it is this organisation's, it holds personal data, and it is nobody who is still a
  member. The worker asks again before it erases.
  """
  @spec eligible(String.t(), String.t(), keyword()) :: :ok | {:error, refusal()}
  def eligible(subject_id, org_id, opts) do
    repo = Keyword.fetch!(opts, :repo)
    resources = Records.resources(opts[:domains])

    case Records.locate(subject_id, org_id, repo, resources) do
      {:error, :subject_not_in_org} ->
        {:error, :not_found}

      {:ok, %{organization: %{checked: false, reason: :record_without_organization}}} ->
        {:error, :owner_unknown}

      {:ok, %{organization: %{checked: false}}} ->
        {:error, :not_found}

      {:ok, %{modules: modules}} ->
        cond do
          not Enum.any?(modules, &personal?/1) -> {:error, :not_personal}
          # one that has started is finished, whoever the person is by now: the key may be gone
          started?(subject_id, repo) -> :ok
          Enum.any?(modules, &member?(&1, subject_id, resources, repo)) -> {:error, :still_member}
          true -> :ok
        end
    end
  end

  defp personal?(resource), do: Enum.any?(Samen.Pii.Info.fields(resource), &(not Samen.Vault.Class.secret?(&1.vault)))

  # A membership resource is one with a role, a status and a `user`. Every status but "removed" is a member, a suspended one too.
  defp member?(user, subject_id, resources, repo) do
    for resource <- resources,
        relationship = Ash.Resource.Info.relationship(resource, :user),
        relationship != nil and relationship.destination == user,
        Enum.all?([:role, :status], &Ash.Resource.Info.attribute(resource, &1)),
        {:ok, id} <- [Records.cast(resource, relationship.source_attribute, subject_id)] do
      field = relationship.source_attribute
      repo.all(from(m in Records.source(resource), where: field(m, ^field) == ^id, select: m.status))
    end
    |> List.flatten()
    |> Enum.any?(&(Samen.Identity.Members.standing(&1) != :removed))
  end

  defp erased?(subject_id, repo) do
    repo.exists?(from(p in Report, where: p.subject_id == ^subject_id and p.outcome in @completed)) and
      not repo.exists?(from(v in VaultRow, where: v.subject_id == ^subject_id and v.state == "active"))
  end

  defp open?(subject_id, org_id, repo), do: requested?(subject_id, org_id, repo) and live_job(subject_id, repo) != nil

  defp last_event(subject_id, org_id, repo) do
    repo.one(
      from(e in Entry,
        where: e.org_id == ^org_id and e.subject_id == ^subject_id and e.event_type in [@requested, @refused, @erased],
        order_by: [desc: e.seq],
        limit: 1
      )
    )
  end

  defp live_job(subject_id, repo) do
    worker = inspect(RequestWorker)

    repo.one(
      from(j in Oban.Job,
        where: j.worker == ^worker and j.state in @live_job and fragment("?->>'subject_id' = ?", j.args, ^subject_id),
        order_by: [desc: j.id],
        limit: 1
      )
    )
  end

  @doc """
  Ask for the erasure of `subject_id` as `actor_id`. The audit event and the job are written together or not at all, and
  two requests at the same time make one. `{:error, refusal}` as `check/3`, or `{:error, {:not_recorded, reason}}`.
  """
  @spec request(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, refusal() | {:not_recorded, term()}}
  def request(subject_id, org_id, actor_id, opts) do
    repo = Keyword.fetch!(opts, :repo)

    Ecto.Multi.new()
    |> Ecto.Multi.run(:lock, fn repo, _ ->
      repo.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["samen:erasure_request:" <> subject_id])
    end)
    |> Ecto.Multi.run(:check, fn _repo, _ -> with(:ok <- check(subject_id, org_id, opts), do: {:ok, :ok}) end)
    |> Ecto.Multi.run(:audit, fn repo, _ -> write(repo, @requested, subject_id, org_id, actor_id, "event=#{@requested}") end)
    |> Samen.Jobs.enqueue_in_tx(:job, RequestWorker.new(%{subject_id: subject_id, org_id: org_id, actor_id: actor_id}))
    |> repo.transaction()
    |> case do
      {:ok, _done} -> :ok
      {:error, :check, refusal, _} -> {:error, refusal}
      {:error, _step, reason, _} -> {:error, {:not_recorded, reason}}
    end
  end

  @doc false
  @spec requested?(String.t(), String.t(), Ecto.Repo.t()) :: boolean()
  def requested?(subject_id, org_id, repo), do: match?(%Entry{event_type: @requested}, last_event(subject_id, org_id, repo))

  @doc false
  # Whether the person `subject_id` is on the way out of `org_id` or out already: their erasure was asked for there, and not refused.
  @spec gone?(String.t(), String.t(), Ecto.Repo.t()) :: boolean()
  def gone?(subject_id, org_id, repo), do: match?(%Entry{event_type: type} when type in [@requested, @erased], last_event(subject_id, org_id, repo))

  @doc false
  @spec started?(String.t(), Ecto.Repo.t()) :: boolean()
  def started?(subject_id, repo), do: repo.exists?(from(p in Report, where: p.subject_id == ^subject_id and p.outcome == "pending"))

  @doc "Record that the erasure asked for cannot be done, with `reason` (a fixed word, never a value)."
  @spec refuse(String.t(), String.t(), String.t(), atom(), keyword()) :: :ok | {:error, term()}
  def refuse(subject_id, org_id, actor_id, reason, opts) do
    with {:ok, _} <- write(opts[:repo], @refused, subject_id, org_id, actor_id, "event=#{@refused} reason=#{reason}"), do: :ok
  end

  defp write(repo, type, subject_id, org_id, actor_id, detail) do
    Writer.write(repo, %{org_id: org_id, event_type: type, subject_id: subject_id, actor_id: actor_id, detail: detail, occurred_at: DateTime.utc_now()})
  end

  @doc """
  The erasures `org_id` asked for, the newest first, each with its state. `opts`: `:repo` (required), `:before` (the `seq`
  a page ended with), `:subject_id` (only of this record), `:now` and `:limit`. `next` is the cursor of the following page.
  """
  @spec states(String.t(), keyword()) :: %{rows: [state()], next: non_neg_integer() | nil}
  def states(org_id, opts) do
    repo = Keyword.fetch!(opts, :repo)
    limit = opts[:limit] || @page_size
    query = from(e in Entry, where: e.org_id == ^org_id and e.event_type == @requested, order_by: [desc: e.seq], limit: ^(limit + 1))
    query = if opts[:before], do: from(e in query, where: e.seq < ^opts[:before]), else: query
    query = if opts[:subject_id], do: from(e in query, where: e.subject_id == ^opts[:subject_id]), else: query

    entries = repo.all(query)
    shown = Enum.take(entries, limit)
    %{rows: Enum.map(shown, &state(&1, repo, opts)), next: if(length(entries) > limit, do: List.last(shown).seq)}
  end

  defp state(%Entry{} = asked, repo, opts) do
    row = %{
      subject_id: asked.subject_id,
      seq: asked.seq,
      requested_at: asked.occurred_at,
      requested_by: asked.actor_id,
      state: :waiting,
      overdue: false,
      finished_at: nil,
      reason: nil,
      outcome: nil,
      backups: nil
    }

    Map.merge(row, progress(asked, next_event(asked, repo), repo, opts))
  end

  # what ended this request: the event of the same record that follows it
  defp next_event(%Entry{} = asked, repo) do
    repo.one(
      from(e in Entry,
        where: e.org_id == ^asked.org_id and e.subject_id == ^asked.subject_id and e.seq > ^asked.seq,
        where: e.event_type in [@requested, @refused, @erased],
        order_by: [asc: e.seq],
        limit: 1
      )
    )
  end

  defp progress(asked, nil, repo, opts) do
    cond do
      started?(asked.subject_id, repo) -> %{state: :unfinished}
      live_job(asked.subject_id, repo) == nil -> %{state: :stopped}
      true -> %{state: :waiting, overdue: DateTime.diff(opts[:now] || DateTime.utc_now(), asked.occurred_at) > @overdue_seconds}
    end
  end

  # asked for again, so nothing had come of this one
  defp progress(_asked, %Entry{event_type: @requested}, _repo, _opts), do: %{state: :stopped}

  defp progress(_asked, %Entry{event_type: @refused} = event, _repo, _opts),
    do: %{state: :refused, finished_at: event.occurred_at, reason: word(event.detail, "reason")}

  defp progress(asked, %Entry{event_type: @erased} = event, _repo, opts) do
    %{
      state: :done,
      finished_at: event.occurred_at,
      outcome: word(event.detail, "outcome"),
      backups: Samen.Vault.backup_exposure_for(asked.subject_id, Keyword.take(opts, [:now]))
    }
  end

  defp word(detail, name) do
    case Regex.run(~r/(?:^| )#{name}=(\S+)/, detail || "") do
      [_, word] -> word
      nil -> nil
    end
  end
end
