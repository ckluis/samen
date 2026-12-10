defmodule Samen.Web.OrgActorOrderTest do
  @moduledoc """
  The organisations a credential belongs to come back in one fixed order: the membership created first is first,
  then the membership id. "The person's first organisation" (`Samen.Web.CurrentOrg`, the armed and the
  not-enforcing paths alike) is therefore the same organisation on every request.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Auth.OrgActor
  alias Samen.Identity.Invite
  alias Samen.Identity.Register
  alias Samen.WebTest.Operator, as: Op

  @password "correct horse battery staple"

  setup do
    prev = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    on_exit(fn -> if prev, do: Application.put_env(:samen_core, :delivery_env, prev), else: Application.delete_env(:samen_core, :delivery_env) end)
    :ok
  end

  defp mods,
    do: %{org: Op.Org, credential: Op.Credential, user: Op.User, membership: Op.Membership, auth_token: Op.AuthToken, invitation: Op.Invitation, repo: Samen.WebTest.Repo}

  defp register! do
    n = System.unique_integer([:positive])

    {:ok, r} =
      Register.register(
        %{org_name: "Order Co #{n}", first_name: "Ada", last_name: "Lovelace", email: "order-#{n}@example.test", password: @password},
        mods()
      )

    Map.put(r, :email, "order-#{n}@example.test")
  end

  # The host's owner invites the person (who already owns an organisation of their own) in as a member.
  defp join!(host, person) do
    scope = %Samen.Scope{actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
    {:ok, _invitation, raw} = Invite.create(mods(), scope, %{email: person.email, role: :member})
    {:ok, _} = Invite.accept(mods(), raw)
  end

  defp membership_in(credential_id, org_id) do
    {:ok, %{user_id: user_id}} = OrgActor.resolve(mods(), credential_id, org_id)
    # a person holds one user (and one membership) per organisation: the user id names the membership
    Op.Membership |> Ash.Query.filter(user_id == ^user_id) |> Ash.read!(authorize?: false) |> List.first()
  end

  defp stamp!(membership, seconds_ago) do
    at = DateTime.utc_now() |> DateTime.add(-seconds_ago, :second) |> DateTime.truncate(:second)

    membership
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:inserted_at, at)
    |> Ash.update!(authorize?: false)
  end

  test "the organisation whose membership was created first is first, and the reverse order reverses it" do
    person = register!()
    host = register!()
    join!(host, person)

    own = person.org.id
    other = host.org.id

    stamp!(membership_in(person.credential.id, own), 7200)
    stamp!(membership_in(person.credential.id, other), 3600)
    assert OrgActor.authorized_org_ids(mods(), person.credential.id) == [own, other]
    assert {:ok, [^own, ^other]} = OrgActor.authorized_org_ids_result(mods(), person.credential.id)

    stamp!(membership_in(person.credential.id, own), 3600)
    stamp!(membership_in(person.credential.id, other), 7200)
    assert OrgActor.authorized_org_ids(mods(), person.credential.id) == [other, own]
    assert {:ok, [^other, ^own]} = OrgActor.authorized_org_ids_result(mods(), person.credential.id)
  end
end
