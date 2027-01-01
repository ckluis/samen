defmodule PawChart.OperatorSortColumnsNotNullTest do
  @moduledoc """
  `pbl_plan.pbl_name` and `vsa_ticket.vsa_subject` were the keyset sort columns of the framework's `Plan` / `Ticket`, whose
  attributes say `allow_nil? false`. The rows of the operator's own mount are in these two tables; its columns were nullable once, and
  `20261117100000_operator_sort_columns_not_null.exs` set them NOT NULL before the rows moved. And `mix samen.verify.indexes` now FAILS on a
  sort attribute that says non-nil over a nullable column (it was an advisory note). The ticket list has since got another order, newest first,
  so its sort column is `vsa_inserted_at`; the subject stays NOT NULL.

  Postgres DDL is transactional, so the "before" state is re-created inside the sandbox transaction and rolls back with the
  test: the red path (the verifier flags each mismatch, naming the table and attribute) is paired with the positive control
  (the migrated database is clean) and the recovery (restoring the constraint clears it).
  """
  use PawChart.DataCase, async: false

  alias Mix.Tasks.Samen.Verify.Indexes

  defp opts do
    app = :pawchart
    [domains: Application.fetch_env!(app, :ash_domains), unmounted: Map.new(Application.get_env(app, :index_unmounted, %{}))]
  end

  defp nullable?(table, column) do
    PawChart.Repo.query!("SELECT is_nullable FROM information_schema.columns WHERE table_name = $1 AND column_name = $2", [table, column]).rows ==
      [["YES"]]
  end

  defp ddl!(sql), do: PawChart.Repo.query!(sql, [])

  test "POSITIVE CONTROL: the migrated database has the sort columns NOT NULL and the verifier reports no violation" do
    refute nullable?("pbl_plan", "pbl_name")
    refute nullable?("vsa_ticket", "vsa_subject")
    refute nullable?("vsa_ticket", "vsa_inserted_at")
    assert Indexes.violations(opts()) == []
  end

  test "RED PATH: re-creating either nullable column makes the verifier flag exactly that table and sort attribute" do
    ddl!("ALTER TABLE pbl_plan ALTER COLUMN pbl_name DROP NOT NULL")
    assert [plan] = Indexes.violations(opts())
    assert plan =~ "Samen.Scopes.Billing.Plan (pbl_plan): sort attribute :name is `allow_nil? false`"

    ddl!("ALTER TABLE vsa_ticket ALTER COLUMN vsa_inserted_at DROP NOT NULL")
    violations = Indexes.violations(opts())
    assert length(violations) == 2
    assert Enum.any?(violations, &(&1 =~ "Samen.Scopes.Support.Ticket (vsa_ticket): sort attribute :inserted_at"))

    # recovery: the constraint back, and the verifier is clean again
    ddl!("ALTER TABLE pbl_plan ALTER COLUMN pbl_name SET NOT NULL")
    ddl!("ALTER TABLE vsa_ticket ALTER COLUMN vsa_inserted_at SET NOT NULL")
    assert Indexes.violations(opts()) == []
  end

  test "the NOT NULL is real: a plan without a name and a ticket without a subject are each refused by the database, naming that column" do
    org = Ecto.UUID.dump!(Ecto.UUID.generate())
    plan = "INSERT INTO pbl_plan (pbl_org_id, pbl_name, pbl_inserted_at, pbl_updated_at) VALUES ($1, $2, now(), now())"
    ticket = "INSERT INTO vsa_ticket (vsa_org_id, vsa_subject, vsa_inserted_at, vsa_updated_at) VALUES ($1, $2, now(), now())"

    # each insert is pinned to ITS column: any other missing NOT NULL column would name another one
    assert {:error, %Postgrex.Error{postgres: %{code: :not_null_violation, column: "pbl_name"}}} =
             PawChart.Repo.query(plan, [org, nil])

    assert {:error, %Postgrex.Error{postgres: %{code: :not_null_violation, column: "vsa_subject"}}} =
             PawChart.Repo.query(ticket, [org, nil])

    # POSITIVE CONTROL: the same two inserts WITH a value succeed, so the refusals above are about the NULL and nothing else
    assert {:ok, %{num_rows: 1}} = PawChart.Repo.query(plan, [org, "Basic"])
    assert {:ok, %{num_rows: 1}} = PawChart.Repo.query(ticket, [org, "Printer on fire"])
  end

  describe "vsa_ticket.vsa_breached" do
    test "POSITIVE CONTROL: the migrated column is NOT NULL with default false, and an insert that omits it gets false" do
      refute nullable?("vsa_ticket", "vsa_breached")

      %{rows: [[default]]} =
        PawChart.Repo.query!("SELECT column_default FROM information_schema.columns WHERE table_name = 'vsa_ticket' AND column_name = 'vsa_breached'", [])

      assert default == "false"

      org = Ecto.UUID.dump!(Ecto.UUID.generate())

      assert %{rows: [[false]]} =
               PawChart.Repo.query!("INSERT INTO vsa_ticket (vsa_org_id, vsa_subject, vsa_inserted_at, vsa_updated_at) VALUES ($1, 's', now(), now()) RETURNING vsa_breached",
                 [org]
               )
    end

    test "RED PATH: an explicit NULL is refused by the database naming that column" do
      org = Ecto.UUID.dump!(Ecto.UUID.generate())

      assert {:error, %Postgrex.Error{postgres: %{code: :not_null_violation, column: "vsa_breached"}}} =
               PawChart.Repo.query("INSERT INTO vsa_ticket (vsa_org_id, vsa_subject, vsa_breached, vsa_inserted_at, vsa_updated_at) VALUES ($1, 's', NULL, now(), now())",
                 [org]
               )
    end

    test "the verifier no longer notes the column, and notes it again when the NOT NULL is dropped" do
      refute Enum.any?(Indexes.notes(opts()), &(&1 =~ "vsa_ticket"))
      ddl!("ALTER TABLE vsa_ticket ALTER COLUMN vsa_breached DROP NOT NULL")
      assert Enum.any?(Indexes.notes(opts()), &(&1 =~ "vsa_ticket"))
    end
  end
end
