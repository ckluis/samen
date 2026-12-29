defmodule Samen.Web.Settings.RevealDecision do
  @moduledoc false
  use Gettext, backend: Samen.Web.Gettext
  # The ONE decision on a pending reveal request in the framework web layer (ADR-056 D4). The page's `approve` / `deny` events
  # (`Samen.Web.Settings.RevealApprovalsLive`) and the plain POSTs (`Samen.Web.Settings.RevealApprovalsController`) both call
  # `decide/5`; `reveal_approve_call_site_scan_test.exs` holds that no other module of `samen_web` calls the engine's
  # `Samen.Reveal.Grants.approve/2` or `deny/2`.
  #
  # `decide/5` resolves everything again at the moment of the decision, in this order, and the first rule that does not hold
  # is the answer:
  #
  #   1. **Plane**: the tenant plane only (`:operator_plane`).
  #   2. **Role**: the signed-in person holds an ACTIVE owner or admin membership in the organisation (`:admin_required`).
  #   3. **Organisation**: the request is in this organisation's own pending queue (`:not_in_queue`, or `:already_decided`
  #      for a request of this organisation that is closed).
  #   4. **A different person**: the approver is not the person who asked (`:same_person`).
  #
  # A lookup that failed is `:unavailable`: nothing is decided.
  #
  # ## A party is a person
  #
  # A request carries the id the operator console acts with: the signed-in session's PRINCIPAL (the credential on the
  # identity spine, or the host's own user id where the host brings its sign-in). A person has one principal and a different
  # `Identity.User` id in every organisation, so the approver is compared, and recorded (`granted_by` / `denied_by`), by the
  # session principal, never by the per-organisation user id. The engine's own check and the `rvg_distinct_party` and
  # approvals constraints then compare persons as well. A request filed under another id of the same person (a second sign-in
  # the session carries, a user row that belongs to the same credential) is refused here too.

  require Ash.Query
  import Ecto.Query, only: [from: 2]

  alias Samen.Reveal.{Grants, RevealRequest}
  alias Samen.Web.{CurrentOrg, Mount}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Reads

  @type action :: :approve | :deny
  @type refusal ::
          :operator_plane | :admin_required | :not_in_queue | :already_decided | :same_person | :unavailable | :not_decided

  # what the engine answers when the request was decided before this decision got the lock
  @already_decided [:not_pending, :already_granted]

  @doc """
  The organisation's pending reveal requests: `{:ok, {rows, n}}`, `n` the pending requests the list could not surface, or
  `{:error, :unavailable}`. The page shows this list and `decide/5` decides only what is in it.
  """
  @spec pending(Mount.t(), String.t()) :: {:ok, {[map()], non_neg_integer()}} | {:error, atom()}
  def pending(%Mount{} = mount, org_id) do
    Guard.run(:settings_reveal_pending, org_id, fn ->
      case Grants.pending_for_org_result(org_id, repo: mount.repo) do
        {:ok, rows} -> {rows, 0}
        # a list that is real but incomplete: shown, with the count of the requests it could not surface
        {:partial, rows, n} -> {rows, n}
        {:error, :unavailable} -> raise "pending reveal read unavailable"
      end
    end)
  end

  @doc """
  Decide `request_id` for `org_id` as `party` (`Samen.Web.Settings.Reads.party/3`: who the session says is acting, never a
  posted value). `{:ok, grant}` for an approval, `{:ok, request}` for a denial, else `{:error, refusal}`; `message/1` words
  both. A refusal writes no grant and leaves the request as it was.
  """
  @spec decide(Mount.t(), String.t() | nil, Reads.party(), term(), action()) :: {:ok, struct()} | {:error, refusal()}
  def decide(%Mount{plane: %{kind: :operator}}, _org_id, _party, _request_id, _action), do: {:error, :operator_plane}
  def decide(_mount, nil, _party, _request_id, _action), do: {:error, :admin_required}

  def decide(%Mount{} = mount, org_id, party, request_id, action) when action in [:approve, :deny] do
    with {:ok, user_id} <- admin(mount, org_id, party.ref),
         {:ok, row} <- queued(mount, org_id, to_string(request_id)),
         :ok <- different_person(mount, party, user_id, row.requestor_id) do
      {_kind, principal} = party.ref
      run(mount, org_id, principal, row, action)
    end
  end

  # The dev legs (`?user=`, the host-wired label) name nobody on an armed host, whatever produced the reference.
  defp admin(mount, org_id, {:dev, _id} = ref) do
    if CurrentOrg.tenant_gate_armed?(mount), do: {:error, :admin_required}, else: admin_role(mount, org_id, ref)
  end

  defp admin(mount, org_id, ref), do: admin_role(mount, org_id, ref)

  defp admin_role(mount, org_id, ref) do
    case Reads.actor_in_org(mount, org_id, ref) do
      {:ok, %{id: user_id, role: role}} ->
        if Samen.Scope.Role.at_least?(role, :admin), do: {:ok, user_id}, else: {:error, :admin_required}

      {:error, :unavailable} ->
        {:error, :unavailable}

      _nobody ->
        {:error, :admin_required}
    end
  end

  defp queued(mount, org_id, request_id) do
    with {:ok, {rows, _unrecovered}} <- pending(mount, org_id) do
      case Enum.find(rows, &(&1.request_id == request_id)) do
        nil -> closed(mount, org_id, request_id)
        row -> {:ok, row}
      end
    else
      {:error, _} -> {:error, :unavailable}
    end
  end

  # Not in the queue: a request of THIS organisation that was decided says so (another approver, another tab, a stale
  # page). Any other id, another organisation's included, is only "not in this queue".
  defp closed(mount, org_id, request_id) do
    with {:ok, id} <- Ecto.UUID.cast(request_id),
         {:ok, org} <- Ecto.UUID.cast(org_id),
         {:ok, true} <-
           Guard.run(:settings_reveal_closed, org_id, fn ->
             mount.repo.exists?(from(q in RevealRequest, where: q.id == ^id and q.org_id == ^org and q.status != "pending"))
           end) do
      {:error, :already_decided}
    else
      {:error, _} -> {:error, :unavailable}
      _ -> {:error, :not_in_queue}
    end
  end

  # The ids this session is known by: the principal, every sign-in the session carries, and the user it acts as here. Two
  # user rows of one credential are one person, so the credential of the requester's user row (when the request names one)
  # is compared as well.
  defp different_person(mount, %{ref: {_kind, principal}, session_ids: session_ids}, user_id, requestor_id) do
    mine = Enum.uniq([principal, user_id | session_ids])

    if requestor_id in mine do
      {:error, :same_person}
    else
      case credentials(mount, [requestor_id | mine]) do
        {:ok, by_user} ->
          my_credentials = mine ++ (by_user |> Map.take(mine) |> Map.values())
          if requestor_id in my_credentials or by_user[requestor_id] in my_credentials, do: {:error, :same_person}, else: :ok

        {:error, _} ->
          {:error, :unavailable}
      end
    end
  end

  # `%{user_id => credential_id}` for the ids that name a user row holding a credential.
  defp credentials(mount, ids) do
    Guard.run(:settings_reveal_person, nil, fn ->
      ids = for id <- ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

      mount
      |> CurrentOrg.identity_mount()
      |> Mount.resource(User)
      |> Ash.Query.filter(id in ^ids and not is_nil(credential_id))
      |> Ash.Query.select([:id, :credential_id])
      |> Ash.Query.limit(max(length(ids), 1))
      # authz-scope: a person's identity is wider than one organisation: this reads which credential at most a handful of
      # user ids belong to (ids only, compared here and never returned), so two of one person's ids are recognised
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.id, &1.credential_id})
    end)
  end

  defp run(mount, org_id, principal, row, :approve) do
    :settings_reveal_decide
    |> Guard.write(org_id, fn ->
      Grants.approve(row.request_id, %{granted_by: principal, org_id: org_id, repo: mount.repo})
    end)
    |> outcome()
  end

  defp run(mount, org_id, principal, row, :deny) do
    :settings_reveal_decide
    |> Guard.write(org_id, fn ->
      Grants.deny(row.request_id, %{denied_by: principal, org_id: org_id, repo: mount.repo})
    end)
    |> outcome()
  end

  defp outcome({:ok, decided}), do: {:ok, decided}
  defp outcome({:error, :self_approval}), do: {:error, :same_person}
  defp outcome({:error, reason}) when reason in @already_decided, do: {:error, :already_decided}
  defp outcome({:error, :unavailable}), do: {:error, :unavailable}
  defp outcome({:error, _reason}), do: {:error, :not_decided}

  defp messages, do: %{
    "approved" => gettext("Reveal approved. A time-boxed grant was issued to the operator who asked."),
    "denied" => gettext("Reveal request denied. No grant was issued."),
    "operator_plane" => gettext("Approving and denying are tenant-plane actions."),
    "admin_required" => gettext("An admin role is required to decide reveal requests."),
    "not_in_queue" => gettext("That reveal request is not in this org's pending queue."),
    "already_decided" => gettext("This reveal request was already decided."),
    "same_person" => gettext("A different person must decide this request: you are the one who asked for it."),
    "unavailable" => gettext("The decision could not be made right now. Nothing was changed; try again."),
    "not_decided" => gettext("Could not decide the reveal request.")
  }

  @doc """
  The words for an outcome: `:approved`, `:denied` or a `t:refusal/0`, or the same as the text of a redirect's `status`
  code. `nil` for anything else, so a made-up code says nothing.
  """
  @spec message(atom() | String.t() | term()) :: String.t() | nil
  def message(code) when is_atom(code) and not is_nil(code), do: Map.get(messages(), Atom.to_string(code))
  def message(code) when is_binary(code), do: Map.get(messages(), code)
  def message(_code), do: nil
end
