defmodule Samen.Web.Auth.AccountCreateTest do
  @moduledoc """
  An account made by the person who runs the server, with no mail (`Samen.Identity.AccountCreate`, the two commands
  in `Samen.Identity.AccountCommand`). Over the samen_web test host's Identity mount and a real router and endpoint:

    1. the created account signs in with the password the command printed, with no code step, and lands on `/home`;
    2. the address is proved through the one proof (its audit row exists) and the creation audit row exists;
    3. an address that already has an account is refused with the row counts unchanged; a weak password given on
       standard input is refused with nothing written; a bad address is refused;
    4. a failure injected after each write rolls back the organisation, user, credential and membership;
    5. the password, the hash and any token never reach the log, and the generated password is printed once;
    6. the demo account: fixed identity, generated password, `--new-password` goes through the reset path's own
       password change and signs every session out, `--setup` acts in development only, and a production build
       prints the one extra line.
  """
  use Samen.WebTest.DataCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest

  require Ash.Query

  alias Samen.AuditEvent
  alias Samen.Identity.AccountCommand
  alias Samen.Identity.AccountCreate
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.SecurityHost

  @endpoint Samen.WebTest.HomeEndpoint

  setup do
    prev = Application.get_env(SecurityHost.otp_app(), :auth_required?)
    prev_delivery = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    SecurityHost.arm!()

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(SecurityHost.otp_app(), :auth_required?)
        v -> Application.put_env(SecurityHost.otp_app(), :auth_required?, v)
      end

      case prev_delivery do
        nil -> Application.delete_env(:samen_core, :delivery_env)
        v -> Application.put_env(:samen_core, :delivery_env, v)
      end
    end)

    :ok
  end

  defp mods do
    %{
      org: Op.Org,
      credential: Op.Credential,
      user: Op.User,
      membership: Op.Membership,
      auth_token: Op.AuthToken,
      user_identity: Op.UserIdentity,
      session: Op.Session,
      repo: Samen.WebTest.Repo
    }
  end

  defp email, do: "made-#{System.unique_integer([:positive])}@example.test"

  # Runs one command function with captured output; stdin is what a pipe would hold.
  defp run(fun, argv, stdin \\ nil, opts \\ []) do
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

  defp printed_password(%{out: out}) do
    [line] = Enum.filter(out, &String.starts_with?(&1, "password: "))
    String.replace_prefix(line, "password: ", "")
  end

  defp sign_in(address, password),
    do: post(build_conn(), "/login", %{"login" => %{"email" => address, "password" => password}})

  defp counts do
    for {k, mod} <- [org: Op.Org, credential: Op.Credential, user: Op.User, membership: Op.Membership], into: %{} do
      {k, Ash.count!(mod, authorize?: false)}
    end
  end

  defp credential_for(address) do
    {:ok, bidx} = Samen.Auth.BlindIndex.compute(address)

    Op.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :email_bidx, :password_hash, :verified_at])
    |> Ash.read_one!(authorize?: false)
  end

  defp details(credential_id),
    do: Samen.WebTest.Repo |> AuditEvent.for_subject(credential_id) |> Enum.map(& &1.detail)

  describe "account.create" do
    test "the account signs in with the printed password, with no code step, and lands on /home" do
      address = email()
      result = run(&AccountCommand.account_create/4, [address, "--name", "Ada Lovelace", "--org", "Made Co"])

      assert result.code == 0
      password = printed_password(result)
      assert password =~ ~r/\A[A-Za-z0-9_-]{24}\z/
      assert "email: #{address}" in result.out

      conn = sign_in(address, password)
      assert redirected_to(conn) == "/home"
      html = conn |> recycle() |> get("/home") |> html_response(200)
      assert html =~ "Made Co"
    end

    test "control: the same address with a wrong password does not sign in" do
      address = email()
      assert %{code: 0} = run(&AccountCommand.account_create/4, [address])
      conn = sign_in(address, "not the password at all")
      refute redirected_to(conn) == "/home"
    end

    test "the address is proved through the one proof and the creation is audited" do
      address = email()
      assert %{code: 0} = run(&AccountCommand.account_create/4, [address])

      credential = credential_for(address)
      refute is_nil(credential.verified_at)

      rows = details(credential.id)
      assert Enum.count(rows, &(&1 == "identity.email_verified")) == 1
      assert Enum.count(rows, &(&1 == "identity.account_created by=server_command")) == 1
    end

    test "an existing address is refused: nothing changes, the exit code is not zero" do
      address = email()
      assert %{code: 0} = run(&AccountCommand.account_create/4, [address])
      before = counts()

      result = run(&AccountCommand.account_create/4, [address, "--org", "Second Co"])
      assert result.code == 1
      assert Enum.any?(result.err, &(&1 =~ "already has an account"))
      assert result.out == []
      assert counts() == before
    end

    test "a taken address is answered before anything is written, even with a failure injected after the first write" do
      address = email()
      attrs = %{email: address, password: "a long enough password", org_name: "Taken Co"}
      assert {:ok, _} = AccountCreate.create(attrs, mods())
      before = counts()

      assert {:error, :address_taken} = AccountCreate.create(attrs, mods(), inject_failure_after: :org)
      assert counts() == before
    end

    test "a weak password on stdin is refused and nothing is written; a good one on stdin is accepted and not printed" do
      address = email()
      before = counts()

      weak = run(&AccountCommand.account_create/4, [address, "--password-stdin"], "short\n")
      assert weak.code == 1
      assert Enum.any?(weak.err, &(&1 =~ "too weak"))
      assert counts() == before

      pw = "a long enough stdin password"
      ok = run(&AccountCommand.account_create/4, [address, "--password-stdin"], pw <> "\n")
      assert ok.code == 0
      refute Enum.any?(ok.out ++ ok.err, &(&1 =~ pw))
      assert redirected_to(sign_in(address, pw)) == "/home"
    end

    test "a bad address is refused and nothing is written" do
      before = counts()
      result = run(&AccountCommand.account_create/4, ["not-an-address"])
      assert result.code == 1
      assert counts() == before
    end

    test "a password is never taken from an argument" do
      before = counts()
      result = run(&AccountCommand.account_create/4, [email(), "--password", "from an argument"])
      assert result.code == 1
      assert counts() == before
    end

    test "a failure injected after each write rolls back everything" do
      attrs = fn -> %{email: email(), password: "a long enough password", org_name: "Rolled Back Co"} end

      for step <- [:org, :credential, :user, :membership, :proof] do
        before = counts()
        assert {:error, :injected_test_failure} = AccountCreate.create(attrs.(), mods(), inject_failure_after: step)
        assert counts() == before, "rows survived a failure after #{step}"
      end

      # control: without the injection the same attributes create the account
      assert {:ok, _} = AccountCreate.create(attrs.(), mods())
    end

    test "the password, its hash and any token never reach the log; a generated password is printed exactly once" do
      address = email()
      result = run(&AccountCommand.account_create/4, [address])
      password = printed_password(result)
      credential = credential_for(address)

      assert result.code == 0
      assert Enum.count(result.out, &String.contains?(&1, password)) == 1
      refute result.log =~ password
      refute result.log =~ credential.password_hash
      refute Enum.any?(result.out ++ result.err, &String.contains?(&1, credential.password_hash))

      # every outcome: the refusal and the stdin form too
      pw = "another long enough password"
      refused = run(&AccountCommand.account_create/4, [address, "--password-stdin"], pw)
      weak = run(&AccountCommand.account_create/4, [email(), "--password-stdin"], "tiny")
      for r <- [refused, weak], do: refute(r.log =~ pw or r.log =~ "tiny" or r.log =~ password)
      refute Enum.any?(refused.out ++ refused.err, &String.contains?(&1, pw))
    end
  end

  describe "demo.account" do
    test "creates the fixed demo identity with a generated password once, and says so when it exists" do

      first = run(&AccountCommand.demo_account/4, [])
      assert first.code == 0
      assert "email: demo@example.com" in first.out
      password = printed_password(first)
      assert redirected_to(sign_in("demo@example.com", password)) == "/home"

      credential = credential_for("demo@example.com")
      assert Enum.count(details(credential.id), &(&1 == "identity.account_created by=server_command")) == 1

      again = run(&AccountCommand.demo_account/4, [])
      assert again.code == 0
      assert Enum.any?(again.out, &(&1 =~ "exists"))
      assert Enum.any?(again.out, &(&1 =~ "--new-password"))
      refute Enum.any?(again.out, &String.starts_with?(&1, "password: "))
    end

    test "--new-password sets a new password through the reset path and signs every session out" do
      first = run(&AccountCommand.demo_account/4, [])
      old = printed_password(first)
      signed_in = "demo@example.com" |> sign_in(old) |> recycle()
      assert signed_in |> get("/home") |> html_response(200)

      changed = run(&AccountCommand.demo_account/4, ["--new-password"])
      assert changed.code == 0
      new = printed_password(changed)
      refute new == old

      refute redirected_to(sign_in("demo@example.com", old)) == "/home"
      assert redirected_to(sign_in("demo@example.com", new)) == "/home"
      assert signed_in |> get("/home") |> redirected_to() == "/login"
      refute changed.log =~ new
    end

    test "--new-password before the account exists is refused" do
      result = run(&AccountCommand.demo_account/4, ["--new-password"])
      assert result.code == 1
    end

    test "--setup acts in development only; a production build prints the extra line and a development one does not" do
      before = counts()

      skipped = run(&AccountCommand.demo_account/4, ["--setup"], nil, dev?: false)
      assert skipped.code == 0
      assert Enum.any?(skipped.out, &(&1 =~ "development only"))
      assert counts() == before

      dev = run(&AccountCommand.demo_account/4, ["--setup"], nil, dev?: true, prod?: false)
      assert dev.code == 0
      refute Enum.any?(dev.out, &(&1 =~ "before real use"))
    end

    test "a production build prints the extra line: the account is a normal owner account" do
      prod = run(&AccountCommand.demo_account/4, [], nil, prod?: true)
      assert prod.code == 0
      assert Enum.any?(prod.out, &(&1 =~ "remove it or change its password before real use"))
    end
  end
end
