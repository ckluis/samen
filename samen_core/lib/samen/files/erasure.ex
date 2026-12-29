defmodule Samen.Files.Erasure do
  @moduledoc false
  # The **file-blob erasure arm** (ADR-046 §4.3 · D4) — the arm that makes crypto-shred
  # reach raw stored file bytes.
  #
  # `Samen.Erasure.shred/2` is a key-destruction job: it makes every *vaulted* value for a
  # subject undecryptable at once. But a stored file **blob** is raw bytes in object storage
  # — it lives OUTSIDE the per-subject-DEK envelope, so key-shred does not reach it (the same
  # class of residue as the `non_pii!` plaintext carve-out). This module is that carve-out's
  # erasure arm: on shred of a subject it locates the subject's `File` rows and deletes their
  # blobs through the governed, ref-counted, fail-honest `Samen.Files.delete_file/3`
  # chokepoint — so an erased subject's file bytes are actually removed.
  #
  # ## Last-reference-aware (T130)
  #
  # Because `Samen.Clone` re-links `storage_key` verbatim, an erased subject's file may share
  # a blob with a NON-erased clone in another context. Deletion rides
  # `Samen.Files.delete_file/3`, whose reference count destroys the physical blob ONLY when
  # the LAST referencing row is gone — so erasing one subject NEVER destroys a blob a
  # non-erased clone still references, and the blob IS removed once the final reference goes.
  #
  # ## Uploaded-BY *and* about-A subject (ADR-046 §7 decision #5)
  #
  # The arm reaches a subject's blobs through a domain **subject-field** — a column on the
  # `File`-like resource that carries a data-subject id. This is deliberately NOT limited to
  # `uploaded_by_id` ("a blob *uploaded BY* the subject"): it equally covers a domain
  # subject-FK naming a data subject the blob is *ABOUT* — e.g. `CRM.Attachment.person_id`,
  # where the blob may be that person's scanned ID or signed contract. A person's
  # right-to-be-forgotten reaches documents *about* them, so shredding that `Person` deletes
  # their `person_id`-linked attachment blobs through the SAME governed, ref-counted, audited
  # `delete_file/3` path (last-reference-aware — a blob a non-erased row still references
  # survives, T130). The completeness gate (`Samen.Erasure.Completeness`) treats such a
  # subject-FK `storage_key` resource as GATED (it MUST have an arm); a genuinely org-owned
  # blob with no subject FK (CMS `Media`) stays an org-lifecycle residual, not a per-subject
  # arm.
  #
  # ## Retention-hold exception (the safety valve — fail-honest)
  #
  # A subject's right-to-be-forgotten can be legitimately overridden by a legal/retention
  # obligation (a document the org must retain). So a spec MAY carry an optional
  # `:hold?` predicate over the row, and any blob for which it answers anything but `false` or `nil`
  # (`true`, the date until which a file is kept) is **NOT deleted**; instead the arm records the delete was SKIPPED under hold
  # (`%{blob_deleted: false, held: true}` in the per-file result, tallied as
  # `"holds_skipped"` in the report). This is fail-honest in both directions: a held blob is
  # never silently deleted (the hold is respected + visible in the report/audit), and an
  # un-held blob is never silently kept (absent a hold predicate every matched blob IS
  # deleted). No schema column is required — the predicate reads the row as read (all of the
  # resource's attributes are selected), so a host keys the hold on whatever field encodes
  # its retention policy (a `legal_hold` flag, a `retained_until` timestamp, …).
  #
  # `:hold?` is absent or a function of one argument. A spec that has anything else under it (`true`, `nil`, a function of
  # another arity) is refused by `check_specs/1`: at the start (`Samen.Erasure.install_default_specs/1`), by
  # `Samen.Erasure.shred/2` before it destroys the key, and here before the first file is read. A predicate that raises for a
  # file keeps that file: the report counts it under `"errors"`, and the erasure goes on with the others.
  #
  # ## Spec-driven, framework-first (the registry)
  #
  # The kernel does not know a host's `File` resource modules, so the arm is expressed as a
  # list of specs the host registers (`config :samen_core, :file_erasure_specs`), exactly
  # like the retention and rollup-erasure spec registries. Each spec is a map:
  #
  #     %{
  #       file_module:    MyApp.PrimitivesScope.File,  # the File resource
  #       subject_field:  :uploaded_by_id,             # column carrying the subject id
  #                                                    # (or a domain subject-FK, e.g. :person_id)
  #       hold?:          fn row -> row.legal_hold end, # optional retention-hold predicate
  #       storage:        Samen.Files.Storage.Local,   # optional; default Local
  #       storage_config: %{root: "/var/lib/app/files"} # optional; default %{}
  #     }
  #
  # Absent any spec the arm is a no-op (returns `[]`) — a host that has not registered file
  # erasure is unchanged, exactly as `Samen.NonPii` redacts nothing until a column is
  # registered. The erasure-completeness verifier (ADR-046 §6) asserts every subject-linked
  # `storage_key` column has such an arm, so a future one cannot ship unregistered; the specs
  # are DERIVED per host by `Samen.Erasure.default_specs/1`, so a fresh `gen.app` covers its
  # about-a-subject blobs by construction.
  #
  # ## Fail-soft inside the erasure transaction
  #
  # Called as a step inside `Samen.Erasure.shred/2`'s transaction, this arm is **fail-soft**:
  # a single file whose blob cannot be deleted (e.g. an unconfigured S3 adapter) is RECORDED
  # as an error in the arm's report but never rolls back the subject's vault erasure — the
  # subject's key is already destroyed; a raw blob that could not be reached is an honest
  # residue for the operator to retry, not a reason to abort the crypto-shred. Each
  # per-file delete runs in its own savepoint (`Samen.Files.delete_file/3`'s transaction),
  # so its rollback on a blob-delete failure is contained.
  #
  # A read that says which files the subject has must succeed: a spec whose rows cannot be read stops the erasure with
  # `{:error, {:files_unreadable, file_resource}}` and rolls its transaction back. The marker of `Samen.Erasure.pending/1`
  # stays, and the same erasure run again finishes the work.

  require Logger
  require Ash.Query

  @doc """
  Delete the blobs of `subject_id`'s files across every registered file-erasure spec.

  `repo` is the erasure transaction's repo (the per-file governed delete runs in a
  savepoint on it). `opts`:

    * `:file_specs` — override the registered specs (tests pass this).
    * `:org_id`     — the subject's org, for the blob-delete audit attribution.
    * `:actor_id`   — who initiated the erasure (recorded in the audit row).

  Returns `{:ok, report}`, a list with a token-only map per spec that the erasure report embeds, or
  `{:error, {:files_unreadable, file_resource}}` when the files of the subject cannot be read. Every spec is read before
  the first blob is deleted.
  """
  @spec erase_subject(String.t(), module(), keyword()) :: {:ok, [map()]} | {:error, {:files_unreadable, String.t()}}
  def erase_subject(subject_id, repo, opts \\ []) when is_binary(subject_id) do
    specs = opts |> specs() |> check_specs!()
    org_id = Keyword.get(opts, :org_id)
    actor_id = Keyword.get(opts, :actor_id)

    with {:ok, found} <- find_all(specs, subject_id, repo) do
      # A file that two specs find (somebody's own upload, about themselves) is gone after the first that deleted it.
      {reports, _gone} =
        Enum.map_reduce(found, MapSet.new(), fn {spec, rows}, gone ->
          rows = Enum.reject(rows, &MapSet.member?(gone, {spec.file_module, &1.id}))
          results = erase_one_spec(spec, rows, repo, org_id, actor_id)
          deleted = for %{refs_remaining: _, file_id: id} <- results, do: {spec.file_module, id}
          {report(spec, results), Enum.into(deleted, gone)}
        end)

      {:ok, reports}
    end
  end

  @doc "The specs an erasure with `opts` uses: `:file_specs`, or those the app registered."
  @spec specs(keyword()) :: [map()]
  def specs(opts), do: Keyword.get(opts, :file_specs) || Application.get_env(:samen_core, :file_erasure_specs, [])

  @doc """
  The registered specs, then those of `derived` for a resource and field the app registered none for: the app's own entry wins,
  because it can carry a retention hold and the storage.
  """
  @spec with_derived([map()]) :: [map()]
  def with_derived(derived), do: Enum.uniq_by(specs([]) ++ derived, &{&1.file_module, &1.subject_field})

  @doc """
  `:ok` when the `:hold?` of every spec is absent or a function of one argument, else
  `{:error, {:file_hold_invalid, [{file_module, subject_field}]}}` with the specs to correct.
  """
  @spec check_specs([map()]) :: :ok | {:error, {:file_hold_invalid, [{module(), atom()}]}}
  def check_specs(specs) do
    case for(%{hold?: hold} = spec <- specs, not is_function(hold, 1), do: {spec.file_module, spec.subject_field}) do
      [] -> :ok
      invalid -> {:error, {:file_hold_invalid, invalid}}
    end
  end

  @doc "`specs` when `check_specs/1` accepts them; raises an `ArgumentError` that names the others."
  @spec check_specs!([map()]) :: [map()]
  def check_specs!(specs) do
    case check_specs(specs) do
      :ok ->
        specs

      {:error, {:file_hold_invalid, invalid}} ->
        raise ArgumentError,
              "the file erasure spec of #{Enum.map_join(invalid, ", ", fn {module, field} -> "#{inspect(module)} (#{inspect(field)})" end)} " <>
                "has a :hold? that is not a function of one argument. Give it a function that takes the row and answers false or nil for a " <>
                "file that may be deleted, or leave :hold? out when no file is held (config :samen_core, :file_erasure_specs)."
    end
  end

  defp find_all(specs, subject_id, repo) do
    Enum.reduce_while(specs, {:ok, []}, fn %{file_module: file_mod, subject_field: field} = spec, {:ok, found} ->
      case find_subject_files(file_mod, field, subject_id, repo) do
        {:ok, rows} -> {:cont, {:ok, found ++ [{spec, rows}]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp erase_one_spec(spec, rows, repo, org_id, actor_id) do
    file_mod = Map.fetch!(spec, :file_module)
    hold_fun = Map.get(spec, :hold?)
    storage = Map.get(spec, :storage, Samen.Files.Storage.Local)
    storage_config = Map.get(spec, :storage_config, %{})

    Enum.map(rows, fn row ->
      # RETENTION-HOLD exception (fail-honest): a blob the org has a legitimate legal /
      # retention obligation for is NOT deleted by erasure — the delete is recorded as
      # SKIPPED under hold, never silently dropped and never silently deleted-under-hold.
      # Where the predicate fails, whether the file must be kept is not known: it stays, as an error.
      case hold(hold_fun, row) do
        :held ->
          %{file_id: Map.get(row, :id), blob_deleted: false, held: true}

        {:failed, what} ->
          Logger.error("[Samen.Files.Erasure] the :hold? of #{inspect(file_mod)} (#{inspect(spec.subject_field)}) failed for file #{inspect(Map.get(row, :id))}: #{what}; the file is kept")
          %{file_id: Map.get(row, :id), blob_deleted: false, error: :hold_failed}

        :free ->
          # without an org_id the audit event names the row's own (`Samen.Files.delete_file/3`)
          scope = %{org_id: org_id, actor_id: actor_id}

          case Samen.Files.delete_file(scope, row,
                 file_module: file_mod,
                 repo: repo,
                 storage: storage,
                 storage_config: storage_config
               ) do
            {:ok, res} ->
              res

            {:error, reason} ->
              Logger.warning(
                "[Samen.Files.Erasure] blob delete failed for file " <>
                  "#{inspect(Map.get(row, :id))} (#{inspect(file_mod)}): #{inspect(reason)}"
              )

              %{file_id: Map.get(row, :id), blob_deleted: false, error: reason}
          end
      end
    end)
  end

  defp report(spec, results) do
    %{
      "file_resource" => inspect(spec.file_module),
      "files_erased" => length(results),
      "blobs_deleted" => Enum.count(results, &(Map.get(&1, :blob_deleted) == true)),
      "holds_skipped" => Enum.count(results, &(Map.get(&1, :held) == true)),
      "errors" => Enum.count(results, &Map.has_key?(&1, :error))
    }
  end

  defp holdable?(file_mod, subject_field, subject_id) do
    case Ash.Resource.Info.attribute(file_mod, subject_field) do
      nil -> true
      attribute -> match?({:ok, _}, Ash.Type.cast_input(attribute.type, subject_id, attribute.constraints))
    end
  end

  # A blob is under a retention hold unless the spec's `:hold?` predicate answers `false` or `nil` for it: a date, a reason or `true`
  # holds. No predicate => no hold (every matched blob is deleted — erasure reaches it). Of a failure only the kind is
  # logged: a message can carry the row.
  defp hold(nil, _row), do: :free

  defp hold(fun, row) do
    if fun.(row), do: :held, else: :free
  rescue
    e -> {:failed, inspect(e.__struct__)}
  catch
    kind, _value -> {:failed, "#{kind}"}
  end

  # Find ALL the subject's File rows, archive-state-inclusive (an archived file of an
  # erased subject must still have its blob reached). The default read is live-only and
  # the `:archived` read is archived-only (`Samen.Archival.OnlyArchived`), so for an
  # archivable resource we union both — a row is either live or archived, never both, so
  # the two sets are disjoint.
  defp find_subject_files(file_mod, subject_field, subject_id, repo) do
    archived = fn ->
      if Samen.Info.archivable?(file_mod),
        do: read_subject_files(Samen.Archival.archived_query(file_mod), file_mod, subject_field, subject_id, repo),
        else: {:ok, []}
    end

    with {:ok, live} <- read_subject_files(file_mod, file_mod, subject_field, subject_id, repo),
         {:ok, archived} <- archived.(),
         do: {:ok, live ++ archived}
  end

  # A subject id is any valid string; a column of another type (a UUID) that cannot hold it has no row about the subject.
  # Asked anyway, the read is refused inside the erasure's transaction, which the refusal rolls back.
  defp read_subject_files(queryable, resource, subject_field, subject_id, repo) do
    if holdable?(resource, subject_field, subject_id), do: read_rows(queryable, resource, subject_field, subject_id, repo), else: {:ok, []}
  end

  # Select EVERY attribute of the resource so the spec's `:hold?` predicate can read
  # whatever field encodes the host's retention policy (a `legal_hold` flag / a
  # `retained_until` timestamp / …) — the minimal retention-hold mechanism needs no
  # dedicated schema column. `storage_key`/`org_id`/`id` (needed by `delete_file/3` and the
  # report) are in that set. Vault-routed columns select as opaque tokens, never plaintext.
  #
  # In a transaction Ash answers a failed read with a rollback, which ends this one and not the erasure's: the erasure is
  # told by the return value and rolls back itself.
  defp read_rows(queryable, resource, subject_field, subject_id, repo) do
    select = resource |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

    query =
      queryable
      |> Ash.Query.filter(^Ash.Expr.ref(subject_field) == ^subject_id)
      |> Ash.Query.ensure_selected(select)

    # authz-scope: about-a-subject erasure sweep — cross-org BY DESIGN (every row the subject
    # appears in must be reachable to erase); pinned to the subject id, vaulted columns stay opaque tokens
    case repo.transaction(fn -> Ash.read!(query, authorize?: false) end) do
      {:ok, rows} -> {:ok, rows}
      {:error, reason} -> unreadable(resource, reason)
    end
  rescue
    e -> unreadable(resource, e)
  end

  defp unreadable(resource, reason) do
    Samen.Observability.Failure.report(:file_erasure, nil, reason)
    {:error, {:files_unreadable, inspect(resource)}}
  end
end
