defmodule Samen.Web.Auth.MemberAddTest do
  @moduledoc """
  The server command that puts a person into an organisation with no mail and no invitation
  (`Samen.Identity.AccountCommand.member_add/4`, the generated `mix <app>.member.add`), over the samen_web test host's
  Identity mount:

    1. an address with no account: an account that belongs to that organisation and to no other, a generated password
       printed once (or the one on standard input), no token or invitation, and the person signs in;
    2. an address whose account is confirmed: the membership is added; password, identities and other memberships stay;
    3. an account whose address is not confirmed is refused with the `account.password` line and nothing is written;
    4. a suspended membership is refused and stays suspended; an active membership is told so and nothing changes;
    5. the role is required and in the role list; a role below `owner` is the operator's to give; `owner` only when it
       is given explicitly to an organisation with no active owner;
    6. the organisation is found by slug or by id and an unknown one writes nothing;
    7. the audit rows say `by=server_command`.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.AuditEvent
  alias Samen.Identity.AccountCommand
  alias Samen.Identity.Confirm
  alias Samen.Identity.Register
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @password "correct horse battery staple"

  setup do
    prev_delivery = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      SecurityHost.disarm!()

      case prev_delivery do
        nil -> Application.delete_env(:samen_core, :delivery_env)
        v -> Application.put_env(:samen_core, :delivery_env, v)
      end
    end)

    # an organisation with an owner and a slug
    slug = "member-add-#{System.unique_integer([:positive])}"
    owner = register!()

    Identity.Org
    |> Ash.get!(owner.org.id, authorize?: false)
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:slug, slug)
    |> Ash.update!()

    {:ok, org: owner.org, owner: owner, slug: slug}
  end

  defp mods do
    %{
      org: Identity.Org,
      credential: Identity.Credential,
      user: Identity.User,
      membership: Identity.Membership,
      auth_token: Identity.AuthToken,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      repo: Samen.WebTest.Repo
    }
  end

  defp email, do: "member-#{System.unique_integer([:positive])}@example.test"

  defp register!(address \\ email()) do
    attrs = %{org_name: "Own Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "L", email: address, password: @password}
    {:ok, result} = Register.register(attrs, Map.take(mods(), [:org, :credential, :user, :membership, :auth_token, :repo]))
    result |> Map.put(:email, address)
  end

  defp confirmed!(address \\ email()) do
    result = register!(address)
    {:ok, _} = Confirm.consume(result.raw_verify_token, Map.take(mods(), [:credential, :auth_token, :user_identity, :session, :repo]))
    result
  end

  defp run(argv, stdin \\ nil) do
    {:ok, agent} = Agent.start_link(fn -> %{out: [], err: []} end)

    io = %{
      stdin: fn -> stdin end,
      out: fn line -> Agent.update(agent, &Map.update!(&1, :out, fn l -> l ++ [line] end)) end,
      err: fn line -> Agent.update(agent, &Map.update!(&1, :err, fn l -> l ++ [line] end)) end
    }

    code = AccountCommand.member_add(argv, mods(), io)
    %{out: out, err: err} = Agent.get(agent, & &1)
    Agent.stop(agent)
    %{code: code, out: out, err: err}
  end

  defp printed_password(%{out: out}) do
    [line] = Enum.filter(out, &String.starts_with?(&1, "password: "))
    String.replace_prefix(line, "password: ", "")
  end

  defp sign_in(address, password), do: post(build_conn(), "/login", %{"login" => %{"email" => address, "password" => password}})

  defp credential_for(address) do
    {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)

    Identity.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :email_bidx, :password_hash, :verified_at])
    |> Ash.read_one!(authorize?: false)
  end

  defp memberships_of(credential_id) do
    users = Identity.User |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)
    ids = Enum.map(users, & &1.id)

    Identity.Membership
    |> Ash.Query.filter(user_id in ^ids)
    |> Ash.Query.ensure_selected([:id, :org_id, :role, :status])
    |> Ash.read!(authorize?: false)
  end

  defp counts do
    for {k, mod} <- [org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, invitation: Identity.Invitation, token: Identity.AuthToken], into: %{} do
      {k, Ash.count!(mod, authorize?: false)}
    end
  end

  defp audit_details(subject_id), do: AuditEvent.for_subject(Samen.WebTest.Repo, subject_id) |> Enum.map(& &1.detail)

  describe "an address with no account" do
    test "gets an account in that organisation only, with a generated password printed once; no invitation or token", ctx do
      address = email()
      before = counts()
      out = run([address, "--org", ctx.slug, "--role", "member"])

      assert out.code == 0
      assert out.err == []
      assert "email: #{address}" in out.out
      credential = credential_for(address)
      refute is_nil(credential.verified_at)
      assert [%{org_id: org_id, role: :member, status: "active"}] = memberships_of(credential.id)
      assert org_id == ctx.org.id

      after_ = counts()
      assert after_.org == before.org
      assert after_.invitation == before.invitation
      assert after_.credential == before.credential + 1
      refute Enum.any?(out.out, &(&1 =~ "/invite/"))

      # the printed password signs in (positive control), a wrong one does not
      assert redirected_to(sign_in(address, printed_password(out)))
      refute get_session_token?(sign_in(address, "not the password at all"))
      assert Enum.any?(audit_details(credential.id), &(&1 =~ "account_created" and &1 =~ "by=server_command"))
    end

    test "a UUID names the organisation with that id only, never one whose slug holds it; CONTROL: the id itself is found", ctx do
      held = Ash.UUID.generate()

      Identity.Org
      |> Ash.Changeset.for_create(:create, %{name: "Mirror", slug: held}, authorize?: false)
      |> Ash.create!()

      before = counts()
      out = run([email(), "--org", held, "--role", "member"])
      assert out.code == 1
      assert counts() == before
      assert %{code: 0} = run([email(), "--org", ctx.org.id, "--role", "member"])
    end

    test "with --password-stdin the password is the one read; a weak one is refused and writes nothing", ctx do
      address = email()
      assert %{code: 0} = run([address, "--org", ctx.slug, "--role", "viewer", "--password-stdin"], "a long passphrase here\n")
      assert redirected_to(sign_in(address, "a long passphrase here"))

      before = counts()
      weak = run([email(), "--org", ctx.slug, "--role", "member", "--password-stdin"], "short\n")
      assert weak.code == 1
      assert hd(weak.err) =~ "too weak"
      assert counts() == before
    end
  end

  defp get_session_token?(conn), do: not is_nil(Plug.Conn.get_session(conn, Samen.Web.Auth.session_token_key()))

  describe "an address whose account is confirmed" do
    test "gets the membership by organisation id; password, other membership and sessions are unchanged", ctx do
      person = confirmed!()
      session = live_session!(person.credential.id)
      before = credential_for(person.email)

      out = run([person.email, "--org", ctx.org.id, "--role", "admin"])
      assert out.code == 0
      assert Enum.any?(out.out, &(&1 =~ "was added"))
      refute Enum.any?(out.out, &String.starts_with?(&1, "password:"))

      assert credential_for(person.email).password_hash == before.password_hash
      assert [_own, %{org_id: org_id, role: :admin}] = person.credential.id |> memberships_of() |> Enum.sort_by(&(&1.org_id == ctx.org.id))
      assert org_id == ctx.org.id
      assert is_nil(session_row(session.id).revoked_at)
      assert Enum.any?(audit_details(person.credential.id), &(&1 =~ "member_added" and &1 =~ "by=server_command"))
    end

    test "an active membership is told so and nothing changes, whatever role is asked", ctx do
      person = confirmed!()
      assert %{code: 0} = run([person.email, "--org", ctx.slug, "--role", "member"])
      before = counts()

      again = run([person.email, "--org", ctx.slug, "--role", "admin"])
      assert again.code == 0
      assert Enum.any?(again.out, &(&1 =~ "already a member"))
      assert counts() == before
      assert Enum.any?(memberships_of(person.credential.id), &(&1.org_id == ctx.org.id and &1.role == :member))
    end

    test "a suspended membership is refused and stays suspended", ctx do
      person = confirmed!()
      assert %{code: 0} = run([person.email, "--org", ctx.slug, "--role", "member"])
      row = Enum.find(memberships_of(person.credential.id), &(&1.org_id == ctx.org.id))

      row
      |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false)
      |> Ash.update!()

      out = run([person.email, "--org", ctx.slug, "--role", "member"])
      assert out.code == 1
      assert hd(out.err) =~ "reactivate it in the app"
      assert Enum.find(memberships_of(person.credential.id), &(&1.org_id == ctx.org.id)).status == "suspended"
    end
  end

  describe "an account whose address is not confirmed" do
    test "is refused with the account.password line and nothing is written", ctx do
      person = register!()
      before = counts()

      out = run([person.email, "--org", ctx.slug, "--role", "member"])
      assert out.code == 1
      assert hd(out.err) =~ "account.password"
      assert counts() == before
      assert is_nil(credential_for(person.email).verified_at)
      refute Enum.any?(memberships_of(person.credential.id), &(&1.org_id == ctx.org.id))
    end
  end

  describe "the role and the organisation" do
    test "the role is required and in the role list; nothing is written otherwise", ctx do
      before = counts()
      none = run([email(), "--org", ctx.slug])
      assert none.code == 1 and hd(none.err) =~ "--role"
      bad = run([email(), "--org", ctx.slug, "--role", "superuser"])
      assert bad.code == 1 and hd(bad.err) =~ "role list"
      assert counts() == before
    end

    test "an unknown organisation, none given and a bad address write nothing", ctx do
      before = counts()
      assert %{code: 1, err: [e1]} = run([email(), "--org", "no-such-org", "--role", "member"])
      assert e1 =~ "no organisation"
      assert %{code: 1, err: [e2]} = run([email(), "--role", "member"])
      assert e2 =~ "--org"
      assert %{code: 1, err: [e3]} = run(["not-an-address", "--org", ctx.slug, "--role", "member"])
      assert e3 =~ "not a valid email"
      assert %{code: 1, err: [e4]} = run([email(), "--org", ctx.slug, "--role", "member", "--surprise"])
      assert e4 =~ "usage"
      assert counts() == before
    end

    test "owner is refused for an organisation that has an owner, and given for one that has none", ctx do
      before = counts()
      refused = run([email(), "--org", ctx.slug, "--role", "owner"])
      assert refused.code == 1
      assert hd(refused.err) =~ "has an owner"
      assert counts() == before

      # an organisation nobody in the app can repair: its only owner is no longer active
      owner_row = Enum.find(memberships_of(ctx.owner.credential.id), &(&1.org_id == ctx.org.id))

      owner_row
      |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false)
      |> Ash.update!()

      address = email()
      given = run([address, "--org", ctx.slug, "--role", "owner"])
      assert given.code == 0
      assert [%{role: :owner}] = memberships_of(credential_for(address).id)
    end

    test "every role below owner is the operator's to give", ctx do
      for role <- ~w(admin member viewer) do
        address = email()
        assert %{code: 0} = run([address, "--org", ctx.slug, "--role", role])
        assert [%{role: granted}] = memberships_of(credential_for(address).id)
        assert Atom.to_string(granted) == role
      end
    end
  end

  defp live_session!(credential_id) do
    Identity.Session
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:token_digest, :crypto.strong_rand_bytes(16) |> Base.encode16())
    |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.utc_now() |> DateTime.add(60, :day))
    |> Ash.create!()
  end

  defp session_row(id) do
    [row] = Identity.Session |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:id, :revoked_at]) |> Ash.read!(authorize?: false)
    row
  end

  describe "giving owner holds a lock on the organisation (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      {:ok, agent} = Agent.start(fn -> %{orgs: [], credentials: []} end)
      Process.put(:made, agent)

      on_exit(fn ->
        purge_made!(Agent.get(agent, & &1))
        Agent.stop(agent)
      end)

      :ok
    end

    defp made(key, id), do: Agent.update(Process.get(:made), &Map.update!(&1, key, fn l -> [id | l] end))

    defp purge_made!(made) do
      for {sql, params} <- [
            {"DELETE FROM #{tbl(Identity.Membership)} WHERE #{col(Identity.Membership, :org_id)} = ANY($1)", :orgs},
            {"DELETE FROM #{tbl(Identity.User)} WHERE #{col(Identity.User, :org_id)} = ANY($1) OR #{col(Identity.User, :credential_id)} = ANY($2)", :orgs},
            {"DELETE FROM #{tbl(Identity.AuthToken)} WHERE #{col(Identity.AuthToken, :credential_id)} = ANY($1)", :credentials},
            {"DELETE FROM #{tbl(Identity.Credential)} WHERE #{col(Identity.Credential, :id)} = ANY($1)", :credentials},
            {"DELETE FROM #{tbl(Identity.Org)} WHERE #{col(Identity.Org, :id)} = ANY($1)", :orgs}
          ] do
        orgs = Enum.map(made.orgs, &Ecto.UUID.dump!/1)
        credentials = Enum.map(made.credentials, &Ecto.UUID.dump!/1)
        args = if String.contains?(sql, "$2"), do: [orgs, credentials], else: [if(params == :orgs, do: orgs, else: credentials)]
        Ecto.Adapters.SQL.query!(Samen.WebTest.Repo, sql, args)
      end
    end

    defp tbl(r), do: AshPostgres.DataLayer.Info.table(r)
    defp col(r, n), do: Ash.Resource.Info.attribute(r, n).source |> to_string()

    test "the command holds the organisation's lock from the owner check to its write; free before and after" do
      owner = register!()
      made(:orgs, owner.org.id)
      made(:credentials, owner.credential.id)

      org =
        Identity.Org
        |> Ash.get!(owner.org.id, authorize?: false)
        |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:slug, "lock-#{System.unique_integer([:positive])}")
        |> Ash.update!()

      # an organisation with no active owner, so the command gives it one
      row = Enum.find(memberships_of(owner.credential.id), &(&1.org_id == org.id))
      row |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false) |> Ash.update!()

      address = email()
      key = org.id
      probe = fn -> Samen.WebTest.Repo.query!("SELECT pg_try_advisory_lock(hashtextextended($1, 2))", [key]).rows end
      unlock = fn -> Samen.WebTest.Repo.query!("SELECT pg_advisory_unlock(hashtextextended($1, 2))", [key]) end
      assert [[true]] = probe.()
      unlock.()

      parent = self()
      hook = fn -> send(parent, {:held, self()}); receive do: (:go -> :ok) end
      io = %{stdin: fn -> nil end, out: fn _ -> :ok end, err: fn _ -> :ok end}

      task = Task.async(fn -> AccountCommand.member_add([address, "--org", org.id, "--role", "owner"], mods(), io, after_org_lock: hook) end)
      assert_receive {:held, holder}, 10_000
      assert [[false]] = probe.()
      send(holder, :go)
      assert 0 = Task.await(task, 30_000)
      assert [[true]] = probe.()
      unlock.()

      {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)
      new_cred = Identity.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id]) |> Ash.read_one!(authorize?: false)
      made(:credentials, new_cred.id)
      assert [%{role: :owner}] = memberships_of(new_cred.id)
    end

    test "an owner command that finds the organisation's lock held says so in one line and changes nothing" do
      owner = register!()
      made(:orgs, owner.org.id)
      made(:credentials, owner.credential.id)

      org =
        Identity.Org
        |> Ash.get!(owner.org.id, authorize?: false)
        |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:slug, "busy-#{System.unique_integer([:positive])}")
        |> Ash.update!()

      row = Enum.find(memberships_of(owner.credential.id), &(&1.org_id == org.id))
      row |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false) |> Ash.update!()

      parent = self()
      hook = fn -> send(parent, {:held, self()}); receive do: (:go -> :ok) end
      quiet = %{stdin: fn -> nil end, out: fn _ -> :ok end, err: fn _ -> :ok end}
      first = Task.async(fn -> AccountCommand.member_add([email(), "--org", org.id, "--role", "owner"], mods(), quiet, after_org_lock: hook) end)
      assert_receive {:held, holder}, 10_000

      {:ok, agent} = Agent.start_link(fn -> [] end)
      io = %{stdin: fn -> nil end, out: fn _ -> :ok end, err: fn l -> Agent.update(agent, &(&1 ++ [l])) end}
      address = email()
      assert 1 = AccountCommand.member_add([address, "--org", org.id, "--role", "owner"], mods(), io)
      assert [line] = Agent.get(agent, & &1)
      assert line =~ "another member.add is giving a role to this organisation"
      assert line =~ "nothing was changed"
      {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)
      assert [] = Identity.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false)

      send(holder, :go)
      assert 0 = Task.await(first, 30_000)
      {:ok, _} = Agent.stop(agent) |> then(fn :ok -> {:ok, :stopped} end)
      Ecto.Adapters.SQL.query!(Samen.WebTest.Repo, "DELETE FROM #{tbl(Identity.Membership)} WHERE #{col(Identity.Membership, :org_id)} = $1", [Ecto.UUID.dump!(org.id)])
      for c <- Identity.Credential |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false), do: made(:credentials, c.id)
    end
  end
end
