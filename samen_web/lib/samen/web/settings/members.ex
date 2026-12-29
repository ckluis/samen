defmodule Samen.Web.Settings.Members do
  @moduledoc """
  The people of an organisation: the list the members page shows and the two decisions its forms post, over
  `Samen.Identity.Members`.

  ## The list

  `page_result/3` reads one bounded page of the memberships that were not removed, each with its user row, whose name and
  addresses are resolved through `Samen.Api.PiiResolution` on the caller's plane: clear on the tenant plane, masked
  (`••••`) on the operator plane, never a `vt_*` token. Names are encrypted, so the order is the membership's id.

  ## The decisions

  `decide/5` is given WHO the session says is acting (`Samen.Web.Settings.Reads.party/3`), never a posted person. The
  operator plane is refused before anything is read. The role a person acts with is resolved here and again by the core
  function, under the organisation's lock.
  """
  use Gettext, backend: Samen.Web.Gettext

  require Ash.Query

  alias Samen.Identity.Members, as: Core
  alias Samen.Scope.Role
  alias Samen.Web.{CurrentOrg, Mount}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Reads

  @page_size 50

  @typedoc "One person: the membership (its `:role` and `:status`) and their user row, plane-resolved (`nil` when there is none)."
  @type row :: %{membership: map(), user: map() | nil}

  @type decision :: {:change_role, String.t()} | :remove
  @type refusal ::
          :operator_plane | :admin_required | :not_allowed | :not_found | :changed | :not_active | :invalid_role | :last_owner | :unavailable

  # -- the list ----------------------------------------------------------------

  @doc """
  One page of `scope`'s people: `{:ok, %{rows:, next:}}`, `next` the cursor of the following page or `nil`. `after` is a
  cursor a page carried; one that is not a cursor reads as the first page.
  """
  @spec page_result(Mount.t(), Samen.Scope.t(), String.t() | nil) :: Guard.result(%{rows: [row()], next: String.t() | nil})
  def page_result(%Mount{} = mount, scope, cursor \\ nil) do
    Guard.run(:settings_members, scope, fn ->
      page = read_page(mount, scope, cursor)
      %{rows: with_users(page.results, mount, scope), next: if(page.more?, do: List.last(page.results).__metadata__.keyset)}
    end)
  end

  @doc "The one person whose membership is `membership_id` in `scope`'s organisation, as a page row, or `{:error, :not_found}`."
  @spec get_result(Mount.t(), Samen.Scope.t(), term()) :: {:ok, row()} | {:error, :not_found | :unavailable}
  def get_result(%Mount{} = mount, scope, membership_id) do
    with {:ok, id} <- Guard.cast_id(membership_id),
         {:ok, rows} <-
           Guard.run(:settings_member, scope, fn ->
             mount |> present() |> Ash.Query.filter(id == ^id) |> Ash.Query.limit(1) |> Ash.read!(scope: scope) |> with_users(mount, scope)
           end) do
      Guard.first_or_not_found(rows)
    else
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _} -> {:error, :not_found}
    end
  end

  @doc "How many invitations of `scope`'s organisation were sent and can still be accepted."
  @spec open_invitations(Mount.t(), Samen.Scope.t()) :: Guard.result(non_neg_integer())
  def open_invitations(%Mount{} = mount, scope) do
    Guard.run(:settings_members_invitations, scope, fn ->
      now = DateTime.utc_now()

      Mount.resource(mount, Invitation)
      |> Ash.Query.filter(status == "pending" and expires_at > ^now)
      |> Ash.count!(scope: scope)
    end)
  end

  defp present(mount) do
    Mount.resource(mount, Membership)
    |> Ash.Query.filter(is_nil(status) or status != "removed")
    |> Ash.Query.ensure_selected([:id, :role, :status, :org_id, :user_id])
  end

  defp read_page(mount, scope, cursor) do
    opts = if is_binary(cursor) and cursor != "", do: [limit: @page_size, after: cursor], else: [limit: @page_size]

    mount
    |> present()
    |> Ash.Query.for_read(:api_read)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.page(opts)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, page} -> page
      {:error, %{errors: [%Ash.Error.Page.InvalidKeyset{} | _]}} when is_binary(cursor) -> read_page(mount, scope, nil)
      {:error, error} -> raise error
    end
  end

  defp with_users(memberships, mount, scope) do
    ids = Enum.map(memberships, & &1.user_id)

    users =
      Mount.resource(mount, User)
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.ensure_selected([:id, :org_id, :handle, :full_name, :emails])
      |> Ash.Query.limit(max(length(ids), 1))
      |> Ash.read!(scope: scope)
      |> Samen.Api.PiiResolution.resolve(Mount.resource(mount, User), scope.actor, repo: mount.repo)
      |> Map.new(&{&1.id, &1})

    Enum.map(memberships, &%{membership: &1, user: users[&1.user_id]})
  end

  # -- the decisions -----------------------------------------------------------

  @doc """
  Make `decision` about the membership `membership_id` of `org_id` as `party`. `from` is the role the page showed.
  `opts[:on_sessions_revoked]` tells the open pages of the person (`Samen.Web.Auth.SessionSockets.disconnect/2`).
  `{:ok, :role_changed | :removed}` or `{:error, refusal}`; `message/1` words both.
  """
  @spec decide(Mount.t(), String.t() | nil, Reads.party(), decision(), map(), keyword()) :: {:ok, atom()} | {:error, refusal()}
  def decide(mount, org_id, party, decision, params, opts \\ [])

  def decide(%Mount{plane: %{kind: :operator}}, _org_id, _party, _decision, _params, _opts), do: {:error, :operator_plane}
  def decide(_mount, nil, _party, _decision, _params, _opts), do: {:error, :admin_required}

  def decide(%Mount{} = mount, org_id, party, decision, params, opts) do
    with {:ok, %{id: user_id, role: role}} <- admin(mount, org_id, party.ref) do
      scope = Reads.user_scope(mount, org_id, user_id, role)
      from = role(params["from"])
      mods = Map.new(opts) |> Map.merge(mods(mount))

      :settings_member_decide
      |> Guard.write(scope, fn -> run(mods, scope, params["id"], from, decision) end)
      |> outcome(decision)
    end
  end

  defp run(mods, scope, id, from, {:change_role, to}), do: Core.change_role(mods, scope, id, from, role(to))
  defp run(mods, scope, id, from, :remove), do: Core.remove(mods, scope, id, from)

  # The dev legs (`?user=`, the host-wired label) name nobody on an armed host, whatever produced the reference.
  defp admin(mount, org_id, ref) do
    if match?({:dev, _}, ref) and CurrentOrg.tenant_gate_armed?(mount) do
      {:error, :admin_required}
    else
      case Reads.actor_in_org(mount, org_id, ref) do
        {:ok, %{role: role} = actor} -> if Role.at_least?(role, :admin), do: {:ok, actor}, else: {:error, :admin_required}
        {:error, :unavailable} -> {:error, :unavailable}
        _nobody -> {:error, :admin_required}
      end
    end
  end

  defp role(name), do: Enum.find(Role.all(), &(Atom.to_string(&1) == name))

  defp mods(mount) do
    %{
      membership: Mount.resource(mount, Membership),
      user: Mount.resource(mount, User),
      api_key: Mount.resource(mount, ApiKey),
      invitation: Mount.resource(mount, Invitation),
      # a host that brings its own sign-in may have neither
      credential: loaded(Mount.resource(mount, Credential)),
      session: loaded(Mount.resource(mount, Session)),
      repo: mount.repo
    }
  end

  defp loaded(module), do: if(Code.ensure_loaded?(module), do: module)

  defp outcome({:ok, _done}, :remove), do: {:ok, :removed}
  defp outcome({:ok, _done}, {:change_role, _to}), do: {:ok, :role_changed}
  # the person is an admin (judged above), so what refuses is the rank of the row or of the role asked for
  defp outcome({:error, :forbidden}, _decision), do: {:error, :not_allowed}
  defp outcome({:error, reason}, _decision) when reason in [:not_found, :changed, :not_active, :invalid_role, :last_owner], do: {:error, reason}
  defp outcome({:error, _reason}, _decision), do: {:error, :unavailable}

  defp messages, do: %{
    "role_changed" => gettext("The role was changed. It counts from that person's next click or request."),
    "removed" => gettext("The person was removed from this organisation. Their API keys here no longer work."),
    "operator_plane" => gettext("Changing roles and removing people are tenant-plane actions."),
    "admin_required" => gettext("An admin role is required to manage the people of this organisation."),
    "not_allowed" => gettext("You can only manage people below your own role, and only give a role below your own. Nothing was changed."),
    "not_found" => gettext("That person is not a member of this organisation. Nothing was changed."),
    "changed" => gettext("That person's role was changed since this page was shown. Nothing was changed; look at the list again."),
    "not_active" => gettext("That membership is suspended, so it has no role to change. Nothing was changed."),
    "invalid_role" => gettext("That is not a role a member can have. Nothing was changed."),
    "last_owner" => gettext("An organisation keeps at least one owner. Nothing was changed."),
    "unavailable" => gettext("That could not be done right now. Nothing was changed; try again.")
  }

  @doc "The words for an outcome of `decide/6`, or for the same as a redirect's `status` code; `nil` for anything else."
  @spec message(term()) :: String.t() | nil
  def message(code) when is_atom(code) and not is_nil(code), do: Map.get(messages(), Atom.to_string(code))
  def message(code) when is_binary(code), do: Map.get(messages(), code)
  def message(_code), do: nil
end
