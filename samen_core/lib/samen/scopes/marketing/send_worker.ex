defmodule Samen.Scopes.Marketing.SendWorker do
  @moduledoc """
  Sends one marketing email that is not part of a campaign (ADR-014 §3 and §7), on the queue `:webhooks_out`.

      Samen.Scopes.Marketing.SendWorker.queue(send, org_id)

  writes the job for a `Send` row of the host and its organization; call it in the transaction that makes the row. The arguments are the name of the host's
  Marketing domain and ids, never an address.

  The email is made and sent like one of a campaign (`Samen.Marketing.Email`): the template and its sender, the link to unsubscribe, and
  the lists read when it is about to go. The row is taken before the provider is called (`Samen.Delivery.Claim`), so an email leaves at
  most once, also when a job is run twice.

  ## How it ends

    * The provider accepted it: the row is `:delivered`. Nothing else makes a row `:delivered`.
    * No provider is configured: `:blocked`, with an audit event and a notification, and the job is tried again. An email that is blocked
      when a provider is there goes.
    * The provider asks to wait: the row is queued again and the job waits, without losing an attempt.
    * Marketing is off (`Samen.Suites`): `:failed` with `:suite_off`, and no provider is called.
    * The organization is suspended (`Samen.Identity.Suspended`): the row stays as it is and the job waits, without losing an attempt.
    * The person may not be mailed: `:suppressed`, with the reason. It is not tried again.
    * Anything else: `:failed`, with the reason. It is not tried again, because an error may have been an accepted email. Two failures are
      tried again, since nothing left: the lists, or the address, could not be read.

  ## Configuration

      config :samen_core, Samen.Scopes.Marketing.SendWorker,
        adapter: MyApp.SendAdapter,
        adapter_config: %{host: "smtp.example.com", ...}

  It is the fallback for an app without `config :samen_core, :delivery_provider`. Without either, a test build uses
  `Samen.Delivery.LocalSink` and any other one has no provider. The environment is `config :samen_core, :delivery_env`, else the one
  Samen was compiled in.
  """
  use Oban.Worker,
    queue: :webhooks_out,
    max_attempts: 20,
    unique: [period: 60]

  use Gettext, backend: Samen.Gettext

  import Ecto.Query, only: [from: 2]

  alias Samen.Delivery.{Chokepoint, Claim}
  alias Samen.Marketing.{Campaigns, Email, Mount}
  alias Samen.Observability.Failure

  # Captured at compile time so the runtime never consults Mix (unavailable in
  # releases). Overridable at runtime via :delivery_env for tests / staging.
  @compiled_env Mix.env()

  # How often the job of a suspended organization looks again.
  @closed_for 900

  @doc "Write the job that sends `send`, a row of a host's `Send` resource in the organization `org_id`."
  @spec queue(Ash.Resource.Record.t(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def queue(send, org_id) do
    %{mount: Mount.name(Mount.of(send.__struct__)), send_id: send.id, org_id: org_id, subscriber_id: send.subscriber_id}
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mount" => name, "send_id" => id, "org_id" => org_id}} = job) do
    with {:ok, mount} <- Mount.fetch(name) do
      rows = from(s in mount.send, where: s.org_id == ^org_id and is_nil(s.run))
      ref = %{mount: mount, repo: mount.repo, rows: rows, org_id: org_id, id: id, last?: job.attempt >= job.max_attempts}
      ref |> attempt() |> last_word(ref)
    else
      {:error, :unknown_mount} -> {:cancel, :unknown_mount}
    end
  end

  # Not a job of `queue/2`: there is nothing it could be tried again with.
  def perform(%Oban.Job{}), do: {:cancel, :unknown_arguments}

  defp attempt(ref) do
    case Samen.Identity.Suspended.closed(ref.org_id) do
      {:ok, false} -> open(ref)
      {:ok, true} -> {:snooze, @closed_for}
      {:error, _unread} -> {:error, :send_failed}
    end
  rescue
    e ->
      # By name and module only: the message of an exception can carry the values of the query.
      Failure.report_write(:marketing_send, ref.org_id, e)
      {:error, :send_failed}
  end

  defp open(ref) do
    case ref.repo.one(from(s in ref.rows, where: s.id == ^ref.id)) do
      %{status: status} = row when status in [:queued, :blocked] -> prepared(ref, row)
      %{status: :sending} = row -> taken(ref, row)
      _finished_or_deleted -> :ok
    end
  end

  defp prepared(ref, row) do
    if Samen.Suites.on?(:marketing), do: ready(ref, row), else: failed(waiting(ref), :suite_off)
  end

  defp ready(ref, row) do
    case Email.prepare(ref.mount, ref.org_id, row.template_id) do
      {:ok, content} ->
        # only a row that still is blocked: another job may have taken it since it was read
        ref.repo.update_all(from(s in ref.rows, where: s.id == ^ref.id and s.status == ^:blocked), set: [status: :queued])
        send_it(ref, content)

      {:stop, :mail_not_configured} ->
        blocked(ref)

      {:stop, reason} ->
        failed(waiting(ref), reason)
    end
  end

  # The row while nobody has taken it: what another job took is that job's to end.
  defp waiting(ref), do: %{ref | rows: from(s in ref.rows, where: s.status in ^[:queued, :blocked])}

  # Another job has it, or had it and died: then nobody knows whether the email left, and it is not sent again.
  defp taken(ref, row) do
    after_seconds = Campaigns.interrupted_after()
    now = DateTime.utc_now()

    case Claim.interrupted(%{ref | rows: from(s in ref.rows, where: s.id == ^ref.id)}, DateTime.add(now, -after_seconds)) do
      1 ->
        tell_failed(ref)
        {:cancel, :interrupted}

      # too early, or it ended since it was read; then the next attempt finds nothing to do
      0 ->
        {:snooze, max(after_seconds - DateTime.diff(now, row.taken_at), 0) + 1}
    end
  end

  defp send_it(ref, content) do
    may_go = fn row ->
      case Email.mailable(ref.mount, ref.org_id, row.subscriber_id) do
        {:ok, subscriber} -> {:send, subscriber}
        {:refuse, reason} -> {:refuse, reason}
        {:error, :unavailable} -> {:stop, :lists_unreadable}
      end
    end

    case Claim.take(ref, ref.id, may_go) do
      {:ok, {:send, subscriber}} -> hand_over(ref, subscriber, content)
      {:ok, {:refused, reason}} -> refused(ref, reason)
      {:ok, :gone} -> :ok
      {:error, :lists_unreadable} -> {:error, :lists_unreadable}
    end
  end

  defp hand_over(ref, subscriber, content) do
    case Email.hand_over(ref.mount, ref.org_id, ref.id, subscriber, content) do
      :no_address ->
        {:refused, reason} = Claim.refuse(ref, ref.id, :no_address)
        refused(ref, reason)

      :unreadable ->
        Claim.back(ref, ref.id, :unreadable)
        {:error, :address_unreadable}

      answer ->
        case Claim.settle(ref, ref.id, answer) do
          :delivered -> :ok
          {:refused, reason} -> refused(ref, reason)
          {:back, {:wait, seconds}} -> {:snooze, seconds}
          {:back, :not_configured} -> blocked(ref)
          {:failed, reason} -> failed(ref, reason)
        end
    end
  end

  # After the last attempt no job is left that would end the row.
  defp last_word({:error, reason}, %{last?: true} = ref) when reason in [:lists_unreadable, :address_unreadable, :send_failed] do
    case ref.repo.one(from(s in ref.rows, where: s.id == ^ref.id, select: s.status)) do
      :sending -> failed(ref, :interrupted)
      status when status in [:queued, :blocked] -> failed(waiting(ref), if(reason == :address_unreadable, do: reason, else: :gave_up))
      _ended -> {:cancel, reason}
    end
  end

  defp last_word(result, _ref), do: result

  # -- the endings ----------------------------------------------------------------------------------------------------

  defp refused(ref, reason) do
    notify(ref, "marketing.send.suppressed", "A marketing email was not sent: this person may not be mailed.")
    {:cancel, reason}
  end

  defp failed(ref, reason) do
    {:failed, ^reason} = Claim.fail(ref, ref.id, reason)
    tell_failed(ref)
    {:cancel, reason}
  end

  defp tell_failed(ref), do: notify(ref, "marketing.send.failed", "A marketing email could not be sent.")

  # Told once, not at each of the attempts.
  defp blocked(ref) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    {count, _} = ref.repo.update_all(from(s in ref.rows, where: s.id == ^ref.id and s.status == ^:queued), set: [status: :blocked, updated_at: now])

    if count == 1 do
      Samen.AuditEvent.insert(ref.repo, %{
        event_type: "system",
        subject_id: ref.id,
        correlation_id: ref.org_id,
        detail: "marketing.send.blocked reason=adapter_unconfigured"
      })

      notify(ref, "marketing.send.blocked", fn -> gettext("A marketing email is waiting: no mail provider is configured.") end)
    end

    {:error, :adapter_unconfigured}
  end

  # Ids and framework copy only. The notification is the organization's.
  defp notify(ref, event_type, body) do
    Samen.Notifications.Engine.emit(%{
      org_id: ref.org_id,
      recipient_id: ref.org_id,
      event_type: event_type,
      channel: :in_app,
      rendered_body: body,
      metadata: %{"send_id" => ref.id}
    })

    :ok
  end

  # -- the provider of this worker's configuration, which other senders fall back to -----------------------------------

  @doc "`Samen.Delivery.Chokepoint.decide/3`."
  @spec decide(module() | nil, map(), atom()) :: {:blocked, :adapter_unconfigured} | {:deliver, module(), map()}
  defdelegate decide(adapter, config, env), to: Chokepoint

  @doc false
  def resolve_adapter, do: :samen_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:adapter)

  @doc false
  def adapter_config, do: :samen_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:adapter_config, %{})

  @doc false
  def env, do: Application.get_env(:samen_core, :delivery_env, @compiled_env)
end
