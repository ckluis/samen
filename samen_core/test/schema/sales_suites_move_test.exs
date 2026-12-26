defmodule Samen.Schema.SalesSuitesMoveTest do
  @moduledoc """
  A deployed app moves its own Crm, SalesOps, Marketing, Outreach and Mailbox into the framework's suites (`Samen.Schema.V07`, ADR-058),
  against a database built from the migrations driftwood and the test host of samen_web had (`test/fixtures/old_app_sales`), stamped at
  version 1. The suites under test are those of `SamenCore.Support.MovedSuites`, compiled with those apps' names; the step is V07's own.

  Rows written by the app's own modules mean the same afterwards, and so does what the app wrote for later: a job in the queue and the
  link in an email that was sent. Both releases read both.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  alias Samen.Marketing.Unsubscribe
  alias Samen.Schema.{Status, SuiteMove, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.Marketing.SendWorker
  alias Samen.Suite.Names
  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.MarketingEmailFixture, as: EmailFixture
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.{Crm, Mailbox, Marketing, Outreach, SalesOps}
  alias SamenCore.TestRepo

  @app_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @sales Path.expand("../fixtures/old_app_sales", __DIR__)
  @v1 20_300_911_000_000
  @v2 20_300_912_000_000

  # V07, for the suites compiled with the old apps' names
  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.{SuiteMove, V07}

    @suites [
      crm: SamenCore.Support.MovedSuites.Crm,
      sales_ops: SamenCore.Support.MovedSuites.SalesOps,
      marketing: SamenCore.Support.MovedSuites.Marketing,
      outreach: SamenCore.Support.MovedSuites.Outreach,
      mailbox: SamenCore.Support.MovedSuites.Mailbox
    ]

    defdelegate create_sql(group), to: V07
    defdelegate indexes(group), to: V07
    defdelegate shape(group), to: V07

    def suites, do: @suites
    def tables, do: Enum.flat_map(@suites, fn {_, suite} -> SuiteMove.tables(suite) end)
    def meta, do: V07.meta()
    def up(ctx), do: SuiteMove.up(ctx, @suites, __MODULE__)
    def down(ctx), do: SuiteMove.down(ctx, @suites)
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.SalesSuitesMoveTest.Step]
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

  # The modules the deployed app has today. Its Outreach is not here: the workers of a sequence keep its name, so the two cannot be in one
  # build.
  defmodule Elixir.Driftwood.Crm do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Crm,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.Crm,
      abbrevs: %{company: "fcm", person: "fpr", pipeline: "fpp", opportunity: "fop", attachment: "fat"}
  end

  defmodule Elixir.Driftwood.SalesOps do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.SalesOps,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.SalesOps,
      person_mod: Driftwood.Crm.Person,
      opportunity_mod: Driftwood.Crm.Opportunity,
      company_mod: Driftwood.Crm.Company,
      abbrevs: %{vendor: "dvs", lead: "dls"}
  end

  defmodule Elixir.Driftwood.Marketing do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Marketing,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.Marketing,
      abbrevs: %{campaign: "fmc", segment: "fmg", subscriber: "fms", template: "fmt", send: "fmn", email_event: "fme", suppression: "fmp", consent_event: "fmv"}
  end

  defmodule Elixir.Samen.WebTest.Mailbox do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Mailbox,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Samen.WebTest.Mailbox,
      abbrevs: %{connection: "mwc", mail_message: "wmm"}
  end

  @suites [Crm, SalesOps, Marketing, Outreach, Mailbox]

  @stopped_addresses 20_300_799_000_000

  defmodule StoppedAddresses do
    use Ecto.Migration
    def up, do: Samen.Delivery.DeliverabilityMigration.up_stopped_address()
    def down, do: Samen.Delivery.DeliverabilityMigration.down_stopped_address()
  end

  setup_all do
    Scratch.start_all!("sales")
    :ok
  end

  setup do
    MovedSuites.run!(@suites)
    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @app_migrations, :up, to_exclusive: 20_260_709_000_000)
    Scratch.migrate(repo(), @sales)
    Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(repo(), Date.utc_today(), 1)

    # the old migrations ran in the old release: the catalog names the app's own modules
    for module <- resources() do
      [_, former] = Names.names_of(module)
      q("UPDATE tam_table SET tam_resource = $1 WHERE tam_resource = $2", [former, inspect(module)])
    end

    Scratch.migrate(repo(), [{@v1, One}])

    before = TestRepo.get_dynamic_repo()
    TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))
    on_exit(fn -> TestRepo.put_dynamic_repo(before) end)
    {:ok, org: Ash.UUID.generate()}
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp resources, do: Enum.flat_map(@suites, &Ash.Domain.Info.resources/1)
  defp move, do: Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}])
  defp back, do: Ecto.Migrator.run(repo(), [{@v1, One}, {@v2, Two}], :down, step: 1, log: false, migration_lock: false)
  defp rows, do: Map.new(Step.tables(), &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY 1")})
  defp indexes(shape), do: for({table, %{"indexes" => indexes}} <- shape, {name, _} <- indexes, do: {table, name})
  defp actor(org), do: %{id: Ash.UUID.generate(), org_id: org, role: :admin, kind: :tenant, plane: :tenant}
  # the release before does not know the suites
  defp as_before(fun) do
    listed = Application.fetch_env!(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, listed -- @suites)
    fun.()
  after
    MovedSuites.run!(@suites)
  end

  defp create!(module, org, attrs, action \\ :create) do
    module |> Ash.Changeset.for_create(action, Map.put(attrs, :org_id, org), actor: actor(org)) |> Ash.create!()
  end

  defp contact!(module, org), do: create!(module, org, %{display_name: "Ana R.", full_name: %{first: "Ana", last: "Rivera"}, emails: ["ana@example.test"]})

  test "a database from the old migrations is adopted: its rows are unchanged, and only the missing lookup indexes are added", %{org: org} do
    company = create!(Driftwood.Crm.Company, org, %{name: "Acme"})
    person = contact!(Driftwood.Crm.Person, org)
    create!(Driftwood.Crm.Opportunity, org, %{name: "Load 7", company_id: company.id, value: Money.new(:USD, "1200.50")})
    create!(Driftwood.SalesOps.Vendor, org, %{name: "Tyres Ltd"})
    create!(Driftwood.Marketing.Subscriber, org, %{email: "sub@example.test"})
    schema = Scratch.everything()
    rows = rows()

    move()

    assert rows() == rows
    after_ = Scratch.everything()
    without = fn shape -> Map.new(Map.delete(shape, "samen_schema_version"), fn {table, shape} -> {table, Map.delete(shape, "indexes")} end) end
    assert without.(after_) == without.(schema)
    assert indexes(schema) -- indexes(after_) == []

    late = for {group, suite} <- Step.suites(), index <- Step.indexes(group), index.late?, do: SuiteMove.render({index.table, index.name} |> Tuple.to_list(), Names.prefixes(suite)) |> List.to_tuple()
    assert Enum.sort(indexes(after_) -- indexes(schema)) == Enum.sort(late)
    assert length(late) == length(resources())

    assert %{"crm" => "adopted", "sales_ops" => "adopted", "marketing" => "adopted", "outreach" => "adopted", "mailbox" => "adopted"} = Version.groups(repo(), "samen")
    assert Version.names(repo(), "samen")[inspect(SalesOps)]["adopted_from"] == "Driftwood.SalesOps"
    assert [["#{inspect(Crm)}.Person"]] == q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'fpr_person'")
    assert {:ok, %{have: 2, need: 2}} = Status.check(repo(), component: Moved)
    assert Ash.get!(Crm.Person, person.id, actor: actor(org)).display_name == "Ana R."
  end

  test "what differs in another way is refused by name, and nothing is changed" do
    for {change, name} <- [
          {"DROP INDEX fmn_send_campaign_recipient_index", "fmn_send_campaign_recipient_index"},
          {"ALTER TABLE fop_opportunity ADD COLUMN fop_colour text", "fop_colour"},
          {"ALTER TABLE dls_lead DROP CONSTRAINT dls_lead_dls_converted_person_id_fkey", "dls_lead_dls_converted_person_id_fkey"}
        ] do
      undo =
        case change do
          "DROP INDEX " <> index -> [[definition]] = q("SELECT indexdef FROM pg_indexes WHERE indexname = $1", [index]); definition
          "ALTER TABLE fop" <> _ -> "ALTER TABLE fop_opportunity DROP COLUMN fop_colour"
          _ -> "ALTER TABLE dls_lead ADD CONSTRAINT dls_lead_dls_converted_person_id_fkey FOREIGN KEY (dls_converted_person_id) REFERENCES fpr_person (fpr_id)"
        end

      q(change)
      before = Scratch.everything()
      error = assert_raise Samen.Schema.AdoptionError, fn -> move() end
      assert Exception.message(error) =~ name
      assert Scratch.everything() == before
      q(undo)
    end

    # CONTROL: as it was, it moves
    move()
  end

  test "a contact of before keeps its protected fields: its organisation reads them, an operator without a grant does not", %{org: org} do
    person = contact!(Driftwood.Crm.Person, org)
    move()

    read = fn module, id -> module |> Ash.Query.ensure_selected([:full_name]) |> Ash.Query.do_filter(id: id) |> Ash.read_one!(actor: actor(org)) end
    written = contact!(Crm.Person, org)

    for {module, record} <- [{Crm.Person, read.(Crm.Person, person.id)}, {Crm.Person, read.(Crm.Person, written.id)}, {Driftwood.Crm.Person, read.(Driftwood.Crm.Person, written.id)}] do
      clear = resolve_on_plane(record, module, :tenant, repo: TestRepo)
      masked = resolve_on_plane(record, module, :operator, repo: TestRepo)
      assert clear.full_name =~ "Rivera"
      assert_plane_masked!(masked.full_name, clear.full_name)
    end

    assert {:error, _} = Ash.get(Crm.Person, person.id, actor: actor(Ash.UUID.generate()))
  end

  test "a lead of before is converted into a contact and a deal of the suite", %{org: org} do
    lead = create!(Driftwood.SalesOps.Lead, org, %{full_name: %{first: "Ben", last: "Okoro"}, emails: [%{address: "ben@example.test"}], company_name: "Okoro Freight"})
    move()

    converted =
      SalesOps.Lead |> Ash.get!(lead.id, actor: actor(org)) |> Ash.Changeset.for_update(:convert, %{}, actor: actor(org)) |> Ash.update!()

    assert %Crm.Person{} = Ash.get!(Crm.Person, converted.converted_person_id, actor: actor(org))
    assert %Crm.Opportunity{} = Ash.get!(Crm.Opportunity, converted.converted_opportunity_id, actor: actor(org))
    # the release before finds both
    assert Ash.get!(Driftwood.SalesOps.Lead, lead.id, actor: actor(org)).converted_person_id == converted.converted_person_id
  end

  describe "what the app wrote for later" do
    setup do
      start_supervised!(%{id: Provider, start: {Provider, :start, []}})
      before = EmailFixture.clear()
      on_exit(fn -> EmailFixture.restore(before) end)
      EmailFixture.configure!(Provider)
      Application.put_env(:samen_core, Unsubscribe, paths: %{Driftwood.Marketing => "/unsubscribe"})
      # an email needs the list of stopped addresses, which a later step makes
      Scratch.migrate(repo(), [{@stopped_addresses, StoppedAddresses}])
      :ok
    end

    defp email!(org, %{marketing: domain}) do
      [subscriber, template, send] = for name <- [:Subscriber, :Template, :Send], do: Module.concat(domain, name)
      person = EmailFixture.create!(subscriber, %{org_id: org, email: "p@example.test"})
      letter = EmailFixture.create!(template, %{org_id: org, name: "Letter", subject_line: "News", body_html: "<p>Hello</p>"})
      row = send |> Ash.Changeset.for_create(:create_checked, %{org_id: org, subscriber_id: person.id, template_id: letter.id}, authorize?: false) |> Ash.create!()
      {person, row}
    end

    defp args(row, org) do
      name = row.__struct__ |> Samen.Marketing.Mount.of() |> Samen.Marketing.Mount.name()
      %{"mount" => name, "send_id" => row.id, "org_id" => org}
    end

    defp status(row), do: q("SELECT fmn_status FROM fmn_send WHERE fmn_id = $1", [Ecto.UUID.dump!(row.id)])

    test "an email queued by the release before is sent by this one, and the other way round", %{org: org} do
      {_person, row} = email!(org, %{marketing: Driftwood.Marketing})
      old = as_before(fn -> args(row, org) end)
      assert old["mount"] == "Elixir.Driftwood.Marketing"
      move()

      assert SendWorker.perform(%Oban.Job{args: old, attempt: 1, max_attempts: 20}) == :ok
      assert status(row) == [["delivered"]]
      assert {:ok, %{domain: Marketing, send: Marketing.Send}} = Samen.Marketing.Mount.fetch(old["mount"])

      # a job of this release carries the name the release before knows
      {_person, row} = email!(org, %{marketing: Marketing})
      new = args(row, org)
      assert new["mount"] == "Elixir.Driftwood.Marketing"
      as_before(fn -> assert SendWorker.perform(%Oban.Job{args: new, attempt: 1, max_attempts: 20}) == :ok end)
      assert status(row) == [["delivered"]]

      # CONTROL: a name that is no Marketing domain sends nothing
      for name <- ["Elixir.Driftwood.Crm", "Elixir.Driftwood.Nothing", "Elixir.Enum"] do
        assert SendWorker.perform(%Oban.Job{args: %{new | "mount" => name}, attempt: 1, max_attempts: 20}) == {:cancel, :unknown_mount}
      end
    end

    test "a link to unsubscribe from before the move works after it, under either name of the page, and the other way round", %{org: org} do
      {person, row} = email!(org, %{marketing: Driftwood.Marketing})
      claims = %{org_id: org, kind: :subscriber, person_id: person.id, send_id: row.id}
      token = fn domain -> {:ok, link} = Unsubscribe.link(domain, claims); String.replace_prefix(link, EmailFixture.base() <> "/", "") end
      old = as_before(fn -> token.(Driftwood.Marketing) end)
      move()

      for domain <- [Marketing, Driftwood.Marketing], do: assert(Unsubscribe.verify(domain, old) == {:ok, claims})
      new = token.(Marketing)
      as_before(fn -> assert Unsubscribe.verify(Driftwood.Marketing, new) == {:ok, claims} end)
      # CONTROL: it is the link of this scope and of no other
      assert Unsubscribe.verify(Outreach, old) == {:error, :invalid_link}

      # the page's path may be configured under the suite's name too
      Application.put_env(:samen_core, Unsubscribe, paths: %{Marketing => "/unsubscribe"})
      assert token.(Marketing) == new

      assert Unsubscribe.confirm(Driftwood.Marketing, claims) == :ok
      assert Ash.get!(Marketing.Subscriber, person.id, actor: actor(org)).status == :unsubscribed
      assert [["unsubscribed", true]] = q("SELECT fmp_reason, fmp_active FROM fmp_suppression")
    end

    test "the jobs of a sequence keep the names of the app's own mount: the scan, the worker and the argument" do
      triggers = AshOban.Info.oban_triggers(Outreach.Enrollment)
      assert [%{scheduler_module_name: Samen.WebTest.Outreach.Enrollment.SequenceStepDueScheduler, worker_module_name: Samen.WebTest.Outreach.Enrollment.SequenceStepDueWorker}] = triggers
      # CONTROL: in a new app they carry the suite's name
      assert [%{worker_module_name: Samen.Scopes.Outreach.Enrollment.SequenceStepDueWorker}] = AshOban.Info.oban_triggers(Samen.Scopes.Outreach.Enrollment)

      assert {:ok, mount} = Samen.Sequences.Mount.fetch("Elixir.Samen.WebTest.Outreach")
      assert %{domain: Outreach, step_send: Outreach.StepSend, contact: Crm.Person} = mount
      assert Samen.Sequences.Mount.name(mount) == "Elixir.Samen.WebTest.Outreach"
    end
  end

  test "a workflow over contacts finds the sequences that write to them, under either name of the contact" do
    for key <- ["Driftwood.Crm.Person", inspect(Crm.Person)] do
      assert %{domain: Outreach, contact: Crm.Person} = Samen.Automation.Emails.mount_of(key)
    end

    # CONTROL: a company is no contact
    assert Samen.Automation.Emails.mount_of("Driftwood.Crm.Company") == nil
  end

  test "a reply is found in the mailbox under the line the app wrote before the move", %{org: org} do
    alias Samen.Sequences.MailboxReplyCheck
    person = contact!(Driftwood.Crm.Person, org)
    began = DateTime.add(DateTime.utc_now(), -60)
    seen = %{direction: :inbound, external_id: "m-1", occurred_at: DateTime.utc_now(), subject_key: "crm.person", subject_id: person.id, body: "Yes"}
    Samen.WebTest.Mailbox.MailMessage |> Ash.Changeset.for_create(:create, Map.put(seen, :org_id, org), authorize?: false) |> Ash.create!()
    move()

    Application.put_env(:samen_core, MailboxReplyCheck, message_resource: Samen.WebTest.Mailbox.MailMessage)
    on_exit(fn -> Application.delete_env(:samen_core, MailboxReplyCheck) end)
    assert MailboxReplyCheck.replied_since?(org, person.id, began, began)
    # CONTROL: nobody else replied
    refute MailboxReplyCheck.replied_since?(org, Ash.UUID.generate(), began, began)
  end

  test "rolling back keeps every table, row and index, and the app's own modules read them", %{org: org} do
    row = q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
    move()
    company = create!(Crm.Company, org, %{name: "Acme"})
    rows = rows()
    built = indexes(Scratch.everything())
    back()

    assert rows() == rows
    assert indexes(Scratch.everything()) == built
    assert q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s") == row
    assert [["Driftwood.Crm.Company"]] = q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'fcm_company'")
    assert Ash.get!(Driftwood.Crm.Company, company.id, actor: actor(org)).name == "Acme"
  end

  test "a resource of a suite is the one the app's own mount defined: the same fields, actions and rules" do
    described = fn module ->
      text = fn term -> term |> inspect(limit: :infinity, printable_limit: :infinity) |> String.replace(["SamenCore.Support.MovedSuites.", "Driftwood.", "Samen.WebTest."], "") end
      attributes = for attribute <- Ash.Resource.Info.attributes(module), do: {attribute.name, attribute.type, attribute.source, attribute.allow_nil?, attribute.public?}
      actions = for action <- Ash.Resource.Info.actions(module), do: {action.name, action.type, action.primary?, Map.get(action, :accept)}
      rules = for policy <- Ash.Policy.Info.policies(module), do: {text.(policy.condition), for(check <- policy.policies, do: {check.type, text.(check.check)})}
      %{attributes: attributes, actions: actions, rules: rules, relationships: for(r <- Ash.Resource.Info.relationships(module), do: {r.name, r.type, text.(r.destination)})}
    end

    for module <- resources() -- Ash.Domain.Info.resources(Outreach) do
      [_, former] = Names.names_of(module)
      assert described.(module) == described.(Module.concat([former]))
      assert %{attributes: [_ | _], actions: [_ | _], rules: [_ | _]} = described.(module)
    end
  end
end
