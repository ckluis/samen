defmodule Samen.Dsar do
  @moduledoc """
  DSAR — Data Subject Access Request export (F3.3; G19). The read-side mirror of
  `Samen.Erasure`: where erasure DESTROYS a subject's data, `export_subject/2`
  GATHERS it into a structured, plane-correct bundle a controller can hand a subject
  under GDPR Art. 15 / CCPA — and records the access on the tamper-evident audit log,
  exactly as erasure records the destruction.

  ## Walks the subject's vault (the authoritative PII store)

  A subject's PII lives as per-subject-encrypted rows in `pii_vault` (keyed by
  `subject_id`); domain rows carry only FK tokens. So the bundle is built by walking
  the subject's vault rows and resolving each to its plane-correct value, plus
  the subject's audit-chain trail (already token-only). This is the same subject-keyed
  spine `Samen.Erasure.shred/2` seals.

  ## One record, and what the bundle says about its own limits

  A vault subject is ONE record: `subject_id` is the primary key of the record that owns the field. A person who is a
  contact, a user and a support contact is three subjects, exported one by one. The bundle never leaves something out
  silently:

    * `withheld` names every secret-class field held (`Samen.Vault.Class`: a TOTP secret, a signing secret) with the
      reason. The value is never decrypted, on any plane.
    * `not_included` names the kinds of data outside the vault: the record's clear columns, custom fields, files, agent
      transcripts, other records (`Samen.Dsar.Records.not_included/5`).
    * `records` names the record, its organisation and when it was archived. An archived record is exported like a live one,
      and so is one of a suite that is off (`Samen.Suites`): `suite_off` names the suite, because the app shows the record nowhere.
    * each value has `current`: `true` for the value the record holds now, `false` for an earlier one that is still
      stored, `nil` when no record was found to compare with.
    * a value the key store cannot open now is `"[unreadable]"`. `"[shredded]"` is said only of a destroyed key.

  ## Bound to the organisation that owns the record

  `:org_id` is REQUIRED (ADR-046 §4.5). A missing org, or the reserved `"__global__"` system chain, is refused
  (`{:error, :org_id_required}`). `pii_vault` has no organisation column, so the organisation is read from the record:

    * the record belongs to another organisation: `{:error, :subject_not_in_org}`, on every plane;
    * the record belongs to this one: `organization.checked` is `true`;
    * it cannot be told (no record with this id, a record without an organisation, no registered resource):
      `organization.checked` is `false` with the reason, and the TENANT plane gets every value masked. The tenant plane
      reads in clear because the organisation owns the data; where that is not established, it does not. The operator
      plane is unaffected: its clear values come from a reveal grant that names this very subject.

  The audit trail is filtered to the organisation (`ach_org_id`), so a subject with events on org A's chain and on org
  B's chain, exported for org A, shows only org A's.

  ## Two-plane split — plaintext derives from a REAL authorization, never a caller boolean

  The bundle is built on a PLANE and never leaks across it. Plaintext is produced ONLY for:

    * `:tenant`   — the organisation that owns the record (checked, see above) → plaintext (no
      reveal grant needed; the tenant is the data owner).
    * `:operator` — cross-tenant / control plane → every value is `••••` (`Masked.mask/0`)
      UNLESS a GENUINE, live reveal grant (distinct-party approved) covers the subject. That
      decision is made by the REAL grant model (`Samen.Reveal.grant_checker/0` — default
      `DenyAll`), NEVER by a caller-asserted boolean: a caller cannot pass `grant?: true` to
      force plaintext. A masked value is NEVER the plaintext, NEVER the ciphertext, and NEVER a
      `vt_*`/token — the same discipline the per-plane masking tests enforce on every surface.

  The DEFAULT plane is `:operator` (fail-closed): an export with no explicit authorization masks
  — never plaintext-by-default. A shredded subject's field resolves to the `"[shredded]"`
  sentinel (the ciphertext is undecryptable — honest absence, not a fabricated value).

  ## Records the access — a HARD PRECONDITION of returning the bundle (O9)

  Every export appends a `dsar_export` event to the subject's hash chain (tokens
  only — plane, counts and whether the organisation was checked, never the exported plaintext), so a subject-access is
  itself on the tamper-evident lifecycle log. That access record is NON-REPUDIATION on a
  GDPR Art. 15 compliance surface — it is the load-bearing "who exported whose data"
  artifact. So the append is a PRECONDITION of handing back the bundle, NOT best-effort:
  if the audit append fails (repo down, missing `aud_chain` table, seq contention), the
  export FAILS with `{:error, {:audit_write_failed, reason}}` and the caller gets NO
  bundle. `export_subject/2` never returns an export it could not account for.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.AuditChain
  alias Samen.AuditChain.Entry
  alias Samen.Dsar.Records
  alias Samen.Masked
  alias Samen.Reveal
  alias Samen.Reveal.Context
  alias Samen.Vault
  alias Samen.Vault.VaultRow

  @shredded_sentinel "[shredded]"
  # a value whose key an operator recorded lost: not shredded (nobody destroyed that key), not readable either
  @key_lost_sentinel "[key lost]"
  # a value the key store could not open for any other reason: an outage or a missing key is not an erasure
  @unreadable_sentinel "[unreadable]"
  @withheld_note "Held by the app. Withheld because it is a sign-in or signing secret."

  @type plane :: :tenant | :operator

  @type bundle :: %{
          subject_id: String.t(),
          plane: plane(),
          exported_at: DateTime.t(),
          organization: Records.organization(),
          records: [map()],
          personal_data: [map()],
          withheld: [map()],
          not_included: [map()],
          audit_trail: [map()]
        }

  @doc """
  Export the vaulted fields of the record `subject_id` as a plane-correct bundle, naming what it withholds
  (`withheld`) and what it does not hold (`not_included`).

  `opts`:
    * `:repo`     — the vault/chain repo (defaults to the erasure default repo).
    * `:plane`    — `:operator` (DEFAULT, fail-closed masked) or `:tenant` (the data owner,
      plaintext). Never plaintext-by-default: the default plane masks.
    * `:org_id`   — **REQUIRED** — the org that owns the record (checked against the record; the audit
      trail is filtered to it and the export event rides that org's chain). A missing org, or the
      reserved `"__global__"` chain, is refused with `{:error, :org_id_required}` (fail-closed; ADR-046 §4.5).
    * `:actor`    — operator-plane only: the operator principal whose LIVE reveal grant is
      checked against the REAL grant model. No actor / no grant → masked.
    * `:grant`    — override the grant checker module (defaults to `Samen.Reveal.grant_checker/0`;
      injectable for tests). There is NO caller-asserted `grant?` boolean — plaintext derives
      from a genuine grant, never a caller assertion.
    * `:actor_id` — who ran the export (recorded in the audit event).
    * `:domains`  — the domains the record is looked up in (defaults to `Samen.HostDomains.registry/0`).

  Returns `{:ok, bundle}` on success. The bundle NEVER contains a token or ciphertext;
  masked values are `Masked.mask/0`. Returns `{:error, :org_id_required}` if no real org was
  asserted, `{:error, :subject_not_in_org}` if the record belongs to another org, or
  `{:error, {:audit_write_failed, reason}}` if the mandatory `dsar_export` access record could not be
  written — the export is refused rather than handed back unaccounted-for (O9).
  """
  @spec export_subject(String.t(), keyword()) :: {:ok, bundle()} | {:error, term}
  def export_subject(subject_id, opts \\ []) when is_binary(subject_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    plane = Keyword.get(opts, :plane, :operator)
    actor = Keyword.get(opts, :actor)
    actor_id = Keyword.get(opts, :actor_id, "system:dsar")

    resources = Records.resources(Keyword.get(opts, :domains))

    with {:ok, org_id} <- require_org(Keyword.get(opts, :org_id)),
         {:ok, located} <- Records.locate(subject_id, org_id, repo, resources) do
      masked? = masked?(plane, subject_id, actor, opts) or not org_established?(plane, located)

      {secret, personal} = subject_id |> vault_rows(repo) |> Enum.split_with(&Samen.Vault.Class.secret?(&1.vault_name))
      personal_data = Enum.map(personal, &Map.put(field_entry(&1, located), :value, resolve_value(&1, org_id, repo, masked?)))
      withheld = Enum.map(secret, &withheld_entry(&1, located))

      bundle = %{
        subject_id: subject_id,
        plane: plane,
        exported_at: DateTime.utc_now(),
        organization: located.organization,
        records: located.records,
        personal_data: personal_data,
        withheld: withheld,
        not_included: Records.not_included(subject_id, org_id, repo, resources, located),
        audit_trail: walk_audit(subject_id, org_id, repo)
      }

      # The access record is a HARD PRECONDITION (O9): no non-repudiation record → no bundle.
      case record_export(repo, org_id, subject_id, actor_id, plane, bundle) do
        {:ok, _entry} -> {:ok, bundle}
        {:error, reason} -> {:error, {:audit_write_failed, reason}}
      end
    end
  end

  @doc """
  What `export_subject/2` would hold for `subject_id`, without a single value: the fields (`personal_data`, each without
  `:value`), `withheld`, `not_included`, `records` and `organization`. Nothing is decrypted, so nothing is recorded.
  Options `:repo`, `:org_id` (required) and `:domains`, and the refusals `:org_id_required` and `:subject_not_in_org`,
  as for `export_subject/2`.
  """
  @spec contents(String.t(), keyword()) :: {:ok, map()} | {:error, :org_id_required | :subject_not_in_org}
  def contents(subject_id, opts) when is_binary(subject_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    resources = Records.resources(Keyword.get(opts, :domains))

    with {:ok, org_id} <- require_org(Keyword.get(opts, :org_id)),
         {:ok, located} <- Records.locate(subject_id, org_id, repo, resources) do
      {secret, personal} = subject_id |> vault_rows(repo) |> Enum.split_with(&Samen.Vault.Class.secret?(&1.vault_name))

      {:ok,
       %{
         subject_id: subject_id,
         organization: located.organization,
         records: located.records,
         personal_data: Enum.map(personal, &field_entry(&1, located)),
         withheld: Enum.map(secret, &withheld_entry(&1, located)),
         not_included: Records.not_included(subject_id, org_id, repo, resources, located)
       }}
    end
  end

  # A named org is a precondition (ADR-046 §4.5): a missing one, or the reserved "__global__" system
  # chain, is refused — an export never spans orgs and never rides the operator/system chain. Whether
  # the record belongs to the named org is decided by `Records.locate/4`.
  defp require_org(nil), do: {:error, :org_id_required}

  defp require_org(org_id) do
    org_id = to_string(org_id)
    if org_id == AuditChain.global_org(), do: {:error, :org_id_required}, else: {:ok, org_id}
  end

  # The tenant plane reads in clear because the organisation owns the record. Where that could not be established,
  # its values stay masked. The operator plane's clear values rest on a grant for this subject, not on the org.
  defp org_established?(:tenant, located), do: located.organization.checked
  defp org_established?(_plane, _located), do: true

  # The plane/grant decision. Plaintext is produced ONLY for the :tenant plane (the tenant owns
  # its own subject's PII, no reveal grant needed) or the :operator plane WITH a genuine, live
  # reveal grant covering the subject. Every other case — unknown plane, operator without a real
  # grant, no actor — masks (fail-closed). The default plane is :operator, so an export with no
  # explicit authorization masks: never plaintext-by-default.
  defp masked?(:tenant, _subject_id, _actor, _opts), do: false
  defp masked?(:operator, subject_id, actor, opts), do: not real_grant?(subject_id, actor, opts)
  defp masked?(_plane, _subject_id, _actor, _opts), do: true

  # Consult the REAL reveal grant model — NEVER a caller-asserted boolean. Requires a LITERAL
  # `true` from the (host-injected, therefore adversarial) grant checker: a truthy non-`true`
  # verdict must NOT admit plaintext (same strictness as `Samen.Api.PiiResolution` egress and
  # `Samen.AI.Chokepoint`). The DEFAULT checker is `Samen.Reveal.DenyAll` (fail-closed), and the
  # real `Samen.Reveal.Grants` requires an active, unexpired, distinct-party-approved grant for
  # (actor, subject_id) — so a caller passing `grant?: true` with no real grant gets `••••`.
  defp real_grant?(subject_id, actor, opts) do
    grant = Keyword.get(opts, :grant, Reveal.grant_checker())

    grant.granted?(%Context{
      actor: actor,
      subject_id: subject_id,
      resource: __MODULE__,
      action: :export_subject,
      label: :dsar
    }) === true
  end

  # The subject's vault rows, every class. The caller splits them by VAULT CLASS (`Samen.Vault.Class`), not by field
  # name, so a new secret-class field is withheld by construction.
  defp vault_rows(subject_id, repo) do
    repo.all(
      from(v in VaultRow,
        where: v.subject_id == ^subject_id,
        order_by: [asc: v.vault_name, asc: v.field_name, asc: v.inserted_at]
      )
    )
  end

  # What a stored value is, without the value: never a token, never ciphertext.
  defp field_entry(%VaultRow{} = v, located) do
    %{vault: v.vault_name, field: v.field_name, label: v.label, state: v.state, current: current?(v, located)}
  end

  # A secret-class field is named and never decrypted, whatever the plane or grant.
  defp withheld_entry(%VaultRow{} = v, located) do
    v |> field_entry(located) |> Map.merge(%{reason: :authentication_secret, note: @withheld_note})
  end

  defp current?(_row, %{tokens: nil}), do: nil
  defp current?(%VaultRow{token: token}, %{tokens: tokens}), do: MapSet.member?(tokens, token)

  # Masked plane → `••••` (never decrypt). Unmasked → reveal plaintext; a value that cannot be read is an
  # honest sentinel, never a fabricated value, and never "shredded" unless its key was destroyed.
  defp resolve_value(_v, _org_id, _repo, true), do: Masked.mask()

  defp resolve_value(%VaultRow{state: "shredded"}, _org_id, _repo, false), do: @shredded_sentinel
  defp resolve_value(%VaultRow{state: "key_lost"}, _org_id, _repo, false), do: @key_lost_sentinel

  defp resolve_value(%VaultRow{token: token, subject_id: subject_id}, org_id, repo, false) do
    case Vault.reveal(%Masked{token: token, label: :dsar}, repo, subject_id: subject_id) do
      {:ok, plaintext} ->
        plaintext

      {:error, :shredded} ->
        @shredded_sentinel

      {:error, reason} ->
        Samen.Observability.Failure.report(:dsar_value_unreadable, org_id, reason)
        @unreadable_sentinel
    end
  end

  # The subject's audit-chain trail for THIS org — already token-only (event_type + timing +
  # bounded detail), safe to include verbatim. Org-bound: filtered on `ach_org_id` so an export
  # scoped to org A never surfaces the same subject's org-B chain entries (cross-org isolation).
  defp walk_audit(subject_id, org_id, repo) do
    repo.all(
      from(e in Entry,
        where: e.subject_id == ^subject_id and e.org_id == ^org_id,
        order_by: [asc: e.occurred_at]
      )
    )
    |> Enum.map(fn %Entry{} = e ->
      %{event_type: e.event_type, occurred_at: e.occurred_at, detail: e.detail}
    end)
  end

  # Append the DSAR access to the subject's chain (tokens only — never the payload).
  # Returns `AuditChain.append/2`'s `{:ok, entry} | {:error, reason}` VERBATIM — the caller
  # gates the bundle on it (O9). A raise (e.g. missing `aud_chain` table) is converted to an
  # `{:error, _}` so the failure is honest, NOT swallowed into a fake success.
  defp record_export(repo, org_id, subject_id, actor_id, plane, bundle) do
    AuditChain.append(
      %{
        org_id: org_id,
        event_type: "dsar_export",
        subject_id: subject_id,
        actor_id: actor_id,
        detail:
          "event=dsar_export plane=#{plane} fields=#{length(bundle.personal_data)} " <>
            "withheld=#{length(bundle.withheld)} org_checked=#{bundle.organization.checked}"
      },
      repo: repo
    )
  rescue
    e -> {:error, {:audit_append_raised, Exception.message(e)}}
  end

  @doc """
  Enumerate the distinct subject_ids touched on the audit chain (the breach-scope
  enumerator the breach-notification runbook consumes; F3.6). Tokens only — this
  reads subject_ids off the tamper-evident chain, never plaintext.

  `opts`:
    * `:repo`    — the chain repo.
    * `:org_id`  — restrict to one org (default: all orgs).
    * `:since`   — only events at/after this `DateTime` (default: no lower bound).
    * `:until`   — only events at/before this `DateTime` (default: no upper bound).

  Returns a sorted list of distinct subject_ids.
  """
  @spec affected_subjects(keyword()) :: [String.t()]
  def affected_subjects(opts \\ []) do
    repo = Keyword.get(opts, :repo) || default_repo()

    query = from(e in Entry, where: not is_nil(e.subject_id), distinct: true, select: e.subject_id)

    query
    |> maybe_filter(:org_id, Keyword.get(opts, :org_id))
    |> maybe_time(:since, Keyword.get(opts, :since))
    |> maybe_time(:until, Keyword.get(opts, :until))
    |> repo.all()
    |> Enum.sort()
  end

  defp maybe_filter(query, _key, nil), do: query
  defp maybe_filter(query, :org_id, org_id), do: from(e in query, where: e.org_id == ^to_string(org_id))

  defp maybe_time(query, _key, nil), do: query
  defp maybe_time(query, :since, dt), do: from(e in query, where: e.occurred_at >= ^dt)
  defp maybe_time(query, :until, dt), do: from(e in query, where: e.occurred_at <= ^dt)

  defp default_repo do
    Samen.Repo.configured!([:non_pii_repo, :reveal_grant_repo, :verify_repo], "Samen.Dsar")
  end
end
