defmodule Samen.Suite.FormerNamesTest do
  @moduledoc """
  Rows and migrations that name a module a framework suite replaced (ADR-058 §5). Each reader of a stored module name finds
  the suite's resource under the former name: search, the PII check of a search registration, workflows and their queued
  jobs, embeddings, approvals of a gated action, record references, the prefix verifier, and an old migration on a fresh
  database.

  `SamenCore.Support.SuiteFixture` took over the tables of `SamenCore.Support.EmbeddingsDomain`. Each test writes under the
  former name, first shows that the name still means the app's module while the suite is not listed, then lists the suite.
  `Gone` stands for a suite whose former module was deleted from the app.

  The last test holds the list of columns that carry a module name: a new one fails until somebody decides what it means after
  a move.
  """
  use ExUnit.Case, async: false

  import Ash.Query

  alias Samen.{Approvals, Search}
  alias Samen.AI.{Embedder, Embeddings}
  alias Samen.SchemaScratch, as: Scratch
  alias SamenCore.Support.{AgentMembershipFixture, EmbeddingsDomain, SuiteFixture}
  alias SamenCore.Support.AutomationFixture.Workflow
  alias SamenCore.Support.NotificationFixture.{Notification, NotificationPreference, SearchIndex}
  alias SamenCore.TestRepo

  @former "SamenCore.Support.EmbeddingsDomain.Article"
  @current "SamenCore.Support.SuiteFixture.Article"

  defmodule Gone do
    def __samen_suite__, do: %{adopted_from: SamenCore.Support.GoneDomain, prefixes: %{article: "emb"}, defaults: [article: "sfa"]}
  end

  defmodule Gone.Article do
    for {name, arity} <- SuiteFixture.Article.__info__(:functions), name != :__struct__ do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: apply(SuiteFixture.Article, unquote(name), unquote(args))
    end
  end

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    :ok
  end

  defp put(key, value) do
    before = Application.fetch_env(:samen_core, key)
    Application.put_env(:samen_core, key, value)

    on_exit(fn ->
      case before do
        {:ok, old} -> Application.put_env(:samen_core, key, old)
        :error -> Application.delete_env(:samen_core, key)
      end
    end)
  end

  defp run_gone!, do: put(:host_domains, [Gone])

  defp scope(org), do: %Samen.Scope{actor: %{id: "u:#{org}", org_id: org, role: :member, plane: :tenant}}

  defp article!(module, org, attrs) do
    module |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org)) |> Ash.create!(authorize?: false)
  end

  test "the former and the suite's module read and write the same row" do
    org = Ash.UUID.generate()
    old = article!(EmbeddingsDomain.Article, org, %{title: "written before the move"})
    assert Ash.get!(SuiteFixture.Article, old.id, authorize?: false).title == "written before the move"

    new = article!(SuiteFixture.Article, org, %{title: "written after the move"})
    assert Ash.get!(EmbeddingsDomain.Article, new.id, authorize?: false).title == "written after the move"
  end

  describe "search" do
    defp register!(org, name, field) do
      SearchIndex
      |> Ash.Changeset.for_create(:create, %{resource_name: name, field_name: field, vector_column: "none", enabled: true, ts_config: "english", org_id: org})
      |> Ash.create!(authorize?: false)
    end

    defp search(org, term), do: Search.query(scope(org), term, resources: [SuiteFixture.Article], search_index: SearchIndex, repo: TestRepo)

    test "a search row stored under the former module still finds the record" do
      org = Ash.UUID.generate()
      article = article!(EmbeddingsDomain.Article, org, %{title: "quarterly invoice", body: "a harbour"})
      register!(org, @former, "title")
      assert search(org, "invoice") == []

      SuiteFixture.run!()
      assert [%Search.Result{id: id, resource: SuiteFixture.Article, resource_name: @current, display: %{title: "quarterly invoice"}}] = search(org, "invoice")
      assert id == article.id
      assert search(org, "harbour") == []

      # rows under both names count together
      register!(org, @current, "body")
      assert [%{id: ^id}] = search(org, "harbour")
      assert [%{id: ^id}] = search(org, "invoice")
    end

    test "registering under the name of a deleted module is checked against the suite's resource" do
      org = Ash.UUID.generate()
      name = "SamenCore.Support.GoneDomain.Article"
      assert_raise Ash.Error.Invalid, ~r/is not a known resource/, fn -> register!(org, name, "title") end

      run_gone!()
      assert register!(org, name, "title").resource_name == name
      assert_raise Ash.Error.Invalid, ~r/is not a known resource/, fn -> register!(org, "SamenCore.Support.GoneDomain.Other", "title") end
    end
  end

  describe "workflows" do
    setup do
      previous = AgentMembershipFixture.install!()
      AgentMembershipFixture.reset()

      on_exit(fn ->
        AgentMembershipFixture.restore!(previous)
        AgentMembershipFixture.reset()
      end)

      put(Samen.Notifications.Engine, notification_module: Notification, preference_module: NotificationPreference, repo: TestRepo)
      put(Samen.Automation, workflow_module: Workflow, repo: TestRepo)
      org = Ash.UUID.generate()
      owner = Ash.UUID.generate()
      AgentMembershipFixture.register_owner(org, owner)
      %{org: org, owner: owner}
    end

    # `only` is the organisation the condition asks for, a field the run reads from the record
    defp workflow!(%{org: org, owner: owner}, key, only) do
      Workflow
      |> Ash.Changeset.for_create(:create, %{
        org_id: org,
        name: "on a new article",
        status: :active,
        trigger_kind: :resource_event,
        resource_key: key,
        event: :created,
        conditions: [%{"attribute" => "org_id", "op" => "eq", "values" => [only]}],
        actions: [%{"kind" => "notify", "recipient" => "owner", "event_type" => "workflow.fired"}],
        owner_id: owner
      })
      |> Ash.create!(authorize?: false)
    end

    defp drain, do: SamenCore.Support.AutomationDrain.all()
    defp fired(%{org: org}), do: Notification |> filter(org_id == ^org) |> Ash.read!(authorize?: false) |> length()

    test "a workflow saved under the former module fires for the suite's resource, and its condition reads the record", ctx do
      workflow!(ctx, @former, ctx.org)
      workflow!(ctx, @former, Ash.UUID.generate())
      article!(SuiteFixture.Article, ctx.org, %{title: "a"})
      drain()
      assert fired(ctx) == 0

      SuiteFixture.run!()
      article!(SuiteFixture.Article, ctx.org, %{title: "b"})
      drain()
      assert fired(ctx) == 1
    end

    test "an event queued under the former name before the move reaches a workflow saved after it", ctx do
      article = article!(EmbeddingsDomain.Article, ctx.org, %{title: "a"})
      workflow!(ctx, @current, ctx.org)

      event = Samen.Automation.EventCapture.envelope(%{org_id: ctx.org, resource_key: @former, event: :created, record_id: article.id})
      Oban.insert!(Samen.Automation.DispatchWorker.new(event))
      drain()
      assert fired(ctx) == 0

      SuiteFixture.run!()
      Oban.insert!(Samen.Automation.DispatchWorker.new(%{event | "event_id" => Ecto.UUID.generate()}))
      drain()
      assert fired(ctx) == 1
    end

    test "a run that waited under the former name is woken by the suite's resource", ctx do
      put(Samen.Automation, workflow_module: Workflow, run_module: SamenCore.Support.AutomationFixture.Run, repo: TestRepo)
      article = article!(SuiteFixture.Article, ctx.org, %{title: "a"})
      workflow = workflow!(ctx, @former, ctx.org)
      run = Samen.Automation.RunRecord.open!(workflow, %{"org_id" => ctx.org, "event_id" => "e", "trigger_kind" => "resource_event"})
      waits = "UPDATE sar_run SET sar_state = 'waiting', sar_wait_resource = $1, sar_wait_record_id = $2, sar_wait_event = 'updated' WHERE sar_id = $3"
      TestRepo.query!(waits, [@former, Ecto.UUID.dump!(article.id), Ecto.UUID.dump!(run.id)])
      woken = fn -> TestRepo.query!("SELECT args->>'run_id' FROM oban_jobs WHERE worker = 'Samen.Automation.EventWorker'").rows end
      change = fn title -> article |> Ash.Changeset.for_update(:update, %{title: title}, authorize?: false) |> Ash.update!() end

      change.("b")
      assert woken.() == []
      SuiteFixture.run!()
      change.("c")
      assert woken.() == [[run.id]]
    end

    test "a stored key of a deleted module resolves for actions and for the condition fields" do
      name = "SamenCore.Support.GoneDomain.Article"
      assert Samen.Automation.Actions.Support.resolve_resource(name) == :error
      assert {:error, _, _, _} = Samen.Automation.NonPiiPredicates.eligible_names(name)

      run_gone!()
      assert Samen.Automation.Actions.Support.resolve_resource(name) == {:ok, Gone.Article}
      assert {:ok, fields} = Samen.Automation.NonPiiPredicates.eligible_names(name)
      assert "org_id" in fields
    end
  end

  describe "embeddings" do
    defp opts(model), do: [repo: TestRepo, embedder: {Embedder.Deterministic, %{model: model}}]

    defp vectors(org) do
      TestRepo.query!("SELECT aie_source_resource, aie_model FROM aie_embedding WHERE aie_org_id = $1::text::uuid ORDER BY 1", [org]).rows
    end

    test "a vector stored under the former module is found under the current name, and a new one takes its place" do
      org = Ash.UUID.generate()
      article = article!(EmbeddingsDomain.Article, org, %{body: "the quick brown fox"})
      other = article!(EmbeddingsDomain.Article, org, %{body: "billing reports"})
      for a <- [article, other], do: {:ok, 1} = Embeddings.embed_record(scope(org), a, EmbeddingsDomain.Article, opts("one"))

      SuiteFixture.run!()
      {:ok, hits} = Embeddings.search(scope(org), "quick brown fox", opts("one"))
      assert [%{source_id: id, source_resource: @current} | _] = hits
      assert id == article.id

      record = Ash.get!(SuiteFixture.Article, article.id, authorize?: false) |> Ash.load!([:body], authorize?: false)
      assert {:ok, 1} = Embeddings.embed_record(scope(org), record, SuiteFixture.Article, opts("one"))
      assert vectors(org) == [[@former, "one"], [@current, "one"]]
      {:ok, hits} = Embeddings.search(scope(org), "quick brown fox", opts("one"))
      assert Enum.count(hits, &(&1.source_id == article.id)) == 1
    end

    test "re-embedding a stale row of the former module leaves no stale row behind" do
      org = Ash.UUID.generate()
      article = article!(EmbeddingsDomain.Article, org, %{body: "the quick brown fox"})
      {:ok, 1} = Embeddings.embed_record(scope(org), article, EmbeddingsDomain.Article, opts("one"))

      SuiteFixture.run!()
      assert {:ok, %{reembedded: 1, errors: []}} = Embeddings.reembed_stale(opts("two"))
      assert vectors(org) == [[@current, "two"]]
      assert {:ok, %{reembedded: 0, errors: []}} = Embeddings.reembed_stale(opts("two"))
    end
  end

  describe "a suite that is off (Samen.Suites)" do
    alias SamenCore.Support.SuiteSwitch

    test "the search finds none of its records" do
      SuiteFixture.stand_for!(:cms)
      org = Ash.UUID.generate()
      article!(SuiteFixture.Article, org, %{title: "quarterly invoice"})
      register!(org, @current, "title")
      assert [_] = search(org, "invoice")
      SuiteSwitch.off!([:cms])
      assert search(org, "invoice") == []
      SuiteSwitch.off!([:chat])
      assert [_] = search(org, "invoice")
    end

    test "none of its texts goes to a provider, none is found, and its stale rows wait without a place in the batch" do
      SuiteFixture.stand_for!(:cms)
      org = Ash.UUID.generate()
      article = article!(SuiteFixture.Article, org, %{body: "the quick brown fox"})
      {:ok, 1} = Embeddings.embed_record(scope(org), article, SuiteFixture.Article, opts("one"))
      # another row, of the app's own: it is always in use
      own = %{id: Ash.UUID.generate(), body: "the quick brown hare"}

      TestRepo.query!("INSERT INTO aie_embedding (aie_id, aie_org_id, aie_source_resource, aie_source_id, aie_field, aie_embedding, aie_model, aie_inserted_at, aie_updated_at) SELECT gen_random_uuid(), aie_org_id, 'Own.Page', $1, aie_field, aie_embedding, $2, aie_inserted_at + interval '1 minute', now() FROM aie_embedding WHERE aie_source_id = $3", [own.id, "one", article.id])

      found = fn -> with({:ok, hits} <- Embeddings.search(scope(org), "quick brown", opts("one")), do: hits |> Enum.map(& &1.source_id) |> Enum.sort()) end
      stale = fn -> TestRepo |> Embeddings.stale_rows("two", limit: 1) |> Enum.map(& &1.source_id) end
      assert found.() == Enum.sort([article.id, own.id])
      assert stale.() == [article.id]

      SuiteSwitch.off!([:cms])
      assert Embeddings.embed_record(scope(org), article, SuiteFixture.Article, opts("one")) == {:error, :suite_off}
      assert found.() == [own.id]
      assert stale.() == [own.id]
      SuiteSwitch.on!()
      assert found.() == Enum.sort([article.id, own.id])
    end
  end

  describe "approvals of a gated action" do
    @kind "Elixir.SamenCore.Support.EmbeddingsDomain.Article:update"
    @kind_now "Elixir.SamenCore.Support.SuiteFixture.Article:update"

    defp request!(org, id, kinds, kind \\ @kind) do
      Approvals.request(%{kind: kind, org_id: org, subject_ref: "samen:emb:#{id}", requested_by: Ecto.UUID.generate(), reason: "a change"}, kinds: kinds)
    end

    test "a request opened under the former module is decided by the registry written for the current one, and the other way round" do
      org = Ash.UUID.generate()
      now = %{@kind_now => {:tenant, Samen.Approvals.Gate}}
      before = %{@kind => {:tenant, Samen.Approvals.Gate}}
      article = article!(EmbeddingsDomain.Article, org, %{title: "a"})

      assert {:ok, approval} = request!(org, article.id, before)
      assert Approvals.Registry.resolve(approval.kind, kinds: now) == {:error, :unregistered_kind}

      SuiteFixture.run!()
      assert Approvals.Registry.resolve(approval.kind, kinds: now) == {:ok, {:tenant, Samen.Approvals.Gate}}
      assert Approvals.Registry.resolve(@kind_now, kinds: before) == {:ok, {:tenant, Samen.Approvals.Gate}}
      assert Approvals.Registry.resolve("Elixir.SamenCore.Support.SuiteFixture.Article:destroy", kinds: before) == {:error, :unregistered_kind}
      assert Approvals.Registry.names_of("pii_reveal") == ["pii_reveal"]

      # asked for again after the move: the pending request is found, not opened twice
      assert {:ok, again} = request!(org, article.id, now, @kind_now)
      assert again.id == approval.id
      assert {:ok, [%{id: listed}]} = Approvals.list_pending(org, @kind_now)
      assert listed == approval.id
      ref = "samen:emb:#{article.id}"
      assert Approvals.subject_refs_with_approval(org, @kind_now, [ref]) == {:ok, MapSet.new([ref])}
    end

    test "the approved action runs on the suite's resource when the former module is deleted" do
      org = Ash.UUID.generate()
      article = article!(EmbeddingsDomain.Article, org, %{title: "a"})
      approval = %{kind: "Elixir.SamenCore.Support.GoneDomain.Article:update", subject_ref: "samen:emb:#{article.id}", org_id: org, requested_by: Ecto.UUID.generate()}
      assert {:error, {:bad_gate_kind, _}} = Approvals.Gate.on_approve(approval, %{})

      run_gone!()
      refute match?({:error, {:bad_gate_kind, _}}, Approvals.Gate.on_approve(approval, %{}))
    end
  end

  test "a record reference of a deleted scope finds the record of the suite, in its own organisation only" do
    org = Ash.UUID.generate()
    article = article!(EmbeddingsDomain.Article, org, %{title: "a"})
    check = &Samen.Policy.SubjectInOrg.subject_in_org(SamenCore.Support.TagsFixture.Tagging, "gone_domain.article", article.id, &1)
    assert check.(org) == {:error, :unknown_subject_key}

    run_gone!()
    assert check.(org) == :ok
    assert check.(Ash.UUID.generate()) == {:error, :not_found}
  end

  describe "the catalog" do
    test "the prefix check covers a table whose catalog row names a deleted module" do
      TestRepo.query!("DELETE FROM tam_table WHERE tam_table_name = 'emb_article'")
      TestRepo.query!("INSERT INTO tam_table (tam_table_name, tam_resource) VALUES ('emb_article', 'SamenCore.Support.GoneDomain.Article')")
      TestRepo.query!("INSERT INTO fld_field (fld_table_name, fld_column_name, fld_logical_name, fld_type) VALUES ('emb_article', 'stray', 'stray', 'String')")
      check = fn -> Enum.filter(Mix.Tasks.Samen.Verify.Prefixes.check(TestRepo), &(&1 =~ "stray")) end
      assert check.() == []

      run_gone!()
      assert [violation] = check.()
      assert violation =~ "expected prefix: emb_"
    end
  end

  # ---------------------------------------------------------------------------
  # Every column that holds a module name, and what a move means for it.

  @decided %{
    "tam_table.tam_resource" => "rewritten by the schema step (`Names.record_sql/2`)",
    "nes_search_index.nes_resource_name" => "read through `Names.current_name/1`",
    "awf_workflow.awf_resource_key" => "read through `Names.names_of/1` and `Names.resolve/1`",
    "sar_run.sar_wait_resource" => "stored as `Advance` was given it; no code resolves it. A step that waits for an event reads it as awf_resource_key",
    "aie_embedding.aie_source_resource" => "read through `Names`; a new vector replaces the former one",
    "apv_approval.apv_kind" => "a gated action's kind: `Approvals.Registry.names_of/1`, `Names.resolve/1`",
    "tst_tagging.tst_subject_key" => "scope and resource, no module: `Samen.Policy.SubjectInOrg` resolves it through `Names`",
    "stw_task.stw_subject_key" => "as tst_subject_key",
    "smm_mail_message.smm_subject_key" => "as tst_subject_key",
    "sdd_doc.sdd_subject_key" => "as tst_subject_key",
    "sdn_note.sdn_subject_key" => "as tst_subject_key",
    "rvq_reveal_request.rvq_resource" => "shown to a person as it was asked; no code resolves it",
    "rvg_reveal_grant.rvg_resource" => "as rvq_resource",
    "aqb_query_ledger.aqb_resource" => "an aggregate module of the app; no suite has one",
    "oban_jobs.worker" => "a worker module; no suite moves one",
    "ai_agent_run.arn_agent_module" => "an agent module of the app; no suite has one",
    "npi_non_pii.npi_table_name" => "a table name: the tables keep theirs",
    "tam_table.tam_table_name" => "a table name",
    "fld_field.fld_table_name" => "a table name",
    "tnt_field.tnt_table_name" => "a table name",
    "tnt_object.tnt_object_key" => "a key the tenant chose",
    "tnt_record.tnr_object_key" => "a key the tenant chose",
    "whk_event.whk_kind" => "an event kind of the provider",
    "dlv_email_event.dlv_kind" => "an event kind of the provider",
    "cea_activity.cea_kind" => "a closed list",
    "sce_event.sce_kind" => "a closed list",
    "stw_task.stw_kind" => "a closed list",
    "aes_escalation.aes_kind" => "a word of the workflow's author",
    "sfc_credential.sfc_kind" => "a closed list",
    "replay_frame.rpf_kind" => "a closed list",
    "mrr_revenue_rollup.mrr_kind" => "a closed list",
    "paf_product_event_rollup.paf_kind" => "a closed list",
    "oea_org_metric.oea_kind" => "a closed list",
    "ai_model_call.sam_kind" => "a closed list"
  }

  test "every text column that may hold a module name has a decision, and every decision has its column" do
    found =
      TestRepo.query!("""
      SELECT table_name || '.' || column_name FROM information_schema.columns
      WHERE table_schema = 'public' AND data_type IN ('text', 'character varying')
        AND (column_name ~ '(resource|module|worker|table_name|object_key|subject_key)' OR column_name ~ '^[a-z]{3}_kind$')
      """).rows
      |> List.flatten()
      |> MapSet.new()

    decided = @decided |> Map.keys() |> MapSet.new()
    assert MapSet.difference(found, decided) |> MapSet.to_list() == [], "say what these columns mean after a suite moves (ADR-058 §5)"
    assert MapSet.difference(decided, found) |> MapSet.to_list() == []
  end
