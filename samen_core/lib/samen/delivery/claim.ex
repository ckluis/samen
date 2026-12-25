defmodule Samen.Delivery.Claim do
  @moduledoc false
  # An email that is a row leaves at most once (ADR-014 §7). A worker takes the row and commits, and only then calls the provider. A row
  # that was taken is not taken again: when the worker dies in between, nobody knows whether the email left, and it ends as `:interrupted`
  # instead of leaving twice.
  #
  #     spec = %{repo: MyApp.Repo, rows: from(s in Send, where: s.org_id == ^org_id)}
  #
  #     case Claim.take(spec, id, fn row -> {:send, row.subscriber_id} end) do
  #       {:ok, {:send, subscriber_id}} -> Claim.settle(spec, id, call_the_provider(subscriber_id))
  #       {:ok, {:refused, _reason}} -> :ok
  #       {:ok, :gone} -> :ok
  #       {:error, stopped} -> stopped
  #     end
  #
  # `rows` is the query of the rows this worker may touch; it has to name the organization. The resource has the attributes `status`
  # (with the values `:queued`, `:sending`, `:delivered`, `:suppressed` and `:failed`), `reason`, `taken_at`, `sent_at`,
  # `provider_message_id` and `updated_at`.
  #
  # `taken: :a_status` in the spec is another value for the state between the two, instead of `:sending`. A resource whose earlier release
  # repeats an email in an unknown state needs one that this release cannot load.
  #
  # `take/4` is a transaction of its own and has to be the outermost one, so that the claim is committed before the provider is called. The
  # others are single writes: call them alone, or inside a transaction of yours, where the answer is stored together with what follows from it.

  import Ecto.Query, only: [from: 2]

  alias Samen.Delivery.Throttle

  @not_configured [:adapter_unconfigured, :not_configured, :not_implemented]

  @type spec :: %{required(:repo) => module(), required(:rows) => Ecto.Queryable.t(), optional(:taken) => atom(), optional(atom()) => term()}
  @type decision :: {:send, term()} | {:refuse, atom()} | {:stop, term()}

  @doc """
  Take one queued row, or refuse it. `decide` gets the locked row and reads whatever decides whether the email may go now, in the same
  transaction: `{:send, value}` takes the row, `{:refuse, reason}` ends it as suppressed, and `{:stop, reason}` leaves it as it was and
  is answered as `{:error, reason}`. `first` runs in the transaction before the row is locked, for a lock that has to come before it;
  anything but `:ok` stops as well. `{:ok, :gone}` says that the row is not queued any more, or that another worker has it.
  """
  @spec take(spec(), String.t(), (struct() -> decision()), (-> :ok | term())) ::
          {:ok, {:send, term()} | {:refused, atom()} | :gone} | {:error, term()}
  def take(%{repo: repo, rows: rows} = spec, id, decide, first \\ fn -> :ok end) do
    repo.transaction(fn ->
      with :ok <- first.(),
           %{} = row <- repo.one(from(s in rows, where: s.id == ^id and s.status == ^:queued, lock: "FOR UPDATE SKIP LOCKED")) do
        case decide.(row) do
          {:send, value} -> write(spec, id, {:send, value}, status: taken(spec), taken_at: now(), reason: nil)
          {:refuse, reason} -> refuse(spec, id, reason)
          {:stop, reason} -> repo.rollback(reason)
        end
      else
        nil -> :gone
        stopped -> repo.rollback(stopped)
      end
    end)
  end

  @doc """
  Write what the provider answered for a taken row.

    * `:delivered`: it accepted the email.
    * `{:refused, :suppression_list}`: the person was put on the list in the meantime, and the provider was not called.
    * `{:back, :not_configured}` and `{:back, {:wait, seconds}}`: nothing left, so the row is queued again.
    * `{:failed, :provider_error}`: anything else. A time-out may have been an accepted email, so it is not sent again.
  """
  @spec settle(spec(), String.t(), {:ok, map()} | {:error, term()}) ::
          :delivered | {:refused, atom()} | {:back, :not_configured | {:wait, pos_integer()}} | {:failed, atom()}
  def settle(spec, id, {:ok, receipt}),
    do: write(spec, id, :delivered, status: :delivered, reason: nil, sent_at: now(), provider_message_id: provider_id(receipt))

  def settle(spec, id, {:error, :suppressed}), do: refuse(spec, id, :suppression_list)
  def settle(spec, id, {:error, reason}) when reason in @not_configured, do: back(spec, id, :not_configured)

  def settle(spec, id, {:error, {:throttled, _}} = throttled) do
    {:snooze, seconds} = Throttle.oban_result(throttled)
    back(spec, id, {:wait, seconds})
  end

  def settle(spec, id, {:error, _reason}), do: fail(spec, id, :provider_error)

  @doc "End a row as refused: the person may not be mailed."
  @spec refuse(spec(), String.t(), atom()) :: {:refused, atom()}
  def refuse(spec, id, reason), do: write(spec, id, {:refused, reason}, status: :suppressed, reason: reason)

  @doc "End a row as failed."
  @spec fail(spec(), String.t(), atom()) :: {:failed, atom()}
  def fail(spec, id, reason), do: write(spec, id, {:failed, reason}, status: :failed, reason: reason)

  @doc "Queue a taken row again. Only for an email of which it is certain that it did not leave."
  @spec back(spec(), String.t(), term()) :: {:back, term()}
  def back(spec, id, why), do: write(spec, id, {:back, why}, status: :queued, taken_at: nil)

  @doc "End the rows as `:interrupted` that were taken before `before` and that nobody finished. Answers how many."
  @spec interrupted(spec(), DateTime.t()) :: non_neg_integer()
  def interrupted(%{repo: repo, rows: rows} = spec, before) do
    taken = taken(spec)

    {count, _} =
      repo.update_all(from(s in rows, where: s.status == ^taken and s.taken_at < ^before),
        set: [status: :failed, reason: :interrupted, updated_at: now()]
      )

    count
  end

  defp taken(spec), do: Map.get(spec, :taken, :sending)

  defp write(%{repo: repo, rows: rows}, id, result, set) do
    {1, _} = repo.update_all(from(s in rows, where: s.id == ^id), set: [updated_at: now()] ++ set)
    result
  end

  defp provider_id(%{provider_message_id: id}) when not is_nil(id), do: to_string(id)
  defp provider_id(_receipt), do: nil

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)
end
