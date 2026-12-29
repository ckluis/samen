defmodule Samen.FilesDeleteTest do
  @moduledoc """
  E4 (ADR-046 §4.3 · D4/T130) — the governed, ref-counted, fail-honest blob-deletion
  chokepoint `Samen.Files.delete_file/3` and the erasure arm that makes crypto-shred reach
  raw stored file bytes.

  Proven here (each with an anti-tautology positive control):

    * **Erasure reaches bytes.** After a subject's file is erased (its LAST reference),
      the physical blob is GONE (`Storage.get` is `:not_found`). Positive control: a
      NON-erased subject's blob remains readable.
    * **T130 direction A (no premature delete).** A source + its clone SHARE a blob
      (`Samen.Clone` re-links `storage_key` verbatim). Deleting ONE (the clone) leaves the
      blob INTACT and the OTHER (source) still reads its bytes.
    * **T130 direction B (last-reference deletes).** After BOTH references are gone, the
      blob bytes ARE removed — no orphaned live blob.
    * **Governance.** The governed path structurally REFUSES to over-delete a
      still-referenced blob (the chokepoint holds — a raw `Storage.delete` WOULD destroy
      it, the governed path does not); the delete is AUDITED (a token-only, org-attributed
      `primitives.file.blob_deleted` event, never the `storage_key`).
    * **Fail-honest.** An UNCONFIGURED adapter's delete returns `{:error, _}`, NEVER a fake
      `{:ok}` — and the reference is PRESERVED (the transaction rolls back), so the last
      reference is never dropped while the blob survives. Positive control: a CONFIGURED
      (Local) adapter DOES delete the last-reference blob.

  The aliasing pair uses `SamenCore.Support.CrmScopeFixture.Attachment` (abbrev `sca`), a
  real `storage_key`-bearing, non-chokepoint resource — exactly the clone-aliasing vector
  ADR-046 §3 names — backed by REAL `Samen.Files.Storage.Local` bytes.
  """
  use ExUnit.Case, async: false

  alias Samen.Files
  alias Samen.Files.Storage.{Local, S3}
  alias Samen.Clone
  alias Samen.Erasure
  alias Samen.Retention
  alias Samen.AuditEvent
  alias SamenCore.TestRepo
  alias SamenCore.Support.CrmScopeFixture.{Attachment, Person}

  require Ash.Query

  @repo TestRepo

  setup do
    Samen.TestSandbox.shared!(@repo)
    Samen.Kms.FileBacked.simulate_outage(false)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    on_exit(fn -> Samen.Kms.FileBacked.simulate_outage(false) end)
    Samen.Kms.FileBacked.init!()
    root = Path.join(System.tmp_dir!(), "files_delete_test_#{System.unique_integer([:positive])}")
    Elixir.File.rm_rf!(root)
    on_exit(fn -> Elixir.File.rm_rf!(root) end)

    org = Ash.UUID.generate()
    %{org: org, scope: tenant_scope(org), storage_config: %{root: root}}
  end

  defp tenant_scope(org, role \\ :member) do
    %Samen.Scope{actor: %{id: "u:#{org}", org_id: org, role: role, kind: :tenant, plane: :tenant}}
  end

  # Create a governed Attachment row carrying `key`, and put REAL bytes at that key.
  defp attach_with_blob(org, scope, cfg, key, bytes) do
    assert {:ok, _} = Local.put(key, bytes, cfg)

    Attachment
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org, file_name: "doc.bin", content_type: "application/octet-stream", storage_key: key},
      scope: scope
    )
    |> Ash.create!()
  end

  defp del_opts(cfg, storage \\ Local) do
    [file_module: Attachment, repo: @repo, storage: storage, storage_config: cfg]
  end

  defp attachment_exists?(id) do
    Attachment
    |> Ash.Query.filter(id == ^id)
    |> Ash.read!(authorize?: false)
    |> case do
      [] -> false
      [_ | _] -> true
    end
  end

  defp uniq, do: System.unique_integer([:positive])

  # A REAL CRM Person (a data subject — its PII is vaulted under subject_id == its own id).
  defp person!(org) do
    attrs = Map.merge(%{org_id: org, display_name: "Data Subject #{uniq()}"}, Samen.Factory.person("Data", "Subject"))
    Samen.Factory.create!(Person, attrs, authorize?: false)
  end

  # A CRM Attachment *ABOUT* a person (person_id domain subject-FK), carrying REAL bytes at
  # `key` — the "scanned ID / signed contract about a person" vector of ADR-046 §7 #5.
  defp attach_about(org, scope, cfg, person_id, key, bytes) do
    assert {:ok, _} = Local.put(key, bytes, cfg)

    Attachment
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org, file_name: "id-scan.bin", content_type: "application/octet-stream", storage_key: key, person_id: person_id},
      scope: scope
    )
    |> Ash.create!()
  end

  # ---------------------------------------------------------------------------
  # T130 — clone/source blob aliasing, both directions.
  # ---------------------------------------------------------------------------

  describe "T130 — ref-counted last-reference delete (both directions)" do
    test "A: deleting the clone leaves the shared blob INTACT; the source still reads it, then B: deleting the source removes it",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "#{org}/shared-#{System.unique_integer([:positive])}.bin"
      bytes = :crypto.strong_rand_bytes(2048)

      source = attach_with_blob(org, scope, cfg, key, bytes)
      {:ok, clone} = Clone.clone(source, scope, repo: @repo)

      # The clone ALIASES the same blob (storage_key re-linked verbatim).
      assert clone.id != source.id
      assert clone.storage_key == key

      # ── Direction A: delete the CLONE. Two references → after removing one, the blob
      # still has a live reference (the source), so it is NOT deleted.
      assert {:ok, a} = Files.delete_file(%{org_id: org, actor_id: "sys"}, clone, del_opts(cfg))
      assert a.blob_deleted == false
      assert a.refs_remaining == 1

      # The blob is intact and the SOURCE still reads its bytes (no premature delete).
      assert {:ok, ^bytes} = Local.get(key, cfg)
      assert attachment_exists?(source.id)
      refute attachment_exists?(clone.id)

      # ── Direction B: delete the SOURCE (the last reference). Now no row references the
      # blob → the bytes ARE removed (no orphaned live blob).
      assert {:ok, b} = Files.delete_file(%{org_id: org, actor_id: "sys"}, source, del_opts(cfg))
      assert b.blob_deleted == true
      assert b.refs_remaining == 0

      assert {:error, :not_found} = Local.get(key, cfg)
      refute attachment_exists?(source.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Governance — the chokepoint holds + the delete is audited.
  # ---------------------------------------------------------------------------

  describe "governance — ungoverned over-delete refused; delete audited" do
    test "the governed path structurally REFUSES to over-delete a still-referenced blob (a raw Storage.delete WOULD destroy it)",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "#{org}/guarded-#{System.unique_integer([:positive])}.bin"
      bytes = :crypto.strong_rand_bytes(512)

      source = attach_with_blob(org, scope, cfg, key, bytes)
      {:ok, _clone} = Clone.clone(source, scope, repo: @repo)

      # Governed delete of ONE reference does NOT touch the blob — the ref-count guard
      # refuses the over-delete that a raw, ungoverned `Storage.delete` would perform.
      assert {:ok, res} = Files.delete_file(%{org_id: org, actor_id: "sys"}, source, del_opts(cfg))
      assert res.blob_deleted == false
      assert {:ok, ^bytes} = Local.get(key, cfg)

      # ANTI-TAUTOLOGY positive control: the blob IS physically there and deletable — a
      # raw ungoverned delete WOULD have destroyed it (the exact hazard the chokepoint
      # prevents). Proven by doing it last: after a raw delete the bytes are gone.
      assert :ok = Local.delete(key, cfg)
      assert {:error, :not_found} = Local.get(key, cfg)
    end

    test "the blob delete writes a token-only, org-attributed audit event (never the storage_key)",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "#{org}/audited-#{System.unique_integer([:positive])}.bin"
      att = attach_with_blob(org, scope, cfg, key, "payload")

      assert {:ok, res} = Files.delete_file(%{org_id: org, actor_id: "sys"}, att, del_opts(cfg))
      assert res.blob_deleted == true

      events = AuditEvent.for_subject(@repo, to_string(att.id))
      blob_event = Enum.find(events, &String.contains?(&1.detail, "primitives.file.blob_deleted"))

      assert blob_event, "a blob-deletion audit event must be written"
      assert blob_event.correlation_id == org, "the event must be org-attributed"
      assert String.contains?(blob_event.detail, "blob_deleted=true")
      # Token-only: the storage_key (a credential-shaped reference) never appears.
      refute String.contains?(blob_event.detail, key)
    end
  end

  # ---------------------------------------------------------------------------
  # Fail-honest — unconfigured adapter refuses; reference preserved.
  # ---------------------------------------------------------------------------

  describe "fail-honest — an unconfigured adapter never fakes {:ok}" do
    test "a last-reference delete through an UNCONFIGURED S3 adapter returns {:error, _} and PRESERVES the reference",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "#{org}/failhonest-#{System.unique_integer([:positive])}.bin"
      att = attach_with_blob(org, scope, cfg, key, "bytes")

      # S3 is unconfigured (no creds) → its delete/2 is fail-honest {:error, :not_configured},
      # NEVER a fake {:ok}. delete_file must surface that AND roll back so the last
      # reference is not dropped while the blob survives.
      assert {:error, {:blob_delete_failed, :not_configured}} =
               Files.delete_file(%{org_id: org, actor_id: "sys"}, att, del_opts(%{}, S3))

      # The reference row is PRESERVED (transaction rolled back) — no silent orphan.
      assert attachment_exists?(att.id)

      # POSITIVE CONTROL: the SAME last-reference delete through the CONFIGURED Local
      # adapter DOES delete the blob and remove the reference — so the refusal above
      # keys on the adapter being unconfigured, not on some incidental failure.
      assert {:ok, ok} = Files.delete_file(%{org_id: org, actor_id: "sys"}, att, del_opts(cfg))
      assert ok.blob_deleted == true
      assert {:error, :not_found} = Local.get(key, cfg)
      refute attachment_exists?(att.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Erasure reaches file bytes.
  # ---------------------------------------------------------------------------

  describe "erasure reaches file bytes (D4)" do
    test "shredding a subject deletes its file blob; a NON-erased subject's blob remains",
         %{org: org, scope: scope, storage_config: cfg} do
      key_a = "#{org}/subject-a-#{System.unique_integer([:positive])}.bin"
      key_b = "#{org}/subject-b-#{System.unique_integer([:positive])}.bin"
      bytes_a = :crypto.strong_rand_bytes(1024)
      bytes_b = :crypto.strong_rand_bytes(1024)

      file_a = attach_with_blob(org, scope, cfg, key_a, bytes_a)
      file_b = attach_with_blob(org, scope, cfg, key_b, bytes_b)

      # Each attachment is keyed as its own erasure subject (subject_field: :id).
      specs = [%{file_module: Attachment, subject_field: :id, storage: Local, storage_config: cfg}]

      assert {:ok, %{report: report}} =
               Erasure.shred(to_string(file_a.id), repo: @repo, org_id: org, file_specs: specs)

      # Subject A's blob bytes are GONE (erasure reached them).
      assert {:error, :not_found} = Local.get(key_a, cfg)
      refute attachment_exists?(file_a.id)

      # POSITIVE CONTROL: the NON-erased subject B's blob is untouched and still reads.
      assert {:ok, ^bytes_b} = Local.get(key_b, cfg)
      assert attachment_exists?(file_b.id)

      # The erasure report surfaces the file-blob arm as reached.
      file_tier = report.tiers["file_blobs"]
      assert is_list(file_tier)
      assert Enum.sum(Enum.map(file_tier, &Map.get(&1, "blobs_deleted", 0))) >= 1
    end

    test "erasure is last-reference-aware: a blob shared with a NON-erased clone survives the subject's shred",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "#{org}/eras-shared-#{System.unique_integer([:positive])}.bin"
      bytes = :crypto.strong_rand_bytes(768)

      subject_file = attach_with_blob(org, scope, cfg, key, bytes)
      {:ok, clone} = Clone.clone(subject_file, scope, repo: @repo)
      assert clone.storage_key == key

      # Erase ONLY the subject_file (subject_field: :id → matches subject_file, not the clone).
      specs = [%{file_module: Attachment, subject_field: :id, storage: Local, storage_config: cfg}]

      assert {:ok, _} =
               Erasure.shred(to_string(subject_file.id), repo: @repo, org_id: org, file_specs: specs)

      # The shared blob SURVIVES — the non-erased clone still references it (T130-safe).
      assert {:ok, ^bytes} = Local.get(key, cfg)
      assert attachment_exists?(clone.id)
      refute attachment_exists?(subject_file.id)
    end
  end

  # ---------------------------------------------------------------------------
  # About-a-subject reach (ADR-046 §7 #5) — a Person's erasure deletes their
  # person_id-linked Attachment blobs through the SAME governed delete_file path.
  # ---------------------------------------------------------------------------

  describe "about-a-subject reach — shredding a Person deletes their person_id-linked blob (D5/§7#5)" do
    test "shredding a Person deletes their person_id-linked Attachment blob; a non-erased person's blob remains; a blob shared with a non-erased row survives",
         %{org: org, scope: scope, storage_config: cfg} do
      p1 = person!(org)
      p2 = person!(org)

      key1 = "#{org}/about-p1-#{uniq()}.bin"
      key2 = "#{org}/about-p2-#{uniq()}.bin"
      key_shared = "#{org}/about-shared-#{uniq()}.bin"
      b1 = :crypto.strong_rand_bytes(1024)
      b2 = :crypto.strong_rand_bytes(1024)
      bs = :crypto.strong_rand_bytes(1024)

      att1 = attach_about(org, scope, cfg, p1.id, key1, b1)
      att2 = attach_about(org, scope, cfg, p2.id, key2, b2)

      # A blob shared by an about-p1 attachment AND an about-p2 attachment (two rows, one key).
      shared_p1 = attach_about(org, scope, cfg, p1.id, key_shared, bs)
      # Re-link the SAME key on a second row about the NON-erased p2 (no re-upload).
      shared_p2 =
        Attachment
        |> Ash.Changeset.for_create(
          :create,
          %{org_id: org, file_name: "id-scan.bin", content_type: "application/octet-stream", storage_key: key_shared, person_id: p2.id},
          scope: scope
        )
        |> Ash.create!()

      # The about-a-subject arm: keyed on the DOMAIN subject-FK :person_id, not uploaded_by_id.
      specs = [%{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg}]

      assert {:ok, %{report: report}} =
               Erasure.shred(to_string(p1.id), repo: @repo, org_id: org, file_specs: specs)

      # p1's about-them blob is GONE — right-to-be-forgotten reached a document ABOUT them.
      assert {:error, :not_found} = Local.get(key1, cfg)
      refute attachment_exists?(att1.id)

      # POSITIVE CONTROL: the NON-erased p2's blob is untouched.
      assert {:ok, ^b2} = Local.get(key2, cfg)
      assert attachment_exists?(att2.id)

      # LAST-REFERENCE-AWARE (T130): the shared blob SURVIVES — p2's row still references it —
      # while p1's referencing row is destroyed.
      assert {:ok, ^bs} = Local.get(key_shared, cfg)
      assert attachment_exists?(shared_p2.id)
      refute attachment_exists?(shared_p1.id)

      # The report surfaces the about-a-subject arm as reached (≥1 blob deleted for p1).
      file_tier = report.tiers["file_blobs"]
      assert Enum.sum(Enum.map(file_tier, &Map.get(&1, "blobs_deleted", 0))) >= 1
    end
  end

  # ---------------------------------------------------------------------------
  # Retention-hold exception (ADR-046 §7 #5 safety valve) — fail-honest.
  # ---------------------------------------------------------------------------

  describe "retention-hold exception — a held blob is NOT deleted by erasure (fail-honest, visible)" do
    test "an Attachment blob under a retention hold is NOT deleted by the Person's erasure and the hold-skip is recorded; without a hold it IS deleted",
         %{org: org, scope: scope, storage_config: cfg} do
      p = person!(org)

      key_held = "#{org}/held-#{uniq()}.bin"
      key_free = "#{org}/free-#{uniq()}.bin"
      b_held = :crypto.strong_rand_bytes(512)
      b_free = :crypto.strong_rand_bytes(512)

      att_held = attach_about(org, scope, cfg, p.id, key_held, b_held)
      att_free = attach_about(org, scope, cfg, p.id, key_free, b_free)

      # The retention hold — a per-spec predicate over the row (the MINIMAL mechanism, no
      # schema column). Here it holds exactly the one blob; a real host reads its own
      # legal_hold / retained_until field off the row.
      held_key = att_held.storage_key
      specs = [
        %{
          file_module: Attachment,
          subject_field: :person_id,
          storage: Local,
          storage_config: cfg,
          hold?: fn row -> row.storage_key == held_key end
        }
      ]

      assert {:ok, %{report: report}} =
               Erasure.shred(to_string(p.id), repo: @repo, org_id: org, file_specs: specs)

      # The HELD blob SURVIVES and its row is preserved — erasure overridden by the
      # legitimate retention obligation, never silently deleted-under-hold.
      assert {:ok, ^b_held} = Local.get(key_held, cfg)
      assert attachment_exists?(att_held.id)

      # POSITIVE CONTROL: the UN-held blob for the SAME person IS deleted (erasure reaches it) —
      # so the survival above keys on the hold, not on some incidental skip.
      assert {:error, :not_found} = Local.get(key_free, cfg)
      refute attachment_exists?(att_free.id)

      # FAIL-HONEST + VISIBLE: the report records the hold-skip AND the real delete.
      file_tier = report.tiers["file_blobs"]
      assert [%{"files_erased" => 2, "blobs_deleted" => 1, "holds_skipped" => 1, "errors" => 0}] = file_tier
    end
  end

  # ==========================================================================
  # I2 (ADR-046 §8 residual #3) — retention `:delete` generic-purge routes the blob
  # through the GOVERNED, ref-counted `delete_file/3` chokepoint (never a raw destroy).
  # ==========================================================================

  # Attachment is archivable, so retention `:delete` purges the TRASH — archived rows keyed
  # on `archived_at` ("purge N days after archive", ADR-040 §5.6). Soft-delete then backdate
  # `sca_archived_at` to `age_days` ago to make an archived row past its retention cutoff.
  defp archive_and_age!(att, age_days) do
    Ash.destroy!(att, authorize?: false)
    ts = DateTime.add(DateTime.utc_now(), -age_days * 24 * 60 * 60, :second) |> DateTime.truncate(:microsecond)
    @repo.query!("UPDATE sca_attachment SET sca_archived_at = $1 WHERE sca_id = $2", [ts, Ecto.UUID.dump!(att.id)])
  end

  # PHYSICAL row existence (archive-inclusive) — an archived-but-not-purged row is absent
  # from `attachment_exists?/1` (the live read) but still physically present, so distinguish
  # "archived" (row present) from "purged" (row physically gone) over the raw table.
  defp attachment_row_present?(id) do
    %{rows: [[n]]} = @repo.query!("SELECT count(*) FROM sca_attachment WHERE sca_id = $1", [Ecto.UUID.dump!(id)])
    n > 0
  end

  describe "retention :delete blob purge (governed chokepoint)" do
    test "an expired :delete sweep of a blob-backed resource PURGES the blob AND the row (governed + audited)",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "ret-del-#{uniq()}"
      bytes = "retention-purge-me-#{uniq()}"
      att = attach_with_blob(org, scope, cfg, key, bytes)
      assert {:ok, ^bytes} = Local.get(key, cfg)

      # A blob-backed resource IS routed through the governed chokepoint on :delete.
      assert Retention.blob_backed?(Attachment)

      # Trash it, then age it past the retention window.
      archive_and_age!(att, 400)
      assert attachment_row_present?(att.id)

      spec = %{
        resource: Attachment,
        ttl_seconds: 90 * 24 * 3600,
        action: :delete,
        timestamp_field: :archived_at,
        storage: Local,
        storage_config: cfg
      }

      assert %{swept: 1} = Retention.sweep([spec], now: DateTime.utc_now(), repo: @repo)

      # GOVERNED reach: the raw blob bytes are GONE and the row is physically destroyed.
      assert {:error, :not_found} = Local.get(key, cfg)
      refute attachment_row_present?(att.id)

      # The delete went through the chokepoint's token-only audit (never the storage_key).
      events = AuditEvent.for_subject(@repo, to_string(att.id))
      refute Enum.any?(events, fn e -> inspect(e) =~ key end)
    end

    test "POSITIVE CONTROL: an in-TTL archived blob-backed row is NEVER touched (blob + row survive)",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "ret-keep-#{uniq()}"
      bytes = "retention-keep-me-#{uniq()}"
      att = attach_with_blob(org, scope, cfg, key, bytes)

      # Trashed just now — well within a 100-year window.
      archive_and_age!(att, 1)

      spec = %{
        resource: Attachment,
        ttl_seconds: 100 * 365 * 24 * 3600,
        action: :delete,
        timestamp_field: :archived_at,
        storage: Local,
        storage_config: cfg
      }

      assert %{swept: 0} = Retention.sweep([spec], now: DateTime.utc_now(), repo: @repo)

      assert {:ok, ^bytes} = Local.get(key, cfg)
      assert attachment_row_present?(att.id)
    end

    test "T130 REF-COUNT SAFETY: sweeping ONE aliasing row leaves a still-referenced blob (governed, not raw)",
         %{org: org, scope: scope, storage_config: cfg} do
      key = "ret-alias-#{uniq()}"
      bytes = "retention-shared-#{uniq()}"
      source = attach_with_blob(org, scope, cfg, key, bytes)
      {:ok, clone} = Clone.clone(source, scope, repo: @repo)

      # The clone ALIASES the same blob; trash + age ONLY the clone (source stays live, so it
      # is never in the archived-trash read the sweep purges).
      assert clone.storage_key == key
      archive_and_age!(clone, 400)

      spec = %{
        resource: Attachment,
        ttl_seconds: 30 * 24 * 3600,
        action: :delete,
        timestamp_field: :archived_at,
        storage: Local,
        storage_config: cfg
      }

      assert %{swept: 1} = Retention.sweep([spec], now: DateTime.utc_now(), repo: @repo)

      # The expired clone's row is physically gone, but the live SOURCE still references the
      # blob — so the ref-counted governed delete leaves the bytes INTACT (a raw delete would
      # have destroyed a still-referenced blob — exactly the T130 lie the chokepoint prevents).
      refute attachment_row_present?(clone.id)
      assert attachment_exists?(source.id)
      assert {:ok, ^bytes} = Local.get(key, cfg)
    end
  end

  describe "files that cannot be read" do
    test "stop the erasure before the first blob goes, and the same erasure run again finishes it", %{org: org, scope: scope, storage_config: cfg} do
      person = person!(org)
      key = "#{org}/unreadable-#{uniq()}.bin"
      attachment = attach_about(org, scope, cfg, person.id, key, "about them")
      specs = [%{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg}]
      shred = fn specs -> Erasure.shred(person.id, repo: @repo, org_id: org, file_specs: specs) end

      # the second of two reads fails: nothing of the first is deleted
      assert {:error, {:erasure_tx_failed, {:files_unreadable, resource}}} = shred.(specs ++ [%{hd(specs) | subject_field: :no_such_column}])
      assert resource == inspect(Attachment)
      assert {:ok, "about them"} = Local.get(key, cfg)
      assert attachment_exists?(attachment.id)
      assert person.id in Enum.map(Erasure.pending(repo: @repo), & &1.subject_id)

      # the database refuses the read
      [table, column] = ["sca_attachment", "sca_person_id"]
      @repo.query!("ALTER TABLE #{table} RENAME COLUMN #{column} TO away", [])
      assert {:error, {:erasure_tx_failed, {:files_unreadable, ^resource}}} = shred.(specs)
      @repo.query!("ALTER TABLE #{table} RENAME COLUMN away TO #{column}", [])
      assert {:ok, "about them"} = Local.get(key, cfg)

      assert {:ok, %{report: report}} = shred.(specs)
      assert [%{"blobs_deleted" => 1, "errors" => 0}] = report.tiers["file_blobs"]
      assert {:error, :not_found} = Local.get(key, cfg)
      refute person.id in Enum.map(Erasure.pending(repo: @repo), & &1.subject_id)
    end
  end

  describe "the report of the erasure" do
    test "a blob the store could not delete is an error, not a deletion, and its row stays", %{org: org, scope: scope, storage_config: cfg} do
      person = person!(org)
      file = attach_about(org, scope, cfg, person.id, "#{org}/stuck-#{uniq()}.bin", "bytes")
      spec = %{file_module: Attachment, subject_field: :person_id, storage: S3, storage_config: %{}}

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, [%{"files_erased" => 1, "blobs_deleted" => 0, "holds_skipped" => 0, "errors" => 1}]} = Files.Erasure.erase_subject(person.id, @repo, file_specs: [spec])
      end)

      assert attachment_exists?(file.id)
      # control: a store that works
      spec = %{spec | storage: Local, storage_config: cfg}
      assert {:ok, [%{"files_erased" => 1, "blobs_deleted" => 1, "errors" => 0}]} = Files.Erasure.erase_subject(person.id, @repo, file_specs: [spec])
    end

    test "a file that two specs find is deleted once and is no error of the second", %{org: org, scope: scope, storage_config: cfg} do
      person = person!(org)
      key = "#{org}/twice-#{uniq()}.bin"
      file = attach_about(org, scope, cfg, person.id, key, "bytes")
      spec = %{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg}

      assert {:ok, [first, second]} = Files.Erasure.erase_subject(person.id, @repo, file_specs: [spec, spec])
      assert %{"files_erased" => 1, "blobs_deleted" => 1, "errors" => 0} = first
      assert %{"files_erased" => 0, "blobs_deleted" => 0, "errors" => 0} = second
      assert {:error, :not_found} = Local.get(key, cfg)
      refute attachment_exists?(file.id)

      # CONTROL: one that the first keeps is still looked at by the second
      kept = attach_about(org, scope, cfg, person.id, "#{org}/kept-#{uniq()}.bin", "bytes")
      assert {:ok, [%{"holds_skipped" => 1}, %{"files_erased" => 1, "blobs_deleted" => 1}]} = Files.Erasure.erase_subject(person.id, @repo, file_specs: [Map.put(spec, :hold?, fn _row -> true end), spec])
      refute attachment_exists?(kept.id)
    end

    test "the audit event names the organization of the file when the erasure names none", %{org: org, scope: scope, storage_config: cfg} do
      person = person!(org)
      file = attach_about(org, scope, cfg, person.id, "#{org}/whose-#{uniq()}.bin", "bytes")
      spec = %{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg}
      assert {:ok, [%{"blobs_deleted" => 1}]} = Files.Erasure.erase_subject(person.id, @repo, file_specs: [spec])
      assert [%{correlation_id: ^org}] = for(e <- AuditEvent.for_subject(@repo, to_string(file.id)), e.detail =~ "primitives.file.blob_deleted", do: e)
    end

    test "a spec that names no field of the resource is a read that failed; CONTROL: the right name is not", %{org: org, storage_config: cfg} do
      person = person!(org)
      erase = fn field -> Files.Erasure.erase_subject(person.id, @repo, file_specs: [%{file_module: Attachment, subject_field: field, storage: Local, storage_config: cfg}]) end
      assert ExUnit.CaptureLog.capture_log(fn -> assert {:error, {:files_unreadable, inspect(Attachment)}} == erase.(:persn_id) end) =~ "read failed read=file_erasure"
      refute ExUnit.CaptureLog.capture_log(fn -> assert {:ok, [%{"files_erased" => 0}]} = erase.(:person_id) end) =~ "read failed"
    end

    test "a hold is a function of the row: anything else under hold? is refused and no file is deleted", %{org: org, scope: scope, storage_config: cfg} do
      person = person!(org)
      key = "#{org}/held-#{uniq()}.bin"
      file = attach_about(org, scope, cfg, person.id, key, "bytes")
      spec = %{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg}
      # a second spec without a hold: the refusal comes before its files too
      specs = &[spec, Map.put(spec, :hold?, &1)]

      for hold <- [true, false, nil, :legal_hold, fn -> true end, fn _row, _more -> true end] do
        assert {:error, {:file_hold_invalid, [{Attachment, :person_id}]}} = Files.Erasure.check_specs(specs.(hold))
        assert_raise ArgumentError, ~r/Attachment \(:person_id\) has a :hold\? that is not a function of one argument/, fn ->
          Files.Erasure.erase_subject(person.id, @repo, file_specs: specs.(hold))
        end

        # the erasure as a whole: refused with the key, the file and the record as they were
        assert {:error, {:file_hold_invalid, [{Attachment, :person_id}]}} = Erasure.shred(to_string(person.id), repo: @repo, org_id: org, file_specs: specs.(hold))
      end

      assert {:ok, %{state: :active}} = Samen.Vault.attest(to_string(person.id))
      assert Erasure.latest_report(to_string(person.id), repo: @repo) == nil
      assert {:ok, "bytes"} = Local.get(key, cfg)
      assert attachment_exists?(file.id)

      # controls: a predicate that holds, one that does not, and no hold at all
      assert :ok = Files.Erasure.check_specs([spec])
      assert {:ok, [%{"holds_skipped" => 1, "blobs_deleted" => 0}]} = Files.Erasure.erase_subject(person.id, @repo, file_specs: [Map.put(spec, :hold?, fn _row -> true end)])
      assert {:ok, %{report: report}} = Erasure.shred(to_string(person.id), repo: @repo, org_id: org, file_specs: [Map.put(spec, :hold?, fn _row -> false end)])
      assert [%{"holds_skipped" => 0, "blobs_deleted" => 1}] = report.tiers["file_blobs"]
    end

    test "a file is held by every answer but false and nil, and by a predicate that fails, which the report counts as an error", %{org: org, scope: scope, storage_config: cfg} do
      person = person!(org)
      key = "#{org}/until-#{uniq()}.bin"
      file = attach_about(org, scope, cfg, person.id, key, "bytes")
      erase = fn hold -> Files.Erasure.erase_subject(person.id, @repo, file_specs: [%{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg, hold?: hold}]) end

      for answer <- [true, ~D[2030-01-01], "court order", 0, []] do
        assert {:ok, [%{"holds_skipped" => 1, "blobs_deleted" => 0, "errors" => 0}]} = erase.(fn _row -> answer end)
      end

      for {fails, kind} <- [{fn row -> raise "about #{row.file_name}" end, "RuntimeError"}, {fn _row -> throw(:no) end, "throw"}, {fn _row -> exit(:no) end, "exit"}] do
        log = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, [%{"files_erased" => 1, "holds_skipped" => 0, "blobs_deleted" => 0, "errors" => 1}]} = erase.(fails) end)
        assert log =~ "failed for file #{inspect(file.id)}: #{kind}; the file is kept"
        # what the failure says can be about the person
        refute log =~ file.file_name
      end

      assert {:ok, "bytes"} = Local.get(key, cfg)
      assert attachment_exists?(file.id)

      # the erasure as a whole: the file with the failing predicate stays, the person's other file goes
      other = "#{org}/other-#{uniq()}.bin"
      attach_about(org, scope, cfg, person.id, other, "more")
      spec = %{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg, hold?: fn row -> if(row.id == file.id, do: raise("no")) end}

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{report: report}} = Erasure.shred(to_string(person.id), repo: @repo, org_id: org, file_specs: [spec])
        assert [%{"files_erased" => 2, "blobs_deleted" => 1, "errors" => 1}] = report.tiers["file_blobs"]
      end)

      assert {:ok, "bytes"} = Local.get(key, cfg)
      assert {:error, :not_found} = Local.get(other, cfg)

      # CONTROL: false and nil delete
      assert {:ok, [%{"holds_skipped" => 0, "blobs_deleted" => 1}]} = erase.(fn _row -> nil end)
      attach_about(org, scope, cfg, person.id, other, "more")
      assert {:ok, [%{"holds_skipped" => 0, "blobs_deleted" => 1}]} = erase.(fn _row -> false end)
    end
  end

  describe "a subject id the file column cannot hold" do
    test "the erasure completes: no file can be about that subject", %{org: org, scope: scope, storage_config: cfg} do
      specs = [%{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg}]
      # `person_id` is a UUID column; a subject id is any valid string
      assert {:ok, %{report: report}} = Erasure.shred("subject-not-a-uuid-#{uniq()}", repo: @repo, file_specs: specs)
      assert [%{"files_erased" => 0, "errors" => 0}] = report.tiers["file_blobs"]

      # control: the same arm reaches the file of a subject the column can hold
      person = person!(org)
      key = "#{org}/about-#{uniq()}.bin"
      file = attach_about(org, scope, cfg, person.id, key, "bytes")
      assert {:ok, %{report: report}} = Erasure.shred(person.id, repo: @repo, file_specs: specs)
      assert [%{"files_erased" => 1, "blobs_deleted" => 1}] = report.tiers["file_blobs"]
      refute attachment_exists?(file.id)
    end

    test "that is not a file that could not be read: the erasure does not stay open", %{storage_config: cfg} do
      subject = "subject-not-a-uuid-#{uniq()}"
      specs = [%{file_module: Attachment, subject_field: :person_id, storage: Local, storage_config: cfg}]
      assert {:ok, _} = Erasure.shred(subject, repo: @repo, file_specs: specs)
      refute subject in Enum.map(Erasure.pending(repo: @repo), & &1.subject_id)
    end
  end
end
