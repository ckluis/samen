defmodule Samen.Versioning.SelectForVersion do
  @moduledoc false
  # Loads a `versioned` resource's attributes onto the write result so ash_paper_trail can
  # build its version diff (ADR-040 §6) — the E7 glue for a samen write result.
  #
  # ## Why this exists
  #
  # ash_paper_trail's `CreateNewVersion` builds the diff from the action **result**,
  # dumping each tracked attribute via `Ash.Type.dump_to_embedded/2`. But a samen create/
  # update result does NOT eagerly materialize every attribute:
  #
  #   * vault-routed (🔒) attributes (`Samen.Type.VaultField`) are deliberately NOT selected
  #     by default (masking-by-omission — a read never materializes a token unasked); and
  #   * even `org_id` and other columns can come back as `%Ash.NotLoaded{}` on the write
  #     result.
  #
  # A `%Ash.NotLoaded{}` reaching `dump_to_embedded/2` fails (for a vault field it hits
  # `VaultField.dump_to_native/2`'s fail-closed `:error` clause) and aborts the whole write.
  #
  # This change adds a **prepended** `after_action` hook (so it runs BEFORE
  # `CreateNewVersion`'s version build, which is also an `after_action`) that loads every
  # attribute onto `result`. Vault attributes load as `%Samen.Masked{}` — which
  # `dump_to_embedded/2` turns back into the bare `vt_*` token — so INV-1 holds by
  # construction: the diff records the token, never plaintext, for both `:changes_only` and
  # the full-row `:snapshot` reconstruction (§6.3(1)). Non-vault attributes load as their
  # values. Added only on `versioned` resources (via `resource.ex`).
  #
  # A page updates the record it read, whose vault fields may be resolved for its plane. Such a value is read again as it is stored, so
  # the version holds the token here too.
  #
  # A destroy that removes the row leaves nothing to load afterwards. Its attributes are read before the delete
  # (`Samen.Policy.StoredRow`), so the last version holds the record as it was.
  use Ash.Resource.Change

  alias Samen.Masked

  @ctx_flag :samen_versioning_selected
  @ctx_before :samen_versioning_before

  @impl true
  def change(changeset, _opts, _context) do
    if removes_row?(changeset) and not Map.has_key?(changeset.context, @ctx_flag),
      do: changeset |> Ash.Changeset.before_action(&read_before/1) |> maybe_attach(),
      else: maybe_attach(changeset)
  end

  @impl true
  def atomic(changeset, _opts, _context) do
    if removes_row?(changeset),
      do: {:not_atomic, "the last version of a record is read before its row is removed"},
      else: {:ok, maybe_attach(changeset)}
  end

  defp removes_row?(%{action: %{type: :destroy, soft?: soft?}}), do: not soft?
  defp removes_row?(_changeset), do: false

  defp read_before(changeset),
    do: Ash.Changeset.put_context(changeset, @ctx_before, Samen.Policy.StoredRow.lock(changeset, names(changeset)))

  defp names(changeset), do: changeset.resource |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

  defp maybe_attach(changeset) do
    if Map.get(changeset.context, @ctx_flag) do
      changeset
    else
      changeset
      |> Ash.Changeset.set_context(%{@ctx_flag => true})
      |> Ash.Changeset.after_action(&select_and_check/2, prepend?: true)
    end
  end

  defp select_and_check(changeset, result) do
    loaded = load_all(changeset, result)

    case legacy_non_token_fields(changeset.resource, loaded) do
      [] -> {:ok, loaded}
      names -> {:error, legacy_error(names)}
    end
  end

  # A vault column holding a `vt_`-prefixed PLAINTEXT (written before token binding, when a raw string
  # starting with `vt_` was kept as-is) loads as a %Masked{} whose token is no minted token.
  # `VaultField.dump_to_native/2` refuses it, which would abort the version build with a bare
  # "invalid" error. Say what is wrong and how to fix it instead. Nothing is auto-fixed.
  defp legacy_non_token_fields(resource, record) do
    for field <- Samen.Pii.Info.fields(resource),
        %Masked{token: token} <- [Map.get(record, field.name)],
        not Samen.Vault.token?(token),
        do: field.name
  end

  defp legacy_error(names) do
    Ash.Error.Changes.InvalidChanges.exception(
      fields: names,
      message:
        "vault column(s) #{Enum.map_join(names, ", ", &inspect/1)} hold a legacy non-token value " <>
          "(a plaintext that starts with \"vt_\"), so this versioned record cannot be updated until it is " <>
          "remediated: run `mix samen.verify.vault_token_binding` to list the rows (class non_token_value) and " <>
          "re-set every field named here to its plaintext in ONE update through the action"
    )
  end

  # Materialize every attribute on `result` (vault fields as %Masked{}). Prefer an in-tx
  # load; fall back to the changeset's force-changed values for any field the load leaves
  # NotLoaded (e.g. a vault field on a resource whose read filter would exclude the row).
  defp load_all(changeset, result) do
    names = names(changeset)
    actor = changeset.context |> Map.get(:private, %{}) |> Map.get(:actor)

    loaded =
      try do
        Ash.load!(as_stored(result), names,
          actor: actor,
          authorize?: false,
          tenant: changeset.tenant,
          domain: changeset.domain,
          reuse_values?: true
        )
      rescue
        _ -> result
      end

    Enum.reduce(names, loaded, fn name, acc ->
      case Map.get(acc, name) do
        %Ash.NotLoaded{} ->
          case fallback_value(changeset, name) do
            {:ok, value} -> Map.put(acc, name, value)
            :error -> acc
          end

        _already_loaded ->
          acc
      end
    end)
  end

  # `result` without the vault fields it holds in clear, so that the load reads them
  defp as_stored(%resource{} = result) do
    for field <- Samen.Pii.Info.fields(resource), not match?(%Masked{}, Map.get(result, field.name)), reduce: result do
      result -> Map.put(result, field.name, %Ash.NotLoaded{type: :attribute, field: field.name})
    end
  end

  # For any attribute the in-tx load could not materialize (e.g. a soft-destroy/archive
  # result the resource's default read filter excludes, so `Ash.load` misses it), fall
  # back to the changeset's own change, then to the row as it was before a delete, then to the caller's record.
  defp fallback_value(changeset, name) do
    with :error <- from_change(changeset, name),
         :error <- from_data(%{data: changeset.context[@ctx_before]}, name),
         :error <- from_data(changeset, name) do
      :error
    end
  end

  defp from_change(changeset, name) do
    case Ash.Changeset.fetch_change(changeset, name) do
      {:ok, value} -> {:ok, value}
      :error -> :error
    end
  end

  defp from_data(%{data: data}, name) when is_struct(data) do
    case Map.get(data, name) do
      %Ash.NotLoaded{} -> :error
      value -> {:ok, value}
    end
  end

  defp from_data(_changeset, _name), do: :error
end
