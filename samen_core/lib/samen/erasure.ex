defmodule Samen.Erasure do
  @moduledoc """
  Crypto-shred orchestration (doc D7/D8; §data; §limits erasure bullet; T1.7).

  `shred/2` is the one entry point that erases a subject. It is a *key-destruction*
  job — NOT a copy-chasing / destruction-by-eventual-consistency job. One key shred
  makes every vaulted value undecryptable across live/replica/backup-PITR/CDC/
  rollup/audit at once (the ciphertext stays; the DEK is gone). The residues that
  live OUTSIDE the per-subject-DEK envelope — so key-shred does NOT reach them — are
  handled by explicit arms here (ADR-046 makes this carve-out list complete):
  trace-sink pseudonyms (unlink with the same DEK), review-gated `non_pii!` plaintext
  columns (redacted row-level), stored file blobs (deleted via the governed
  ref-counted `Samen.Files` chokepoint — §4.3 D4), the recomputable `email_bidx`
  blind index (tombstoned to a random sentinel on principal-account erasure — §4.1 D1),
  Tier-1 `pii_declared: true` custom-bag plaintext (per-key redacted from the sealed
  jsonb bag via `Samen.CustomFields.Erasure` — §4.2 D3), and Tier-2 custom-OBJECT
  `pii_declared: true` record-bag plaintext (per-key redacted from the `tnt_record` bag via
  `Samen.CustomObjects.Erasure` — §8 residual #2).

  ## What `shred/2` does (T1.7 (a)–(d))

    1. **Destroys the subject key** via the `Samen.Kms` adapter (`shred/1`). This
       is the load-bearing act: after it, `Samen.Vault.reveal/3` returns
       `{:error, :shredded}` for EVERY vault row of the subject, everywhere.
    2. **Writes the SHREDDED sentinel** on the subject's `pii_vault` rows
       (`state = "shredded"`, `erased_at = now`). The domain-row token FK now
       points at a dangling / sentinel vault row (doc D7 "down to a dangling
       token"). The ciphertext is left in place (it is useless bytes) so the
       oracle can still *see* that every key-reachable copy is undecryptable.
    3. **Redacts registered `non_pii!` columns** (`Samen.NonPii.redact_for_subject/3`)
       — the plaintext carve-out key-shred cannot reach — and records the tally.
    4. **Emits an audit row** (`rvl_reveal_audit`, event `"erased"`) so the erasure
       is on the tamper-evident lifecycle log the reveal grants already write to.
    5. **Writes + returns the erasure report artifact** (`era_erasure_report`):
       attestation id, outcome, which tiers were touched, redaction tally — the
       artifact the T2.9 oracle consumes.

  Steps 2–5 run in ONE Ecto transaction so a partial erasure never leaves a
  half-stamped state. Step 1 (the key shred) happens FIRST and OUTSIDE the tx: the
  key store is external (ADR-001), so its destruction cannot participate in the
  Postgres transaction — and it is the load-bearing guarantee, so it must succeed
  before we bother sealing the DB tiers. If the DB-tier tx then fails, the key is
  still gone (fail-safe: the data is already unrecoverable); a re-run is idempotent
  and completes the sentinel/redaction/report.

  **Resumable.** Everything the post-shred arms need that is derived from LIVE state
  (the subject's `subject_ref` pseudonym, which dies with the key) is committed as a
  `"pending"` marker row in `era_erasure_report` BEFORE the shred and deleted by the
  completing transaction. A re-run after a post-shred failure reads it back, so the
  fold-ledger and fold-source withdrawal run on the retry and the report equals an
  uninterrupted run's. A shredded key with no marker and no earlier completed report
  is refused (`{:error, {:shred_reference_lost, report}}`), never recorded as
  `:no_pseudonym`. See ADR-048 §7.3 addendum (2026-11-15).

  ## Idempotence

  A second `shred/2` for the same subject is safe. The KMS `shred/1` is idempotent
  (returns the existing tombstone). Sealing already-sealed vault rows is a no-op.
  Re-redaction writes 0 additional cells. The attestation stays positive
  (`:shredded` with `destroyed_at`). A fresh report row is written each call with
  `outcome: "already_shredded"` on the second, so the audit trail shows both calls.

  ## Return

  `{:ok, %{attestation: attestation, report: report}}` on success — the attestation
  is ALWAYS positive after a successful shred (`state: :shredded`). `{:error, term}`
  only if the key store itself is unreachable at shred time (fail-closed: no
  attestation is fabricated).
  """

  alias Samen.Kms
  alias Samen.Vault
  alias Samen.Vault.VaultRow
  alias Samen.Erasure.Report
  alias Samen.NonPii
  alias Samen.Reveal.Grants

  import Ecto.Query, only: [from: 2]

  @pending_outcome "pending"
  @completed_outcomes ["shredded", "already_shredded", "absent", "key_lost"]

  @doc """
  DERIVE the canonical erasure specs for a host from its LIVE Ash schema.

  The framework-first activation seam (the erasure analogue of
  `Samen.Jobs.default_queue_config/0` + `install_defaults/1`): rather than every host
  hand-wiring which of its abbrev-prefixed tables carry `email_bidx` / `storage_key`,
  the specs are DERIVED from the host's own materialized resources so a fresh `gen.app`
  is erasure-complete by construction.

  Returns `%{blind_index_erasure_specs: [...], file_erasure_specs: [...]}`:

    * one `blind_index_erasure_spec` per **registered** derived-linkable column
      (`Samen.DerivedLinkable`) — `email_bidx` on Credential/Invitation (subject_column
      `"id"`), `sent_to_bidx` on AuthToken (subject_column `"credential_id"`). An
      UNregistered `_bidx` column is deliberately NOT auto-covered — the completeness
      gate fails it so a new blind index must be registered, never silently activated.
    * one `file_erasure_spec` per **subject-linked** `storage_key` resource (one carrying
      a data-subject field — `uploaded_by_id` for a blob *uploaded BY* a subject, or a
      domain subject-FK like `person_id` for a blob *ABOUT* a subject, ADR-046 §7 #5).
      Org-asset blobs (no subject field, e.g. CMS `Media`) are org-lifecycle, not
      per-subject-erasure residues, and get no subject-keyed spec. (A host with a
      legitimate retention obligation on some about-a-subject blobs adds a `:hold?`
      predicate to the derived spec — the retention-hold exception; see `Samen.Files.Erasure`.)

  Options are passed to `Samen.Erasure.Completeness.resources/1` (`:resources`/`:domains`/
  `:otp_app`) so tests can derive against an explicit resource list.

  A2 (ADR-047 §7.4, §9#4 TAKEN): the derived map also carries one `retention_specs`
  entry per **vault-routed transcript** resource (a `pii do` block declaring
  `:transcript` — `Samen.AI.Agent.Run` is the first) — the default 90-day `:shred`
  retention arm keyed on the row's OWN id (the per-row crypto-shred unit), because a
  transcript's DEK is keyed on the run, not on any person the run discussed, so
  subject-level reach is by retention only. The window is host-configurable
  (`config :samen_core, Samen.AI.Agent, transcript_retention_days: n`); the derived arm
  is what makes `mix samen.gen.app` erasure-complete by construction and what the
  erasure-completeness gate's transcript arm asserts.
  """
  @spec default_specs(keyword()) :: %{
          blind_index_erasure_specs: [map()],
          file_erasure_specs: [map()],
          retention_specs: [map()]
        }
  def default_specs(opts \\ []) do
    residues = Samen.Erasure.Completeness.discover(opts)

    bidx =
      for r <- residues.derived_linkable, r.registered? do
        %{
          table_name: r.table,
          bidx_column: r.column,
          subject_column: r.subject_column,
          label: spec_label(r.resource)
        }
      end

    files =
      for r <- residues.storage_key, r.subject_field do
        %{file_module: r.resource, subject_field: r.subject_field}
      end

    transcripts =
      for r <- residues.transcript do
        %{
          resource: r.resource,
          ttl_seconds: transcript_retention_days() * 86_400,
          action: :shred,
          subject_field: :id,
          timestamp_field: :inserted_at
        }
      end

    %{blind_index_erasure_specs: bidx, file_erasure_specs: files, retention_specs: transcripts}
  end

  # The ratified transcript retention window (ADR-047 §9#4 TAKEN: 90 days; hosts may
  # lengthen or shorten). Fail-closed shape: junk config degrades to the ratified 90.
  defp transcript_retention_days do
    case Application.get_env(:samen_core, Samen.AI.Agent, [])[:transcript_retention_days] do
      n when is_integer(n) and n > 0 -> n
      _ -> 90
    end
  end

  @doc """
  Install the derived erasure specs into `:samen_core` application env, so the erasure
  ARMS (`Samen.Auth.BlindIndexErasure` / `Samen.Files.Erasure`) actually fire for this
  host's resources. Called once at `application.ex` start (the Oban `install_defaults/1`
  seam's twin) and by `mix samen.verify.erasure_completeness` before it checks.

  Idempotent. Returns the installed spec map.

  A2: the derived transcript `retention_specs` are MERGED into `:samen_core,
  :retention_specs` — appended only for resources the host has not already registered a
  spec for (host entries always win; a host tightening the window is never clobbered
  back to the default). The derived `file_erasure_specs` are added in the same way: an entry
  of the host for the same resource and field stays, with its `:hold?` and its storage. A
  `:hold?` that is not a function of one argument raises an `ArgumentError`, so such an app
  does not start. The `Samen.Retention.SweepWorker` daily cron then enforces them
  with zero host wiring.
  """
  @spec install_default_specs(keyword()) :: %{
          blind_index_erasure_specs: [map()],
          file_erasure_specs: [map()],
          retention_specs: [map()]
        }
  def install_default_specs(opts \\ []) do
    derived = default_specs(opts)
    specs = %{derived | file_erasure_specs: Samen.Files.Erasure.check_specs!(Samen.Files.Erasure.with_derived(derived.file_erasure_specs))}
    Application.put_env(:samen_core, :blind_index_erasure_specs, specs.blind_index_erasure_specs)
    Application.put_env(:samen_core, :file_erasure_specs, specs.file_erasure_specs)

    existing = Application.get_env(:samen_core, :retention_specs, [])

    host_covered =
      MapSet.new(existing, fn spec -> spec |> Samen.Retention.Spec.normalize() |> Map.get(:resource) end)

    derived_new =
      Enum.reject(specs.retention_specs, fn spec -> MapSet.member?(host_covered, spec.resource) end)

    Application.put_env(:samen_core, :retention_specs, existing ++ derived_new)
    specs
  end

  # A short human label for the token-only erasure report (never PII).
  defp spec_label(resource) do
    resource |> Module.split() |> List.last() |> Macro.underscore()
  end

  @doc """
  Crypto-shred `subject_id`. See the module doc for the full sequence.

  Options:
    * `:repo` — the Ecto repo for the DB-tier work (vault sentinel, non_pii!
      redaction, audit row, report). Defaults to the configured `:non_pii_repo` /
      `:reveal_grant_repo` / `:verify_repo`.
    * `:actor_id` — who initiated the erasure (recorded in the audit row).
      Defaults to `"system:erasure"`.
    * Must NOT run inside a transaction on the repo: the resume marker has to commit before the key is destroyed.
      Inside one it returns `{:error, :erasure_in_transaction}` and nothing is read or shredded.
    * `:acknowledge_lost_reference` — operator override for the one state a retry refuses
      (`{:error, {:shred_reference_lost, report}}`: key already destroyed, no resume marker, no
      earlier completed report). `true` completes the DB tiers and DISCLOSES the withdrawal as
      `unavailable` (`shred_reference_lost_acknowledged`), and the lifecycle audit row says so. Kernel option for an operator
      (console/mix task) only: no tenant, API or LiveView path passes it, and `Samen.Retention` never does.
    * `:resources` / `:domains` / `:otp_app` — which resources the blind-index precondition derives from (default:
      the host app's `:ash_domains`); `:bidx_specs` replaces the derived list and skips the precondition.

  Refused BEFORE anything is read, recorded or destroyed (the subject's key is untouched):
  `{:error, :erasure_in_transaction}`, `{:error, {:blind_index_uncovered, [{resource, column}]}}` (a `_bidx`
  column of the live schema that `Samen.DerivedLinkable` does not register, so no arm can clear it) and
  `{:error, {:blind_index_no_resources, lookup_options}}` (the derivation found no resources at all) and
  `{:error, {:file_hold_invalid, [{file_module, subject_field}]}}` (a file erasure spec whose `:hold?` is not a function of one
  argument) and
  `{:error, {:kms_key_missing, live_rows}}` (the key store has no key for the subject while the vault holds
  `live_rows` live rows for it: nothing is recorded, sealed or destroyed, and the erasure is not complete; a subject
  with no vaulted data is erased and reported as `absent`).
  """
  @spec shred(String.t(), keyword()) ::
          {:ok, %{attestation: Kms.attestation(), report: Report.t()}} | {:error, term}
  def shred(subject_id, opts \\ []) when is_binary(subject_id) do
    # The resume marker is only durable if it COMMITS before `Kms.shred/1` destroys the key (external, not
    # transactional). Inside a caller's transaction it would roll back with that transaction while the key stays
    # destroyed, and the retry would find neither key nor marker. So refuse BEFORE anything is read or shredded.
    r = Keyword.get(opts, :repo) || default_repo()

    cond do
      r.in_transaction?() -> {:error, :erasure_in_transaction}
      # a node that read the database bound to another key store completes no erasure against it: nothing is recorded
      Samen.Kms.Binding.cached_mismatch?(r) -> {:error, :key_store_mismatch}
      true -> do_shred(subject_id, opts)
    end
  end

  defp do_shred(subject_id, opts) do
    # PRECONDITION, before anything is read, recorded or destroyed: erasure must be able to clear every blind
    # index (and must have derived the schema it clears from at all). A refusal here leaves the subject's key
    # live and writes nothing, so the operator fixes the registration and retries. Run any later, it would
    # fail AFTER `Kms.shred/1` had destroyed the key, which is the one step that cannot be taken back.
    # A file spec whose hold is not a predicate is refused here for the same reason: the deletion of a file is final.
    with :ok <- Samen.Files.Erasure.check_specs(Samen.Files.Erasure.specs(opts)),
         {:ok, plan} <- Samen.Auth.BlindIndexErasure.plan(opts),
         do: do_shred(subject_id, opts, plan)
  end

  defp do_shred(subject_id, opts, bidx_plan) do
    r = Keyword.get(opts, :repo) || default_repo()
    actor_id = Keyword.get(opts, :actor_id, "system:erasure")
    # Optional: the subject's org, so the erasure event rides that org's T4.3 chain
    # (ADR-002). Absent → the reserved "__global__" operator/system chain.
    org_id = Keyword.get(opts, :org_id) || Samen.AuditChain.global_org()

    # Options forwarded to the rollup erasure policy (T2.3): `:specs` (override the
    # registry) and `:raw_retained?` (force the rebuild/suppress arm — tests use
    # this to exercise the archived-window suppress arm without physically
    # detaching a partition; see the simulation seam in `Samen.Rollup`).
    rollup_opts = Keyword.take(opts, [:specs, :raw_retained?])

    # Options for the file-blob erasure arm (ADR-046 §4.3 D4): the registered file
    # specs (or the config default), the subject's org (for the token-only blob-delete
    # audit; nil → each file's own org_id), and who initiated the erasure.
    file_opts = [
      file_specs: Keyword.get(opts, :file_specs),
      org_id: Keyword.get(opts, :org_id),
      actor_id: actor_id
    ]

    # The blind-index erasure arm (ADR-046 §4.1 D1; amends ADR-035 §4.1): the specs and login-failure tables
    # `BlindIndexErasure.plan/1` already derived and checked as the precondition above (the registered
    # `email_bidx` specs, or the config default). Fires ONLY on principal-account erasure
    # (subject == the credential/invitation owner — matched on the row's own key), never a
    # per-tenant data-subject shred (which would break the org-less human's cross-org login).
    bidx_specs = [bidx_specs: bidx_plan.specs, login_failure_specs: bidx_plan.login_failures]

    # The Tier-1 custom-bag erasure arm (ADR-046 §4.2 D3): the registered `custom` bag
    # specs (or the config default). Per-KEY redaction of `pii_declared: true` plaintext
    # keys in the sealed jsonb bag (key-shred cannot reach plaintext-in-bag; NonPii is
    # whole-column). Empty when no spec is registered.
    custom_bag_specs = Keyword.get(opts, :custom_bag_specs)

    # The Tier-2 custom-OBJECT record-bag erasure arm (ADR-046 §8 residual #2): the
    # registered `:record_bag_erasure_specs` (or the config default). Per-KEY redaction of a
    # custom object's `pii_declared: true` plaintext keys in the `tnt_record` bag (the
    # analogue of the Tier-1 arm, keyed via the record's opaque `refs` subject reference).
    # Empty when no spec is registered.
    record_bag_specs = Keyword.get(opts, :record_bag_specs)

    # STEP 0 (ADR-048 §7.3, C4 / O-3 answer (i)) — READ THE PSEUDONYM WHILE THE DEK IS
    # STILL LIVE. `HMAC(psk_S, subject_id)` is keyed off the subject's OWN DEK, so once
    # STEP 1 destroys that key the ref can NEVER be recomputed — and the §7.3 provenance
    # index rows keyed by it would be permanently orphaned, unreachable by any later
    # re-run. This is a parameter CAPTURE, not a reordering: `Kms.shred/1` below still
    # runs FIRST and OUTSIDE the DB transaction, exactly as ADR-046's envelope requires.
    #
    # FAIL-CLOSED: a read that fails for any reason other than the two AUTHORITATIVE ones
    # aborts the erasure here — nothing is destroyed, nothing is sealed, nothing is
    # attested, no report is written — because an outage must never masquerade as a
    # completed erasure. See `pseudonym_ref/1` for the disposition table.
    # RESUMABILITY (ADR-048 §7.3 addendum, 2026-11-15). The ref is also made DURABLE here: while the key is live,
    # `resolve_reference/3` commits a `"pending"` marker row (`subject_ref` + disposition) BEFORE the irreversible
    # `Kms.shred/1`. If anything after the shred fails, the next call finds the key `:shredded`, takes the ref from the
    # marker, and the withdrawal arms run exactly as they would have the first time. The marker is deleted in the same
    # transaction that completes the erasure, so a finished erasure leaves no extra row. A `:shredded` key with NO
    # marker and NO earlier completed report cannot be reconstructed, and is refused loudly — never recorded as
    # `:no_pseudonym` as if there had been nothing to withdraw.
    # Rows recorded `key_lost` are counted BEFORE anything seals them: a key made for newer data of the same subject does
    # not make the old rows "shredded", and the report says how many were under a key recorded lost.
    lost_rows = key_lost_rows(subject_id, r)

    case resolve_reference(subject_id, r, Keyword.get(opts, :acknowledge_lost_reference, false)) do
      {:error, _} = fail_closed ->
        fail_closed

      {:ok, subject_ref, disposition} ->
        # STEP 1 — destroy the key FIRST, outside the DB tx. This is the load-bearing
        # act. It is the ONLY thing that can make the guarantee fail closed (if the
        # key store is unreachable we must NOT proceed and NOT fabricate an
        # attestation).
        case Kms.shred(subject_id) do
          {:ok, attestation} ->
            # the key that was destroyed may be a newer one: the outcome still says rows were under a key recorded lost, and
            # the derived-summary tier says the old pseudonym could not be withdrawn
            {mode, disclosed} = key_lost_disclosure(subject_id, r, lost_rows, disposition)
            seal_db_tiers(subject_id, attestation, mode, actor_id, org_id, r, rollup_opts, file_opts, bidx_specs, custom_bag_specs, record_bag_specs, subject_ref, disclosed, lost_rows)

          {:error, :absent} ->
            # Subject never had a key. Still redact any non_pii! rows and write a
            # report so an erasure request for a plaintext-only subject is honored
            # and attested (outcome: "absent"). A key that was live at STEP 0, or a subject whose vault holds live
            # rows, is a key that went missing: the resume marker is kept and nothing is sealed.
            with :ok <- key_not_lost(subject_id, disposition, r) do
              absent_att = %{
                subject_id: subject_id,
                state: :absent,
                destroyed_at: nil,
                attestation_id: nil,
                km_version: nil,
                checked_at: DateTime.utc_now()
              }

              outcome = if disposition == :key_lost, do: "key_lost", else: "absent"
              seal_db_tiers(subject_id, absent_att, outcome, actor_id, org_id, r, rollup_opts, file_opts, bidx_specs, custom_bag_specs, record_bag_specs, subject_ref, disposition, lost_rows)
            end

          {:error, reason} ->
            # Key store error — FAIL CLOSED. No sentinel, no report, no fabricated attestation. The marker is
            # KEPT: `Kms.shred/1` promises nothing about the key on an error (a remote delete can succeed and the
            # response time out), so the marker may be the only durable copy of the ref. The retry handles both
            # cases: key still live -> the marker is refreshed; key gone -> the ref is read from the marker.
            {:error, {:kms_shred_failed, reason}}
        end
    end
  end

  # STEP 0, made resumable. Returns `{:ok, subject_ref | nil, disposition}` or an `{:error, _}` that aborts BEFORE
  # anything is destroyed (or, for a lost reference, refuses to continue). Disposition table:
  #
  #   key live            -> compute the ref, COMMIT the pending marker, then the caller shreds
  #   key :absent         -> no ref can exist; nothing to record
  #   key :shredded       -> the ref is read back from the pending marker (a previous call died after the shred);
  #                          no marker but an earlier COMPLETED report -> the old idempotent re-run (`:shredded`
  #                          disclosure); neither -> `{:error, {:shred_reference_lost, report}}` (operator action)
  defp resolve_reference(subject_id, r, acknowledge?) do
    case pseudonym_ref(subject_id) do
      {:ok, ref, :performed} when is_binary(ref) ->
        case record_pending(subject_id, ref, r) do
          :ok -> {:ok, ref, :performed}
          {:error, reason} -> {:error, {:erasure_pending_failed, reason}}
        end

      # The store says it has no key for a subject whose vault holds live rows: the key is missing, not never made.
      # Recording this as an erasure would seal data nothing can ever decrypt as if it had been destroyed on purpose.
      {:ok, nil, :absent} ->
        # no live row: a plaintext-only subject (`:absent`), or one whose rows were recorded `key_lost` (or whose
        # earlier erasure completed as `key_lost`): the key is gone for good, the erasure completes and says so
        with {:ok, nil, :absent} <- refuse_missing_key(subject_id, r) do
          {:ok, nil, absent_disposition(subject_id, r)}
        end

      {:ok, nil, :shredded} ->
        recover_reference(subject_id, r, acknowledge?)

      other ->
        other
    end
  end

  # `{:ok, nil, :absent}` for a subject with no live vault row (a plaintext-only subject: the erasure is honoured and
  # attested as "absent"); `{:error, {:kms_key_missing, live_rows}}` otherwise, before anything is recorded or destroyed.
  defp refuse_missing_key(subject_id, r) do
    case live_rows(subject_id, r) do
      {:ok, 0} -> {:ok, nil, :absent}
      {:ok, rows} -> {:error, {:kms_key_missing, rows}}
      {:error, _} = unreadable -> unreadable
    end
  end

  # The outcome mode and the disclosed disposition of an erasure that destroyed a key. Rows recorded `key_lost` are
  # counted before they are sealed (`lost_rows`); a subject with ANY earlier `key_lost` report stays `key_lost` on every
  # later erasure, when no row is left to count (`key_lost_reported?/2`).
  defp key_lost_disclosure(subject_id, r, lost_rows, disposition) do
    cond do
      lost_rows > 0 -> {"key_lost", partial_after_loss(disposition)}
      key_lost_reported?(subject_id, r) -> {"key_lost", disposition}
      true -> {:from_state, disposition}
    end
  end

  # Does the subject have ANY earlier erasure report with the outcome `key_lost`? The one question every reader of
  # "was this subject erased as key_lost" asks (`absent_disposition/2`, `key_lost_disclosure/4`, `key_lost?/2`, the
  # oracle's key attestation through `key_lost_report/2`).
  defp key_lost_reported?(subject_id, r), do: r.exists?(key_lost_reports(subject_id))

  defp key_lost_reports(subject_id), do: from(p in Report, where: p.subject_id == ^subject_id and p.outcome == "key_lost")

  # How many of the subject's rows are recorded `key_lost` (before any seal of this call).
  defp key_lost_rows(subject_id, r) do
    r.one(from(v in VaultRow, where: v.subject_id == ^subject_id and v.state == "key_lost", select: count(v.token)))
  end

  # The pseudonym the withdrawal arms ran under belongs to the key that exists now; index rows keyed by the pseudonym of
  # the key recorded lost cannot be matched, so the disclosure says so.
  defp partial_after_loss(:performed), do: :performed_after_loss
  defp partial_after_loss(other), do: other

  defp absent_disposition(subject_id, r) do
    lost? =
      r.exists?(from(v in VaultRow, where: v.subject_id == ^subject_id and v.state == "key_lost")) or
        key_lost_reported?(subject_id, r)

    if lost?, do: :key_lost, else: :absent
  end

  # `:ok` when the store's `:absent` is the truth about this subject: its key was not live at STEP 0
  # (`disposition != :performed`) and the vault holds no live row. Otherwise `{:error, {:kms_key_missing, live_rows}}`.
  defp key_not_lost(subject_id, disposition, r) do
    case live_rows(subject_id, r) do
      {:ok, 0} when disposition != :performed -> :ok
      {:ok, rows} -> {:error, {:kms_key_missing, rows}}
      {:error, _} = unreadable -> unreadable
    end
  end

  # The number of live vault rows of the subject: `0` unless the vault holds them (`Samen.Vault.vault_state/2` is
  # `:live`). A vault that cannot be read is `{:error, {:vault_state_unreadable, message}}`.
  defp live_rows(subject_id, r) do
    if Vault.vault_state(subject_id, r) == :live do
      {:ok, r.aggregate(from(v in VaultRow, where: v.subject_id == ^subject_id and v.state == "active"), :count)}
    else
      {:ok, 0}
    end
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, {:vault_state_unreadable, Exception.message(e)}}
  end

  defp record_pending(subject_id, ref, r) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    tiers = %{"pending" => %{"subject_ref" => ref, "disposition" => "performed"}}

    result =
      case pending_row(subject_id, r) do
        nil ->
          %Report{}
          |> Ecto.Changeset.cast(
            %{subject_id: subject_id, outcome: @pending_outcome, tiers: tiers, recorded_at: now},
            [:subject_id, :outcome, :tiers, :recorded_at]
          )
          |> r.insert()

        %Report{} = row ->
          row |> Ecto.Changeset.cast(%{tiers: tiers, recorded_at: now}, [:tiers, :recorded_at]) |> r.update()
      end

    case result do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp pending_row(subject_id, r) do
    r.one(
      from(p in Report,
        where: p.subject_id == ^subject_id and p.outcome == ^@pending_outcome,
        order_by: [desc: p.recorded_at],
        limit: 1
      )
    )
  end

  defp recover_reference(subject_id, r, acknowledge?) do
    case pending_row(subject_id, r) do
      %Report{tiers: %{"pending" => %{"subject_ref" => ref}}} when is_binary(ref) ->
        {:ok, ref, :performed}

      _ ->
        cond do
          completed_report?(subject_id, r) -> {:ok, nil, :shredded}
          acknowledge? -> {:ok, nil, :lost_acknowledged}
          true -> lost_reference(subject_id, r)
        end
    end
  rescue
    e -> {:error, {:pseudonym_unavailable, Exception.message(e)}}
  end

  defp completed_report?(subject_id, r) do
    r.exists?(from(p in Report, where: p.subject_id == ^subject_id and p.outcome in ^@completed_outcomes))
  end

  # The key is gone and nothing durable says which fold-index rows were the subject's: that cannot be rebuilt, and
  # finishing the erasure would report derived AI context as withdrawn when it is not. Write an operator-action report
  # (token-only) and refuse.
  defp lost_reference(subject_id, r) do
    case r.one(
           from(p in Report,
             where: p.subject_id == ^subject_id and p.outcome == "operator_action_required",
             order_by: [desc: p.recorded_at],
             limit: 1
           )
         ) do
      %Report{} = existing -> {:error, {:shred_reference_lost, existing}}
      nil -> write_lost_reference_report(subject_id, r)
    end
  end

  defp write_lost_reference_report(subject_id, r) do
    attrs = %{
      subject_id: subject_id,
      outcome: "operator_action_required",
      tiers: %{
        "derived_summaries" => %{"invalidation" => "unavailable", "reason" => "shred_reference_lost"},
        "operator_action" =>
          "key destroyed but no recorded subject_ref: derived AI summaries citing this subject cannot be " <>
            "withdrawn automatically; re-run with acknowledge_lost_reference: true only after a manual review"
      },
      recorded_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
    }

    case %Report{}
         |> Ecto.Changeset.cast(attrs, [:subject_id, :outcome, :tiers, :recorded_at])
         |> r.insert() do
      {:ok, report} -> {:error, {:shred_reference_lost, report}}
      # still refused, but the operator report itself could not be written: say so, tagged
      {:error, reason} -> {:error, {:shred_reference_lost_unreported, reason}}
    end
  end

  @doc """
  Erasures that started (the key was live and a resume marker was committed) and have not completed — one entry per
  subject with a `"pending"` marker row. After a successful `shred/2` there is none; a leftover marker means a
  `shred/2` died part-way and must be re-run (it resumes from the marker). Token-only: subject id and recorded time.
  """
  @spec pending(keyword()) :: [%{subject_id: String.t(), recorded_at: DateTime.t()}]
  def pending(opts \\ []) do
    r = Keyword.get(opts, :repo) || default_repo()

    r.all(
      from(p in Report,
        where: p.outcome == ^@pending_outcome,
        order_by: [asc: p.recorded_at],
        select: %{subject_id: p.subject_id, recorded_at: p.recorded_at}
      )
    )
  end

  @stuck_after_seconds 900

  @doc """
  Report every erasure whose resume marker is older than `:max_age_seconds` (default #{@stuck_after_seconds}) — a stuck
  erasure. While a marker exists it links the subject id to the pseudonym that keys the retained fold-source rows
  (and it persists in backups taken meanwhile), so a marker that does not clear is both an unfinished erasure and a
  re-linkage: an operator must see it. Value-free: one `Samen.Observability.Failure` log line + telemetry per stuck
  marker, carrying no subject id and no pseudonym. Returns the number reported. Called on every `Samen.Retention.sweep/2`.

  Options: `:repo`, `:now` (default `DateTime.utc_now/0`), `:max_age_seconds`.
  """
  @spec report_stuck(keyword()) :: non_neg_integer()
  def report_stuck(opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    cutoff = DateTime.add(now, -Keyword.get(opts, :max_age_seconds, @stuck_after_seconds), :second)
    stuck = Enum.filter(pending(opts), &(DateTime.compare(&1.recorded_at, cutoff) == :lt))
    Enum.each(stuck, fn _ -> Samen.Observability.Failure.report_write(:erasure_stuck_marker, nil, :marker_not_cleared) end)
    length(stuck)
  rescue
    e ->
      Samen.Observability.Failure.report(:erasure_pending_read, nil, e)
      0
  end

  # The STEP 0 pseudonym read and its DISPOSITION TABLE (ADR-048 §7.3; the C4 ruling in
  # `_orch-runs/.../nodes/C4R/work/fail-closed.md`):
  #
  # The THIRD element is D-01's DISPOSITION (operator ruling 2026-09-09). `:absent` and
  # `:shredded` both yield a `nil` ref, but they are NOT the same fact, and collapsing them —
  # as this function did before D-01 — is what left the erasure report unable to say whether
  # derived-summary invalidation was performed. The ref drives the withdrawal arms; the
  # disposition drives the DISCLOSURE (`derived_summaries_tier/1`). Token-only, never PII.
  #
  #   {:ok, pseudonym}      -> {:ok, hex ref, :performed}
  #                                            — the normal path; threads into seal_db_tiers/13
  #   {:error, :absent}     -> {:ok, nil, :absent}
  #                                            — AUTHORITATIVE: the subject never had a DEK, so
  #                                              no subject_ref keyed to one can exist
  #   {:error, :shredded}   -> {:ok, nil, :shredded}
  #                                            — AUTHORITATIVE: the DEK is provably gone, so every
  #                                              index row is ALREADY permanently unlinkable.
  #                                              The DISCLOSED CARVE-OUT: the criterion's literal
  #                                              phrasing is "other than :absent", but a strict
  #                                              fail-closed here would break the shipped
  #                                              idempotency contract (`erasure_test.exs`
  #                                              RED PATH C — a second shred stays positive and
  #                                              writes a second report). `:shredded` is not an
  #                                              outage; it is a positive statement that the key
  #                                              is gone, which is the very condition that makes
  #                                              the rows inert. Fail-closed is not wrong here —
  #                                              it simply has no residue left to protect.
  #   anything else         -> FAIL CLOSED     — :unavailable, :not_configured, :not_implemented,
  #                                              a timeout, an unexpected term, a raise. This is
  #                                              byte-for-byte the posture the `Kms.shred/1` arm
  #                                              above already takes for the key store itself.
  defp pseudonym_ref(subject_id) do
    case Vault.pseudonym(subject_id) do
      {:ok, pseudonym} when is_binary(pseudonym) ->
        {:ok, Samen.AI.Agent.Compaction.encode_ref(pseudonym), :performed}

      {:error, :absent} ->
        {:ok, nil, :absent}

      {:error, :shredded} ->
        {:ok, nil, :shredded}

      other ->
        {:error, {:pseudonym_unavailable, pseudonym_reason(other)}}
    end
  rescue
    e -> {:error, {:pseudonym_unavailable, Exception.message(e)}}
  end

  defp pseudonym_reason({:error, reason}), do: reason
  defp pseudonym_reason(other), do: other

  # STEP 2–5 in one transaction. `outcome_mode` is `:from_state` (derive from the
  # seal result — "shredded" on the first call that seals rows, "already_shredded"
  # on an idempotent later call) or a fixed string (e.g. "absent").
  defp seal_db_tiers(subject_id, attestation, outcome_mode, actor_id, org_id, r, rollup_opts, file_opts, bidx_specs, custom_bag_specs, record_bag_specs, subject_ref, disposition, lost_rows) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    multi =
      Ecto.Multi.new()
      # STEP 2 — SHREDDED sentinel on vault rows. Idempotent (only stamps rows
      # not already sealed). Returns the number newly sealed.
      |> Ecto.Multi.update_all(
        :seal_vault,
        from(v in VaultRow, where: v.subject_id == ^subject_id and v.state != "shredded"),
        set: [state: "shredded", erased_at: now, updated_at: now]
      )
      # STEP 3 — redact registered non_pii! plaintext columns (the carve-out).
      |> Ecto.Multi.run(:redact_non_pii, fn repo, _changes ->
        {:ok, count, details} = NonPii.redact_for_subject(subject_id, repo)
        {:ok, %{count: count, details: details}}
      end)
      # STEP 3b — rebuild-or-exclude-on-erasure for every registered rollup (T2.3
      # (b)). A derived aggregate computed BEFORE the shred can still encode the
      # subject (key-shred does not touch a count) — so each rollup is governed
      # separately: REBUILD without the subject where the raw partitions are
      # retained, or EXCLUDE/SUPPRESS the derived row where the window is
      # archived/detached. Runs INSIDE the erasure tx so it commits atomically
      # with the sentinel/redaction/report.
      |> Ecto.Multi.run(:rollups, fn repo, _changes ->
        {:ok, Samen.Rollup.erase_subject(subject_id, repo, rollup_opts)}
      end)
      # STEP 3c — file-blob erasure arm (ADR-046 §4.3 D4). Raw stored file bytes live
      # OUTSIDE the per-subject-DEK envelope, so key-shred does not reach them: this arm
      # deletes the subject's file blobs through the governed, ref-counted, fail-honest
      # Samen.Files.delete_file/3 chokepoint (last-reference-aware — a blob a NON-erased
      # clone still references survives, T130). Fail-soft: a file whose blob cannot be
      # reached is recorded, never rolls back the subject's vault erasure.
      |> Ecto.Multi.run(:file_blobs, fn repo, _changes ->
        # `{:error, {:files_unreadable, _}}` rolls the transaction back: the marker survives, the retry resumes
        Samen.Files.Erasure.erase_subject(subject_id, repo, file_opts)
      end)
      # STEP 3d — blind-index erasure arm (ADR-046 §4.1 D1; amends ADR-035 §4.1). The
      # recomputable `email_bidx` HMAC lives OUTSIDE the per-subject-DEK envelope (it is
      # keyed on the shared, permanently-un-shreddable `sys:bidx`), so key-shred does not
      # reach it: left as-is it keeps an erased subject's email confirmable forever via an
      # equality oracle. This arm tombstones `email_bidx` to a fresh random sentinel — but
      # ONLY on principal-account erasure (the arm matches the credential/invitation OWNER's
      # own key; a per-tenant data-subject shred matches zero rows, so the org-less human's
      # cross-org login is never broken). Runs INSIDE the tx, fail-closed (pure in-DB write).
      |> Ecto.Multi.run(:blind_index, fn repo, _changes ->
        # Coverage was checked as the precondition (`BlindIndexErasure.plan/1`), so nothing here can need a
        # rescue: a failure of the in-DB write itself raises and rolls the transaction back.
        {:ok, Samen.Auth.BlindIndexErasure.erase_subject(subject_id, repo, bidx_specs)}
      end)
      # STEP 3e — Tier-1 custom-bag erasure arm (ADR-046 §4.2 D3). A `pii_declared: true`
      # custom field stores PLAINTEXT in the sealed `custom` jsonb bag (never vaulted), so
      # key-shred does not reach it and NonPii (whole-column) cannot redact it key-by-key.
      # This arm removes exactly the org's pii_declared keys from the subject's bag rows.
      # Runs INSIDE the tx, fail-closed (pure in-DB write).
      |> Ecto.Multi.run(:custom_bag, fn repo, _changes ->
        {:ok, Samen.CustomFields.Erasure.erase_subject(subject_id, repo, custom_bag_specs: custom_bag_specs)}
      end)
      # STEP 3f — Tier-2 custom-OBJECT record-bag erasure arm (ADR-046 §8 residual #2). A
      # custom object's `pii_declared: true` field stores PLAINTEXT in the shared `tnt_record`
      # attributes bag (never vaulted), so key-shred does not reach it — the analogue of the
      # Tier-1 bag, keyed via the record's opaque `refs` subject reference. This arm removes
      # exactly the object's pii_declared keys from the subject's records. Runs INSIDE the tx,
      # fail-closed (pure in-DB write).
      |> Ecto.Multi.run(:record_bag, fn repo, _changes ->
        {:ok, Samen.CustomObjects.Erasure.erase_subject(subject_id, repo, record_bag_specs: record_bag_specs)}
      end)
      # STEP 3f-b — ADR-048 §7.3 step 3, the BOUNDED WITHDRAWAL WALK over the fold LEDGERS
      # (C4). Runs BEFORE the index arm below on purpose: the walk resolves its targets from
      # the index rows (by `subject_ref`, regardless of their withdrawn stamp) and rewrites
      # each cited run's transcript through the SAME accepted `:advance` chokepoint, which
      # re-projects the ledger into the index. Doing the ledger first therefore leaves the
      # stamp as the LAST word on those rows. `nil` is the same recorded no-op as below.
      |> Ecto.Multi.run(:fold_ledger, fn repo, _changes ->
        case subject_ref do
          ref when is_binary(ref) ->
            # `{:error, {:fold_ledger_unavailable, _, _}}` aborts + rolls back the tx: the marker survives, the retry resumes
            Samen.AI.Agent.Compaction.withdraw(ref, repo: repo)

          nil ->
            {:ok, %{runs_walked: 0, folds_withdrawn: 0, rounds: 0, halted: :no_pseudonym}}
        end
      end)
      # STEP 3g — ADR-048 §7.3 step 3, the PROVENANCE-INDEX withdrawal arm (C4). The
      # pseudonym-keyed `ai_agent_fold_source` rows are NEUTRALIZED (stamped withdrawn),
      # never deleted: §7.3 keeps the rows and kills the key, and the key is already gone
      # by the time this runs. `subject_ref` is the STEP 0 capture — the only way to match
      # these rows now, since the pseudonym became uncomputable the instant STEP 1 ran.
      # `nil` means the STEP 0 read was authoritatively `:absent`/`:shredded`: there is no
      # ref, therefore nothing keyed to one, and the arm is a recorded no-op rather than a
      # silent skip.
      |> Ecto.Multi.run(:fold_sources, fn repo, _changes ->
        case subject_ref do
          ref when is_binary(ref) ->
            {:ok, Samen.AI.Agent.FoldSource.withdraw_subject(ref, repo, now: now)}

          nil ->
            {:ok, %{table: :no_pseudonym, rows_withdrawn: 0}}
        end
      end)
      # STEP 3h — the erasure is now complete in this transaction: drop the resume marker (`resolve_reference/3`). It
      # commits or rolls back WITH the arms above, so the marker survives exactly while some arm has not durably run.
      |> Ecto.Multi.delete_all(
        :clear_pending,
        from(p in Report, where: p.subject_id == ^subject_id and p.outcome == ^@pending_outcome)
      )
      # STEP 5 (built here, needs step 2/3/3b/3c results) — the erasure report.
      |> Ecto.Multi.run(:report, fn repo, changes ->
        {sealed, _} = changes.seal_vault
        %{count: redacted, details: redaction_details} = changes.redact_non_pii
        rollup_report = changes.rollups
        file_report = changes.file_blobs
        blind_index_report = changes.blind_index
        custom_bag_report = changes.custom_bag
        record_bag_report = changes.record_bag

        tiers =
          build_tiers(subject_id, attestation, sealed, redaction_details, rollup_report, file_report, blind_index_report, custom_bag_report, record_bag_report, repo, disposition, lost_rows)
        outcome = resolve_outcome(outcome_mode, subject_id, sealed, repo)

        report_attrs = %{
          subject_id: subject_id,
          attestation_id: attestation[:attestation_id],
          outcome: outcome,
          tiers: tiers,
          vault_rows_sealed: sealed,
          non_pii_rows_redacted: redacted,
          recorded_at: now
        }

        %Report{}
        |> Ecto.Changeset.cast(report_attrs, [
          :subject_id,
          :attestation_id,
          :outcome,
          :tiers,
          :vault_rows_sealed,
          :non_pii_rows_redacted,
          :recorded_at
        ])
        |> repo.insert()
      end)
      # STEP 4a — audit row on the reveal lifecycle log (event "erased").
      |> Ecto.Multi.run(:audit, fn repo, changes ->
        {sealed, _} = changes.seal_vault
        %{count: redacted} = changes.redact_non_pii
        outcome = changes.report.outcome

        # `strict: true`: the erasure record is the point of this step, so a failed chain write aborts the erasure
        # transaction (the retry is idempotent) instead of leaving a lifecycle row the chain never saw.
        Grants.write_audit(repo, %{
          event: "erased",
          subject_id: subject_id,
          actor_id: actor_id,
          # D-01 clause 5 — the run RECORDS the derived-summary disposition, not only the
          # report. Same value the `"derived_summaries"` report tier carries, from the same
          # `derived_summary_invalidation/1`. Token-only, never PII.
          detail:
            "outcome=#{outcome} attestation_id=#{attestation[:attestation_id] || "none"} " <>
              "vault_sealed=#{sealed} non_pii_redacted=#{redacted} " <>
              "derived_summary_invalidation=#{derived_summary_invalidation(disposition)}" <>
              acknowledged_detail(disposition)
        }, strict: true)
      end)
      # STEP 4b — append-only event tier row (T2.2: erasure events mirror to
      # aud_event carrying tokens only, never plaintext PII).
      |> Ecto.Multi.run(:aud_event, fn repo, changes ->
        {sealed, _} = changes.seal_vault
        %{count: redacted} = changes.redact_non_pii
        outcome = changes.report.outcome

        # Emit to the aud_event tier AND seal into the T4.3 hash chain (ADR-002).
        # Post-shred the erasure event survives on the tamper-evident chain (its hash
        # is over tokens, not plaintext) while the subject stays unrecoverable — the
        # doc's "immutable AND crypto-shreddable" resolution, proven by the shred test.
        Samen.AuditChain.Writer.write(repo, %{
          org_id: org_id,
          event_type: "erasure",
          subject_id: subject_id,
          actor_id: actor_id,
          # D-01 clause 5, the chain half — the tamper-evident record carries the same
          # derived-summary disposition token the report tier and the STEP 4a audit carry.
          detail:
            "outcome=#{outcome} vault_sealed=#{sealed} non_pii_redacted=#{redacted} " <>
              "attestation_id=#{attestation[:attestation_id] || "none"} " <>
              "derived_summary_invalidation=#{derived_summary_invalidation(disposition)}" <>
              acknowledged_detail(disposition),
          occurred_at: now
        })
      end)

    case r.transaction(multi) do
      {:ok, %{report: report}} ->
        {:ok, %{attestation: attestation, report: report}}

      {:error, _step, reason, _changes} ->
        {:error, {:erasure_tx_failed, reason}}
    end
  end

  # ---------------------------------------------------------------------------
  # Tier descriptors — what the T2.9 oracle reads (D7 report).
  # ---------------------------------------------------------------------------

  defp build_tiers(subject_id, attestation, sealed, redaction_details, rollup_report, file_report, blind_index_report, custom_bag_report, record_bag_report, repo, disposition, lost_rows) do
    remaining_active =
      repo.aggregate(
        from(v in VaultRow, where: v.subject_id == ^subject_id and v.state == "active"),
        :count
      )

    total_vault =
      repo.aggregate(from(v in VaultRow, where: v.subject_id == ^subject_id), :count)

    kms_tier =
      if lost_rows > 0, do: %{"key_lost_rows" => lost_rows}, else: %{}

    %{
      "kms" => Map.merge(kms_tier, %{
        # a key recorded lost is neither destroyed by this system nor never made: its own disclosed state
        "state" => if(disposition == :key_lost, do: "key_lost", else: to_string(attestation[:state])),
        "attestation_id" => attestation[:attestation_id],
        # Oracle check-3: a positive :shredded tombstone is required. We surface
        # the state so the oracle can assert it (:absent/:active => FAIL there).
        "positive_tombstone" => attestation[:state] == :shredded,
        # Oracle check-2b (Gate-0 P2 shred defence-in-depth): the wrapped DEK must
        # be ACTUALLY destroyed, not merely tombstoned. false == key gone == good.
        "key_material_present" => Kms.adapter().key_material_present?(subject_id)
      }),
      "vault" => %{
        "rows_total" => total_vault,
        "rows_sealed_this_call" => sealed,
        # The invariant the oracle asserts: NO vault row for the subject is still
        # "active" after erasure. (0 active == sealed.)
        "rows_still_active" => remaining_active
      },
      "registered_non_pii" => %{
        # The carve-out tier: assert row-level redaction ran.
        "columns" => redaction_details
      },
      # Derived-aggregate tier (T2.3): the per-rollup rebuild-or-exclude report —
      # each entry is `%{"rollup" => name, "arm" => "rebuild"|"suppress",
      # "rows_affected" => n}`. The oracle asserts every registered rollup was
      # governed (rebuilt subject-free or the subject's derived rows suppressed);
      # a registered rollup ABSENT from this list on a post-shred report is a
      # fail-closed gap.
      "rollups" => rollup_report,
      # File-blob tier (ADR-046 §4.3 D4): the per-file-resource report of blobs the
      # erasure arm deleted for the subject (last-reference-aware). Empty when no file
      # erasure spec is registered. Token-only (counts + resource name, never a key).
      "file_blobs" => file_report,
      # Blind-index tier (ADR-046 §4.1 D1): the per-resource report of `email_bidx`
      # columns tombstoned for the subject (principal-account erasure only). Empty when
      # no blind-index spec is registered, or when this is a per-tenant data-subject shred
      # (no owning-principal row matches). Token-only (counts + resource label).
      "blind_index" => blind_index_report,
      # Custom-bag tier (ADR-046 §4.2 D3): the per-resource report of `pii_declared`
      # bag keys redacted from the subject's rows. Empty when no custom-bag spec is
      # registered. Token-only (row/key counts + resource label, never a key value).
      "custom_bag" => custom_bag_report,
      # Custom-OBJECT record-bag tier (ADR-046 §8 residual #2): the per-object report of
      # `pii_declared` keys redacted from the subject's `tnt_record` rows. Empty when no
      # record-bag spec is registered. Token-only (row/key counts + object label).
      "record_bag" => record_bag_report,
      # Derived-summary invalidation tier (D-01, operator ruling 2026-09-09) — the erasure
      # report DISCLOSES whether the §7.3 derived-summary invalidation could be performed for
      # this subject, and WHY NOT when it could not. Before D-01 a report written after a
      # `{:error, :shredded}` STEP 0 read was INDISTINGUISHABLE from one written after a clean
      # invalidation: the report claimed a clean erasure while the subject's derived AI
      # summaries survived un-invalidated. That is the repo's own fail-honest lie
      # (ADR-014/024/026) wearing an erasure hat. Token-only, never PII.
      "derived_summaries" => derived_summaries_tier(disposition)
    }
  end

  # D-01's disclosure, keyed off the STEP 0 disposition (`pseudonym_ref/1`). `:absent` and
  # `:shredded` MUST stay distinct here — collapsing them back into one value is exactly the
  # defect D-01 was raised against.
  defp derived_summaries_tier(disposition) do
    %{
      "invalidation" => derived_summary_invalidation(disposition),
      "reason" => derived_summary_reason(disposition)
    }
  end

  # The operator override is AUDITED: the lifecycle row (which already carries `actor_id`) names it.
  defp acknowledged_detail(:lost_acknowledged), do: " acknowledged_lost_reference=true"
  defp acknowledged_detail(_), do: ""

  defp derived_summary_invalidation(:performed), do: "performed"
  defp derived_summary_invalidation(:shredded), do: "unavailable"
  defp derived_summary_invalidation(:lost_acknowledged), do: "unavailable"
  defp derived_summary_invalidation(:absent), do: "not_applicable"
  # withdrawn for the key that exists now; the rows of the key recorded lost could not be matched
  defp derived_summary_invalidation(:performed_after_loss), do: "partial"
  # the pseudonym was keyed off the lost key: the fold-index rows cannot be matched, and the report says so
  defp derived_summary_invalidation(:key_lost), do: "unavailable"

  defp derived_summary_reason(:performed), do: nil
  defp derived_summary_reason(:shredded), do: "pseudonym_shredded"
  defp derived_summary_reason(:lost_acknowledged), do: "shred_reference_lost_acknowledged"
  defp derived_summary_reason(:absent), do: "no_dek"
  defp derived_summary_reason(:key_lost), do: "key_recorded_lost"
  defp derived_summary_reason(:performed_after_loss), do: "key_recorded_lost"

  # ---------------------------------------------------------------------------
  # Read side — the oracle / operator consumes these.
  # ---------------------------------------------------------------------------

  @doc """
  The most recent erasure report for a subject (T2.9 consumes this), or `nil`.
  """
  @spec latest_report(String.t(), keyword()) :: Report.t() | nil
  def latest_report(subject_id, opts \\ []) do
    r = Keyword.get(opts, :repo) || default_repo()

    r.one(
      from(rep in Report,
        # a "pending" resume marker is not a report (it has no tiers/attestation to read)
        where: rep.subject_id == ^subject_id and rep.outcome != ^@pending_outcome,
        order_by: [desc: rep.recorded_at],
        limit: 1
      )
    )
  end

  @doc """
  Has `subject_id` been erased? True iff ALL of:

    1. the KMS attests `:shredded` (positive tombstone — system of record), AND
    2. the wrapped DEK is **actually gone** from the key store
       (`key_material_present?/1 == false`) — defence in depth over the tombstone
       (Gate-0 vault-stack fix, P2): a tombstone written while the key survives is
       NOT a real erasure, so we key on ACTUAL key-material destruction, not the
       tombstone alone, AND
    3. no vault row for the subject is still `"active"` (DB-tier sentinel witness).

  Any of these failing → `false` (fail closed). A subject that was ever erased as `key_lost` is NOT `erased?`: some of its rows were under a key this system did
  not destroy (see `key_lost?/2`).
  """
  @spec erased?(String.t(), keyword()) :: boolean()
  def erased?(subject_id, opts \\ []) do
    r = Keyword.get(opts, :repo) || default_repo()

    with {:ok, %{state: :shredded}} <- Kms.adapter().attest(subject_id),
         # P2 defence-in-depth: the key material must ACTUALLY be destroyed, not
         # merely tombstoned. A surviving DEK means the ciphertext is recoverable.
         false <- Kms.adapter().key_material_present?(subject_id) do
      active =
        r.aggregate(
          from(v in VaultRow, where: v.subject_id == ^subject_id and v.state == "active"),
          :count
        )

      # a subject whose erasure completed as `key_lost` had rows under a key this system did not destroy: not erased
      active == 0 and not key_lost?(subject_id, opts)
    else
      _ -> false
    end
  end

  @doc """
  The earliest erasure report of `subject_id` with the outcome `key_lost`, or `nil`: the subject's key had been recorded
  lost (`Samen.Kms.Reconcile`) when it was erased, so its remaining arms ran and its rows were sealed, but no key was
  destroyed by this system for them. Once a subject has such a report, every later erasure of it is `key_lost` too, so this
  answers "was it ever erased as key_lost", not "what was the latest outcome".
  """
  @spec key_lost_report(String.t(), keyword()) :: Report.t() | nil
  def key_lost_report(subject_id, opts \\ []) do
    r = Keyword.get(opts, :repo) || default_repo()
    r.one(from(p in key_lost_reports(subject_id), order_by: [asc: p.recorded_at], limit: 1))
  end

  @doc """
  Was `subject_id` ever erased as `key_lost` (see `key_lost_report/2`)? Never true for a subject that was only shredded.
  """
  @spec key_lost?(String.t(), keyword()) :: boolean()
  def key_lost?(subject_id, opts \\ []), do: key_lost_report(subject_id, opts) != nil

  # Resolve the report outcome. A fixed string (e.g. "absent") passes through.
  # For `:from_state` we distinguish the FIRST erasure (rows newly sealed > 0)
  # from an idempotent later call (0 newly sealed but the subject already has
  # sealed vault rows) — so the report/audit trail shows both calls faithfully.
  defp resolve_outcome(mode, _subject_id, _sealed, _repo) when is_binary(mode), do: mode

  defp resolve_outcome(:from_state, subject_id, sealed, repo) do
    cond do
      sealed > 0 ->
        "shredded"

      repo.aggregate(from(v in VaultRow, where: v.subject_id == ^subject_id), :count) > 0 ->
        # All rows already sealed by a prior call — idempotent re-run.
        "already_shredded"

      true ->
        # Key shredded, no vault rows at all (plaintext-only subject or already
        # cleaned). Still a positive erasure.
        "shredded"
    end
  end

  defp default_repo do
    Samen.Repo.configured!([:non_pii_repo, :reveal_grant_repo, :verify_repo], "Samen.Erasure")
  end
end
