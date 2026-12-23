defmodule Samen.WebTest.SpineAccounts do
  @moduledoc """
  Real accounts for the samen_web test host's identity spine (`Samen.WebTest.Operator`): `register!/0`
  (a tenant + owner through `Samen.Identity.Register`), `accept_into!/2` (an invitee who ACCEPTS a real
  invitation, so the membership row carries the role), `suspend!/2`, and `user_id/2`. Used by the tests
  that drive a real `POST /login` (`Samen.WebTest.SecurityEndpoint`) rather than a hand-built session.
  """
  require Ash.Query

  alias Samen.Auth.OrgActor
  alias Samen.Identity.Invite
  alias Samen.Identity.Register
  alias Samen.WebTest.Operator, as: Op

  @password "correct horse battery staple"

  @doc "The password every account registered here logs in with."
  def password, do: @password

  defp register_mods,
    do: %{org: Op.Org, credential: Op.Credential, user: Op.User, membership: Op.Membership, auth_token: Op.AuthToken, repo: Samen.WebTest.Repo}

  defp invite_mods,
    do: %{invitation: Op.Invitation, credential: Op.Credential, user: Op.User, membership: Op.Membership, repo: Samen.WebTest.Repo}

  @doc "Register a tenant (an org and its owner). The result carries the owner's `:email`."
  def register! do
    attrs = %{
      org_name: "Role Co #{System.unique_integer([:positive])}",
      first_name: "Ada",
      last_name: "Lovelace",
      email: "role-#{System.unique_integer([:positive])}@example.test",
      password: @password
    }

    {:ok, result} = Register.register(attrs, register_mods())
    confirm!(result)
    Map.put(result, :email, attrs.email)
  end

  @doc """
  Confirm the address of a freshly registered account (the link its sign-up mail carries), so it can sign in:
  no one signs in before the address is confirmed.
  """
  def confirm!(%{raw_verify_token: raw}) do
    mods = %{credential: Op.Credential, auth_token: Op.AuthToken, user_identity: Op.UserIdentity, session: Op.Session, repo: Samen.WebTest.Repo}
    {:ok, _} = Samen.Identity.Confirm.consume(raw, mods)
    :ok
  end

  @doc """
  Set the creation time of `account`'s membership in `org_id` to `seconds_ago` seconds before now (second
  precision, which is what `Membership.inserted_at` holds). "The person's first organisation" is the one whose
  membership was created first, so a test that needs a known first organisation stamps its memberships instead of
  relying on the order they happened to be created in within one second.
  """
  def stamp_membership!(account, org_id, seconds_ago) do
    {:ok, %{user_id: user_id}} = OrgActor.resolve(%{user: Op.User, membership: Op.Membership}, account.credential.id, org_id)
    at = DateTime.utc_now() |> DateTime.add(-seconds_ago, :second) |> DateTime.truncate(:second)

    Op.Membership
    |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:id, :user_id, :org_id, :inserted_at])
    |> Ash.read!(authorize?: false)
    |> List.first()
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:inserted_at, at)
    |> Ash.update!(authorize?: false)
  end

  @doc "A new account that accepted a real invitation into `host`'s org with `role`."
  def accept_into!(host, role) do
    invitee = register!()

    owner_scope = %Samen.Scope{
      actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    {:ok, _inv, raw_token} = Invite.create(invite_mods(), owner_scope, %{email: invitee.email, role: role})
    {:ok, _joined} = Invite.accept(invite_mods(), raw_token)
    invitee
  end

  @doc "`account` (already a person with a login) accepts a real invitation into `host`'s org with `role`: one person, two orgs."
  def also_accept_into!(host, account, role) do
    owner_scope = %Samen.Scope{
      actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}
    }

    {:ok, _inv, raw_token} = Invite.create(invite_mods(), owner_scope, %{email: account.email, role: role})
    {:ok, _joined} = Invite.accept(invite_mods(), raw_token)
    account
  end

  @doc "The per-org `Identity.User` id of `account` in `org_id`."
  def user_id(account, org_id) do
    {:ok, %{user_id: id}} = OrgActor.resolve(%{user: Op.User, membership: Op.Membership}, account.credential.id, org_id)
    id
  end

  @doc "Suspend `account`'s membership in `org_id` (an inactive membership gives no access)."
  def suspend!(account, org_id) do
    user_id = user_id(account, org_id)
    [m] = Op.Membership |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id) |> Ash.read!(authorize?: false)
    m |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false) |> Ash.update!()
  end

  @doc "Change `account`'s membership role in `org_id` (a demotion, or a promotion)."
  def set_role!(account, org_id, role) do
    user_id = user_id(account, org_id)
    [m] = Op.Membership |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id) |> Ash.read!(authorize?: false)
    m |> Ash.Changeset.for_update(:update, %{role: role}, authorize?: false) |> Ash.update!()
  end

  @doc """
  Delete the committed accounts of a test that ran with `Samen.TestSandbox.auto!/1`: `[{org id, credential id}]`, with
  their users, memberships, notifications, invitations, tokens and sessions.
  """
  def purge!(made) do
    {orgs, credentials} = Enum.unzip(made)
    orgs = Enum.map(orgs, &Ecto.UUID.dump!/1)
    credentials = Enum.map(credentials, &Ecto.UUID.dump!/1)
    table = &AshPostgres.DataLayer.Info.table/1
    col = fn mod, name -> Ash.Resource.Info.attribute(mod, name).source end
    users = "SELECT #{col.(Op.User, :id)} FROM #{table.(Op.User)} WHERE #{col.(Op.User, :org_id)} = ANY($1) OR #{col.(Op.User, :credential_id)} = ANY($2)"

    Samen.WebTest.Repo.query!("DELETE FROM #{table.(Op.Membership)} WHERE #{col.(Op.Membership, :org_id)} = ANY($1) OR #{col.(Op.Membership, :user_id)} IN (#{users})", [orgs, credentials])
    Samen.WebTest.Repo.query!("DELETE FROM #{table.(Op.User)} WHERE #{col.(Op.User, :org_id)} = ANY($1) OR #{col.(Op.User, :credential_id)} = ANY($2)", [orgs, credentials])
    Samen.WebTest.Repo.query!("DELETE FROM #{table.(Samen.WebTest.Primitives.Notification)} WHERE #{col.(Samen.WebTest.Primitives.Notification, :org_id)} = ANY($1)", [orgs])
    Samen.WebTest.Repo.query!("DELETE FROM #{table.(Op.Invitation)} WHERE #{col.(Op.Invitation, :org_id)} = ANY($1)", [orgs])
    for mod <- [Op.AuthToken, Op.UserIdentity, Op.Session], do: Samen.WebTest.Repo.query!("DELETE FROM #{table.(mod)} WHERE #{col.(mod, :credential_id)} = ANY($1)", [credentials])
    Samen.WebTest.Repo.query!("DELETE FROM #{table.(Op.Credential)} WHERE #{col.(Op.Credential, :id)} = ANY($1)", [credentials])
    Samen.WebTest.Repo.query!("DELETE FROM #{table.(Op.Org)} WHERE #{col.(Op.Org, :id)} = ANY($1)", [orgs])
  end

  @doc """
  `Task.async/1` for a test with committed rows (`Samen.TestSandbox.auto!/1`): the task takes a database connection of
  its own. A plain task looks up the connection of the process that started it first, and two tasks that wait for one
  connection prove nothing about each other's locks.
  """
  def own_connection(fun) do
    Task.async(fn ->
      Process.delete(:"$callers")
      fun.()
    end)
  end

  @doc "Whether `task` is held up by a lock in the database: it has not ended, and a backend waits for a lock."
  def waits_for_lock?(task, tries \\ 50) do
    %{rows: [[waiting]]} =
      Samen.WebTest.Repo.query!("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")

    cond do
      not Process.alive?(task.pid) -> false
      waiting > 0 -> true
      tries == 0 -> false
      true -> Process.sleep(50) && waits_for_lock?(task, tries - 1)
    end
  end
end
