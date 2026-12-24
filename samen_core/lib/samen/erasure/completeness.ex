defmodule Samen.Erasure.Completeness do
  @moduledoc """
  Erasure-completeness DISCOVERY + ASSERTION — the ADR-046 §6 capstone gate.

  ## The failure this exists to make impossible

  `Samen.Erasure.shred/2` is a KEY-destruction job: one `Samen.Kms.shred/1` makes every
  *vaulted* value for a subject undecryptable at once. But a plaintext-or-linkable value
  that lives **outside the per-subject-DEK envelope** is not reached by key destruction —
  and if no erasure arm touches it, a shredded subject's data survives, silently. The
  panel found the moduledoc's two-item carve-out list was actually FIVE. The `email_bidx`
  blind index slipped past every gate because `schema.dict.json` **grandfathers**
  pre-existing columns — the exact mechanism this gate refuses to use.

  ## What this module does instead (the QueueParity move)

  It **discovers** every out-of-envelope residue from the LIVE schema + registries
  (never `schema.dict`), and **asserts** a registered `subject_id`-keyed erasure arm
  reaches each. Residue classes:

    * **(a) derived-linkable columns** — blind-index / keyed-HMAC columns (`email_bidx`
      and any `_bidx` sibling), discovered via `Samen.DerivedLinkable` (the explicit
      marker registry) AND the structural `_bidx` backstop. Each must be REGISTERED in
      the marker AND covered by a `:blind_index_erasure_specs` entry. An unregistered
      `_bidx` column FAILS (a future blind index cannot ship un-erasable).
    * **(b) `pii_declared`-capable custom bags** — every `public?: true` `:map` `:custom`
      bag column. Masking is automatic-by-construction (the resolver reads every org's
      `tnt_field`), and erasure is guaranteed at the `Samen.CustomFields.define_field/2`
      chokepoint (a `pii_declared: true` field is REFUSED unless a `:custom_bag_erasure_specs`
      spec covers its table). The gate asserts BOTH governing mechanisms are live. The SAME
      define-time discipline covers the **custom-OBJECT record bag** (`tnt$obj$…`, ADR-046 §8
      residual #2): a `pii_declared: true` field on a tenant-defined object table is EQUALLY
      refused unless a `:record_bag_erasure_specs` arm covers the object, so a custom object
      cannot carry PII in its `tnt_record` bag with no erasure arm.
    * **(c) `storage_key` columns** — raw stored file blobs (outside the DEK envelope).
      A subject-linked blob (the resource carries a data-subject field — `uploaded_by_id`
      for a blob *uploaded BY* a subject, or a domain subject-FK like `person_id` for a
      blob *ABOUT* a subject, ADR-046 §7 #5) must be covered by a `:file_erasure_specs`
      entry. An org-asset blob (no data-subject field, e.g. CMS `Media`) is not a
      per-subject-erasure residue; it is REPORTED as an org-lifecycle residual (named, not
      silently dropped). Additionally, EVERY `storage_key` blob (subject-linked and org-asset)
      must have its RETENTION `:delete` generic-purge routed through the governed ref-counted
      `Samen.Files.delete_file/3` chokepoint (`Samen.Retention.blob_backed?/1`), never a raw
      `Ash.destroy!` that orphans the blob bytes (ADR-046 §8 residual #3).
    * **(d) regression floor** — the already-covered classes: `non_pii!` columns
      (redacted row-level inside `shred/2`) and DEK-keyed pseudonyms (unlinked for free
      by key-shred). Asserted still-wired so a refactor cannot drop them.
    * **(e) vault-routed transcripts** (ADR-047 §7.4, batch A2) — every resource whose
      `pii do` block declares a `:transcript` attribute. The transcript IS inside the
      DEK envelope (it is not an out-of-envelope residue, and classes (a)–(c) gain no
      member from it) — but its DEK is keyed on the ROW's own id, not on any person the
      run discussed, so **subject-level reach is by retention only**: the gate asserts a
      registered `:retention_specs` `:shred` arm (subject_field `:id`) covers each such
      resource, exactly as `Samen.Erasure.default_specs/1` derives it (90 days, operator
      decision ADR-047 §9#4 TAKEN). Without that arm a transcript would live until
      account erasure — the indefinite-liability window §7.4 exists to close. The
      broader "self-keyed vaulted free text" class (e.g. `Automation.Reminder.note`)
      remains the carried ADR-046 §7#5 residual, ruled on together with it — this arm
      deliberately covers the transcript class ADR-047 ships, not that open decision.

  ## Non-vacuity (the A2/X9/QueueParity lesson — MANDATORY)

  A discovery gate passes trivially when discovery finds nothing. This one FAILS CLOSED
  on an empty residue set: `email_bidx` + `storage_key` columns exist in every host that
  mounts identity + primitives, so an empty derived-linkable OR storage_key discovery is
  a broken verifier, never a green one. A host that mounts neither (an app generated with `--headless`) has
  none of these columns, and the database says so: with `:database_columns` (`database_columns/1`) an empty class
  passes only when every resource's table is in the database and no table there has a column of the class
  (`absence/3`). The database does not depend on what the discovery reads, so a discovery that misses a column
  still fails, and so does a database that is not migrated. And every coverage assertion is REFUTABLE:
  `check/1` accepts injected spec lists, so a unit test hands it a set with one arm
  removed and the check must name the now-uncovered residue (proving it is not a tautology).

  ## Scope

  `resources/1` enumerates every Ash resource in the app's configured `:ash_domains`
  (like `Mix.Tasks.Samen.Verify.SameOrgFk`). Running under a host it covers that host's
  materialized identity + primitives + scope resources; the specs are activated at
  `application.ex` start by `Samen.Erasure.install_default_specs/1`, so each host checks
  its own live population against its own registered arms.
  """

  alias Samen.DerivedLinkable

  # Physical attributes that mark a File-like resource's DATA SUBJECT. This covers both a
  # blob *uploaded BY* a subject (`uploaded_by_id`) AND a blob *ABOUT* a subject named by a
  # domain subject-FK (`person_id` → a CRM Person, whose scanned ID / signed contract the
  # blob may be — ADR-046 §7 decision #5). A `storage_key` resource carrying ANY of these is
  # subject-linked (per-subject erasable → MUST have a `:file_erasure_specs` arm); one
  # carrying NONE is a genuinely org-owned asset (CMS `Media`) — an org-lifecycle residual,
  # not a per-subject-shred residue.
  @subject_fields [:uploaded_by_id, :person_id]

  # ---------------------------------------------------------------------------
  # Resource enumeration
  # ---------------------------------------------------------------------------

  @doc """
  Every Ash resource in the app's configured domains.

  Options:
    * `:resources` — an explicit resource list, bypassing domain resolution (tests).
    * `:domains`   — explicit domains (default: the otp_app's `:ash_domains`).
  """
  @spec resources(keyword()) :: [module()]
  def resources(opts \\ []) do
    case Keyword.fetch(opts, :resources) do
      {:ok, list} when is_list(list) ->
        list

      :error ->
        opts
        |> domains()
        |> Enum.flat_map(&Ash.Domain.Info.resources/1)
        |> Enum.uniq()
    end
  end

  defp domains(opts) do
    case Keyword.get(opts, :domains) do
      list when is_list(list) and list != [] ->
        list

      _ ->
        # With no Mix (a release) the app resolves to :samen_core, whose registry is the host's
        # `:samen_core, :host_domains` (`Samen.HostDomains`), not Ash's `:ash_domains` key for samen_core.
        case Keyword.get(opts, :otp_app) || app() do
          :samen_core -> Samen.HostDomains.registry()
          otp_app -> Application.get_env(otp_app, :ash_domains, [])
        end
    end
  end

  defp app do
    case function_exported?(Mix.Project, :config, 0) and Mix.Project.config()[:app] do
      nil -> :samen_core
      false -> :samen_core
      app -> app
    end
  end

  # ADR-048 §7.3 (C4I4, the Q-01 ruling) — APPLICABILITY of the derived-summary HARD floor.
  #
  # The floor itself is unchanged and still HARD (`nodes/C4R/work/nonvacuity.md`): where the
  # class has meaning, discovering zero is a FAILURE. What C4 got wrong was its SCOPE — its
  # own comment asserted "every host that mounts samen_core has the agent-run transcript
  # surface", and that premise is FALSE for this repo (`Samen.AI.Domain`: driftwood mounts
  # it, demo/pawchart/samen_web and every `mix samen.gen.app` template do not). So the floor
  # applies where the AI plane is MOUNTED, and that applicability is DECLARED rather than
  # assumed.
  #
  # The predicate is STRUCTURAL and HOST-LEVEL: it reads the HOST's own configured
  # `:ash_domains` through the SAME `domains/1` the resource traversal uses, and asks one
  # question — does this host mount the AI plane at all?
  #
  # It is deliberately NOT derived from the thing it guards. Keying applicability off "does
  # any resource declare a `:transcript` pii attribute" would reintroduce directive §6's
  # defect in its purest form: deleting the attribute would silently zero the floor and the
  # gate would go green having verified nothing about withdrawal. No resource-level edit can
  # switch this predicate off — only un-mounting the whole AI plane from the host's config
  # can, and that is a visible, reviewable change to the host, not a quiet deletion inside
  # the surface under audit.
  defp ai_plane_mounted?(opts) do
    Enum.member?(domains(opts), Samen.AI.Domain)
  end

  # ---------------------------------------------------------------------------
  # Discovery (from the LIVE schema — never schema.dict)
  # ---------------------------------------------------------------------------

  @doc """
  Discover every out-of-envelope residue across `resources/1` — plus class (e), the
  in-envelope-but-retention-reached vault-routed transcripts (ADR-047 §7.4).

  Returns `%{derived_linkable: [...], storage_key: [...], custom_bag: [...],
  transcript: [...]}`.
  """
  @spec discover(keyword()) :: %{
          derived_linkable: [map()],
          storage_key: [map()],
          custom_bag: [map()],
          transcript: [map()],
          derived_summary: [map()]
        }
  def discover(opts \\ []) do
    resources = resources(opts)
    transcript = discover_transcript(resources)

    %{
      derived_linkable: DerivedLinkable.discover(resources),
      storage_key: discover_storage_key(resources),
      custom_bag: discover_custom_bag(resources),
      transcript: transcript,
      derived_summary: derived_summary(transcript)
    }
  end

  defp discover_storage_key(resources) do
    for resource <- resources, attr = attribute(resource, :storage_key), attr != nil do
      %{
        resource: resource,
        table: table(resource),
        column: to_string(attr.source || attr.name),
        subject_field: subject_field(resource)
      }
    end
  end

  # The bag attribute is `attribute(:custom, :map, public?: true)` — the Tier-1 bag.
  defp discover_custom_bag(resources) do
    bag = Samen.CustomFields.bag_attr()

    for resource <- resources, attr = attribute(resource, bag), attr != nil, map_attr?(attr) do
      %{
        resource: resource,
        table: table(resource),
        column: to_string(attr.source || attr.name)
      }
    end
  end

  defp map_attr?(attr), do: attr.type in [:map, Ash.Type.Map] and attr.public? == true

  # (e) vault-routed transcripts (ADR-047 §7.4): a resource whose `pii do` block
  # declares a `:transcript` pii_attribute. Discovered from the LIVE pii declarations
  # (`Samen.Pii.Info.fields/1`), never schema.dict — the same no-grandfathering rule as
  # every other class. The physical column resolves through the materialized attribute
  # (`pii_<abbrev>_transcript`).
  defp discover_transcript(resources) do
    for resource <- resources,
        field <- pii_fields(resource),
        field.name == :transcript do
      attr = attribute(resource, :transcript)

      %{
        resource: resource,
        table: table(resource),
        column: to_string((attr && (attr.source || attr.name)) || :transcript),
        vault: field.vault
      }
    end
  end

  # No rescue: a module whose PII declarations cannot be introspected must FAIL the completeness check, not drop
  # out of discovery (`rescue _ -> []` made an un-introspectable resource look like one with nothing to erase).
  defp pii_fields(resource), do: Samen.Pii.Info.fields(resource)

  # (f) DERIVED-SUMMARY segments (ADR-048 §7.3, batch C4) — the compaction fold ledger a
  # vault-routed transcript carries.
  #
  # This is a PROJECTION of `discover_transcript/1`, deliberately NOT a second arm: there
  # is ONE traversal over `pii_fields/1` in this module and this class rides it, so a
  # resource whose transcript surface stops being discovered loses BOTH classes at once
  # and cannot be silently half-covered. It is reported under its OWN key because it is a
  # DIFFERENT residue with a different reach:
  #
  #   * the `transcript` class is IN-envelope — sealed under the ROW's own DEK, so it is
  #     reached by the row's retention `:shred` arm (ADR-047 §7.4);
  #   * a fold SUMMARY inside that same blob is derived from a DIFFERENT subject's data and
  #     is sealed under the RUN's DEK, not theirs. Shredding the cited subject's key does
  #     NOT make it undecryptable — it is out of THEIR envelope. That is precisely why
  #     §7.3 needs an explicit withdrawal arm, and why this class carries its own floor.
  #
  # `discover_transcript/1`'s own map is left byte-identical: `agent_dual_view_test.exs`'s
  # E7 arm pins its exact shape against the pre-C1 baseline.
  defp derived_summary(transcript_residues) do
    for r <- transcript_residues do
      %{
        resource: r.resource,
        table: r.table,
        column: r.column,
        vault: r.vault,
        index_table: "ai_agent_fold_source"
      }
    end
  end

  defp subject_field(resource) do
    Enum.find(@subject_fields, fn f -> attribute(resource, f) != nil end)
  end

  # ---------------------------------------------------------------------------
  # A second opinion on an empty class: the database itself
  # ---------------------------------------------------------------------------

  @typedoc "The columns of every table of a database, by table name."
  @type database_columns :: %{String.t() => [String.t()]}

  @doc "The columns of every table and view of `repo`'s database outside Postgres's own schemas."
  @spec database_columns(Ecto.Repo.t()) :: {:ok, database_columns()} | {:error, term()}
  def database_columns(repo) do
    sql = """
    SELECT c.relname, a.attname
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND a.attnum > 0 AND NOT a.attisdropped
      AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
    """

    with {:ok, %{rows: rows}} <- Ecto.Adapters.SQL.query(repo, sql, []) do
      {:ok, Enum.group_by(rows, &hd/1, &List.last/1)}
    end
  end

  @doc """
  Whether a database really has no column of a class that discovery found empty.

    * `:none`: every resource's table is there, and no table has such a column;
    * `{:present, ["table.column"]}`: the database has some, so the discovery missed them;
    * `{:unproven, ["table"]}`: these tables of the resources are not in the database, or (an empty list) no resource
      with a table was found at all. A database that does not hold the app's schema proves nothing.
  """
  @spec absence(:derived_linkable | :storage_key, [module()], database_columns()) ::
          :none | {:present, [String.t()]} | {:unproven, [String.t()]}
  def absence(class, resources, columns) do
    tables = for r <- resources, Ash.Resource.Info.data_layer(r) == AshPostgres.DataLayer, do: table(r)
    present = for {table, names} <- columns, name <- names, of_class?(class, name), do: "#{table}.#{name}"

    cond do
      present != [] -> {:present, Enum.sort(present)}
      tables == [] -> {:unproven, []}
      true -> with [_ | _] = missing <- Enum.reject(tables, &Map.has_key?(columns, &1)), do: {:unproven, Enum.sort(missing)}, else: ([] -> :none)
    end
  end

  # Physical names carry the resource's abbrev in front (`cpc_email_bidx`).
  defp of_class?(:storage_key, name), do: String.ends_with?(name, "storage_key")

  defp of_class?(:derived_linkable, name),
    do: DerivedLinkable.structural?(name) or Enum.any?(DerivedLinkable.registered_names(), &String.ends_with?(name, &1))

  # Without the database's word an empty class is a failed discovery.
  defp absent?(class, opts) do
    case opts[:database_columns] do
      nil -> false
      columns -> absence(class, resources(opts), columns) == :none
    end
  end

  # ---------------------------------------------------------------------------
  # Assertion
  # ---------------------------------------------------------------------------

  @doc """
  Assert every discovered residue is reached by a registered erasure arm.

  Returns `{:ok, report}` on success or `{:error, {:no_residues_discovered, ...} |
  {:incomplete, violations, report}}`.

  Options (all optional; the defaults read the registered config so the gate checks the
  RUNTIME arms):

    * `:resources` / `:domains` / `:otp_app` — passed to `resources/1`.
    * `:bidx_specs`      — override `:blind_index_erasure_specs` (refutability).
    * `:file_specs`      — override `:file_erasure_specs` (refutability).
    * `:retention_specs` — override `:retention_specs` (transcript-arm refutability).
    * `:database_columns` — what `database_columns/1` read. Without it an empty derived-linkable or storage_key
      class always fails; with it, unless `absence/3` says `:none`.
    * `:skip_bag_guard?` — skip the live `pii_declared` guard probe (tests without a repo).
  """
  @spec check(keyword()) :: {:ok, map()} | {:error, term()}
  def check(opts \\ []) do
    residues = discover(opts)

    bidx_specs = opts[:bidx_specs] || Application.get_env(:samen_core, :blind_index_erasure_specs, [])
    file_specs = opts[:file_specs] || Application.get_env(:samen_core, :file_erasure_specs, [])

    retention_specs =
      opts[:retention_specs] || Application.get_env(:samen_core, :retention_specs, [])

    cond do
      # NON-VACUITY floor: the two hard residue classes exist in every host that mounts identity
      # (email_bidx) and primitives (storage_key). An empty set is a broken discovery, never a pass
      # (A2/X9/QueueParity), unless the database itself has no such column (`absence/3`).
      residues.derived_linkable == [] and not absent?(:derived_linkable, opts) ->
        {:error, {:no_residues_discovered, :derived_linkable}}

      residues.storage_key == [] and not absent?(:storage_key, opts) ->
        {:error, {:no_residues_discovered, :storage_key}}

      # ADR-048 §7.3 (C4) — the THIRD hard class. A guard whose SCOPE is derived from the
      # thing it guards can be silently zeroed by editing that thing: `derived_summary` is
      # discovered from the SAME `pii_fields/1` traversal the transcript class rides, so a
      # change that stops discovering transcripts would zero this class too and — on the
      # SOFT side of the floor, where `transcript` and `custom_bag` sit — the gate would go
      # green having verified nothing about withdrawal. It is HARD for the same reason
      # `derived_linkable` and `storage_key` are: in a host that mounts the AI plane, an
      # empty set is a broken discovery (or an unregistered §7.3 arm), never a pass.
      # `nodes/C4R/work/nonvacuity.md` is the ruling and it STANDS.
      #
      # Its SCOPE, however, is declared rather than assumed (C4I4 / the Q-01 ruling): the
      # floor binds a host that MOUNTS the AI plane. `ai_plane_mounted?/1` reads the HOST's
      # configured `:ash_domains` — never the transcript attribute this class discovers, so
      # nothing inside the guarded surface can switch the floor off. A host that does not
      # mount the plane skips the class and the mix task SAYS SO on its own line; a skip
      # that is not reported is indistinguishable from a pass.
      residues.derived_summary == [] and ai_plane_mounted?(opts) ->
        {:error, {:no_residues_discovered, :derived_summary}}

      true ->
        {dl_violations, dl_report} = check_derived_linkable(residues.derived_linkable, bidx_specs)
        {sk_violations, sk_report} = check_storage_key(residues.storage_key, file_specs, opts)
        {bag_violations, bag_report} = check_custom_bag(residues.custom_bag, opts)
        {tr_violations, tr_report} = check_transcript(residues.transcript, retention_specs)
        {ds_violations, ds_report} = check_derived_summary(residues.derived_summary, opts)
        floor = regression_floor()

        violations =
          dl_violations ++
            sk_violations ++ bag_violations ++ tr_violations ++ ds_violations ++ floor.violations

        report = %{
          derived_linkable: dl_report,
          storage_key: sk_report,
          custom_bag: bag_report,
          transcript: tr_report,
          derived_summary: ds_report,
          regression_floor: floor.report,
          org_asset_residuals: sk_report.org_assets
        }

        case violations do
          [] -> {:ok, report}
          _ -> {:error, {:incomplete, violations, report}}
        end
    end
  end

  # (a) derived-linkable — must be marker-registered AND spec-covered.
  defp check_derived_linkable(residues, specs) do
    violations =
      Enum.flat_map(residues, fn r ->
        cond do
          not r.registered? ->
            [
              "UNREGISTERED derived-linkable column #{r.table}.#{r.column} " <>
                "(#{inspect(r.resource)}): a `_bidx`-shaped blind index that is NOT in " <>
                "`Samen.DerivedLinkable` — an equality oracle over its input space that " <>
                "crypto-shred cannot reach. Register it (logical name → owning-principal " <>
                "subject column) AND add a :blind_index_erasure_specs arm."
            ]

          not bidx_covered?(r, specs) ->
            [
              "UNREACHED derived-linkable column #{r.table}.#{r.column} " <>
                "(#{inspect(r.resource)}): registered as derived-linkable but NO " <>
                "`:blind_index_erasure_specs` entry covers it — a shredded subject's value " <>
                "stays confirmable via the equality oracle. Register a tombstone arm " <>
                "(subject_column: #{inspect(r.subject_column)})."
            ]

          true ->
            []
        end
      end)

    # `applicable: false` is reached only past the floor: the database has no such column (`absence/3`)
    {violations,
     %{count: length(residues), columns: Enum.map(residues, &"#{&1.table}.#{&1.column}"), applicable: residues != []}}
  end

  defp bidx_covered?(r, specs) do
    Enum.any?(specs, fn spec ->
      to_string(Map.get(spec, :table_name)) == r.table and
        to_string(Map.get(spec, :bidx_column, "email_bidx")) == r.column
    end)
  end

  # (c) storage_key — subject-linked blobs need a file spec; org-asset blobs are residual.
  # PLUS: the RETENTION `:delete` generic-purge arm must route EVERY storage_key blob (subject
  # -linked AND org-asset) through the governed, ref-counted `Samen.Files.delete_file/3`
  # chokepoint — never a raw `Ash.destroy!` that drops the row and ORPHANS the blob bytes
  # (ADR-046 §8 residual #3). `Samen.Retention.blob_backed?/1` is the LIVE routing predicate the
  # `:delete` sweep itself branches on, so asserting it here ties the gate to the real behavior:
  # neuter the predicate and both the sweep (raw destroy, blob survives) AND this arm flip.
  # Injectable (`:retention_blob_backed_fun`) so a unit test models the gap and proves detection.
  defp check_storage_key(residues, specs, opts) do
    {subject_linked, org_assets} = Enum.split_with(residues, & &1.subject_field)
    blob_backed_fun = opts[:retention_blob_backed_fun] || (&Samen.Retention.blob_backed?/1)

    file_violations =
      Enum.flat_map(subject_linked, fn r ->
        if file_covered?(r, specs) do
          []
        else
          [
            "UNREACHED storage_key blob on #{inspect(r.resource)} (#{r.table}.#{r.column}, " <>
              "subject field #{inspect(r.subject_field)}): NO `:file_erasure_specs` entry " <>
              "names this file_module — a shredded subject's raw file bytes are never " <>
              "deleted. Register a file-erasure arm (subject_field: #{inspect(r.subject_field)})."
          ]
        end
      end)

    retention_violations =
      Enum.flat_map(residues, fn r ->
        if blob_backed_fun.(r.resource) do
          []
        else
          [
            "UN-PURGED storage_key blob on #{inspect(r.resource)} (#{r.table}.#{r.column}): " <>
              "`Samen.Retention`'s `:delete` generic-purge does NOT route this blob through the " <>
              "governed ref-counted `Samen.Files.delete_file/3` chokepoint — an expired-retention " <>
              "`:delete` would drop the row via a raw destroy and ORPHAN the blob bytes (never " <>
              "deleted, never ref-count-checked). Route it through the chokepoint (ADR-046 §8 #3)."
          ]
        end
      end)

    retention_blob_aware? = retention_violations == []

    report = %{
      count: length(residues),
      subject_linked: Enum.map(subject_linked, &"#{&1.table}.#{&1.column}"),
      org_assets: Enum.map(org_assets, &"#{inspect(&1.resource)} (#{&1.table}.#{&1.column})"),
      retention_blob_aware: retention_blob_aware?,
      applicable: residues != []
    }

    {file_violations ++ retention_violations, report}
  end

  defp file_covered?(r, specs) do
    Enum.any?(specs, fn spec -> Map.get(spec, :file_module) == r.resource end)
  end

  # (b) custom bag — masking automatic + erasure guaranteed at the define chokepoint.
  #
  # Two rungs of the SAME discipline are asserted here:
  #   * FIRST-CLASS bag (`:custom` column on a catalog resource) — masking resolver live +
  #     `define_field/2` refuses a `pii_declared: true` field on an un-covered table.
  #   * CUSTOM-OBJECT record bag (`tnt$obj$…`, ADR-046 §8 residual #2) — the analogue rung:
  #     `define_field/2` must EQUALLY refuse a `pii_declared: true` field on a `tnt$obj$…`
  #     object table unless a `:record_bag_erasure_specs` arm covers the object. Without this
  #     a custom object could carry PII in its `tnt_record` bag with no erasure arm — the exact
  #     escape the E6 first-class rung closes. Refutable: restore the blanket `tnt$obj$` exempt
  #     (or inject `:object_guard_fun`) and the object-bag rung is named un-enforced.
  defp check_custom_bag(residues, opts) do
    masking_ok? = masking_arm_present?()
    guard_fun = opts[:object_guard_fun] || (&define_object_guard_enforced?/0)

    {guard_ok?, object_guard_ok?} =
      if opts[:skip_bag_guard?] do
        {true, true}
      else
        {define_guard_enforced?(), guard_fun.()}
      end

    violations =
      []
      |> add_if(
        residues != [] and not masking_ok?,
        "custom-bag MASKING arm missing: the universal `pii_declared` masking resolver " <>
          "(Samen.Api.PiiResolution) is not present — a pii_declared bag key could ship " <>
          "UNMASKED to an operator without a grant."
      )
      |> add_if(
        residues != [] and masking_ok? and not guard_ok?,
        "custom-bag ERASURE guard not enforced: `Samen.CustomFields.define_field/2` no " <>
          "longer REFUSES a `pii_declared: true` field on an un-covered table — a " <>
          "pii_declared bag could ship UN-ERASABLE (no `:custom_bag_erasure_specs` arm)."
      )
      |> add_if(
        not object_guard_ok?,
        "custom-OBJECT record-bag ERASURE guard not enforced: `Samen.CustomFields.define_field/2` " <>
          "no longer REFUSES a `pii_declared: true` field on a `tnt$obj$…` object table — a " <>
          "custom object's `tnt_record` bag could ship UN-ERASABLE (no `:record_bag_erasure_specs` " <>
          "arm), escaping the discipline first-class resources cannot (ADR-046 §8 residual #2)."
      )

    {violations,
     %{
       count: length(residues),
       columns: Enum.map(residues, &"#{&1.table}.#{&1.column}"),
       masking_arm: masking_ok?,
       erasure_guard: guard_ok?,
       object_bag_guard: object_guard_ok?
     }}
  end

  # The universal masking resolver that omits/masks pii_declared bag keys on a masked plane.
  defp masking_arm_present? do
    loaded_exported?(Samen.Api.PiiResolution, :resolve, 4)
  end

  defp loaded_exported?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  # Prove the define-time erasability guard is LIVE: a `pii_declared: true` field on a
  # table no `:custom_bag_erasure_specs` entry covers MUST be refused. The guard runs
  # BEFORE any DB insert (it only reads config), so this probe needs no live row — a
  # throwaway repo is never used because the guard short-circuits first. If the guard is
  # neutered, define_field proceeds and either returns {:ok, _} or raises reaching the
  # insert; either way it is NOT the refusal, so the guard is reported un-enforced.
  defp define_guard_enforced? do
    probe = %{
      org_id: "erasure-completeness-probe",
      table_name: "__erasure_completeness_probe__",
      field_name: "probe",
      type: :string,
      pii_declared: true
    }

    match?(
      {:error, {:pii_declared_unerasable, "__erasure_completeness_probe__"}},
      Samen.CustomFields.define_field(probe, __probe_repo__())
    )
  rescue
    e ->
      # closed: a probe that cannot run reads as "guard not enforced" -> a finding; reported so the cause is known
      Samen.Observability.Failure.report(:erasure_define_guard_probe, nil, e)
      false
  end

  # A non-nil placeholder repo so define_field does not call default_repo!/0; the guard
  # refuses before the repo is ever touched (the insert is never reached).
  defp __probe_repo__, do: Samen.Repo.configured([:vault_repo]) || :__erasure_completeness_no_repo__

  # Prove the CUSTOM-OBJECT record-bag erasability guard is LIVE (ADR-046 §8 residual #2):
  # a `pii_declared: true` field on a `tnt$obj$…` object table that no `:record_bag_erasure_specs`
  # entry covers MUST be refused, exactly as the first-class rung refuses on an un-covered
  # physical table. Like `define_guard_enforced?/0` the guard short-circuits before any DB
  # insert (it only reads config), so this probe needs no live row. If the blanket `tnt$obj$`
  # exemption is restored, define_field returns `{:ok, _}` (or raises reaching the insert) —
  # either way NOT the refusal, so the object-bag guard is reported un-enforced.
  defp define_object_guard_enforced? do
    object_table = Samen.CustomObjects.object_table("__erasure_completeness_probe__")

    probe = %{
      org_id: "erasure-completeness-probe",
      table_name: object_table,
      field_name: "probe",
      type: :string,
      pii_declared: true
    }

    match?(
      {:error, {:pii_declared_unerasable, ^object_table}},
      Samen.CustomFields.define_field(probe, __probe_repo__())
    )
  rescue
    e ->
      Samen.Observability.Failure.report(:erasure_define_object_guard_probe, nil, e)
      false
  end

  # (e) vault-routed transcripts (ADR-047 §7.4) — each discovered transcript resource
  # must be covered by a registered retention `:shred` arm keyed on the row's OWN id
  # (the per-row crypto-shred unit). Refutable: `check/1` accepts `:retention_specs`,
  # so a test hands it an empty list and the check must NAME the uncovered transcript.
  # No hard non-vacuity floor here (a host that mounts no agent domain legitimately
  # discovers zero transcripts); non-vacuity is proven by the unit red-path instead.
  defp check_transcript(residues, retention_specs) do
    violations =
      Enum.flat_map(residues, fn r ->
        if transcript_covered?(r, retention_specs) do
          []
        else
          [
            "UNREACHED vault-routed transcript #{r.table}.#{r.column} " <>
              "(#{inspect(r.resource)}): inside the DEK envelope but keyed on the ROW's " <>
              "own id, so subject-level reach is by retention ONLY (ADR-047 §7.4) — and " <>
              "NO registered `:retention_specs` `:shred` arm (subject_field :id) covers " <>
              "this resource. Without it the transcript lives until account erasure. " <>
              "Register the arm (Samen.Erasure.default_specs/1 derives the ratified " <>
              "90-day spec — §9#4)."
          ]
        end
      end)

    {violations,
     %{
       count: length(residues),
       columns: Enum.map(residues, &"#{&1.table}.#{&1.column}"),
       covered:
         residues
         |> Enum.filter(&transcript_covered?(&1, retention_specs))
         |> Enum.map(&"#{&1.table}.#{&1.column}")
     }}
  end

  defp transcript_covered?(r, retention_specs) do
    Enum.any?(retention_specs, fn spec ->
      spec = Samen.Retention.Spec.normalize(spec)

      spec.resource == r.resource and spec.action == :shred and spec.subject_field == :id and
        is_integer(spec.ttl_seconds) and spec.ttl_seconds > 0
    end)
  end

  # (f) derived-summary — ADR-048 §7.3's WITHDRAWAL arm must actually be reachable.
  #
  # The class is only a gate if the arm behind it exists: the bounded walk that neutralizes
  # the cited folds, and the pseudonym-keyed index the walk resolves its targets from. Both
  # are asserted as LIVE exports (the `regression_floor/0` discipline), so deleting either
  # names this class unreached instead of quietly leaving the residue with no arm.
  # Injectable so a unit test can model the gap and prove the detection is refutable.
  defp check_derived_summary(residues, opts) do
    arm_fun = opts[:derived_summary_arm_fun] || (&derived_summary_arm_wired?/0)
    arm_wired? = arm_fun.()

    violations =
      Enum.flat_map(residues, fn r ->
        if arm_wired? do
          []
        else
          [
            "UNREACHED derived-summary segments in #{r.table}.#{r.column} " <>
              "(#{inspect(r.resource)}): the fold ledger carries summaries DERIVED from " <>
              "other subjects' data and sealed under THIS row's DEK — shredding a cited " <>
              "subject's key does not reach them. ADR-048 §7.3's withdrawal arm " <>
              "(Samen.AI.Agent.Compaction.withdraw/2 + the #{r.index_table} provenance " <>
              "index) is NOT wired, so an erased subject's derived text survives."
          ]
        end
      end)

    {violations,
     %{
       count: length(residues),
       columns: Enum.map(residues, &"#{&1.table}.#{&1.column}"),
       arm_wired: arm_wired?,
       # C4I4 / the Q-01 ruling: applicability travels IN the report so the mix task can
       # REPORT a skipped class instead of silently omitting it. Read from the host's
       # `:ash_domains`, never from the discovered residues — `count: 0` alone can never
       # tell a reader whether the class was scoped out or broken.
       applicable: ai_plane_mounted?(opts)
     }}
  end

  defp derived_summary_arm_wired? do
    loaded_exported?(Samen.AI.Agent.Compaction, :withdraw, 2) and
      loaded_exported?(Samen.AI.Agent.FoldSource, :withdraw_subject, 3)
  end

  # (d) regression floor — the already-covered classes must stay wired.
  defp regression_floor do
    non_pii_wired? = loaded_exported?(Samen.NonPii, :redact_for_subject, 3)
    pseudonym_dek_keyed? = loaded_exported?(Samen.Vault, :pseudonym, 1)

    violations =
      []
      |> add_if(not non_pii_wired?, "regression floor: Samen.NonPii.redact_for_subject/3 missing (non_pii! carve-out unwired).")
      |> add_if(not pseudonym_dek_keyed?, "regression floor: Samen.Vault.pseudonym/1 missing (DEK-keyed pseudonym carve-out unwired).")

    %{report: %{non_pii: non_pii_wired?, dek_pseudonym: pseudonym_dek_keyed?}, violations: violations}
  end

  defp add_if(list, true, msg), do: [msg | list]
  defp add_if(list, false, _msg), do: list

  # ---------------------------------------------------------------------------

  # No rescue (see `pii_fields/1`): `Ash.Resource.Info.attribute/2` returns nil for an absent attribute; it only
  # RAISES for a module that is not a resource, which must fail the check rather than skip the module.
  defp attribute(resource, name), do: Ash.Resource.Info.attribute(resource, name)

  defp table(resource), do: AshPostgres.DataLayer.Info.table(resource)
end
