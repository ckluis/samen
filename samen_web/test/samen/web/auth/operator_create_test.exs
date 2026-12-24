defmodule Samen.Web.Auth.OperatorCreateTest do
  @moduledoc """
  The server command that lets the person who runs the deployment sign in to the operator console
  (`Samen.Identity.AccountCommand.operator_create/4`, the generated `mix <app>.operator.create`), over the samen_web test
  host's Identity mount:

    1. a new address: the operator organisation is made with the configured id, the account is a member of it and of no
       other organisation, the generated password is printed once, no token or invitation exists, the person signs in;
    2. an address that already has an account keeps its password and every membership and gains the operator one;
    3. a second run for one address changes nothing and says so;
    4. refusals (no operator organisation configured, a bad address, a weak password, a role the console does not
       accept) write nothing;
    5. the audit rows say `by=server_command`.
  """
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.AuditEvent
  alias Samen.Identity.AccountCommand
  alias Samen.Scopes.Identity
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint
  @org_id "0f000000-0000-4000-8000-0000000000aa"
  @opts [operator_org_id: @org_id, operator_org_name: "Acme operator"]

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

    :ok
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

  defp email, do: "op-#{System.unique_integer([:positive])}@example.test"

  defp run(fun, argv, stdin, opts) do
    {:ok, agent} = Agent.start_link(fn -> %{out: [], err: []} end)

    io = %{
      stdin: fn -> stdin end,
      out: fn line -> Agent.update(agent, &Map.update!(&1, :out, fn l -> l ++ [line] end)) end,
      err: fn line -> Agent.update(agent, &Map.update!(&1, :err, fn l -> l ++ [line] end)) end
    }

    log = capture_log(fn -> send(self(), {:code, fun.(argv, mods(), io, opts)}) end)
    code = receive do: ({:code, c} -> c)
    %{out: out, err: err} = Agent.get(agent, & &1)
    Agent.stop(agent)
    %{code: code, out: out, err: err, log: log}
  end

  defp operator_create(argv, stdin \\ nil, opts \\ @opts), do: run(&AccountCommand.operator_create/4, argv, stdin, opts)

  defp printed_password(%{out: out}) do
    [line] = Enum.filter(out, &String.starts_with?(&1, "password: "))
    String.replace_prefix(line, "password: ", "")
  end

  defp sign_in(address, password),
    do: post(build_conn(), "/login", %{"login" => %{"email" => address, "password" => password}})

  defp credential_for(address) do
    {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)

    Identity.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :email_bidx, :password_hash, :verified_at])
    |> Ash.read_one!(authorize?: false)
  end

  defp counts do
    for {k, mod} <- [org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership], into: %{} do
      {k, Ash.count!(mod, authorize?: false)}
    end
  end

  # The organisations the credential holds an active membership in, as {org id, role}.
  defp memberships_of(credential_id) do
    users = Identity.User |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)
    ids = Enum.map(users, & &1.id)

    Identity.Membership
    |> Ash.Query.filter(user_id in ^ids)
    |> Ash.Query.ensure_selected([:org_id, :role, :status])
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.org_id, &1.role})
    |> Enum.sort()
  end

  defp memberships_rows(credential_id) do
    users = Identity.User |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)
    ids = Enum.map(users, & &1.id)
    Identity.Membership |> Ash.Query.filter(user_id in ^ids) |> Ash.read!(authorize?: false)
  end

  defp details(credential_id),
    do: Samen.WebTest.Repo |> AuditEvent.for_subject(credential_id) |> Enum.map(& &1.detail)

  describe "an address with no account" do
    test "makes the operator organisation and an account that belongs to it and to no other, printed once, no token" do
      address = email()
      assert counts().org == 0

      result = operator_create([address])
      assert result.code == 0

      credential = credential_for(address)
      assert memberships_of(credential.id) == [{@org_id, :owner}]
      assert counts().org == 1
      assert Ash.get!(Identity.Org, @org_id, authorize?: false).name == "Acme operator"

      password = printed_password(result)
      assert password =~ ~r/\A[A-Za-z0-9_-]{24}\z/
      assert Enum.count(result.out, &String.contains?(&1, password)) == 1
      refute result.log =~ password
      refute result.log =~ credential.password_hash
      refute Enum.any?(result.out ++ result.err, &(&1 =~ "/invite/" or &1 =~ "token"))
      assert "email: #{address}" in result.out
      assert Enum.any?(result.out, &(&1 =~ "/operator/accounts"))
      assert counts().credential == 1
      assert Ash.count!(Identity.Invitation, authorize?: false) == 0
    end

    test "the person signs in with the printed password; a wrong one does not (control)" do
      address = email()
      result = operator_create([address])

      assert redirected_to(sign_in(address, printed_password(result))) == "/home"
      refute redirected_to(sign_in(address, "not the password at all")) == "/home"
    end

    test "the password may come from standard input and is then not printed" do
      address = email()
      pw = "a long enough stdin password"
      result = operator_create([address, "--password-stdin"], pw <> "\n")

      assert result.code == 0
      refute Enum.any?(result.out ++ result.err, &(&1 =~ pw))
      assert redirected_to(sign_in(address, pw)) == "/home"
    end

    test "the creation is audited by the server command" do
      address = email()
      assert %{code: 0} = operator_create([address])

      rows = details(credential_for(address).id)
      assert Enum.count(rows, &(&1 == "identity.auth.account_created by=server_command")) == 1
    end

    test "a second operator joins the organisation that exists: still one organisation" do
      assert %{code: 0} = operator_create([email()])
      assert %{code: 0} = operator_create([email()])

      assert counts().org == 1
      assert counts().membership == 2
    end
  end

  describe "an address that already has an account" do
    test "keeps its password and its own organisation and gains the operator membership" do
      address = email()
      made = run(&AccountCommand.account_create/4, [address, "--org", "Owner Co"], nil, [])
      password = printed_password(made)
      credential = credential_for(address)
      [{tenant_org, :owner}] = memberships_of(credential.id)

      result = operator_create([address])

      assert result.code == 0
      refute Enum.any?(result.out, &String.starts_with?(&1, "password: "))
      assert Enum.any?(result.out, &(&1 =~ "added to the operator organisation"))
      assert Enum.any?(result.out, &(&1 =~ "open sessions reach the console at their next request"))
      assert Enum.sort(memberships_of(credential.id)) == Enum.sort([{tenant_org, :owner}, {@org_id, :owner}])
      assert credential_for(address).password_hash == credential.password_hash
      assert redirected_to(sign_in(address, password)) == "/home"
      assert Enum.count(details(credential.id), &(&1 == "identity.auth.member_added by=server_command")) == 1
    end
  end

  describe "the organisation" do
    alias Samen.Identity.AccountCreate

    test "is made once with the configured id and named as asked; a second call returns the same row" do
      assert {:ok, org} = AccountCreate.ensure_org(mods(), @org_id, "Named operator")
      assert org.id == @org_id
      assert org.name == "Named operator"
      refute is_nil(org.onboarded_at)
      assert {:ok, again} = AccountCreate.ensure_org(mods(), @org_id, "Another name")
      assert again.name == "Named operator"
      assert counts().org == 1
    end

    test "the organisation create is open to a caller with no actor, so the command's create does not depend on authorizing" do
      assert {:ok, %{name: "No actor"}} =
               Identity.Org |> Ash.Changeset.for_create(:create, %{name: "No actor"}, authorize?: true) |> Ash.create()
    end

    test "an id or a name that is not text is not a call it answers" do
      assert_raise FunctionClauseError, fn -> apply(AccountCreate, :ensure_org, [mods(), nil, "x"]) end
      assert_raise FunctionClauseError, fn -> apply(AccountCreate, :ensure_org, [mods(), @org_id, nil]) end
    end

    test "a person who has a user row in it and no membership gets the membership, not a second user row" do
      assert %{code: 0} = operator_create([email()])
      address = email()
      assert %{code: 0} = operator_create([address])
      credential = credential_for(address)
      before = counts()

      for membership <- memberships_rows(credential.id), do: Ash.destroy!(membership, authorize?: false)
      assert %{code: 0} = operator_create([address])

      assert memberships_of(credential.id) == [{@org_id, :owner}]
      assert counts().user == before.user
    end
  end

  describe "run twice for one address" do
    test "the second run changes nothing, says so, exits 0 and prints no password" do
      address = email()
      first = operator_create([address])
      password = printed_password(first)
      before = counts()

      second = operator_create([address])

      assert second.code == 0
      assert Enum.any?(second.out, &(&1 =~ "already an operator"))
      refute Enum.any?(second.out, &String.starts_with?(&1, "password: "))
      assert counts() == before
      assert redirected_to(sign_in(address, password)) == "/home"
    end

    test "control: the same address on another account would have been a change" do
      address = email()
      assert %{code: 0} = operator_create([address])
      other = email()
      before = counts()

      assert %{code: 0} = operator_create([other])
      refute counts() == before
    end
  end

  describe "who already is an operator, and who is not one" do
    defp set_membership(address, field, value) do
      for m <- memberships_rows(credential_for(address).id) do
        m |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(field, value) |> Ash.update!()
      end
    end

    test "an admin of the operator organisation is already an operator: exit 0, the documented sentence, nothing changed" do
      address = email()
      assert %{code: 0} = operator_create([address])
      set_membership(address, :role, :admin)
      before = counts()

      result = operator_create([address])

      assert result.code == 0
      assert Enum.any?(result.out, &(&1 =~ "is already an operator; nothing was changed"))
      assert counts() == before
      assert memberships_of(credential_for(address).id) == [{@org_id, :admin}]
    end

    test "an account whose address is not confirmed is refused: no membership, exit 1, one line saying how to go on" do
      address = email()
      password = "a long enough password"
      {:ok, _} = Samen.Identity.Register.register(%{org_name: "Unconfirmed Co", email: address, password: password}, mods())
      before = counts()

      result = operator_create([address])

      assert result.code == 1
      assert [line] = result.err
      assert line =~ "not confirmed"
      assert line =~ "account.password"
      assert result.out == []
      assert counts() == before
      refute {@org_id, :owner} in memberships_of(credential_for(address).id)
    end

    test "the unconfirmed-address line names the release form on a release and the mix form otherwise (control)" do
      address = email()
      {:ok, _} = Samen.Identity.Register.register(%{org_name: "Unconfirmed Co", email: address, password: "a long enough password"}, mods())

      release = operator_create([address], nil, @opts ++ [form: :release])
      assert [line] = release.err
      assert line =~ "bin/<app> eval '<App>.Release.account_password([\"<email>\"])'"
      refute line =~ "mix <app>"

      mix = operator_create([address], nil, @opts ++ [form: :mix])
      assert [line] = mix.err
      assert line =~ "`mix <app>.account.password <email>`"
      refute line =~ "bin/<app>"
    end

    # A credential no password was ever set on (an identity provider made it) and whose address nobody proved.
    defp passwordless_unproved!(address) do
      {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)

      credential =
        Identity.Credential
        |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
        |> Ash.Changeset.force_change_attribute(:password_hash, nil)
        |> Ash.Changeset.force_change_attribute(:hash_scheme, nil)
        |> Ash.Changeset.force_change_attribute(:verified_at, nil)
        |> Ash.create!()

      Identity.UserIdentity
      |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:credential_id, credential.id)
      |> Ash.Changeset.force_change_attribute(:provider, :google)
      |> Ash.Changeset.force_change_attribute(:provider_uid, "sub-#{System.unique_integer([:positive])}")
      |> Ash.Changeset.force_change_attribute(:linked_at, DateTime.utc_now())
      |> Ash.create!()

      credential
    end

    defp identities_of(credential_id),
      do: Identity.UserIdentity |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)

    test "an account with no password whose address nobody proved is refused too: nothing is written, not even the organisation" do
      address = email()
      credential = passwordless_unproved!(address)
      before = counts()

      result = operator_create([address])

      assert result.code == 1
      assert [line] = result.err
      assert line =~ "not confirmed"
      assert counts() == before
      assert Identity.Org |> Ash.Query.filter(id == ^@org_id) |> Ash.read!(authorize?: false) == []
      assert memberships_of(credential.id) == []
    end

    test "control: after the password command proved the address the account is added, and the identity bound before it no longer exists" do
      address = email()
      credential = passwordless_unproved!(address)
      assert [_] = identities_of(credential.id)
      assert %{code: 1} = operator_create([address])

      assert %{code: 0} = run(&AccountCommand.account_password/4, [address], nil, [])

      assert identities_of(credential.id) == [], "the proof retires every identity bound before it"
      assert %{code: 0} = operator_create([address])
      assert {@org_id, :owner} in memberships_of(credential.id)
    end

    test "control: the same account once its address is confirmed is added" do
      address = email()
      {:ok, _} = Samen.Identity.Register.register(%{org_name: "Unconfirmed Co", email: address, password: "a long enough password"}, mods())
      assert %{code: 1} = operator_create([address])

      credential_for(address)
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:verified_at, DateTime.utc_now() |> DateTime.truncate(:second))
      |> Ash.update!()

      assert %{code: 0} = operator_create([address])
      assert {@org_id, :owner} in memberships_of(credential_for(address).id)
    end

    test "a suspended membership of the operator organisation is not changed and the command says so" do
      assert %{code: 0} = operator_create([email()])
      address = email()
      assert %{code: 0} = operator_create([address])
      set_membership(address, :status, "suspended")

      result = operator_create([address])

      assert result.code == 1
      assert Enum.any?(result.err, &(&1 =~ "suspended"))
      assert Enum.any?(result.err, &(&1 =~ "not changed"))
      assert [%{status: "suspended"}] = memberships_rows(credential_for(address).id)
    end
  end

  describe "refusals write nothing" do
    test "no operator organisation configured" do
      before = counts()
      result = operator_create([email()], nil, [])

      assert result.code == 1
      assert Enum.any?(result.err, &(&1 =~ "operator_org_id"))
      assert counts() == before
    end

    test "a bad address" do
      before = counts()
      result = operator_create(["not-an-address"])

      assert result.code == 1
      assert counts() == before
    end

    test "a weak password on standard input leaves no organisation behind" do
      before = counts()
      result = operator_create([email(), "--password-stdin"], "short\n")

      assert result.code == 1
      assert Enum.any?(result.err, &(&1 =~ "too weak"))
      assert counts() == before
    end

    test "a password is never taken from an argument" do
      before = counts()
      result = operator_create([email(), "--password", "from an argument"])

      assert result.code == 1
      assert counts() == before
    end

    test "an account that holds a role below what the console accepts is refused, not promoted" do
      address = email()
      assert %{code: 0} = operator_create([address])
      credential = credential_for(address)
      [membership] = Identity.Membership |> Ash.Query.filter(org_id == ^@org_id) |> Ash.read!(authorize?: false)

      membership
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:role, :member)
      |> Ash.update!()

      result = operator_create([address])

      assert result.code == 1
      assert Enum.any?(result.err, &(&1 =~ "role the operator console does not accept"))
      assert memberships_of(credential.id) == [{@org_id, :member}]
    end
  end
end
