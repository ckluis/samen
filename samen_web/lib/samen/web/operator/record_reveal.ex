defmodule Samen.Web.Operator.RecordReveal do
  @moduledoc false
  use Gettext, backend: Samen.Web.Gettext
  # The ONE way the framework web layer files a reveal request (ADR-056 D4): an operator asks for the protected fields of one
  # record of the organisation they hold an impersonation session for. The page's `request_reveal` event
  # (`Samen.Web.Operator.RecordsLive`) and the plain POST (`Samen.Web.Operator.RecordsController`) both call `request/4`.
  #
  # A request grants nothing. It is a pending row and a `requested` event on the ORGANISATION's audit chain, written in one
  # transaction, and it waits for an owner or admin of that organisation (`Samen.Web.Settings.RevealDecision`).
  #
  # `request/4` resolves everything at the moment of the request, in this order, and the first rule that does not hold is the
  # answer. Nothing is written for any of them:
  #
  #   1. **Role**: a role that may write through the console (`Samen.Web.Operator.Authz.write_role?/1`; `:forbidden`).
  #   2. **Reason**: present (`:reason_required`).
  #   3. **Limit**: per operator, then per organisation (`:rate_limited`, `Samen.Web.RateLimit`).
  #   4. **Session**: the operator's active session for the organisation, inside their account scope
  #      (`Samen.Web.Operator.Impersonation.gate/3`; `:denied`, `:out_of_scope`).
  #   5. **Record**: a record of the session's organisation (`Samen.Web.Records.find/3`; `:not_found`, the same answer for
  #      another organisation's record, an unknown id and a malformed one).
  #   6. **Something to reveal**: the resource declares a reveal action (`:nothing_to_reveal`).
  #   7. **No second request**: this operator has none pending for this record (`:already_requested`).
  #   8. **The reason names no person** (`Samen.PiiReasonScan`, in the engine; `:personal_reason`).
  #
  # The request gives the record's id and the reason. Who asks is the session's operator, the organisation is the session's,
  # and the resource and action are the mount's.

  import Ecto.Query, only: [from: 2]

  alias Samen.Reveal.{Grants, RevealRequest}
  alias Samen.RowSecurity
  alias Samen.Web.{Mount, Operator, RateLimit, Records}
  alias Samen.Web.Operator.{Authz, Impersonation}
  alias Samen.Web.Reads.Guard

  @typedoc "Who asks, as the server resolved them, on which operator console."
  @type asks :: %{mount: Mount.t(), operator_id: String.t() | nil, operator_role: atom() | nil}

  @type refusal ::
          :forbidden
          | :reason_required
          | :personal_reason
          | :rate_limited
          | :denied
          | :out_of_scope
          | :not_found
          | :nothing_to_reveal
          | :already_requested
          | :unavailable

  @doc "File a request for the record `record_id` of `org_id`: `{:ok, request}` or `{:error, refusal}` (`message/1` words both)."
  @spec request(asks(), term(), term(), term()) :: {:ok, RevealRequest.t()} | {:error, refusal()}
  def request(%{mount: %Mount{} = mount, operator_id: operator_id, operator_role: role}, org_id, record_id, reason) do
    records = Records.operator_mount(mount)

    with :ok <- may_write(role),
         :ok <- has_reason(reason),
         :ok <- RateLimit.check(:operator_reveal_request, :operator_id, to_string(operator_id)),
         {:ok, actor, _session} <- Impersonation.gate(operator_id, org_id, Operator.otp_app(mount)),
         :ok <- RateLimit.check(:operator_reveal_request_org, :org_id, actor.org_id),
         {:ok, record} <- Records.find(records, Impersonation.read_scope(actor), record_id),
         {:ok, resource, action} <- revealable(records) do
      file(mount.repo, %{
        subject_id: record.id,
        requestor_id: actor.id,
        org_id: actor.org_id,
        resource: inspect(resource),
        action: action,
        reason: String.trim(reason),
        repo: mount.repo
      })
    else
      {:error, reason} when reason in [:forbidden, :reason_required, :rate_limited, :not_found, :nothing_to_reveal] -> {:error, reason}
      refused when refused in [:denied, :out_of_scope] -> {:error, refused}
      _unavailable -> {:error, :unavailable}
    end
  end

  @doc """
  Whether a request can be filed from this console by `role` at all: the role may write and the mounted resource declares a
  reveal action. The page offers its form only then; `request/4` asks again.
  """
  @spec offered?(Mount.t(), atom() | nil) :: boolean()
  def offered?(%Mount{} = mount, role),
    do: Authz.write_role?(role) and match?({:ok, _, _}, revealable(Records.operator_mount(mount)))

  @doc "Of the records `ids`, those `operator_id` has a pending request for: `{:ok, ids}` or `{:error, :unavailable}`."
  @spec pending(Mount.t(), String.t(), [String.t()]) :: {:ok, [String.t()]} | {:error, Guard.failure()}
  def pending(_mount, _operator_id, []), do: {:ok, []}

  def pending(%Mount{repo: repo}, operator_id, ids) do
    Guard.run(:operator_reveal_pending, nil, fn ->
      repo.all(from(q in RevealRequest, where: q.requestor_id == ^operator_id and q.subject_id in ^ids and q.status == "pending", select: q.subject_id))
    end)
  end

  defp may_write(role), do: if(Authz.write_role?(role), do: :ok, else: {:error, :forbidden})

  defp has_reason(reason), do: if(is_binary(reason) and String.trim(reason) != "", do: :ok, else: {:error, :reason_required})

  defp revealable(records) do
    with {:ok, resource} <- Records.resource(records) do
      case resource |> Samen.Pii.Info.reveal_actions() |> Enum.sort() do
        [action | _] -> {:ok, resource, action}
        [] -> {:error, :nothing_to_reveal}
      end
    end
  end

  # Two requests at once for one record by one operator take turns, so the second sees the first. The lock is this node's
  # own: an app runs as ONE instance per database (ADR-054). It is not a database lock: a session lock does not survive a
  # transaction pooler, and a transaction around the engine's own would let a failure to open the approval take back the
  # request the engine has recorded.
  defp file(repo, attrs) do
    RowSecurity.with_org(attrs.org_id, fn ->
      lock = {{__MODULE__, attrs.requestor_id, attrs.subject_id}, self()}

      :operator_reveal_request
      |> Guard.write(attrs.org_id, fn ->
        :global.trans(lock, fn -> if pending?(repo, attrs), do: {:error, :already_requested}, else: Grants.request(attrs) end, [node()])
      end)
      |> case do
        {:ok, request} -> {:ok, request}
        {:error, :already_requested} -> {:error, :already_requested}
        {:error, {:pii_shaped_reason, _shape}} -> {:error, :personal_reason}
        {:error, _reason} -> {:error, :unavailable}
      end
    end)
  end

  defp pending?(repo, attrs) do
    repo.exists?(from(q in RevealRequest, where: q.requestor_id == ^attrs.requestor_id and q.subject_id == ^attrs.subject_id and q.status == "pending"))
  end

  defp messages, do: %{
    requested: {:info, gettext("The request was sent. An owner or admin of this account decides it; reload the page after that.")},
    already_requested: {:info, gettext("You already asked for this record. An owner or admin of the account has yet to decide.")},
    forbidden: {:error, gettext("Your operator role may not request a reveal.")},
    reason_required: {:error, gettext("A reason is required to request a reveal.")},
    personal_reason: {:error, gettext("The reason must name the ticket, not the person.")},
    rate_limited: {:error, gettext("Too many requests were sent just now. Nothing was sent; try again later.")},
    denied: {:error, gettext("An active impersonation session for this account is needed first.")},
    out_of_scope: {:error, gettext("This account is not in your scope.")},
    not_found: {:error, gettext("That record is not in this account.")},
    nothing_to_reveal: {:error, gettext("This record type has no protected field to reveal.")},
    unavailable: {:error, gettext("The request could not be sent right now. Nothing was changed; try again.")}
  }

  @doc "Every outcome `message/1` words."
  @spec codes() :: [atom()]
  def codes, do: Map.keys(messages())

  @doc "The flash for an outcome: `:requested` or a `t:refusal/0`."
  @spec message(atom()) :: {:info | :error, String.t()}
  def message(code), do: Map.fetch!(messages(), code)
end
