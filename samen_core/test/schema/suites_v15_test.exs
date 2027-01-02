defmodule Samen.Schema.SuitesV15Test do
  @moduledoc """
  Step V15 of the `samen` schema, against a scratch database: the address a person asked to sign in with, since when an organization is suspended, the
  tables of the suite Support for the notes about an account and for feedback, and in Billing the items of a subscription and the dunning cases.

    * an app that lists none of Identity, Support and Billing does not need the step; one that does, does not start without it;
    * a new app and an app that ran the steps before it get the same columns, with their catalog rows, and nothing else changes;
    * the added tables are what the committed snapshot says, in an app that lists their suite, also when it lists it later, and the step that made
      the suite, its shape and its record stay as they were;
    * a column that is there already is taken when it has the type and may be empty, and refused otherwise, with nothing changed;
    * the way back removes what the step made, and leaves a column it found.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Introspect, Snapshot, Status, SuiteMove, V05, V15, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Billing, Identity, Support}
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites

  @version 15
  @before 20_301_401_000_000
  @step 20_301_402_000_000
  @step_again 20_301_403_000_000

  alias __MODULE__.{Before, Step, StepAgain, UpToTheStep}

  # The schema up to this step: what an app needs is asked of it, whatever a later step adds.
  defmodule UpToTheStep do
    use Samen.Schema.Component, id: "samen", steps: Enum.take_while(Samen.Schema.steps(), &(&1 != V15)) ++ [V15]
  end

  defmodule Before do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 14, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      def up, do: Samen.Schema.up(__MODULE__, version: 15, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: 14, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v15")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp back, do: Ecto.Migrator.run(repo(), [{@before, Before}, {@step, Step}], :down, step: 1, log: false, migration_lock: false)
  defp report, do: Status.dry_run(repo(), component: UpToTheStep, app_role: Scratch.role())
  defp groups, do: q("SELECT sch_groups FROM samen_schema_version WHERE sch_component = 'samen'") |> hd() |> hd()
  defp columns, do: q("SELECT table_name::text, column_name::text, data_type::text, is_nullable::text FROM information_schema.columns WHERE table_schema = 'public' ORDER BY 1, 2")
  defp ours, do: Enum.filter(columns(), fn [_, column | _] -> column =~ ~r/^(usr_new_email|ido_suspended_at|bsb_subscription_items)$/ end)
  defp catalog, do: q("SELECT fld_table_name, fld_column_name FROM fld_field WHERE fld_column_name ~ '_(new_email|suspended_at|subscription_items)$' ORDER BY 1")

  @org ["ido_org", "ido_suspended_at", "timestamp without time zone", "YES"]
  @person ["usr_user", "usr_new_email", "text", "YES"]

  # a database whose suites were moved by the steps before this one, as an app has it that ran them with the release before
  defp to_before(suites) do
    MovedSuites.run!(suites)
    migrate([{@before, Before}])
    q("DELETE FROM fld_field WHERE fld_column_name ~ '_(new_email|suspended_at|subscription_items)$'")
    assert {catalog(), ours()} == {[], []}
  end

  test "an app that lists none of the suites does not need the step; one that does, does not start without it" do
    MovedSuites.run!([Approvals])
    assert UpToTheStep.current_version() < @version

    for suite <- [Identity, Support, Billing] do
      Scratch.reset!()
      MovedSuites.run!([suite])
      assert UpToTheStep.current_version() == @version
      migrate([{@before, Before}])
      assert {:error, {:behind, %{need: @version}} = reason} = Status.check(repo(), component: UpToTheStep)
      assert Status.describe(reason) =~ ~r{docs/upgrade/from-v0\.9\.0\.md [^)]*step D104}
      migrate([{@step, Step}])
      assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: UpToTheStep)
    end
  end

  test "the step adds the two columns with their catalog rows and changes nothing else; a second run changes nothing" do
    to_before([Identity])
    before = columns()
    recorded = groups()
    assert [%{group: :new_address_of_person, action: :converge}, %{group: :suspension_of_organization, action: :converge, details: [detail]}] = report().groups
    assert detail =~ "ido_suspended_at"

    migrate([{@step, Step}])
    assert columns() -- before == [@org, @person]
    assert before -- columns() == []
    assert catalog() == [["ido_org", "ido_suspended_at"], ["usr_user", "usr_new_email"]]
    assert groups() == Map.merge(recorded, %{"new_address_of_person" => "created", "suspension_of_organization" => "created"})
    assert report().groups == []

    built = Scratch.everything()
    migrate([{@step_again, StepAgain}])
    assert Scratch.everything() == built

    # the way back leaves the database as the steps before made it
    Scratch.migrate(repo(), [{@step_again, StepAgain}], :down)
    assert columns() == before
    assert catalog() == []
    assert groups() == recorded
    assert Samen.Schema.installed(repo()) == 14
  end

  @notes "qar_account_note"
  @feedback "qas_feedback"
  @dunning "qat_dunning_case"
  @added [account_note_of_operator: {Support, Support.AccountNote, @notes}, feedback_to_operator: {Support, Support.Feedback, @feedback}, dunning_case_of_provider: {Billing, Billing.DunningCase, @dunning}]

  test "the added tables equal the committed snapshot (priv/samen/schema/v15.json), and hold every field with an index for their pages" do
    suites = @added |> Enum.map(fn {_group, {suite, _module, _table}} -> suite end) |> Enum.uniq()
    MovedSuites.run!(suites)
    migrate([{@step, Step}])
    assert V15.tables() == for({_group, {_suite, _module, table}} <- @added, do: table)

    shapes = for {group, {suite, _module, table}} <- @added, do: {group, suite, Introspect.snapshot(repo(), [table], app_role: Scratch.role())}
    built = for {group, suite, shape} <- shapes, into: %{}, do: {to_string(group), by_role(shape, suite)}

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1", do: File.write!(Path.expand("../../priv/samen/schema/v15.json", __DIR__), Snapshot.encode(built))

    assert built == Snapshot.load!(15)
    for {group, suite, shape} <- shapes, do: assert(SuiteMove.render(V15.shape(group), Names.prefixes(suite)) == shape)

    for {group, {suite, module, name}} <- @added do
      table = Introspect.table(repo(), name)
      assert table["columns"] |> Map.keys() |> Enum.sort() == module |> Samen.Catalog.fields() |> Enum.map(& &1.column_name) |> Enum.sort()
      assert {:ok, spec} = Samen.Indexing.spec(module)
      assert Map.has_key?(table["indexes"], spec.name), spec.name
      for index <- V15.indexes(group), do: assert(index.name |> SuiteMove.render(Names.prefixes(suite)) |> byte_size() <= 63)
    end
  end

  test "an app that has Support gets the two tables; the suite's own tables and its record stay" do
    MovedSuites.run!([Support])
    migrate([{@before, Before}])
    for table <- [@notes, @feedback], do: refute(table in SuiteMove.tables(Support))
    own = Introspect.snapshot(repo(), SuiteMove.tables(Support), app_role: Scratch.role())
    assert Enum.sort(Map.keys(own)) == V05.shape(:support) |> SuiteMove.render(Names.prefixes(Support)) |> Map.keys() |> Enum.sort()
    before = columns()
    record = Version.names(repo(), "samen")
    assert [%{group: :account_note_of_operator, action: :create}, %{group: :feedback_to_operator, action: :create}] = report().groups

    migrate([{@step, Step}])
    assert (columns() -- before) |> Enum.map(&hd/1) |> Enum.uniq() == [@notes, @feedback]
    assert before -- columns() == []
    assert Introspect.snapshot(repo(), SuiteMove.tables(Support), app_role: Scratch.role()) == own
    assert %{"account_note_of_operator" => "created", "feedback_to_operator" => "created", "support" => "created"} = groups()
    added = %{inspect(Support.AccountNote) => %{"prefixes" => %{"account_note" => "qar"}}, inspect(Support.Feedback) => %{"prefixes" => %{"feedback" => "qas"}}}
    assert Version.names(repo(), "samen") == Map.merge(record, added)
    assert Names.check(repo(), "samen") == :ok

    # a record that names another table is a disagreement, as it is for the suite's own names
    q(~s|UPDATE samen_schema_version SET sch_names = jsonb_set(sch_names, ARRAY[$1, 'prefixes', 'account_note'], '"qzz"')|, [inspect(Support.AccountNote)])
    assert {:error, {:names, %{problems: [problem]}}} = Names.check(repo(), "samen")
    assert problem =~ ~s(account_note: the build has "qar", the database recorded "qzz")

    back()
    assert columns() == before
    assert Version.names(repo(), "samen") == record
    assert q("SELECT count(*) FROM tam_table WHERE tam_table_name = ANY($1)", [[@notes, @feedback]]) == [[0]]
  end

  test "the way back refuses to drop notes that were written" do
    refuses_to_drop(@notes, "qar_account_org_id, qar_author_id, qar_org_id, qar_inserted_at, qar_updated_at", "x, x, x, now(), now()")
  end

  test "the way back refuses to drop feedback that was written" do
    refuses_to_drop(@feedback, "qas_author_id, qas_org_id, qas_source, qas_kind, qas_inserted_at, qas_updated_at", "x, x, 'person', 'idea', now(), now()")
  end

  test "the way back refuses to drop dunning cases that were written" do
    refuses_to_drop(@dunning, "qat_provider_invoice_ref, qat_org_id, qat_inserted_at, qat_updated_at", "'in_1', x, now(), now()")
  end

  @items ["bsb_subscription", "bsb_subscription_items", "jsonb", "YES"]

  test "an app that has Billing gets the items of a subscription and the table of the dunning cases; the way back takes both" do
    to_before([Billing])
    before = columns()
    record = Version.names(repo(), "samen")
    assert [%{group: :items_of_subscription, action: :converge}, %{group: :dunning_case_of_provider, action: :create}] = report().groups

    migrate([{@step, Step}])
    assert Enum.reject(columns() -- before, &(hd(&1) == @dunning)) == [@items]
    assert before -- columns() == []
    assert catalog() == [["bsb_subscription", "bsb_subscription_items"]]
    assert %{"items_of_subscription" => "created", "dunning_case_of_provider" => "created", "billing" => "created"} = groups()
    assert Version.names(repo(), "samen") == Map.put(record, inspect(Billing.DunningCase), %{"prefixes" => %{"dunning_case" => "qat"}})
    assert Names.check(repo(), "samen") == :ok
    q("INSERT INTO qat_dunning_case (qat_provider_invoice_ref, qat_org_id, qat_inserted_at, qat_updated_at) SELECT 'in_1', gen_random_uuid(), now(), now()")
    assert_raise Postgrex.Error, ~r/unique_invoice/, fn -> q("INSERT INTO qat_dunning_case (qat_provider_invoice_ref, qat_org_id, qat_inserted_at, qat_updated_at) SELECT 'in_1', qat_org_id, now(), now() FROM qat_dunning_case") end

    q("DELETE FROM qat_dunning_case")
    back()
    assert columns() == before
    assert {catalog(), Version.names(repo(), "samen")} == {[], record}
  end

  defp refuses_to_drop(table, columns, values) do
    MovedSuites.run!([Support, Identity, Billing])
    migrate([{@before, Before}, {@step, Step}])
    q("INSERT INTO #{table} (#{columns}) SELECT #{values} FROM (SELECT gen_random_uuid() AS x) one")
    before = Scratch.everything()
    assert_raise Samen.Schema.RollbackRefused, ~r/#{table}/, fn -> back() end
    assert Scratch.everything() == before
  end

  defp by_role(shape, suite) do
    prefixes = Names.prefixes(suite)
    any = prefixes |> Map.values() |> Enum.join("|")
    roles = Map.new(prefixes, fn {role, prefix} -> {prefix, "{#{role}}"} end)
    json = shape |> Jason.encode!() |> then(&Regex.replace(~r/(?<![a-z])(pii_)?(#{any})(?=_)/, &1, fn _, pii, prefix -> pii <> roles[prefix] end))
    Jason.decode!(json)
  end

  test "a suite listed later gets its part from another delegate of the same version, and the way back takes it away" do
    MovedSuites.run!([Approvals])
    migrate([{@step, Step}])
    assert ours() == []
    MovedSuites.run!([Approvals, Identity])
    migrate([{@step_again, StepAgain}])
    assert ours() == [@org, @person]
    without = columns()
    MovedSuites.run!([Approvals, Identity, Support])
    migrate([{@step_again + 1, StepAgain}])
    assert (columns() -- without) |> Enum.map(&hd/1) |> Enum.uniq() |> Enum.sort() == Enum.sort([@notes, @feedback | SuiteMove.tables(Support)])
    Scratch.migrate(repo(), [{@step_again + 1, StepAgain}], :down)
    assert Enum.filter(columns(), &(hd(&1) in [@notes, @feedback])) == []
  end

  test "a column that is there already is taken as it is, and the way back leaves it with what it holds" do
    to_before([Identity])
    q("ALTER TABLE ido_org ADD COLUMN ido_suspended_at TIMESTAMP(0)")
    q("INSERT INTO ido_org (ido_name, ido_suspended_at, ido_inserted_at, ido_updated_at) VALUES ('w', '2031-01-01', now(), now())")
    migrate([{@step, Step}])
    assert %{"suspension_of_organization" => "adopted", "new_address_of_person" => "created"} = groups()
    assert catalog() == [["ido_org", "ido_suspended_at"], ["usr_user", "usr_new_email"]]

    back()
    assert q("SELECT ido_suspended_at::text FROM ido_org") == [["2031-01-01 00:00:00"]]
    assert ours() == [@org]
  end

  test "a column of another kind under the name is refused, and nothing changes" do
    for {table, definition} <- [{"usr_user", "usr_new_email INTEGER"}, {"usr_user", "usr_new_email TEXT NOT NULL DEFAULT 'x'"}, {"ido_org", "ido_suspended_at DATE"}] do
      Scratch.reset!()
      to_before([Identity])
      q("ALTER TABLE #{table} ADD COLUMN #{definition}")
      before = Scratch.everything()
      error = assert_raise AdoptionError, fn -> migrate([{@step, Step}]) end
      assert error.message =~ hd(String.split(definition))
      assert Scratch.everything() == before
      assert report().refuses?
    end
  end

  test "the step holds no table name of any app" do
    refute File.read!(V15.module_info(:compile)[:source]) =~ ~r/(?<![a-z{])(usr|ido|bsb|qar|qas|qat)_/
  end
end
