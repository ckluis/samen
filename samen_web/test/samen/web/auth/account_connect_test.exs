defmodule Samen.Web.Auth.AccountConnectTest do
  @moduledoc """
  The server command that gives a user an organisation already has a sign-in (`Samen.Identity.AccountCommand.account_connect/4` over
  `Samen.Identity.AccountConnect`, the generated `mix <app>.account.connect`), on the samen_web test host's Identity mount:

    1. without `--apply` nothing is written; with it the person signs in as the user they were, with the role and the rows of before;
    2. exactly one user of the organisation matches, by the address in the profile or by `--user`; anything else is refused;
    3. a user with a sign-in, one with no active membership and an erased one are refused, and so is an account nobody confirmed;
    4. an account the address has is connected with its password; it is never connected twice in one organisation;
    5. no line that is printed holds the address, and the audit row says what was done, with ids only;
    6. what was read before the locks is judged again under them.
  """
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.AuditEvent
  alias Samen.Identity.{AccountCommand, AccountConnect, Confirm, Register}
  alias Samen.Scopes.Identity
  alias Samen.WebTest.{Repo, SecurityHost}

  @endpoint Samen.WebTest.HomeEndpoint
  @password "correct horse battery staple"

  setup do
    previous = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      SecurityHost.disarm!()
      if previous, do: Application.put_env(:samen_core, :delivery_env, previous), else: Application.delete_env(:samen_core, :delivery_env)
    end)
  end

  defp mods do
    for {key, name} <- [org: Org, credential: Credential, user: User, membership: Membership, auth_token: AuthToken, user_identity: UserIdentity, session: Session],
        into: %{repo: Repo},
        do: {key, Module.concat(Identity, name)}
  end

  defp email, do: "connect-#{System.unique_integer([:positive])}@example.test"

  defp org! do
    n = System.unique_integer([:positive])
    Identity.Org |> Ash.Changeset.for_create(:create, %{name: "Before Co #{n}", slug: "before-#{n}"}, authorize?: false) |> Ash.create!()
  end

  # a user of an app without sign-in: a profile and a membership, no credential
  defp user!(org, address, opts \\ []) do
    emails = if address, do: [%{label: "work", address: address}], else: nil
    user = Identity.User |> Ash.Changeset.for_create(:create, %{org_id: org.id, handle: "ada", emails: emails}, authorize?: false) |> Ash.create!()

    if role = Keyword.get(opts, :role, :owner) do
      Identity.Membership
      |> Ash.Changeset.for_create(:create, %{org_id: org.id, user_id: user.id, role: role}, authorize?: false)
      |> Ash.create!()
    end

    user
  end

  defp confirmed!(address) do
    {:ok, account} = Register.register(%{org_name: "Own Co", email: address, password: @password, first_name: "Ada", last_name: "L"}, mods())
    {:ok, _} = Confirm.consume(account.raw_verify_token, mods())
    account
  end

  defp run(argv, stdin \\ nil, opts \\ []) do
    {:ok, agent} = Agent.start_link(fn -> {[], []} end)

    io = %{
      stdin: fn -> stdin end,
      out: fn line -> Agent.update(agent, fn {out, err} -> {out ++ [line], err} end) end,
      err: fn line -> Agent.update(agent, fn {out, err} -> {out, err ++ [line]} end) end
    }

    code = AccountCommand.account_connect(argv, mods(), io, opts)
    {out, err} = Agent.get(agent, & &1)
    Agent.stop(agent)
    %{code: code, out: out, err: err, all: Enum.join(out ++ err, "\n")}
  end

  defp password_of(%{out: out}) do
    [line] = Enum.filter(out, &String.starts_with?(&1, "password: "))
    String.replace_prefix(line, "password: ", "")
  end

  defp signed_in?(address, password) do
    conn = post(build_conn(), "/login", %{"login" => %{"email" => address, "password" => password}})
    not is_nil(Plug.Conn.get_session(conn, Samen.Web.Auth.session_token_key()))
  end

  defp credential_id(address), do: Samen.Identity.AccountCreate.credential_id(address, mods())

  defp linked(user) do
    [%{credential_id: id}] = Identity.User |> Ash.Query.filter(id == ^user.id) |> Ash.Query.select([:id, :credential_id]) |> Ash.read!(authorize?: false)
    id
  end

  defp col(resource, name), do: Ash.Resource.Info.attribute(resource, name).source |> to_string()

  defp counts, do: Map.new([Identity.Org, Identity.Credential, Identity.User, Identity.Membership, Identity.AuthToken, AuditEvent], &{&1, Repo.aggregate(&1, :count)})

  # what a refusal is: exit 1, one line, nothing written, and no address in it
  defp refused(argv, address, opts \\ []) do
    before = counts()
    out = run(argv, nil, opts)
    assert %{code: 1, out: [], err: [line]} = out
    assert counts() == before
    refute line =~ address
    assert line =~ "nothing was changed"
    line
  end

  describe "a user without a sign-in" do
    test "a dry run names the user and changes nothing; with --apply the person signs in as that user" do
      {org, address} = {org!(), email()}
      user = user!(org, address)
      _colleague = user!(org, email(), role: :member)
      before = counts()

      dry = run([address, "--org", org.slug])
      assert %{code: 0, err: []} = dry
      assert dry.all =~ user.id and dry.all =~ "role owner" and dry.all =~ "--apply"
      assert dry.all =~ "gets an account"
      refute dry.all =~ "password: "
      assert counts() == before
      assert linked(user) == nil

      done = run([address, "--org", org.slug, "--apply"])
      assert %{code: 0, err: []} = done
      refute (dry.all <> done.all) =~ address
      assert "sign in at: /login" in done.out
      refute done.all =~ "note:"

      # the user and the membership of before, one new account, one audit row
      credential_id = credential_id(address)
      assert linked(user) == credential_id
      assert {:ok, %{user_id: user_id, role: :owner}} = Samen.Auth.OrgActor.resolve(mods(), credential_id, org.id)
      assert user_id == user.id
      after_ = counts()
      assert Map.take(after_, [Identity.Org, Identity.User, Identity.Membership, Identity.AuthToken]) == Map.take(before, [Identity.Org, Identity.User, Identity.Membership, Identity.AuthToken])
      assert after_[Identity.Credential] == before[Identity.Credential] + 1

      assert signed_in?(address, password_of(done))
      refute signed_in?(address, "not the password at all")

      assert [row] = Repo |> AuditEvent.for_subject(credential_id) |> Enum.filter(&(&1.detail =~ "account_connected"))
      assert row.detail == "identity.auth.account_connected by=server_command user=#{user.id}"
      assert row.correlation_id == org.id
    end

    test "the address is matched as at sign-in: capitals and spaces do not matter" do
      {org, address} = {org!(), email()}
      user = user!(org, String.upcase(address))
      assert %{code: 0} = run([" " <> address, "--org", org.id, "--apply"])
      assert linked(user) == credential_id(address)
    end

    test "with --password-stdin the password is the one read; a weak one is refused and writes nothing" do
      {org, address} = {org!(), email()}
      user = user!(org, address)
      before = counts()
      assert %{code: 1, err: [weak]} = run([address, "--org", org.id, "--password-stdin", "--apply"], "short\n")
      assert weak =~ "too weak"
      assert {counts(), linked(user)} == {before, nil}

      done = run([address, "--org", org.id, "--password-stdin", "--apply"], "a long passphrase here\n")
      assert done.code == 0
      refute done.all =~ "a long passphrase here"
      assert signed_in?(address, "a long passphrase here")
    end

    test "a second run says so and changes nothing" do
      {org, address} = {org!(), email()}
      user!(org, address)
      assert %{code: 0} = run([address, "--org", org.id, "--apply"])
      before = counts()
      again = run([address, "--org", org.id, "--apply"])
      assert %{code: 0, out: [line]} = again
      assert line =~ "already signs in as that user"
      refute line =~ address
      assert counts() == before
    end
  end

  describe "exactly one user" do
    test "nobody with the address is refused, also when another organisation has one" do
      {org, other, address} = {org!(), org!(), email()}
      user!(org, email())
      elsewhere = user!(other, address)
      assert refused([address, "--org", org.id, "--apply"], address) =~ "no user of that organisation matches"
      assert refused([address, "--org", org.id, "--user", elsewhere.id, "--apply"], address) =~ "no user of that organisation matches"

      # POSITIVE CONTROL: in the organisation that has the user
      assert %{code: 0} = run([address, "--org", other.id, "--apply"])
      assert linked(elsewhere) == credential_id(address)
    end

    test "two with the address are refused until one is named" do
      {org, address} = {org!(), email()}
      {first, second} = {user!(org, address), user!(org, address, role: :member)}
      line = refused([address, "--org", org.id, "--apply"], address)
      assert line =~ "2 users" and line =~ "--user"

      assert %{code: 0} = run([address, "--org", org.id, "--user", second.id, "--apply"])
      assert linked(first) == nil
      assert linked(second) == credential_id(address)

      # the account has its user in this organisation now
      assert refused([address, "--org", org.id, "--user", first.id, "--apply"], address) =~ "another user of the organisation"
    end

    test "every user of a large organisation is looked at" do
      {org, address} = {org!(), email()}
      user = user!(org, address)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      row = fn id -> Map.new([id: id, org_id: Ecto.UUID.dump!(org.id), inserted_at: now, updated_at: now], fn {name, value} -> {col(Identity.User, name), value} end) end
      # ids that sort before the person's, more than one read takes
      Repo.insert_all(Samen.Catalog.table_name(Identity.User), for(n <- 1..450, do: row.(<<0::112, n::16>>)))
      assert run([address, "--org", org.id]).all =~ user.id
    end

    test "a user named by id whose profile has another address is connected, and the output says what that means for mail" do
      {org, address} = {org!(), email()}
      user = user!(org, nil)
      dry = run([address, "--org", org.id, "--user", user.id])
      done = run([address, "--org", org.id, "--user", user.id, "--apply"])
      assert {dry.code, done.code} == {0, 0}
      assert dry.all =~ "the user's profile does not have this address"
      assert done.all =~ "the user's profile does not have this address"
      assert signed_in?(address, password_of(done))
    end

    test "an address that cannot be read could be a second match: refused, and the user is named instead" do
      {org, address} = {org!(), email()}
      user = user!(org, address)
      unreadable = user!(org, email())
      Repo.query!("UPDATE pii_vault SET ciphertext = '\\x00' WHERE subject_id = $1", [unreadable.id])

      ExUnit.CaptureLog.capture_log(fn ->
        assert refused([address, "--org", org.id, "--apply"], address) =~ "addresses of 1 users of that organisation could not be read"
      end)

      assert %{code: 0} = run([address, "--org", org.id, "--user", user.id, "--apply"])
    end
  end

  describe "a user who may not get one" do
    test "a user with another sign-in keeps it" do
      {org, address} = {org!(), email()}
      user = user!(org, address)
      assert %{code: 0} = run([address, "--org", org.id, "--apply"])
      other = email()
      assert refused([other, "--org", org.id, "--user", user.id, "--apply"], other) =~ "already has a sign-in"
      assert linked(user) == credential_id(address)
    end

    test "a user with no active membership is refused; CONTROL: once it is active the command connects" do
      {org, address} = {org!(), email()}
      user = user!(org, address, role: nil)
      assert refused([address, "--org", org.id, "--apply"], address) =~ "no active membership"

      membership = Identity.Membership |> Ash.Changeset.for_create(:create, %{org_id: org.id, user_id: user.id, role: :member}, authorize?: false) |> Ash.create!()
      set = fn status -> Identity.Membership |> Ash.get!(membership.id, authorize?: false) |> Ash.Changeset.for_update(:update, %{status: status}, authorize?: false) |> Ash.update!() end
      set.("suspended")
      assert refused([address, "--org", org.id, "--apply"], address) =~ "no active membership"
      set.("active")
      assert %{code: 0} = run([address, "--org", org.id, "--apply"])
    end

    test "an erased person is not found by the address and is refused by the id" do
      {org, address} = {org!(), email()}
      user = user!(org, address)
      Samen.Vault.shred(user.id)
      Repo.query!("UPDATE pii_vault SET state = 'shredded' WHERE subject_id = $1", [user.id])
      assert refused([address, "--org", org.id, "--apply"], address) =~ "no user of that organisation matches"
      assert refused([address, "--org", org.id, "--user", user.id, "--apply"], address) =~ "was erased"
    end
  end

  describe "an address that has an account" do
    test "a confirmed account is connected with its password; its other organisation stays" do
      {org, address} = {org!(), email()}
      user = user!(org, address, role: :admin)
      account = confirmed!(address)

      assert run([address, "--org", org.id]).all =~ "its password stays"
      done = run([address, "--org", org.id, "--apply"])
      assert done.code == 0
      assert password_of(done) == "unchanged, the one the account has"
      assert linked(user) == account.credential.id
      assert Enum.sort(Samen.Auth.OrgActor.authorized_org_ids(mods(), account.credential.id)) == Enum.sort([org.id, account.org.id])
      assert signed_in?(address, @password)
    end

    test "an account another user of the organisation signs in with is refused; CONTROL: an address without an account connects" do
      {org, address} = {org!(), email()}
      user!(org, address)
      other = user!(org, email(), role: :member)
      assert run([address, "--org", org.id, "--apply"]).code == 0

      assert refused([address, "--org", org.id, "--user", other.id, "--apply"], address) =~ "belongs to another user"
      assert linked(other) == nil
      assert run([email(), "--org", org.id, "--user", other.id, "--apply"]).code == 0
    end

    test "an account nobody confirmed is refused, with the command that confirms it" do
      {org, address} = {org!(), email()}
      user!(org, address)
      {:ok, _} = Register.register(%{org_name: "Own Co", email: address, password: @password}, mods())
      assert refused([address, "--org", org.id, "--apply"], address) =~ "account.password"
      assert refused([address, "--org", org.id, "--apply"], address, form: :release) =~ "Release.account_password"
    end
  end

  test "a bad address, no organisation, an unknown one, a user that is no id and an unknown option are refused" do
    {org, address} = {org!(), email()}
    user!(org, address)
    assert %{code: 1, err: [bad]} = run(["not-an-address", "--org", org.id])
    assert bad =~ "valid email"
    assert refused([address], address) =~ "--org"
    assert refused([address, "--org", "no-such-org"], address) =~ "no organisation"
    assert refused([address, "--org", org.id, "--user", "ada"], address) =~ "--user"
    assert %{code: 1, err: [usage]} = run([address, "--org", org.id, "--surprise"])
    assert usage =~ "usage: account.connect"
  end

  describe "between the reading and the writing" do
    test "a user who lost the membership, and one whose role changed, are not connected; CONTROL: unchanged, the user is" do
      {org, address} = {org!(), email()}
      user = user!(org, address, role: :member)
      [membership] = Identity.Membership |> Ash.Query.filter(user_id == ^user.id) |> Ash.read!(authorize?: false)
      change = fn attrs -> fn -> membership |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!() end end

      assert {:error, :not_a_member} = AccountConnect.connect(address, org.id, @password, mods(), before_lock: change.(%{status: "suspended"}))
      assert {:error, :changed} = AccountConnect.connect(address, org.id, @password, mods(), before_lock: change.(%{role: :admin}))
      assert {linked(user), credential_id(address)} == {nil, nil}
      assert {:ok, %{role: :member}} = AccountConnect.connect(address, org.id, @password, mods(), before_lock: change.(%{role: :member}))
    end
  end

  describe "two commands for one user (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      org = org!()

      on_exit(fn ->
        for {module, field} <- [{Identity.Membership, :org_id}, {Identity.User, :org_id}, {Identity.Org, :id}] do
          Repo.query!("DELETE FROM #{Samen.Catalog.table_name(module)} WHERE #{col(module, field)} = $1", [Ecto.UUID.dump!(org.id)])
        end
      end)

      %{org: org}
    end

    test "the second waits for the first and is refused: the user keeps the sign-in the first gave", %{org: org} do
      user = user!(org, nil)
      winner = Ecto.UUID.generate()
      parent = self()

      task =
        Task.async(fn ->
          AccountConnect.connect(email(), org.id, @password, mods(), user_id: user.id, before_lock: fn -> send(parent, {:found, self()}); receive do: (:go -> :ok) end)
        end)

      assert_receive {:found, second}, 30_000

      Repo.transaction(fn ->
        Repo.query!("UPDATE #{Samen.Catalog.table_name(Identity.User)} SET #{col(Identity.User, :credential_id)} = $1 WHERE #{col(Identity.User, :id)} = $2", [Ecto.UUID.dump!(winner), Ecto.UUID.dump!(user.id)])
        send(second, :go)
        wait_for_a_waiter()
      end)

      assert {:error, :has_sign_in} = Task.await(task, 30_000)
      assert linked(user) == winner
    end
  end

  defp wait_for_a_waiter(tries \\ 200) do
    case Repo.query!("SELECT count(*) FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid))").rows do
      [[0]] when tries > 0 -> Process.sleep(25) && wait_for_a_waiter(tries - 1)
      [[n]] -> assert n > 0, "the second command did not wait for the first"
    end
  end
end
