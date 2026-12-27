defmodule Samen.Schema.SuiteMoveTest do
  @moduledoc """
  A deployed app moves its own Approvals and Primitives into the framework's suites (`Samen.Schema.SuiteMove`, ADR-058), against a
  database built from the migrations a generated app had at the time of ADR-048 (`test/fixtures/old_app_migrations`) and stamped
  at version 1. The suites under test are `SamenCore.Support.MovedSuites`, compiled with that app's names; the step is V02's own.

  Every refusal changes nothing, and has the same database, put right, as its positive control.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Status, SuiteMove, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites

  @old_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @v1 20_300_901_000_000
  @v2 20_300_902_000_000
  @org "11111111-1111-1111-1111-111111111111"
  @other_org "22222222-2222-2222-2222-222222222222"

  # V02, for the two suites compiled with the old app's names
  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.{SuiteMove, V02}

    @suites [approvals: SamenCore.Support.MovedSuites.Approvals, primitives: SamenCore.Support.MovedSuites.Primitives]

    defdelegate create_sql(group), to: V02
    defdelegate indexes(group), to: V02
    defdelegate shape(group), to: V02

    def suites, do: @suites
    def tables, do: Enum.flat_map(@suites, fn {_, suite} -> SuiteMove.tables(suite) end)
    def meta, do: V02.meta()
    def up(ctx), do: SuiteMove.up(ctx, @suites, __MODULE__)
    def down(ctx), do: SuiteMove.down(ctx, @suites)
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.SuiteMoveTest.Step]
  end

  defmodule One do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Two do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  # the module a deployed app has today: the scope mounted under the app's own namespace, on the abbrevs the registry gives it
  defmodule Elixir.Driftwood.Primitives do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Primitives,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.Primitives,
      abbrevs: %{notification: "fnt", notification_preference: "fnp", file: "ffl", search_index: "fsh", webhook: "fwh", feature_flag: "fff"}
  end

  setup_all do
    Scratch.start_all!("move")
    :ok
  end

  setup do
    MovedSuites.run!([MovedSuites.Approvals, MovedSuites.Primitives])
    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @old_migrations)
    # the old migrations ran in the old release: the catalog names the app's own modules
    for {_, suite} <- Step.suites(), module <- Ash.Domain.Info.resources(suite) do
      [_, former] = Names.names_of(module)
      q("UPDATE tam_table SET tam_resource = $1 WHERE tam_resource = $2", [former, inspect(module)])
    end

    Scratch.migrate(repo(), [{@v1, One}])
    :ok
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp move, do: Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}])
  defp stamp, do: q("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'")
  defp rows, do: Map.new(Step.tables(), &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY 1")})
  defp indexes(shape), do: for({table, %{"indexes" => indexes}} <- shape, {name, _} <- indexes, do: {table, name})
  defp resources, do: q("SELECT tam_table_name, tam_resource FROM tam_table WHERE tam_table_name = ANY($1) ORDER BY 1", [Step.tables()])

  defp plan(group) do
    ctx = %Samen.Schema.Ctx{
      repo: repo(), caller: __MODULE__, component: "samen", version: 2, app_role: Scratch.role(), existing: Samen.Schema.Introspect.table_names(repo())
    }

    SuiteMove.plan(ctx, {group, Step.suites()[group]}, Step)
  end

  defp flag(name, org \\ @org),
    do: q("INSERT INTO fff_feature_flag (fff_name, fff_org_id, fff_inserted_at, fff_updated_at) VALUES ($1, $2::text::uuid, now(), now())", [name, org])

  defp file(name),
    do: q("INSERT INTO ffl_file (ffl_filename, ffl_storage_key, ffl_org_id, ffl_inserted_at, ffl_updated_at) VALUES ($1, 'k', $2::text::uuid, now(), now())", [name, @org])

  # the move is refused, the message holds each of `parts`, and the database is as it was
  defp refused!(parts) do
    before = Scratch.everything()
    row = q("SELECT to_jsonb(s) FROM samen_schema_version s")
    # the dry run says it before anything runs
    assert Enum.any?(Keyword.keys(Step.suites()), &match?({:refuse, _, _}, plan(&1)))

    error = assert_raise AdoptionError, fn -> move() end
    for part <- parts, do: assert(error.message =~ part, "the message lacks #{inspect(part)}:\n#{error.message}")

    assert Scratch.everything() == before
    assert q("SELECT to_jsonb(s) FROM samen_schema_version s") == row
    error
  end

  test "a database from the old migrations is adopted: its rows are unchanged, and only missing lookup indexes are added" do
    flag("beta")
    file("a.pdf")

    q(
      "INSERT INTO fnt_notification (fnt_recipient_id, fnt_event_type, pii_fnt_rendered_body, fnt_org_id, fnt_inserted_at, fnt_updated_at) VALUES (gen_random_uuid(), 'invoice.created', 'token', $1::text::uuid, now(), now())",
      [@org]
    )

    q("INSERT INTO fap_approval (fap_kind, fap_subject_ref, fap_requested_by, fap_inserted_at, fap_updated_at) VALUES ('pii_reveal', 's', 'r', now(), now())")
    schema = Scratch.everything()
    rows = rows()
    assert {:converge, %{name: "without_lookup_indexes"}, _, _} = plan(:primitives)

    move()

    assert stamp() == [[2]]
    assert rows() == rows
    after_ = Scratch.everything()
    without = fn shape -> Map.new(Map.delete(shape, "samen_schema_version"), fn {table, shape} -> {table, Map.delete(shape, "indexes")} end) end
    assert without.(after_) == without.(schema)
    assert indexes(schema) -- indexes(after_) == []

    assert Enum.sort(indexes(after_) -- indexes(schema)) == [
             {"fap_approval", "fap_approval_org_id_idx"},
             {"fff_feature_flag", "fff_feature_flag_name_org_idx"},
             {"fff_feature_flag", "fff_feature_flag_org_name_id_idx"},
             {"ffl_file", "ffl_file_org_inserted_at_id_idx"},
             {"ffl_file", "ffl_file_status_org_idx"},
             {"fnp_notification_preference", "fnp_notification_preference_org_id_idx"},
             {"fnt_notification", "fnt_notification_org_inserted_at_id_idx"},
             {"fsh_search_index", "fsh_search_index_org_id_idx"},
             {"fsh_search_index", "fsh_search_index_unique_idx"},
             {"fwh_webhook", "fwh_webhook_org_id_idx"},
             {"fwh_webhook", "fwh_webhook_status_org_idx"}
           ]

    assert %{"approvals" => "adopted", "primitives" => "adopted"} = Version.groups(repo(), "samen")
    assert Version.names(repo(), "samen")["SamenCore.Support.MovedSuites.Primitives"]["adopted_from"] == "Driftwood.Primitives"
    for [table, resource] <- resources(), do: assert(resource =~ "SamenCore.Support.MovedSuites.", table)
    assert {:ok, %{have: 2, need: 2}} = Status.check(repo(), component: Moved)

    # nothing is left to do: the tables are what the step expects, exactly
    assert {:adopt, _} = plan(:primitives)
    assert {:adopt, _} = plan(:approvals)
  end

  test "the app's former module and the suite's read and write the same row, before and after the move" do
    alias Driftwood.Primitives.FeatureFlag, as: Former
    alias MovedSuites.Primitives.FeatureFlag, as: Moved

    before = SamenCore.TestRepo.get_dynamic_repo()
    SamenCore.TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))
    on_exit(fn -> SamenCore.TestRepo.put_dynamic_repo(before) end)

    row = fn flag -> Map.take(flag, [:id, :name, :enabled, :stage, :rollout_pct, :metadata, :target_rules, :archived_at]) end
    create = fn module, name -> module |> Ash.Changeset.for_create(:create, %{name: name, org_id: @org}) |> Ash.create!(authorize?: false) end

    old = create.(Former, "before")
    move()
    assert row.(Ash.get!(Moved, old.id, authorize?: false)) == row.(old)

    # the release before the move still runs on the moved tables
    new = create.(Moved, "after")
    assert row.(Ash.get!(Former, new.id, authorize?: false)) == row.(new)
    assert_raise Ash.Error.Unknown, ~r/fff_feature_flag_name_org_idx/, fn -> create.(Former, "after") end

    for {role, _} <- MovedSuites.Primitives.__samen_suite__().prefixes do
      columns = fn namespace -> namespace |> Names.resource_module(role) |> Samen.Catalog.fields() |> Enum.map(& &1.column_name) |> Enum.sort() end
      assert columns.(Driftwood.Primitives) == columns.(MovedSuites.Primitives)
    end
  end

  test "rolling back keeps every table, row and index, and gives the version row and the catalog their former values" do
    flag("beta")
    row = q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
    resources = resources()

    move()
    moved = Map.delete(Scratch.everything(), "samen_schema_version")
    refute resources() == resources
    Ecto.Migrator.run(repo(), [{@v1, One}, {@v2, Two}], :down, step: 1, log: false, migration_lock: false)

    assert Map.delete(Scratch.everything(), "samen_schema_version") == moved
    assert q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s") == row
    assert resources() == resources
    assert [["beta"]] = q("SELECT fff_name FROM fff_feature_flag")
  end

  test "duplicate flag names: the move refuses and lists them; it deletes nothing" do
    flag("beta")
    flag("beta")
    flag("gamma")
    flag("beta", @other_org)

    refused!(["fff_feature_flag_name_org_idx cannot be built", "2 rows with beta, #{@org}", "no row is deleted"])
    |> then(fn error -> refute(error.message =~ "gamma" or error.message =~ @other_org) end)

    assert {:refuse, _, [%{kind: :duplicates}]} = plan(:primitives)

    # POSITIVE CONTROL: one of the two gets another name
    q("UPDATE fff_feature_flag SET fff_name = 'beta-old' WHERE ctid = (SELECT max(ctid) FROM fff_feature_flag WHERE fff_name = 'beta' AND fff_org_id = $1::text::uuid)", [@org])
    move()
    assert stamp() == [[2]]
    assert [[4]] = q("SELECT count(*) FROM fff_feature_flag")
  end

  test "many duplicates: the first twenty are listed and the rest counted" do
    for n <- 1..23, _ <- 1..2, do: flag("flag-#{String.pad_leading(to_string(n), 2, "0")}")
    error = refused!(["2 rows with flag-20,", "and 3 more"])
    refute error.message =~ "flag-21"
  end

  # {label, change, the change back, what the message says}
  @alterations [
    {"a column that is gone", "ALTER TABLE fwh_webhook RENAME COLUMN fwh_label TO fwh_name", "ALTER TABLE fwh_webhook RENAME COLUMN fwh_name TO fwh_label",
     ["fwh_webhook column fwh_label", ":absent"]},
    {"another type", "ALTER TABLE ffl_file ALTER COLUMN ffl_size_bytes TYPE numeric", "ALTER TABLE ffl_file ALTER COLUMN ffl_size_bytes TYPE integer",
     ["ffl_file column ffl_size_bytes", "numeric"]},
    {"a dropped NOT NULL", "ALTER TABLE fnt_notification ALTER COLUMN fnt_org_id DROP NOT NULL", "ALTER TABLE fnt_notification ALTER COLUMN fnt_org_id SET NOT NULL",
     ["fnt_notification column fnt_org_id"]},
    {"no check of the two parties", "ALTER TABLE fap_approval DROP CONSTRAINT fap_distinct_party",
     "ALTER TABLE fap_approval ADD CONSTRAINT fap_distinct_party CHECK ((fap_decided_by IS NULL OR fap_decided_by <> fap_requested_by) AND (fap_state NOT IN ('approved', 'rejected') OR fap_decided_by IS NOT NULL))",
     ["fap_approval constraint fap_distinct_party"]},
    {"another index under a lookup index's name", "CREATE INDEX ffl_file_status_org_idx ON ffl_file (ffl_org_id)", "DROP INDEX ffl_file_status_org_idx",
     ["ffl_file index ffl_file_status_org_idx"]},
    {"a rule on the table", "CREATE RULE drop_flags AS ON INSERT TO fff_feature_flag DO INSTEAD NOTHING", "DROP RULE drop_flags ON fff_feature_flag",
     ["fff_feature_flag rule drop_flags"]},
    {"a missing table", "ALTER TABLE fsh_search_index RENAME TO fsh_search_index_old", "ALTER TABLE fsh_search_index_old RENAME TO fsh_search_index",
     ["only some of these tables exist", "table fsh_search_index"]}
  ]

  for {label, alter, restore, parts} <- @alterations do
    test "a table altered by hand is refused: #{label}" do
      q(unquote(alter))
      refused!(unquote(parts))
      q(unquote(restore))
      move()
      assert stamp() == [[2]]
    end
  end

  test "a missing index that is no lookup index is refused: it is what keeps one pending approval" do
    q("DROP INDEX fap_approval_pending_global_idx")
    refused!(["fap_approval index fap_approval_pending_global_idx"])
    q("CREATE UNIQUE INDEX fap_approval_pending_global_idx ON fap_approval (fap_kind, fap_subject_ref) WHERE fap_state = 'pending' AND fap_org_id IS NULL")
    move()
    assert stamp() == [[2]]
  end

  test "a map whose former tables are not there is refused: the step creates no empty table beside the app's rows" do
    q("ALTER TABLE fap_approval RENAME TO mine")
    refused!(["came from Driftwood.Approvals, and none is here", "table fap_approval"])
    q("ALTER TABLE mine RENAME TO fap_approval")
    move()
    assert stamp() == [[2]]
  end

  describe "what the app added to the tables itself" do
    @own [
      "CREATE INDEX ffl_file_by_type ON ffl_file (ffl_content_type)",
      "ALTER TABLE ffl_file ADD COLUMN ffl_note text",
      "CREATE FUNCTION ffl_touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$",
      "CREATE TRIGGER ffl_touch_trg BEFORE INSERT ON ffl_file FOR EACH ROW EXECUTE FUNCTION ffl_touch()"
    ]
    @names ["ffl_file_by_type", "ffl_note", "ffl_touch_trg"]

    defp declare(extras) do
      Application.put_env(:samen_core, :schema_extras, extras)
      on_exit(fn -> Application.delete_env(:samen_core, :schema_extras) end)
    end

    test "is refused until the app declares it, then listed and left alone" do
      for sql <- @own, do: q(sql)
      refused!(@names)

      # declared for another table, it is declared for no one
      declare(%{"fwh_webhook" => @names})
      refused!(@names)

      declare(%{"ffl_file" => @names})
      assert {:converge, _, _, notes} = plan(:primitives)
      for name <- @names, do: assert(Enum.any?(notes, &(&1 =~ "the app's own" and &1 =~ name and &1 =~ "left alone")), name)

      move()
      file = Scratch.everything()["ffl_file"]
      assert Map.has_key?(file["indexes"], "ffl_file_by_type")
      assert Map.has_key?(file["triggers"], "ffl_touch_trg")
      assert Map.has_key?(file["columns"], "ffl_note")
    end

    test "stays refused, declared or not, when a write of the framework could fail on it" do
      q("CREATE UNIQUE INDEX ffl_one_name ON ffl_file (ffl_filename)")
      q("ALTER TABLE ffl_file ADD COLUMN ffl_must text NOT NULL")
      q("ALTER TABLE ffl_file ADD CONSTRAINT ffl_small CHECK (ffl_size_bytes < 10)")
      q("ALTER TABLE ffl_file ADD COLUMN ffl_filled text NOT NULL DEFAULT 'x'")
      declare(%{"ffl_file" => ["ffl_one_name", "ffl_must", "ffl_small", "ffl_filled"]})

      error = refused!(["ffl_one_name", "ffl_must", "ffl_small"])
      refute error.message =~ "ffl_filled"

      for sql <- ["DROP INDEX ffl_one_name", "ALTER TABLE ffl_file DROP COLUMN ffl_must", "ALTER TABLE ffl_file DROP CONSTRAINT ffl_small"], do: q(sql)
      move()
      assert stamp() == [[2]]
    end

    test "a declared name that the framework uses is still compared" do
      q("ALTER TABLE ffl_file ALTER COLUMN ffl_metadata DROP DEFAULT")
      declare(%{"ffl_file" => ["ffl_metadata"]})
      refused!(["ffl_file column ffl_metadata"])
    end
  end

  describe "building an index on a live table" do
    test "a table above the row limit is refused with the statement to run first; the next run finds the index" do
      Application.put_env(:samen_core, :schema_index_row_limit, 2)
      on_exit(fn -> Application.delete_env(:samen_core, :schema_index_row_limit) end)
      for n <- 1..3, do: file("#{n}.pdf")

      statement = "CREATE INDEX CONCURRENTLY IF NOT EXISTS ffl_file_status_org_idx ON ffl_file (ffl_status, ffl_org_id);"
      error = refused!(["ffl_file has more than 2 rows", statement])

      for [sql] <- Regex.scan(~r/CREATE INDEX CONCURRENTLY [^;]+/, error.message), do: q(sql)
      move()
      assert stamp() == [[2]]
    end

    test "POSITIVE CONTROL: a table at the limit is built inside the migration" do
      Application.put_env(:samen_core, :schema_index_row_limit, 2)
      on_exit(fn -> Application.delete_env(:samen_core, :schema_index_row_limit) end)
      for n <- 1..2, do: file("#{n}.pdf")
      move()
      assert stamp() == [[2]]
    end

    test "an index a failed CONCURRENTLY build left invalid is refused by name" do
      flag("beta")
      flag("beta")
      build = "CREATE UNIQUE INDEX CONCURRENTLY fff_feature_flag_name_org_idx ON fff_feature_flag (fff_name, fff_org_id)"
      assert_raise Postgrex.Error, fn -> q(build) end
      q("DELETE FROM fff_feature_flag")

      refused!(["fff_feature_flag: the index fff_feature_flag_name_org_idx is INVALID"])
      q("DROP INDEX fff_feature_flag_name_org_idx")
      q(build)
      move()
      assert stamp() == [[2]]
    end

    test "a lock that is not free in 5 seconds fails the move, and nothing is changed" do
      test = self()

      holder =
        Task.async(fn ->
          repo().transaction(fn ->
            q("LOCK TABLE ffl_file IN ROW EXCLUSIVE MODE")
            send(test, :locked)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :locked, 5_000
      before = Scratch.everything()
      error = assert_raise Postgrex.Error, fn -> move() end
      assert error.postgres.code == :lock_not_available
      send(holder.pid, :release)
      Task.await(holder)

      assert Scratch.everything() == before
      move()
      assert stamp() == [[2]]
    end
  end

  test "a role in a template is replaced exactly: an abbrev that is a word elsewhere in the text changes nothing else" do
    assert SuiteMove.render("{file}_file_{file}_key, key_word {other}", %{file: "key"}) == "key_file_key_key, key_word {other}"
    assert SuiteMove.render(%{"{file}_a" => ["{file}", 1, nil, true]}, %{file: "abc"}) == %{"abc_a" => ["abc", 1, nil, true]}
  end
end
