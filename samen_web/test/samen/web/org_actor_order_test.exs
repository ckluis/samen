defmodule Samen.Web.OrgActorOrderTest do
  @moduledoc """
  The organisations a credential belongs to come back in one fixed order: the membership created first is first,
  then the membership id. "The person's first organisation" (`Samen.Web.CurrentOrg`, the armed and the
  not-enforcing paths alike) is therefore the same organisation on every request.
  """
  use Samen.WebTest.DataCase, async: false


  alias Samen.Auth.OrgActor
  alias Samen.Identity.Invite
  alias Samen.Identity.Register
  alias Samen.Scopes.Identity

  @password "correct horse battery staple"

  setup do
    prev = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    on_exit(fn -> if prev, do: Application.put_env(:samen_core, :delivery_env, prev), else: Application.delete_env(:samen_core, :delivery_env) end)
    :ok
  end

  defp mods,
    do: %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, invitation: Identity.Invitation, repo: Samen.WebTest.Repo}

  defp register! do
    n = System.unique_integer([:positive])

    {:ok, r} =
      Register.register(
        %{org_name: "Order Co #{n}", first_name: "Ada", last_name: "Lovelace", email: "order-#{n}@example.test", password: @password},
        mods()
      )

    # an invitation adds a membership to an account whose address is confirmed
    Samen.WebTest.SpineAccounts.confirm!(r)
    Map.put(r, :email, "order-#{n}@example.test")
  end

  # The host's owner invites the person (who already owns an organisation of their own) in as a member.
  defp join!(host, person) do
    scope = %Samen.Scope{actor: %{id: host.user.id, org_id: host.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
    {:ok, _invitation, raw} = Invite.create(mods(), scope, %{email: person.email, role: :member})
    {:ok, _} = Invite.accept(mods(), raw)
  end

  test "the organisation whose membership was created first is first, and the reverse order reverses it" do
    person = register!()
    host = register!()
    join!(host, person)

    own = person.org.id
    other = host.org.id

    Samen.WebTest.SpineAccounts.stamp_membership!(person, own, 7200)
    Samen.WebTest.SpineAccounts.stamp_membership!(person, other, 3600)
    assert OrgActor.authorized_org_ids(mods(), person.credential.id) == [own, other]
    assert {:ok, [^own, ^other]} = OrgActor.authorized_org_ids_result(mods(), person.credential.id)

    Samen.WebTest.SpineAccounts.stamp_membership!(person, own, 3600)
    Samen.WebTest.SpineAccounts.stamp_membership!(person, other, 7200)
    assert OrgActor.authorized_org_ids(mods(), person.credential.id) == [other, own]
    assert {:ok, [^other, ^own]} = OrgActor.authorized_org_ids_result(mods(), person.credential.id)
  end
end
