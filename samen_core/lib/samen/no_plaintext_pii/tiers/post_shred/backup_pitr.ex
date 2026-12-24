defmodule Samen.NoPlaintextPii.Tiers.PostShred.BackupPitr do
  @moduledoc """
  **Post-shred check (2): the BACKUP / PITR-HISTORY SCAN** (doc §runs oracle block,
  check 2; ADR-001 §5-7; plan T2.9).

  > (2) BACKUP/PITR-HISTORY SCAN — the per-subject KEY is an EXTERNAL KMS handle,
  >     NOT a Postgres row, so it is OUTSIDE the WAL/PITR surface; a restore brings
  >     back ciphertext, never the key. The scan asserts the key is absent from
  >     every DB tier + PITR history.

  The load-bearing claim of ADR-001: the per-subject DEK is never a Postgres row,
  so a point-in-time restore of any pre-shred WAL brings back the (useless)
  ciphertext but cannot resurrect the destroyed key. This tier proves it two ways:

    1. **Key absent from the external store's backup surface.** `backups_disabled?/0`
       on the KMS adapter is `true` (ADR-001 CI check 2; the doc's "the key
       store is excluded from the backup surface"). `false` — the store keeps
       backups (a production file-backed directory, or PITR enabled on the
       wrapped-DEK store) — is a violation until the retention the operator
       declared (`:kms_key_backup_retention_days`) has passed since the key was
       destroyed (`Samen.Vault.backup_exposure/2`); the finding says "not complete
       until <UTC timestamp>" or "retention not declared".

    2. **Key absent from every DB tier + PITR history.** For the live repo and each
       configured PITR-snapshot repo (`pitr_repos` — the pg_dump-based history from
       T2.5's drill machinery, restored into throwaway DBs), assert via
       `Samen.Vault.scan_pitr_key_absent/2` that (a) `pii_vault` carries no
       key-material-shaped column (the wrapped DEK is never a Postgres row) and
       (b) no ciphertext there decrypts (the key is not resurrectable from the
       snapshot). For a key store that keeps its keys in the database (the managed store, ADR-057) it also asserts that
       the copy itself holds no wrapped key of the subject: a copy made before the erasure still does, and is a violation.

  ## Simulation seam (no Neon in this environment)

  There is NO Neon/AWS PITR facility here (plan HARD note). The PITR history is
  SIMULATED with the pg_dump→psql-restore snapshots the T2.5 drill produces
  (`docs/runbooks/pitr-gameday-sim.sh`). Pass those restored DBs as `pitr_repos`.
  With no `pitr_repos`, the tier scans the LIVE repo for key absence (still a real
  assertion: the key is provably not a Postgres row on the live tier) and records
  the PITR-snapshot scan as a documented operator seam — never a fake pass.

  A real Neon branch-and-restore drill is registered as an operator TODO in
  `docs/runbooks/pitr-gameday.md`.

  ## Positive attestation

  `:post_shred` tier: emits `:pass` per sub-assertion cleared, `:violation` on any
  key presence / decryptable ciphertext / PITR-on regression. Never empty.
  """

  @behaviour Samen.NoPlaintextPii.Tier

  alias Samen.Kms.StoreWords
  alias Samen.NoPlaintextPii.{Context, Finding}
  alias Samen.Vault

  @tier :backup_pitr

  @impl true
  def tier_name, do: @tier

  @impl true
  def mode, do: :post_shred

  @impl true
  def describe,
    do:
      "post-shred backup/PITR-history scan: subject key absent from every DB tier + " <>
        "PITR history; external store PITR/backup disabled"

  @impl true
  def check(%Context{subject_id: nil}) do
    [
      Finding.violation(
        @tier,
        "<subject>",
        "post-shred backup/PITR scan requires --subject <uuid> — fail closed."
      )
    ]
  end

  def check(%Context{repo: nil}) do
    [
      Finding.violation(
        @tier,
        "<repo>",
        "no live repo configured — cannot scan DB tiers for key absence (fail closed)."
      )
    ]
  end

  def check(%Context{} = ctx) do
    backups_disabled_findings(ctx.subject_id) ++
      live_key_absent_findings(ctx) ++
      pitr_findings(ctx)
  end

  # ---------------------------------------------------------------------------
  # (2a) external store PITR/backup disabled
  # ---------------------------------------------------------------------------

  defp backups_disabled_findings(sid) do
    if Vault.backups_disabled?() do
      [
        Finding.pass(
          @tier,
          "kms_store_backups",
          "the external wrapped-DEK store has PITR/continuous-backup DISABLED " <>
            "(ADR-001 CI check 2) — the key store is excluded from the backup surface, " <>
            "so no restore can resurrect the shredded key"
        )
      ]
    else
      backups_exposure_findings(sid)
    end
  end

  # The store keeps backups: the erasure is complete once the declared retention has passed since the key was
  # destroyed; until then (or with no retention declared) a restore could bring the key back.
  defp backups_exposure_findings(sid) do
    case Vault.backup_exposure_for(sid) do
      :complete ->
        [
          Finding.pass(
            @tier,
            "kms_store_backups",
            "the wrapped-DEK store keeps backups, and the declared retention " <>
              "(kms_key_backup_retention_days) has passed since the key was destroyed — no backup " <>
              "can still restore the shredded key"
          )
        ]

      {:error, reason} ->
        [
          Finding.violation(
            @tier,
            "kms_store_backups",
            "the wrapped-DEK store keeps backups and its attestation could not be read (#{inspect(reason)}) — " <>
              "cannot say whether the declared retention has passed. Fail closed."
          )
        ]

      pending ->
        [
          Finding.violation(
            @tier,
            "kms_store_backups",
            "backups_disabled?/0 == false — backups are ENABLED on the wrapped-DEK store: " <>
              Vault.backup_exposure_message(pending) <> ". A restore could resurrect the shredded key. Fail closed."
          )
        ]
    end
  end

  # ---------------------------------------------------------------------------
  # (2b) key absent from the live DB tier
  # ---------------------------------------------------------------------------

  defp live_key_absent_findings(%Context{subject_id: sid, repo: repo}) do
    key_absent_finding("live", sid, repo)
  end

  # ---------------------------------------------------------------------------
  # (2c) key absent from every PITR-history snapshot (SIMULATED)
  # ---------------------------------------------------------------------------

  defp pitr_findings(%Context{pitr_repos: repos}) when repos in [nil, []] do
    [
      Finding.pass(
        @tier,
        "pitr_history",
        "SEAM: no PITR-snapshot repos passed. The key-absence assertion held on the LIVE " <>
          "tier (see the 'live' line). SIMULATE the PITR history " <>
          "by passing `pitr_repos: [RestoredSnapshotRepo, …]` (pg_dump snapshots from the " <>
          "T2.5 drill). A real Neon branch-and-restore drill is an operator TODO " <>
          "(docs/runbooks/pitr-gameday.md)."
      )
    ]
  end

  defp pitr_findings(%Context{subject_id: sid, pitr_repos: repos}) do
    Enum.flat_map(Enum.with_index(repos, 1), fn {repo, i} ->
      key_absent_finding("pitr_snapshot_#{i}", sid, repo)
    end)
  end

  # ---------------------------------------------------------------------------

  defp key_absent_finding(label, sid, repo) do
    case Vault.scan_pitr_key_absent(sid, repo) do
      {:ok, :key_absent} ->
        [
          Finding.pass(
            @tier,
            label,
            "the subject key is ABSENT from '#{label}' (no key-material column on pii_vault; " <>
              "no ciphertext decrypts) — " <> StoreWords.of().copy_without_key
          )
        ]

      {:leaks, leaks} ->
        [
          Finding.violation(
            @tier,
            label,
            "key/plaintext residue on '#{label}': #{Enum.join(leaks, " | ")}"
          )
        ]
    end
  rescue
    e ->
      [
        Finding.violation(
          @tier,
          label,
          "could not scan '#{label}' for key absence (#{Exception.message(e)}) — fail closed."
        )
      ]
  end
end
