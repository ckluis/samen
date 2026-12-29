defmodule Samen.Schema.GrantsTest do
  @moduledoc """
  The grant rule of adoption (ADR-055 §4): the owner of a kernel table and the app's Postgres role are separate things.

    * only the APP ROLE's privileges are compared with the committed snapshot, and only for being too many: a role that
      holds a privilege the framework revokes (UPDATE, DELETE or TRUNCATE on `aud_chain`) refuses adoption;
    * every other grantee (the owner, a reporting role, PUBLIC) is listed in the adoption report and never refuses;
    * when the app role is the owner, or a superuser, adoption proceeds and the report says plainly that the append-only
      REVOKE cannot bind that role.

  Built from this host's own copied migrations, with real Postgres roles (created per test, dropped on exit).
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Adopt, Ctx, Introspect}
  alias Samen.SchemaScratch, as: Scratch

  @version 20_300_501_000_000

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  setup_all do
    Scratch.start_all!("grants")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    Scratch.migrate_host!()
    q("DROP TABLE aqb_query_ledger")
    suffix = :rand.uniform(1_000_000)
    roles = for name <- ~w(app reporting), into: %{}, do: {name, "grants_#{name}_#{suffix}"}
    for {_, role} <- roles, do: q("CREATE ROLE #{role} NOLOGIN")

    on_exit(fn ->
      Application.put_env(:samen_core, :aud_event_app_role, Scratch.role())
      # roles are cluster-wide: drop the ones this test created (never any other)
      for {_, role} <- roles do
        repo().query!("DROP OWNED BY #{role}")
        repo().query!("DROP ROLE IF EXISTS #{role}")
      end
    end)

    {:ok, roles: roles}
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows

  defp ctx(role), do: %Ctx{repo: repo(), caller: __MODULE__, component: "samen", version: 1, app_role: role, existing: Introspect.table_names(repo())}
  defp adopt_chain(role), do: Adopt.ensure(ctx(role), ["aud_chain"], fn -> flunk("the table exists: nothing to create") end)
  defp notes(role), do: elem(adopt_chain(role), 1) |> Enum.join("\n")

  # what a real deployment looks like: the owner (the migration role) built the tables, the app role only has what it was granted
  defp grant_app_role(app) do
    q("GRANT SELECT, INSERT ON aud_chain TO #{app}")
    q("GRANT SELECT, INSERT, UPDATE ON whk_event TO #{app}")
  end

  describe "Introspect.privileges/1 (the ACL as a shape records it)" do
    test "an ACL carrying MAINTAIN (Postgres 17 adds it to owner defaults) reads as the fixed privilege set" do
      acl = ["TRIGGER", "MAINTAIN", "SELECT", "DELETE", "INSERT", "UPDATE", "TRUNCATE", "REFERENCES", "SELECT", "MAINTAIN"]

      assert Introspect.privileges(acl) == ~w(DELETE INSERT REFERENCES SELECT TRIGGER TRUNCATE UPDATE)
    end

    test "a privilege outside the fixed set never enters a shape, and the fixed ones are all kept" do
      assert Introspect.privileges(["MAINTAIN"]) == []
      assert Introspect.privileges(~w(SELECT INSERT)) == ~w(INSERT SELECT)
    end
  end

  test "owner and app role differ: adoption proceeds, the owner's own privileges are not compared", %{roles: %{"app" => app}} do
    grant_app_role(app)
    assert {:adopted, notes} = adopt_chain(app)
    refute Enum.join(notes, "\n") =~ "cannot bind"
    assert Enum.join(notes, "\n") =~ "owner #{Scratch.role()}"
  end

  test "what creates a missing table takes no argument: anything else is refused before the tables are looked at", %{roles: %{"app" => app}} do
    grant_app_role(app)
    assert_raise FunctionClauseError, fn -> apply(Adopt, :ensure, [ctx(app), ["aud_chain"], fn _ctx -> :ok end]) end
  end

  test "the whole delegate adopts under a separate app role and stamps", %{roles: %{"app" => app}} do
    grant_app_role(app)
    Application.put_env(:samen_core, :aud_event_app_role, app)
    Scratch.migrate(repo(), [{@version, Delegate}])
    assert [[1]] = q("SELECT sch_version FROM samen_schema_version")
  end

  test "an app role that can UPDATE the audit chain refuses adoption, naming the privilege", %{roles: %{"app" => app}} do
    grant_app_role(app)
    q("GRANT UPDATE ON aud_chain TO #{app}")

    error = assert_raise AdoptionError, fn -> adopt_chain(app) end
    assert error.message =~ "aud_chain grants"
    assert error.message =~ "UPDATE"

    # POSITIVE CONTROL: the privilege taken away, the same call adopts
    q("REVOKE UPDATE ON aud_chain FROM #{app}")
    assert {:adopted, _} = adopt_chain(app)
  end

  test "the app role may not TRUNCATE or DELETE the chain either (inherited through PUBLIC counts: it is the app role's privilege)", %{roles: %{"app" => app}} do
    grant_app_role(app)
    q("GRANT DELETE ON aud_chain TO PUBLIC")
    assert_raise AdoptionError, ~r/aud_chain grants.*DELETE/s, fn -> adopt_chain(app) end
  end

  test "an extra grantee does not refuse adoption and is listed", %{roles: %{"app" => app, "reporting" => reporting}} do
    grant_app_role(app)
    q("GRANT SELECT ON aud_chain TO #{reporting}")
    q("GRANT SELECT ON aud_chain TO PUBLIC")

    assert {:adopted, _} = adopt_chain(app)
    report = notes(app)
    assert report =~ reporting
    assert report =~ "PUBLIC"
  end

  test "the app role is the owner: adoption proceeds and says the REVOKE cannot bind that role", %{roles: %{"app" => app}} do
    for table <- Enum.filter(Samen.Schema.V01.tables(), &MapSet.member?(Introspect.table_names(repo()), &1)), do: q("ALTER TABLE #{table} OWNER TO #{app}")

    assert {:adopted, _} = adopt_chain(app)
    assert notes(app) =~ "cannot bind"
    assert notes(app) =~ "owns"
  end

  test "the app role is a superuser: adoption proceeds and says so" do
    assert {:adopted, _} = adopt_chain(Scratch.role())
    assert notes(Scratch.role()) =~ "superuser"
    assert notes(Scratch.role()) =~ "cannot bind"
  end
end