end

defmodule Samen.Suite.OldMigrationTest do
  @moduledoc """
  An app's old migrations name the modules of their day. On a fresh database they run after a framework suite replaced the
  module and the app deleted it (ADR-058 §5).
  """
  use ExUnit.Case, async: false

  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.FormerNamesTest.Gone

  defmodule Old do
    use Samen.Migration

    def up do
      execute("CREATE TABLE emb_article (emb_id uuid PRIMARY KEY, emb_org_id uuid, emb_title jsonb, emb_inserted_at timestamp)")
      catalog_sync([SamenCore.Support.GoneDomain.Article])
      create_org_keyset_indexes([SamenCore.Support.GoneDomain.Article])
      create_jsonb_path_index(SamenCore.Support.GoneDomain.Article, :title, ["a"])
    end

    def down do
      drop_jsonb_path_index(SamenCore.Support.GoneDomain.Article, :title, ["a"])
      drop_org_keyset_indexes([SamenCore.Support.GoneDomain.Article])
      catalog_sync_down([SamenCore.Support.GoneDomain.Article])
      execute("DROP TABLE emb_article")
    end
  end

  setup_all do
    Scratch.start_all!("oldmigration")
    :ok
  end

  setup do
    before = Application.fetch_env!(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
    Scratch.reset!()
  end

  test "an old migration naming a deleted module replays" do
    old = [{20_300_901_000_000, Old}]
    assert_raise ArgumentError, fn -> Scratch.migrate(Scratch.Repo, old) end

    Application.put_env(:samen_core, :host_domains, [Gone])
    Scratch.migrate(Scratch.Repo, old)
    assert Scratch.Repo.query!("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'emb_article'").rows == [[inspect(Gone.Article)]]
    assert [["emb_title"]] = Scratch.Repo.query!("SELECT fld_column_name FROM fld_field WHERE fld_logical_name = 'title'").rows

    Scratch.migrate(Scratch.Repo, old, :down)
    assert Scratch.Repo.query!("SELECT count(*) FROM fld_field").rows == [[0]]
  end
end
