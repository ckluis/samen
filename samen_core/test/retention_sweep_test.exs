defmodule Samen.RetentionSweepTest do
  @moduledoc """
  F3.2 — per-scope retention / TTL sweep (`Samen.Retention`).

  The load-bearing guarantee: a row past its configured TTL IS swept; a row within
  TTL is NEVER touched; a spec with an invalid (non-positive) TTL is REFUSED rather
  than sweeping the whole table (fail-closed).

  Anti-tautology: every "swept" assertion is paired with a same-table "retained"
  positive control differing only in age — so "swept" is a real, refutable outcome
  and never an "empty the table" bug.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias SamenCore.TestRepo, as: Repo
  alias Samen.Archival
  alias Samen.AuditChain.TenantView
  alias Samen.Retention
  alias Samen.Retention.Spec
  alias Samen.Vault

  alias SamenCore.Support.Crm.Company
  alias SamenCore.Support.Archivable.{Person, Widget}

  @repo Repo

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Samen.Kms.FileBacked.simulate_outage(false)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)

    on_exit(fn ->
      Application.delete_env(:samen_core, :retention_specs)
      Samen.Kms.FileBacked.simulate_outage(false)
    end)

    :ok
  end

  @now ~U[2026-07-20 12:00:00Z]

  # ── ADR-040 §5.6 helpers (E6 retention integration) ─────────────────────────

  defp tenant_scope(org_id) do
    %Samen.Scope{
      actor: %{id: "u:#{org_id}", org_id: org_id, role: :member, kind: :tenant, plane: :tenant}
    }
  end

  defp new_widget(scope, org, code) do
    Widget
    |> Ash.Changeset.for_create(:create, %{org_id: org, code: code, name: "W-#{code}"}, scope: scope)
    |> Ash.create!()
  end

  defp new_person(scope, org, first, last, email) do
    attrs =
      Map.merge(
        %{org_id: org, job_title: "Ops"},
        Samen.Factory.person(first, last, email: email)
      )

    Samen.Factory.create!(Person, attrs, scope)
  end

  defp archived_widgets(scope), do: Widget |> Ash.Query.for_read(:archived) |> Ash.read!(scope: scope)
  defp archived_people(scope), do: Person |> Ash.Query.for_read(:archived) |> Ash.read!(scope: scope)

  # Force `<table>.<col>` to `age_days` before `now` — simulates an archive that
  # happened long ago (the retention clock), mirroring `company_aged!`'s pattern for
  # `inserted_at` but on the E6 `archived_at` column (usec precision, T124).
  defp backdate!(table, id_col, col, id, age_days, now) do
    ts = DateTime.add(now, -age_days * 24 * 60 * 60, :second) |> DateTime.truncate(:microsecond)
    Repo.query!("UPDATE #{table} SET #{col} = $1 WHERE #{id_col} = $2", [ts, Ecto.UUID.dump!(id)])
  end

  defp widget_row_exists?(id) do
    %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM arv_widget WHERE arv_id = $1", [Ecto.UUID.dump!(id)])
    n > 0
  end

  # Create a Company and force its inserted_at to `age_days` ago (the retention clock).
  defp company_aged!(name, age_days) do
    row =
      Company
      |> Ash.Changeset.for_create(:create, %{name: name, org_id: Ash.UUID.generate()})
      |> Ash.create!(authorize?: false)

    ts = DateTime.add(@now, -age_days * 24 * 60 * 60, :second) |> DateTime.truncate(:second)
    Repo.query!("UPDATE cpy_company SET cpy_inserted_at = $1 WHERE cpy_id = $2", [ts, Ecto.UUID.dump!(row.id)])
    row
  end

  defp exists?(id) do
    Company |> Ash.Query.filter(id == ^id) |> Ash.read!(authorize?: false) != []
  end

  describe "the sweep reads in batches" do
    setup do
      Application.put_env(:samen_core, :retention_batch, 2)
      on_exit(fn -> Application.delete_env(:samen_core, :retention_batch) end)
    end

    defp reads_of(fun) do
      me = self()
      name = "retention-batch-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        name,
        [:samen_core, :test_repo, :query],
        fn _event, _measure, meta, _config ->
          if self() == me and meta.query =~ ~r/^SELECT .*"cpy_company"/s and meta.query =~ "LIMIT", do: send(me, {:batch, meta.query})
        end,
        nil
      )

      result = fun.()
      :telemetry.detach(name)
      {result, drain(0)}
    end

    defp drain(n), do: receive(do: ({:batch, _} -> drain(n + 1)), after: (0 -> n))

    test "every expired row goes, however many batches they fill, and a fresh one stays" do
      old = for i <- 1..5, do: company_aged!("stale-#{i}", 400)
      fresh = company_aged!("fresh", 10)
      spec = %Spec{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :delete}

      {report, reads} = reads_of(fn -> Retention.sweep([spec], now: @now) end)

      assert report.swept == 5
      assert reads == 3, "5 rows in batches of 2 are 3 reads, got #{reads}"
      for row <- old, do: refute(exists?(row.id))
      assert exists?(fresh.id)
    end

    test "a subject with rows in two batches is erased once" do
      subject = "retention-batches-#{System.unique_integer([:positive])}"
      {:ok, _} = Vault.store_field(subject, :pii_email, :emails, "s@example.com", @repo)
      for _ <- 1..3, do: company_aged!(subject, 400)

      spec = %Spec{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :shred, subject_field: :name}
      assert Retention.sweep([spec], now: @now, repo: Repo).swept == 1
    end
  end

  describe ":delete sweep — the TTL wall" do
    test "a row OLDER than the TTL is swept; a fresher row is RETAINED (positive control)" do
      old = company_aged!("stale", 400)
      fresh = company_aged!("fresh", 10)

      # 365-day TTL: `old` (400d) is expired, `fresh` (10d) is not.
      spec = %Spec{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :delete}
      report = Retention.sweep([spec], now: @now)

      assert report.swept == 1
      refute exists?(old.id), "an over-TTL row must be swept"
      assert exists?(fresh.id), "an in-TTL row must be retained"
    end

    test "a row exactly AT the TTL edge is expired (<= cutoff)" do
      edge = company_aged!("edge", 30)
      spec = %Spec{resource: Company, ttl_seconds: 30 * 24 * 60 * 60, action: :delete}
      report = Retention.sweep([spec], now: @now)
      assert report.swept == 1
      refute exists?(edge.id)
    end

    test "with NOTHING expired the sweep touches nothing" do
      keep = company_aged!("keep", 5)
      spec = %Spec{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :delete}
      assert %{swept: 0} = Retention.sweep([spec], now: @now)
      assert exists?(keep.id)
    end
  end

  describe "fail-closed cutoff — an invalid TTL never sweeps the table" do
    test "a zero / nil / negative TTL is REFUSED (swept: 0, all rows retained)" do
      a = company_aged!("a", 1000)
      b = company_aged!("b", 2000)

      for bad <- [0, -1, nil, "365"] do
        report = Retention.sweep([%Spec{resource: Company, ttl_seconds: bad, action: :delete}], now: @now)
        assert report.swept == 0, "ttl=#{inspect(bad)} must sweep nothing"
      end

      # Both very-old rows survive — the guard, not the age, protected them.
      assert exists?(a.id)
      assert exists?(b.id)
    end

    test "cutoff/2 raises on a non-positive TTL (never computes a 'delete everything' wall)" do
      assert_raise FunctionClauseError, fn -> Retention.cutoff(0, @now) end
      assert Retention.cutoff(86_400, @now) == DateTime.add(@now, -86_400, :second)
    end
  end

  describe ":shred sweep — an expired subject-bearing row crypto-shreds its subject" do
    test "a shred the erasure PRECONDITION refuses is REPORTED, not counted, and the subject's key is untouched" do
      doomed = "retention-refused-#{System.unique_integer([:positive])}"
      {:ok, _} = Vault.store_field(doomed, :pii_email, :emails, "d@example.com", @repo)
      _old = company_aged!(doomed, 400)

      spec = %Spec{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :shred, subject_field: :name}

      # A host whose `:ash_domains` derive nothing: erasure cannot know which blind indexes to clear.
      prev = Application.get_env(:samen_core, :host_domains)
      Application.put_env(:samen_core, :host_domains, [])

      on_exit(fn ->
        if prev, do: Application.put_env(:samen_core, :host_domains, prev), else: Application.delete_env(:samen_core, :host_domains)
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{swept: 0} = Retention.sweep([spec], now: @now, repo: @repo)
        end)

      # reported, value-free, naming the operation and the tag
      assert log =~ "write=retention_shred"
      assert log =~ "cause=blind_index_no_resources"
      # nothing irreversible happened: the key is live, so the next sweep (after the fix) can still erase
      assert Samen.Kms.adapter().key_material_present?(doomed)
      refute Samen.Erasure.erased?(doomed, repo: @repo)

      # CONTROL: the same row erases once the lookup is healthy, so the refusal above was the precondition's
      Application.put_env(:samen_core, :host_domains, prev)
      assert %{swept: 1} = Retention.sweep([spec], now: @now, repo: @repo)
      assert Samen.Erasure.erased?(doomed, repo: @repo)
    end

    test "the subject on an over-TTL row is shredded via Samen.Erasure; a fresh subject survives" do
      shred_subject = "retention-subj-#{System.unique_integer([:positive])}"
      keep_subject = "retention-keep-#{System.unique_integer([:positive])}"
      {:ok, _} = Vault.store_field(shred_subject, :pii_email, :emails, "a@example.com", @repo)
      {:ok, _} = Vault.store_field(keep_subject, :pii_email, :emails, "b@example.com", @repo)

      # Model subject-bearing rows: the Company `name` carries the subject id (the
      # spec's `subject_field`). One is over TTL, one is fresh.
      _old = company_aged!(shred_subject, 400)
      _fresh = company_aged!(keep_subject, 5)

      spec = %Spec{
        resource: Company,
        ttl_seconds: 365 * 24 * 60 * 60,
        action: :shred,
        subject_field: :name
      }

      report = Retention.sweep([spec], now: @now, repo: @repo)
      assert report.swept == 1

      # The expired row's subject is crypto-shredded; the fresh row's subject is intact.
      assert Samen.Erasure.erased?(shred_subject, repo: @repo)
      refute Samen.Erasure.erased?(keep_subject, repo: @repo)
    end

    test "a subject whose key is gone with no recorded reference is an OPERATOR action: logged, not counted, not looped" do
      lost = "retention-lost-#{System.unique_integer([:positive])}"
      {:ok, _} = Vault.store_field(lost, :pii_email, :emails, "c@example.com", @repo)
      {:ok, _} = Vault.shred(lost)
      _old = company_aged!(lost, 400)

      spec = %Spec{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :shred, subject_field: :name}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{swept: 0} = Retention.sweep([spec], now: @now, repo: @repo)
          assert %{swept: 0} = Retention.sweep([spec], now: @now, repo: @repo)
        end)

      require Ecto.Query
      assert log =~ "needs OPERATOR ACTION"
      refute Samen.Erasure.erased?(lost, repo: @repo)
      # one operator report, however many sweeps
      assert 1 ==
               @repo.aggregate(
                 Ecto.Query.from(r in Samen.Erasure.Report,
                   where: r.subject_id == ^lost and r.outcome == "operator_action_required"
                 ),
                 :count
               )
    end
  end

  # ── D5 (ADR-046 §4.4) — a retention-driven shred rides the TENANT's chain ────

  # Create a subject-bearing Company in a SPECIFIC org (name carries the subject
  # id, like the :shred test above) and age its inserted_at past the TTL.
  defp company_in_org_aged!(org_id, name, age_days) do
    row =
      Company
      |> Ash.Changeset.for_create(:create, %{name: name, org_id: org_id})
      |> Ash.create!(authorize?: false)

    ts = DateTime.add(@now, -age_days * 24 * 60 * 60, :second) |> DateTime.truncate(:second)
    Repo.query!("UPDATE cpy_company SET cpy_inserted_at = $1 WHERE cpy_id = $2", [ts, Ecto.UUID.dump!(row.id)])
    row
  end

  describe "D5 — retention shred is org-attributed (ADR-046 §4.4)" do
    test "the erasure event lands on the TENANT's chain, not __global__" do
      org_id = Ash.UUID.generate()
      subject_id = "ret-org-subj-#{System.unique_integer([:positive])}"
      {:ok, _} = Vault.store_field(subject_id, :pii_email, :emails, "d5@example.com", @repo)

      _old = company_in_org_aged!(org_id, subject_id, 400)

      spec = %Spec{
        resource: Company,
        ttl_seconds: 365 * 24 * 60 * 60,
        action: :shred,
        subject_field: :name
      }

      report = Retention.sweep([spec], now: @now, repo: @repo)
      assert report.swept == 1
      assert Samen.Erasure.erased?(subject_id, repo: @repo)

      # The erasure event is retrievable on the TENANT's own chain via TenantView —
      # org-attributed, so the tenant can see the erasure of its own data subject.
      {:ok, view} = TenantView.for_org(org_id, repo: @repo)

      assert Enum.any?(view.entries, fn e ->
               e.event_type == "erasure" and e.subject_id == subject_id
             end),
             "the retention-driven shred's erasure event MUST land on the tenant org's chain — " <>
               "entries: #{inspect(view.entries)}"
    end

    test "ANTI-TAUTOLOGY: __global__ is refused; another org's chain is clean" do
      org_id = Ash.UUID.generate()
      other_org = Ash.UUID.generate()
      subject_id = "ret-org-subj-#{System.unique_integer([:positive])}"
      {:ok, _} = Vault.store_field(subject_id, :pii_email, :emails, "d5b@example.com", @repo)

      _old = company_in_org_aged!(org_id, subject_id, 400)

      spec = %Spec{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :shred, subject_field: :name}
      assert %{swept: 1} = Retention.sweep([spec], now: @now, repo: @repo)

      # Had the event landed on "__global__" (the pre-fix behavior), NO tenant could
      # ever see it — TenantView refuses the reserved partition outright.
      assert {:error, :not_a_tenant_org} = TenantView.for_org("__global__", repo: @repo)

      # And the event is NOT visible on an unrelated org's chain — proving the
      # attribution is to THIS tenant specifically, not blanket-written everywhere.
      {:ok, other_view} = TenantView.for_org(other_org, repo: @repo)

      refute Enum.any?(other_view.entries, fn e ->
               e.event_type == "erasure" and e.subject_id == subject_id
             end),
             "the erasure must be attributed to the OWNING org only — leaked into #{other_org}"
    end
  end

  describe "worker + crontab wiring" do
    test "SweepWorker reads app-config specs and returns :ok" do
      old = company_aged!("worker-stale", 400)
      Application.put_env(:samen_core, :retention_specs, [
        %{resource: Company, ttl_seconds: 365 * 24 * 60 * 60, action: :delete}
      ])

      assert :ok = Samen.Retention.SweepWorker.perform(%Oban.Job{id: 1, args: %{}})
      refute exists?(old.id)
    end

    test "an unconfigured host is a safe no-op (empty specs)" do
      Application.delete_env(:samen_core, :retention_specs)
      assert :ok = Samen.Retention.SweepWorker.perform(%Oban.Job{id: 2, args: %{}})
    end

    test "the retention sweep is on the default crontab" do
      workers = Enum.map(Samen.Jobs.default_crontab(), fn {_c, w} -> w end)
      assert Samen.Retention.SweepWorker in workers
    end
  end

  # ── ADR-040 §5.6 — E6 retention integration + archived-count sweep (T37g) ────

  describe "archived-inclusive sweep path (§5.6)" do
    test "past-TTL archived row is swept + truly removed; in-TTL retained; live row untouched" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)

      stale = new_widget(scope, org, "ret-stale")
      fresh = new_widget(scope, org, "ret-fresh")
      never_archived = new_widget(scope, org, "ret-live")

      {:ok, _} = Archival.archive(stale, scope: scope)
      {:ok, _} = Archival.archive(fresh, scope: scope)
      # never_archived stays live: archived_at is NULL.

      # `stale` archived 400 days ago (past a 365-day window); `fresh` archived "now"
      # (within it).
      backdate!("arv_widget", "arv_id", "arv_archived_at", stale.id, 400, @now)

      spec = %Spec{
        resource: Widget,
        ttl_seconds: 365 * 24 * 60 * 60,
        action: :delete,
        timestamp_field: :archived_at
      }

      report = Retention.sweep([spec], now: @now)
      assert report.swept == 1

      # The over-TTL archived row is truly GONE — not merely hidden by the default
      # filter, not re-archived by a bare `Ash.destroy!` (which would be a no-op on
      # an already-archived row): gone even from the physical table.
      refute widget_row_exists?(stale.id)

      # The in-TTL archived row is RETAINED — still visible via :archived (trash).
      assert Enum.any?(archived_widgets(scope), &(&1.id == fresh.id))

      # A LIVE row (never archived) is untouched regardless of the same TTL — its
      # archived_at is NULL and never matches `<=` the cutoff (fail-safe by SQL
      # semantics, proven directly rather than assumed).
      assert Enum.any?(Widget |> Ash.read!(scope: scope), &(&1.id == never_archived.id))
    end

    test ":shred also reads archived-inclusive; past-TTL subject shredded, in-TTL untouched, both rows remain" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)

      old_person = new_person(scope, org, "Grace", "Hopper", "grace.hopper@sample.invalid")
      fresh_person = new_person(scope, org, "Ada", "Lovelace", "ada.lovelace@sample.invalid")

      {:ok, _} = Archival.archive(old_person, scope: scope)
      {:ok, _} = Archival.archive(fresh_person, scope: scope)

      backdate!("avf_person", "avf_id", "avf_archived_at", old_person.id, 400, @now)

      spec = %Spec{
        resource: Person,
        ttl_seconds: 365 * 24 * 60 * 60,
        action: :shred,
        timestamp_field: :archived_at,
        subject_field: :id
      }

      report = Retention.sweep([spec], now: @now, repo: @repo)
      assert report.swept == 1

      assert Samen.Erasure.erased?(old_person.id, repo: @repo)
      refute Samen.Erasure.erased?(fresh_person.id, repo: @repo)

      # :shred key-destroys, it does not delete the row (§5.1 unchanged) — both
      # rows remain visible via :archived; the archived-count is unaffected by shred.
      archived_ids = archived_people(scope) |> Enum.map(& &1.id)
      assert old_person.id in archived_ids
      assert fresh_person.id in archived_ids
      assert report.archived == 2
    end
  end

  describe "archived-count sweep report (§5.6, T37 c2)" do
    test "archived (remaining) and swept (purged) are distinct numbers; archived matches an independent :archived read" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)

      a = new_widget(scope, org, "cnt-a")
      b = new_widget(scope, org, "cnt-b")
      c = new_widget(scope, org, "cnt-c")

      {:ok, _} = Archival.archive(a, scope: scope)
      {:ok, _} = Archival.archive(b, scope: scope)
      {:ok, _} = Archival.archive(c, scope: scope)

      # a, b past a 30-day window (swept); c stays at "now" (retained).
      backdate!("arv_widget", "arv_id", "arv_archived_at", a.id, 60, @now)
      backdate!("arv_widget", "arv_id", "arv_archived_at", b.id, 60, @now)

      spec = %Spec{
        resource: Widget,
        ttl_seconds: 30 * 24 * 60 * 60,
        action: :delete,
        timestamp_field: :archived_at
      }

      report = Retention.sweep([spec], now: @now)

      assert report.swept == 2
      assert report.archived == 1
      refute report.swept == report.archived

      assert [%{resource: Widget, action: :delete, swept: 2, archived: 1}] = report.by_spec

      # Independent cross-check: a freshly-issued :archived read (not the same
      # internal call path `Retention.archived_count/2` uses) agrees with the report.
      independent_count = Widget |> Ash.Query.for_read(:archived) |> Ash.count!(scope: scope)
      assert independent_count == 1
    end

    test "archived_count/2 is decrypt-independent (INV-1) under a KMS outage; 0 for non-archivable" do
      org = Ash.UUID.generate()
      scope = tenant_scope(org)

      person = new_person(scope, org, "Ada", "Lovelace", "ada.lovelace@sample.invalid")
      {:ok, _} = Archival.archive(person, scope: scope)

      Samen.Kms.FileBacked.simulate_outage(true)

      assert Retention.archived_count(Person, authorize?: false) == 1

      # A non-archivable resource always reports 0 — nothing can be archived.
      assert Retention.archived_count(Company, authorize?: false) == 0
    end
  end

  describe "archivable_specs/2 — a catalog walk, not a hand list (§5.6)" do
    test "one spec per archivable resource in the domain, all riding timestamp_field: :archived_at" do
      specs = Retention.archivable_specs(SamenCore.Support.Archivable)

      archivable_resources =
        SamenCore.Support.Archivable
        |> Samen.Catalog.resource_modules()
        |> Enum.filter(&Samen.Info.archivable?/1)
        |> MapSet.new()

      spec_resources = specs |> Enum.map(& &1.resource) |> MapSet.new()

      assert spec_resources == archivable_resources
      assert MapSet.member?(archivable_resources, Widget)
      assert MapSet.member?(archivable_resources, Person)
      assert Enum.all?(specs, &(&1.timestamp_field == :archived_at))
      assert Enum.all?(specs, &(&1.action == :delete))
      assert Enum.all?(specs, &(&1.ttl_seconds == Retention.default_ttl_seconds().archived))
    end

    test "ttl_seconds/action are host-tunable; a domain with nothing archivable yields no specs" do
      specs =
        Retention.archivable_specs(SamenCore.Support.Archivable,
          ttl_seconds: 30 * 24 * 60 * 60,
          action: :shred
        )

      assert length(specs) == 2
      assert Enum.all?(specs, &(&1.ttl_seconds == 30 * 24 * 60 * 60))
      assert Enum.all?(specs, &(&1.action == :shred))

      # SamenCore.Support.Crm mounts only non-archivable resources (Company/Contact) —
      # proves the walk finds nothing rather than defaulting to some hand list.
      assert Retention.archivable_specs(SamenCore.Support.Crm) == []
    end
  end
end
