defmodule Samen.Schema.SuiteMergeTest do
  @moduledoc """
  An app that had the tables of one suite twice, for its organisations and for its operator, brings them together
  (`Samen.Schema.SuiteMerge`, ADR-058). The suite is `SamenCore.Support.MovedSuites.Book`: `fb*` stays, `dp*` moves in.

  Both directions are proven on the whole database: `down` gives back the tables, the indexes and every row, those written since the
  merge too. Every refusal changes nothing, and has the same database, put right, as its positive control.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  alias Samen.Schema.{AdoptionError, Ctx, Introspect, RollbackRefused, SuiteMove, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.Book
  alias SamenCore.TestRepo

  @old_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @v1 20_300_901_000_000
  @v2 20_300_902_000_000
  @operator "99999999-9999-4999-8999-999999999999"
  @org "11111111-1111-4111-8111-111111111111"
  @tables ~w(fbc_customer fbp_plan fbs_subscription)
  @former ~w(dpc_customer dpp_plan dps_subscription)

  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.SuiteMove

    @suites [book: SamenCore.Support.MovedSuites.Book]
    @create [
      """
      CREATE TABLE {customer}_customer (
        {customer}_provider_customer_ref TEXT,
        {customer}_status                TEXT DEFAULT 'active',
        {customer}_currency              TEXT DEFAULT 'USD',
        {customer}_custom                JSONB DEFAULT '{}'::jsonb,
        pii_{customer}_billing_name      TEXT,
        pii_{customer}_billing_email     TEXT,
        {customer}_id                    UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {customer}_org_id                UUID NOT NULL,
        {customer}_inserted_at           TIMESTAMP(0) NOT NULL,
        {customer}_updated_at            TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {plan}_plan (
        {plan}_name              TEXT NOT NULL,
        {plan}_label             TEXT,
        {plan}_description       TEXT,
        {plan}_provider_plan_ref TEXT,
        {plan}_interval          TEXT DEFAULT 'monthly',
        {plan}_enabled           BOOLEAN DEFAULT true,
        {plan}_features          JSONB DEFAULT '{}'::jsonb,
        {plan}_custom            JSONB DEFAULT '{}'::jsonb,
        {plan}_archived_at       TIMESTAMP,
        {plan}_id                UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {plan}_org_id            UUID NOT NULL,
        {plan}_inserted_at       TIMESTAMP(0) NOT NULL,
        {plan}_updated_at        TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {subscription}_subscription (
        {subscription}_provider_subscription_ref TEXT,
        {subscription}_custom                    JSONB DEFAULT '{}'::jsonb,
        {subscription}_customer_id               UUID NOT NULL CONSTRAINT {subscription}_subscription_{subscription}_customer_id_fkey REFERENCES {customer}_customer ({customer}_id),
        {subscription}_plan_id                   UUID CONSTRAINT {subscription}_subscription_{subscription}_plan_id_fkey REFERENCES {plan}_plan ({plan}_id),
        {subscription}_id                        UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {subscription}_org_id                    UUID NOT NULL,
        {subscription}_inserted_at               TIMESTAMP(0) NOT NULL,
        {subscription}_updated_at                TIMESTAMP(0) NOT NULL
      )
      """
    ]
    @indexes [
      {:customer, ~w(org_id id), "org_id_idx", late: true},
      {:subscription, ~w(provider_subscription_ref), "provider_ref_index", unique: true}
    ]

    def suites, do: @suites
    def create_sql(:book), do: @create
    def indexes(:book), do: SuiteMove.index_list(@indexes)
    # what the tables of this step look like, by role: read once from a database the step itself built (`capture!/0`)
    def shape(:book), do: :persistent_term.get(__MODULE__)
    def tables, do: SuiteMove.tables(SamenCore.Support.MovedSuites.Book)
    def meta, do: %{phase: :expand, reversible: true, notes: []}
    def up(ctx), do: SuiteMove.up(ctx, @suites, __MODULE__)
    def down(ctx), do: SuiteMove.down(ctx, @suites)

    @doc "The tables of `prefixes`, as the step makes them."
    def build!(prefixes, repo) do
      for sql <- @create, do: repo.query!(SuiteMove.render(sql, prefixes))

      for index <- indexes(:book), not index.late? do
        table = SuiteMove.render(index.table, prefixes)
        columns = Enum.map_join(index.columns, ", ", &SuiteMove.render(&1, prefixes))
        repo.query!("CREATE #{if index.unique?, do: "UNIQUE "}INDEX #{SuiteMove.render(index.name, prefixes)} ON #{table} (#{columns})")
      end
    end

    @doc "Learn `shape/1` from the tables under the abbrevs `qqc`, `qqp` and `qqs`."
    def capture!(repo, role) do
      prefixes = %{customer: "qqc", plan: "qqp", subscription: "qqs"}
      build!(prefixes, repo)
      repo.query!("CREATE INDEX qqc_customer_org_id_idx ON qqc_customer (qqc_org_id, qqc_id)")
      shape = Samen.Schema.Introspect.snapshot(repo, ~w(qqc_customer qqp_plan qqs_subscription), app_role: role)
      text = Enum.reduce(prefixes, Jason.encode!(shape), fn {name, prefix}, text -> String.replace(text, prefix, "{#{name}}") end)
      :persistent_term.put(__MODULE__, Jason.decode!(text))
    end
  end

  defmodule Merged do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.SuiteMergeTest.Step]
  end

  defmodule One do
    use Ecto.Migration
    def up, do: Merged.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Merged.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Two do
    use Ecto.Migration
    def up, do: Merged.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Merged.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule CustomFields do
    use Samen.Migration
    def up, do: create_tnt_field_table()
    def down, do: drop(table(:tnt_field))
  end

  # the operator's customer as the app has it before the merge, on the abbrev the registry gives it
  defmodule OperatorBook do
    use Ash.Domain, validate_config_inclusion?: false
    require Samen.Scopes.Billing.Blueprint

    resources do
      resource(Driftwood.Operator.Customer)
    end

    Samen.Scopes.Billing.Blueprint.define_customer(Elixir.Driftwood.Operator.Customer, :samen_core, Samen.Schema.SuiteMergeTest.OperatorBook, SamenCore.TestRepo, "dpc")
  end

  setup_all do
    Scratch.start_all!("merge")
    :ok
  end

  setup do
    before = Application.fetch_env(:samen_core, :operator_org_id)
    Application.put_env(:samen_core, :operator_org_id, @operator)

    on_exit(fn ->
      Application.delete_env(:samen_core, :schema_extras)

      case before do
        {:ok, id} -> Application.put_env(:samen_core, :operator_org_id, id)
        :error -> Application.delete_env(:samen_core, :operator_org_id)
      end
    end)

    Scratch.reset!(catalog?: false)
    Step.capture!(repo(), Scratch.role())
    Scratch.reset!(catalog?: false)
    MovedSuites.run!([Book])
    Scratch.migrate(repo(), @old_migrations, :up, to_exclusive: 20_260_709_000_000)
    Scratch.migrate(repo(), [{@v1, One}])
    Scratch.migrate(repo(), [{@v1 - 1, CustomFields}])
    entry = Book.__samen_suite__()
    Step.build!(entry.prefixes, repo())
    Step.build!(entry.merged_prefixes, repo())

    for {table, resource} <- Enum.zip(@former ++ @tables, for(from <- [Driftwood.Operator, Driftwood.Billing], name <- [Customer, Plan, Subscription], do: Module.concat(from, name))) do
      q("INSERT INTO tam_table (tam_table_name, tam_resource) VALUES ($1, $2)", [table, inspect(resource)])
      q("INSERT INTO fld_field (fld_table_name, fld_column_name, fld_logical_name, fld_type) VALUES ($1, $2, 'org_id', 'uuid')", [table, String.slice(table, 0, 3) <> "_org_id"])
    end

    Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(repo(), Date.utc_today(), 1)
    Scratch.fingerprints!()
    # the resources are compiled on the test repo: here it is the scratch database
    dynamic = TestRepo.get_dynamic_repo()
    TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))
    on_exit(fn -> TestRepo.put_dynamic_repo(dynamic) end)
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp merge, do: Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}])
  defp back, do: Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}], :down, to_exclusive: @v1)
  defp rows(tables), do: Map.new(tables, &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY to_jsonb(t)::text")})
  defp catalog, do: {q("SELECT tam_table_name, tam_resource FROM tam_table ORDER BY 1"), q("SELECT fld_table_name, fld_column_name, fld_logical_name, fld_type FROM fld_field ORDER BY 1, 2")}
  defp definitions, do: q("SELECT tnt_org_id::text, tnt_table_name, tnt_field_name FROM tnt_field ORDER BY 1, 2, 3")
  defp ids(table), do: for([id] <- q("SELECT #{String.slice(table, 0, 3)}_id::text FROM #{table} ORDER BY 1"), do: id)

  # one line for each fact of the tables; the lookup index the step builds on the set that stays is kept on the way back
  defp shape do
    facts = fn shape -> for {part, content} <- shape, fact <- if(is_map(content), do: content, else: [content]), do: inspect({part, fact}, limit: :infinity, printable_limit: :infinity) end

    for {table, shape} <- Scratch.everything(), table != "samen_schema_version", fact <- facts.(shape), not (fact =~ "fbc_customer_org_id_idx"), do: table <> " " <> fact
  end

  # everything the merge touches, and the comparison: only what differs is shown
  defp all, do: {shape(), rows(@tables ++ @former), catalog(), definitions()}

  defp same!({shape, rows, catalog, definitions}) do
    {shape_now, rows_now, catalog_now, definitions_now} = all()
    assert {shape -- shape_now, shape_now -- shape} == {[], []}
    assert {rows_now, catalog_now, definitions_now} == {rows, catalog, definitions}
  end

  defp customer(prefix, org, opts \\ []) do
    id = opts[:id] || Ecto.UUID.generate()

    q("INSERT INTO #{prefix}_customer (#{prefix}_id, #{prefix}_org_id, #{prefix}_custom, #{prefix}_inserted_at, #{prefix}_updated_at) VALUES ($1::text::uuid, $2::text::uuid, $3, now(), now())", [
      id,
      org,
      opts[:custom] || %{}
    ])

    id
  end

  defp plan(prefix, org, name) do
    [[id]] = q("INSERT INTO #{prefix}_plan (#{prefix}_org_id, #{prefix}_name, #{prefix}_inserted_at, #{prefix}_updated_at) VALUES ($1::text::uuid, $2, now(), now()) RETURNING #{prefix}_id::text", [org, name])
    id
  end

  defp subscription(prefix, org, customer, plan, ref) do
    [[id]] =
      q(
        "INSERT INTO #{prefix}_subscription (#{prefix}_org_id, #{prefix}_customer_id, #{prefix}_plan_id, #{prefix}_provider_subscription_ref, #{prefix}_inserted_at, #{prefix}_updated_at) VALUES ($1::text::uuid, $2::text::uuid, $3::text::uuid, $4, now(), now()) RETURNING #{prefix}_id::text",
        [org, customer, plan, ref]
      )

    id
  end

  defp field(org, table, name),
    do: q("INSERT INTO tnt_field (tnt_org_id, tnt_table_name, tnt_field_name, tnt_type, inserted_at, updated_at) VALUES ($1::text::uuid, $2, $3, 'string', now(), now())", [org, table, name])

  # a book on each side: one organisation that bills its own customer, and the operator that bills the organisation
  defp books do
    theirs = customer("fbc", @org)
    theirs_plan = plan("fbp", @org, "Theirs")
    ours = customer("dpc", @operator, custom: %{"tenant_org_id" => @org})
    ours_plan = plan("dpp", @operator, "Ours")

    %{
      theirs: theirs,
      theirs_plan: theirs_plan,
      theirs_subscription: subscription("fbs", @org, theirs, theirs_plan, "sub_theirs"),
      ours: ours,
      ours_plan: ours_plan,
      ours_subscription: subscription("dps", @operator, ours, ours_plan, "sub_ours")
    }
  end

  defp dry_run do
    ctx = %Ctx{
      repo: repo(), caller: __MODULE__, component: "samen", version: 2, app_role: Scratch.role(), existing: Introspect.table_names(repo())
    }

    SuiteMove.plan(ctx, {:book, Book}, Step)
  end

  # the merge is refused, the dry run says so first, the message holds each of `parts`, and the database is as it was
  defp refused!(parts) do
    before = all()
    assert {:refuse, _, [_ | _]} = dry_run()
    error = assert_raise AdoptionError, fn -> merge() end
    for part <- parts, do: assert(error.message =~ part, "the message lacks #{inspect(part)}:\n#{error.message}")
    same!(before)
  end

  defp merged! do
    merge()
    refute Enum.any?(@former, &(&1 in Introspect.table_names(repo())))
  end

  describe "the merge" do
    test "both books are in one set of tables, each row with its id, its organisation and what it refers to" do
      book = books()
      former = rows(@former)
      kept = rows(@tables)

      assert {:converge, _, _, notes} = dry_run()
      assert "dpc_customer: 1 row(s) move into fbc_customer, and the table goes" in notes

      merged!()

      assert ids("fbc_customer") == Enum.sort([book.theirs, book.ours])
      assert ids("fbp_plan") == Enum.sort([book.theirs_plan, book.ours_plan])
      assert ids("fbs_subscription") == Enum.sort([book.theirs_subscription, book.ours_subscription])

      now = rows(@tables)
      for {table, rows} <- kept, row <- rows, do: assert(row in now[table])

      for {{from, rows}, to} <- Enum.zip(Enum.sort(former), @tables), [row] <- rows do
        renamed = Map.new(row, fn {column, value} -> {String.replace(column, String.slice(from, 0, 3), String.slice(to, 0, 3)), value} end)
        assert [renamed] in now[to]
      end

      assert [[ours, ours_plan]] = q("SELECT fbs_customer_id::text, fbs_plan_id::text FROM fbs_subscription WHERE fbs_org_id = $1::text::uuid", [@operator])
      assert {ours, ours_plan} == {book.ours, book.ours_plan}
    end

    test "the catalog names the suite's resources only, and the former modules still mean them" do
      books()
      merged!()
      {tables, fields} = catalog()
      assert for([table, resource] <- tables, table in @tables, do: resource) == for(name <- [Customer, Plan, Subscription], do: inspect(Module.concat(Book, name)))
      refute Enum.any?(tables ++ fields, &(hd(&1) in @former))

      assert Names.current(Driftwood.Operator.Customer) == Book.Customer
      assert Names.current(Driftwood.Billing.Customer) == Book.Customer
      assert Names.names_of(Book.Customer) == [inspect(Book.Customer), "Driftwood.Billing.Customer", "Driftwood.Operator.Customer"]
      assert %{"merged_from" => "Driftwood.Operator", "adopted_from" => "Driftwood.Billing"} = Version.names(repo(), "samen")[inspect(Book)]
    end

    test "a build that names another second set than the database recorded is told so" do
      books()
      merged!()
      assert Names.check(repo(), "samen") == :ok

      for {path, value, message} <- [
            {["merged_from"], "Other.Operator", ~s(merged_from: the build has "Driftwood.Operator", the database recorded "Other.Operator")},
            {["merged_prefixes", "plan"], "xpp", ~s(merged plan: the build has "dpp", the database recorded "xpp")}
          ] do
        q("UPDATE samen_schema_version SET sch_names = jsonb_set(sch_names, $1, to_jsonb($2::text))", [[inspect(Book) | path], value])
        assert {:error, {:names, %{problems: problems}}} = Names.check(repo(), "samen")
        assert Enum.any?(problems, &(&1 =~ message))
      end
    end

    test "a column of the operator's own comes along with its values and its default; the app's own index is named before it goes" do
      q("ALTER TABLE dpc_customer ADD COLUMN dpc_x_region TEXT DEFAULT 'north'")
      q("CREATE INDEX my_region_idx ON dpc_customer (dpc_x_region)")
      Application.put_env(:samen_core, :schema_extras, %{"dpc_customer" => ["my_region_idx"]})
      book = books()
      before = all()

      {:converge, _, _, notes} = dry_run()
      assert "dpc_customer: the app's own my_region_idx goes with the table; make it on fbc_customer if you need it there" in notes
      merged!()

      region = fn id -> q("SELECT fbc_x_region FROM fbc_customer WHERE fbc_id = $1::text::uuid", [id]) end
      assert region.(book.ours) == [["north"]]
      assert region.(book.theirs) == [[nil]]
      later = customer("fbc", @operator)
      assert region.(later) == [["north"]]

      q("DELETE FROM fbc_customer WHERE fbc_id = $1::text::uuid", [later])
      back()
      same!(before)
    end

    test "the definitions of custom fields and a foreign key of the app's own table follow" do
      book = books()
      field(@operator, "dpc_customer", "region")
      field(@org, "fbc_customer", "region")
      q("CREATE TABLE my_note (note_customer UUID CONSTRAINT my_note_customer_fkey REFERENCES dpc_customer (dpc_id) ON DELETE CASCADE)")
      q("INSERT INTO my_note VALUES ($1::text::uuid)", [book.ours])
      before = all()

      merged!()

      assert definitions() == [[@org, "fbc_customer", "region"], [@operator, "fbc_customer", "region"]]
      assert [[definition]] = q("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'my_note_customer_fkey'")
      assert definition == "FOREIGN KEY (note_customer) REFERENCES fbc_customer(fbc_id) ON DELETE CASCADE"

      back()
      same!(before)
      assert [["FOREIGN KEY (note_customer) REFERENCES dpc_customer(dpc_id) ON DELETE CASCADE"]] = q("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'my_note_customer_fkey'")
    end

    test "a copy that does not read as the original is refused" do
      books()
      q("CREATE FUNCTION my_upper() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.fbp_name := upper(NEW.fbp_name); RETURN NEW; END $$")
      q("CREATE TRIGGER my_upper_trg BEFORE INSERT ON fbp_plan FOR EACH ROW EXECUTE FUNCTION my_upper()")
      Application.put_env(:samen_core, :schema_extras, %{"fbp_plan" => ["my_upper_trg"]})
      before = all()

      error = assert_raise AdoptionError, fn -> merge() end
      assert error.message =~ "fbp_plan: the 1 row(s) copied from dpp_plan do not read as they did there"
      same!(before)

      # POSITIVE CONTROL: without the trigger the same rows move
      q("DROP TRIGGER my_upper_trg ON fbp_plan")
      merged!()
    end
  end

  describe "the way back" do
    test "gives the same database, and the merge can run again" do
      books()
      before = all()
      merged!()
      back()
      same!(before)
      assert Version.merges(repo(), "samen") == %{}
      assert Version.names(repo(), "samen") == %{}

      merged!()
      back()
      same!(before)
    end

    test "takes the rows written since the merge along, and leaves the organisations' where they are" do
      book = books()
      merged!()
      ours = customer("fbc", @operator)
      ours_subscription = subscription("fbs", @operator, ours, book.ours_plan, "sub_later")
      theirs = customer("fbc", @org)
      q("UPDATE fbp_plan SET fbp_name = 'Renamed' WHERE fbp_id = $1::text::uuid", [book.ours_plan])

      back()

      assert ids("dpc_customer") == Enum.sort([book.ours, ours])
      assert ids("dps_subscription") == Enum.sort([book.ours_subscription, ours_subscription])
      assert q("SELECT dpp_name FROM dpp_plan") == [["Renamed"]]
      assert ids("fbc_customer") == Enum.sort([book.theirs, theirs])
      assert ids("fbs_subscription") == [book.theirs_subscription]
    end

    test "gives the operator's tables their triggers and privileges again" do
      q("CREATE FUNCTION my_note() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$")
      q("CREATE TRIGGER my_note_trg AFTER UPDATE ON dpp_plan FOR EACH ROW EXECUTE FUNCTION my_note()")
      q("GRANT SELECT, UPDATE ON dpp_plan TO PUBLIC")
      Application.put_env(:samen_core, :schema_extras, %{"dpp_plan" => ["my_note_trg"]})
      privileges = fn -> q("SELECT grantee, privilege_type FROM information_schema.table_privileges WHERE table_name = 'dpp_plan' ORDER BY 1, 2") end
      books()
      {before, granted} = {all(), privileges.()}
      assert ["PUBLIC", "UPDATE"] in granted

      merged!()
      back()
      same!(before)
      assert privileges.() == granted
    end

    test "uses the organisation the merge recorded, whatever the config says by then" do
      book = books()
      merged!()
      Application.put_env(:samen_core, :operator_org_id, @org)
      back()
      assert ids("dpc_customer") == [book.ours]
    end

    test "keeps a column the merge added while an organisation has a value in it" do
      q("ALTER TABLE dpc_customer ADD COLUMN dpc_x_region TEXT")
      book = books()
      merged!()
      q("UPDATE fbc_customer SET fbc_x_region = 'south'")
      back()
      assert q("SELECT fbc_x_region FROM fbc_customer") == [["south"]]
      assert q("SELECT dpc_id::text, dpc_x_region FROM dpc_customer") == [[book.ours, "south"]]
    end

    test "is refused while a row of the app's own table, written since, refers to one of the operator's" do
      book = books()
      merged!()
      q("CREATE TABLE my_note (note_customer UUID CONSTRAINT my_note_customer_fkey REFERENCES fbc_customer (fbc_id) ON DELETE CASCADE)")
      q("INSERT INTO my_note VALUES ($1::text::uuid), ($2::text::uuid)", [book.ours, book.theirs])

      error = assert_raise RollbackRefused, fn -> back() end
      assert error.message =~ "1 of my_note (my_note_customer_fkey)"
      assert q("SELECT count(*) FROM my_note") == [[2]]

      # POSITIVE CONTROL: the note on the organisation's customer keeps nothing, and is kept
      q("DELETE FROM my_note WHERE note_customer = $1::text::uuid", [book.ours])
      back()
      assert q("SELECT note_customer::text FROM my_note") == [[book.theirs]]
    end

    test "is refused while an organisation's row refers to one of the operator's, or the other way round" do
      book = books()
      merged!()
      mixed = subscription("fbs", @org, book.theirs, book.ours_plan, "sub_mixed")
      before = {Scratch.everything(), rows(@tables)}

      error = assert_raise RollbackRefused, fn -> back() end
      assert error.message =~ "1 of fbs_subscription (fbs_subscription_fbs_plan_id_fkey)"
      refute error.message =~ "customer_id_fkey"
      assert {Scratch.everything(), rows(@tables)} == before

      # POSITIVE CONTROL: without that row it runs
      q("DELETE FROM fbs_subscription WHERE fbs_id = $1::text::uuid", [mixed])
      other = subscription("fbs", @operator, book.theirs, nil, "sub_other_way")
      assert_raise RollbackRefused, ~r/1 of fbs_subscription \(fbs_subscription_fbs_customer_id_fkey\)/, fn -> back() end
      q("DELETE FROM fbs_subscription WHERE fbs_id = $1::text::uuid", [other])
      back()
      assert ids("dpp_plan") == [book.ours_plan]
    end
  end

  describe "refused, with nothing changed" do
    test "no operator organisation is configured" do
      books()

      for wrong <- [nil, "the operator"] do
        Application.put_env(:samen_core, :operator_org_id, wrong)
        refused!(["no operator organisation is configured"])
      end

      Application.put_env(:samen_core, :operator_org_id, @operator)
      merged!()
    end

    test "the operator's set has a row or a custom field of another organisation" do
      books()
      stray = customer("dpc", @org)
      field(@org, "dpp_plan", "colour")
      refused!(["dpc_customer is the operator's, and 1 row(s)", "#{stray} of organisation #{@org}", "dpp_plan is the operator's, and 1 custom field(s)", "colour of organisation #{@org}"])

      q("DELETE FROM dpc_customer WHERE dpc_id = $1::text::uuid", [stray])
      q("DELETE FROM tnt_field")
      merged!()
    end

    test "the organisations' set has a row or a custom field of the operator organisation" do
      books()
      stray = customer("fbc", @operator)
      field(@operator, "fbp_plan", "colour")
      refused!(["fbc_customer is the organisations' own, and 1 row(s)", stray, "Give them to an organisation made for them", "fbp_plan is the organisations' own, and 1 custom field(s)"])

      q("DELETE FROM fbc_customer WHERE fbc_id = $1::text::uuid", [stray])
      q("DELETE FROM tnt_field")
      merged!()
    end

    test "a row of each set has the same id, or the same reference of the provider" do
      book = books()
      twin = customer("dpc", @operator, id: book.theirs)
      double = subscription("dps", @operator, book.ours, nil, "sub_theirs")
      # an empty reference is on both sides, and is no shared value
      subscription("dps", @operator, book.ours, nil, nil)
      subscription("fbs", @org, book.theirs, nil, nil)

      refused!([
        "fbc_customer and dpc_customer have 1 row(s) with the same fbc_id",
        "fbs_subscription and dps_subscription have 1 row(s) with the same fbs_provider_subscription_ref",
        "#{book.theirs_subscription} and #{double}"
      ])

      q("DELETE FROM dpc_customer WHERE dpc_id = $1::text::uuid", [twin])
      q("DELETE FROM dps_subscription WHERE dps_id = $1::text::uuid", [double])
      merged!()
    end

    test "a column of the app has two types, or a view reads the operator's table" do
      books()
      q("ALTER TABLE dpc_customer ADD COLUMN dpc_x_size INTEGER")
      q("ALTER TABLE fbc_customer ADD COLUMN fbc_x_size TEXT")
      q("CREATE VIEW my_customers AS SELECT dpc_id FROM dpc_customer")
      refused!(["fbc_customer.fbc_x_size is text, and dpc_customer.dpc_x_size, whose values it would take, is integer", "the view my_customers reads dpc_customer"])

      q("DROP VIEW my_customers")
      q("ALTER TABLE dpc_customer ALTER COLUMN dpc_x_size TYPE TEXT")
      merged!()
    end

    test "a BIGINT takes the values of an INTEGER, and an INTEGER does not take those of a BIGINT" do
      books()
      q("ALTER TABLE dpc_customer ADD COLUMN dpc_x_size BIGINT")
      q("ALTER TABLE fbc_customer ADD COLUMN fbc_x_size INTEGER")
      refused!(["fbc_customer.fbc_x_size is integer, and dpc_customer.dpc_x_size, whose values it would take, is bigint"])

      q("ALTER TABLE dpc_customer ALTER COLUMN dpc_x_size TYPE INTEGER")
      q("ALTER TABLE fbc_customer ALTER COLUMN fbc_x_size TYPE BIGINT")
      merged!()
    end

    test "the operator's tables are missing, or are not the suite's" do
      books()
      q("ALTER TABLE dpc_customer ALTER COLUMN dpc_status SET NOT NULL")
      refused!(["dpc_customer", "dpc_status"])
      q("ALTER TABLE dpc_customer ALTER COLUMN dpc_status DROP NOT NULL")
      merged!()
      back()

      q("DROP TABLE dps_subscription, dpp_plan, dpc_customer")
      assert {:refuse, context, [_, _, _]} = dry_run()
      assert context =~ "Driftwood.Operator (the config says it has a second set of these tables, and none is here)"
      assert_raise AdoptionError, fn -> merge() end
    end

    test "a long list is cut, and the count is the whole" do
      books()
      for _ <- 1..23, do: customer("dpc", @org)
      refused!(["23 row(s)", "and 3 more"])
    end
  end

  describe "a protected value of the operator's customer" do
    setup do
      attrs = %{org_id: @operator, billing_name: "Acme Freight", billing_email: "books@acme.test"}
      ours = Driftwood.Operator.Customer |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
      merged!()
      %{id: ours.id, row: Book.Customer |> Ash.get!(ours.id, authorize?: false) |> Ash.load!([:billing_name, :billing_email], authorize?: false)}
    end

    test "reads clear on the tenant plane and masked on the operator plane, and the table holds a token", %{id: id, row: row} do
      tenant = resolve_on_plane(row, Book.Customer, :tenant, repo: repo())
      operator = resolve_on_plane(row, Book.Customer, :operator, repo: repo())
      assert_plane_clear!(tenant.billing_name, "Acme Freight")
      assert_leak_detected!(inspect(tenant.billing_email), "books@acme.test")
      assert_plane_masked!(operator.billing_name, "Acme Freight")
      assert_plane_masked!(operator.billing_email, "books@acme.test")

      assert [[name]] = q("SELECT pii_fbc_billing_name FROM fbc_customer WHERE fbc_id = $1::text::uuid", [id])
      Samen.VaultTokenAssert.assert_vault_token(name)
    end

    test "dies with an erasure of the customer, and stays dead on the way back", %{id: id, row: row} do
      # POSITIVE CONTROL: before it, the name is read
      assert inspect(resolve_on_plane(row, Book.Customer, :tenant, repo: repo()).billing_name) =~ "Acme Freight"
      assert {:ok, _} = Samen.Erasure.shred(id, repo: repo(), specs: [])
      refute inspect(resolve_on_plane(row, Book.Customer, :tenant, repo: repo())) =~ "Acme Freight"

      back()
      former = Driftwood.Operator.Customer |> Ash.get!(id, authorize?: false) |> Ash.load!([:billing_name], authorize?: false)
      refute inspect(resolve_on_plane(former, Driftwood.Operator.Customer, :tenant, repo: repo())) =~ "Acme Freight"
    end
  end
end
