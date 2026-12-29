defmodule Samen.Vault.Change do
  @moduledoc """
  The resource ↔ vault integration (Gate-0 vault-stack fix, mandatory P0).

  A global `Ash.Resource.Change` (`Samen.Resource` injects it into every resource
  that has a `pii do` block) that makes vault routing **transparent** on the real
  Ash `:create` / `:update` actions:

    * **On write** — for each vault-routed `pii_attribute` the changeset sets, it
      1. resolves the row's **subject_id** (the crypto-shred unit — the resource's
         primary key), forcing/generating it on create if absent;
      2. **re-runs a SCALAR field's DECLARED logical type `cast_input`** (ADR-036 D3
         conformance, T99): `Samen.Transformers.MaterializePii` materialized the
         column as `Samen.Type.VaultField` (identity cast), so this is the single
         point on the vaulted write path where a scalar declared type
         (`EmailAddress`/`PhoneNumber`/`URL`/…) validates the plaintext — a value the
         type rejects is refused as a normal changeset error (DB unchanged), and the
         cast-normalized value is vaulted (a phone reveals E.164-normalized, identical
         to the org-plaintext path). Composite fields are left as-is EXCEPT
         `Samen.Type.Address` (ADR-036 H4/T14, the §10 addendum's own-boundary
         validation) — see `cast_declared_types/1` for why;
      3. calls `Samen.Vault.store_fields/4`, which encrypts each plaintext value
         under the subject DEK into a `pii_vault` row (ciphertext + token);
      4. **replaces the domain column value with the opaque `vt_*` token**
         (`force_change_attribute`), so the domain table only ever receives a
         token — never plaintext. `Samen.Type.VaultField.dump_to_native/2` is the
         last-line guard: it refuses to write a non-token, so even a bug that
         skipped this change fails closed rather than leaking plaintext.

    * **On read** — no per-resource hook is needed: the vault column's type
      (`Samen.Type.VaultField`) presents `%Samen.Masked{}` from the stored token
      via `cast_stored`, so `Ash.read` returns `%Masked{}` as the field's normal
      value.

  The subject key + ciphertext write happen in `before_action`, inside the same
  Ecto transaction Ash opens for the action, so a failed insert rolls back the
  vault rows too (via the repo's transaction) — no orphan ciphertext, no
  half-tokenized domain row.
  """
  use Ash.Resource.Change

  alias Samen.Pii.Info
  alias Samen.Masked

  @impl true
  def change(changeset, _opts, _context) do
    fields = Info.fields(changeset.resource)

    cond do
      fields == [] -> changeset
      upsert?(changeset) -> refuse_upsert(changeset)
      true -> changeset |> Ash.Changeset.after_action(&written/2) |> Ash.Changeset.before_action(fn cs -> guarded_route(cs, fields) end)
    end
  end

  # `route_fields/2` adds its own after_action. A bulk action decides whether the written records come back to such hooks before any
  # before_action runs, so there has to be one from the start.
  defp written(_changeset, record), do: {:ok, record}

  # Fail closed (WP28 review S1): the guard below can only undo a write inside a transaction, and with
  # none open the vault rows (and the domain row) are already committed when it fires. So a write that
  # reaches the data layer outside a transaction (an action declared `transaction? false`, a bulk
  # `transaction: false`) is refused here, before a vault insert or a row write.
  defp guarded_route(changeset, fields) do
    if changeset.action_type in [:create, :update] and not repo!(changeset).in_transaction?() do
      Ash.Changeset.add_error(changeset,
        field: :vault,
        message:
          "a write to a resource with vault-routed PII requires an open transaction: the vault rows " <>
            "and the domain row must commit or roll back together (do not use `transaction? false` / " <>
            "`transaction: false` on it)"
      )
    else
      route_fields(changeset, fields)
    end
  end

  # Route every set PII field's plaintext into the vault, replacing the column
  # value with the token. Fields the changeset did not touch are left alone (their
  # existing token stays); an explicit `nil` clears the field (no vault row).
  defp route_fields(changeset, fields) do
    repo = repo!(changeset)
    subject_id = resolve_subject_id(changeset)

    # Collect the (field, plaintext) pairs the caller actually set to a plaintext value. A
    # %Masked{} means "already vaulted": it is not encrypted again, but it IS bound below.
    # Every other value, a "vt_"-prefixed string included, is plaintext.
    {to_vault, masked} =
      Enum.reduce(fields, {[], []}, fn field, {plain, masked} ->
        case fetch_plaintext(changeset, field.name) do
          {:set, %Masked{token: token}} ->
            if token == current_token(changeset, field),
              do: {plain, masked},
              else: {plain, [{field, token} | masked]}

          {:set, nil} ->
            {plain, masked}

          {:set, plaintext} ->
            {[{field, plaintext} | plain], masked}

          :unset ->
            {plain, masked}
        end
      end)

    case bind_masked(Enum.reverse(masked), subject_id, repo) do
      :ok ->
        bound? = masked != [] or to_vault != []

        case Enum.reverse(to_vault) do
          [] ->
            looked_up(changeset, fields, masked, [], subject_id, bound?)

          to_vault ->
            changeset |> ensure_subject_attr(subject_id) |> do_vault(subject_id, to_vault, repo, &looked_up(&1, fields, masked, &2, subject_id, bound?))
        end

      {:error, failures} ->
        reject_unbound(changeset, failures)
    end
  end

  # The last part of the before_action: the fingerprints a record of this resource is found by (`Samen.Pii.Lookup`), made from what goes to
  # the vault while it is still plaintext, and written after the record.
  defp looked_up(changeset, fields, masked, casted, subject_id, bound?) do
    if Info.lookups(changeset.resource) == [] do
      guard_written_row(changeset, fields, subject_id, bound?, {nil, []})
    else
      again = for {field, _token} <- masked, into: %{}, do: {field.name, :masked}
      cleared = for field <- fields, match?({:ok, nil}, Ash.Changeset.fetch_change(changeset, field.name)), into: %{}, do: {field.name, :cleared}
      set = for {field, value} <- casted, into: %{}, do: {field.name, {:plaintext, dump_plaintext(value)}}

      case Samen.Pii.Lookup.prepare(changeset.resource, changeset.action_type, subject_id, org_of(changeset), again |> Map.merge(cleared) |> Map.merge(set)) do
        {:ok, written} -> guard_written_row(changeset, fields, subject_id, bound?, written)
        # text: an outage of the key store, as the messages below
        {:error, reason} -> Ash.Changeset.add_error(changeset, field: :vault, message: "the fingerprints a record is found by could not be made: #{inspect(reason)}")
      end
    end
  end

  # The write-side guard (WP28 S1/N1), an after_action inside the action transaction. It checks the
  # truth AFTER the write, where the build-time view can be wrong:
  #   * the written row's primary key is the vault subject this action minted/bound under. Inside
  #     the action Ash marks EVERY create as an upsert, so a call-site `Ash.create(cs, upsert?: true)`
  #     onto an existing identity cannot be told apart in a before_action; the existing row would
  #     keep its PK while its new tokens were minted under a throwaway UUID (masked forever, never
  #     shredded with the row). An error here rolls the transaction back: the vault rows
  #     (`store_fields` uses the same repo) and the domain write both.
  #   * every vault attribute on the changeset is still exactly what this change approved (a later
  #     host before_action that swapped in an unchecked %Masked{} is refused).
  defp guard_written_row(%Ash.Changeset{errors: [_ | _]} = changeset, _fields, _subject, _bound?, _looked_up),
    do: changeset

  defp guard_written_row(changeset, fields, subject_id, bound?, looked_up) do
    approved = Map.new(fields, fn field -> {field.name, vault_view(changeset, field.name)} end)
    pk = pk_attr(changeset.resource)

    repo = repo!(changeset)

    Ash.Changeset.after_action(changeset, fn cs, result ->
      cond do
        bound? and to_string(Map.get(result, pk)) != subject_id ->
          refuse_written(repo, invalid_vault(:vault, "vault subject does not match the written row (an upsert onto an existing record?)"))

        swapped = Enum.find(fields, &(vault_view(cs, &1.name) != Map.fetch!(approved, &1.name))) ->
          refuse_written(repo, invalid_vault(swapped.name, "the vault value was changed after Samen.Vault.Change approved it"))

        Samen.Pii.Lookup.write(cs.resource, result, looked_up) != :ok ->
          refuse_written(repo, invalid_vault(:vault, "the value could not be read again for the fingerprints the record is found by"))

        true ->
          {:ok, result}
      end
    end)
  end

  # Undo the write ourselves. Returning `{:error, _}` is not enough: Ash rolls back only while the caller
  # leaves `rollback_on_error?` at its default (true), and commits the error's transaction otherwise.
  # `guarded_route/2` guarantees a transaction is open here, so this always rolls back the vault rows and
  # the domain write together (in a caller's outer transaction it aborts that one, which fails closed).
  defp refuse_written(repo, error), do: repo.rollback(error)

  # What the changeset will write for a vault field, comparable across hooks. Never a plaintext.
  defp vault_view(changeset, name) do
    case Ash.Changeset.fetch_change(changeset, name) do
      {:ok, %Masked{token: token}} -> {:token, token}
      {:ok, nil} -> :cleared
      {:ok, _other} -> :other
      :error -> :unchanged
    end
  end

  defp invalid_vault(field, message),
    do: Ash.Error.Changes.InvalidChanges.exception(fields: [field], message: message)

  # The token this record already holds for `field` (an untouched round-trip of its own value
  # needs no check and no query). A create has none.
  defp current_token(changeset, field) do
    case Map.get(changeset.data || %{}, field.name) do
      %Masked{token: token} -> token
      _ -> nil
    end
  end

  # ONE batched lookup for every changed %Masked{} of this changeset: the token's vault row must
  # belong to THIS record (subject = its primary key), this vault and this field. On a create
  # without an explicit primary key the subject is a fresh UUID, so no existing token can be
  # bound: a new record cannot own a token it did not mint. Id-preserving moves pass the PK.
  defp bind_masked([], _subject_id, _repo), do: :ok
  defp bind_masked(pairs, subject_id, repo), do: Samen.Vault.check_bindings(pairs, subject_id, repo)

  defp reject_unbound(changeset, failures) do
    scope = %{org_id: org_of(changeset)}

    failures
    |> Enum.map(fn {_field, reason} -> reason end)
    |> Enum.uniq()
    |> Enum.each(&Samen.Observability.Failure.report_write(:vault_token_unbound, scope, &1))

    Enum.reduce(failures, changeset, fn {field_name, reason}, cs ->
      Ash.Changeset.add_error(cs,
        field: field_name,
        message:
          "vault token not bound to this record (#{reason}): a token can only be re-set on the " <>
            "record, vault and field it was minted for; set the plaintext instead"
      )
    end)
  end

  # The record's org for the report's log line: the new value on a create, else the stored row's (an
  # unselected attribute is `%Ash.NotLoaded{}`, not an org).
  defp org_of(changeset) do
    Enum.find(
      [Map.get(changeset.attributes, :org_id), Map.get(changeset.data, :org_id)],
      &is_binary/1
    )
  end

  # An upsert-create would mint under a generated UUID rather than the existing row's primary
  # key, so a later token check/reveal would be bound to the wrong subject. Until upsert subject
  # resolution is designed, a PII resource refuses it (fail closed). Checked at BUILD time
  # (`change/3`): inside the action Ash sets `context.private.upsert?` on EVERY create, so only
  # the build-time flag (an upsert action, or `for_create(…, upsert?: true)`) is meaningful here. A
  # call-site `Ash.create(cs, upsert?: true)` is caught after the write by `guard_written_row/5`.
  defp upsert?(changeset) do
    changeset.action_type == :create and
      (changeset.action.upsert? == true or get_in(changeset.context, [:private, :upsert?]) == true)
  end

  defp refuse_upsert(changeset) do
    Ash.Changeset.add_error(changeset,
      field: :vault,
      message:
        "upsert is not supported on a resource with vault-routed PII: the vault subject is the " <>
          "record's primary key, which an upsert cannot know before the write"
    )
  end

  # `then` gets the changeset with the tokens and what was vaulted, unless a value was refused.
  defp do_vault(changeset, subject_id, to_vault, repo, then) do
    # ADR-036 D3 conformance (T99): re-run each field's DECLARED logical type
    # `cast_input` (validation AND normalization) BEFORE the plaintext reaches the
    # vault. `Samen.Transformers.MaterializePii` swaps every pii_attribute's declared
    # type for `Samen.Type.VaultField` (identity cast), so this is the single point on
    # the vaulted write path where the declared type's validation runs — a garbage
    # email / out-of-allowlist URL is refused, a scalar phone number is normalized
    # (reveal returns the normalized value, byte-identical to the org-plaintext path).
    # FullName/Emails/Phones keep their existing at-rest byte shape unvalidated;
    # `Samen.Type.Address` (ADR-036 H4/T14) is cast-and-refused the same as a scalar —
    # see `cast_declared_types/1` and the §10 addendum in docs/adr/ADR-036-rich-types.md.
    case cast_declared_types(to_vault) do
      {:error, field} ->
        reject_cast(changeset, field)

      {:ok, {casted, clears}} ->
        changeset
        |> apply_clears(clears)
        |> store_casted(subject_id, casted, repo)
        |> then.(casted)
    end
  end

  defp store_casted(changeset, _subject_id, [], _repo), do: changeset

  defp store_casted(changeset, subject_id, casted, repo) do
    # Group by vault so store_fields batches per subject/vault under one DEK unwrap.
    casted
    |> Enum.group_by(fn {field, _value} -> field.vault end)
    |> Enum.reduce_while(changeset, fn {vault_name, entries}, cs ->
      pairs = Enum.map(entries, fn {field, value} -> {field.name, dump_plaintext(value)} end)

      locate = [resource: changeset.resource, record: subject_id]

      case Samen.Vault.store_fields(subject_id, vault_name, pairs, repo, locate: locate) do
        {:ok, tokens} ->
          updated =
            Enum.reduce(entries, cs, fn {field, _value}, acc ->
              token = Map.fetch!(tokens, field.name)
              Ash.Changeset.force_change_attribute(acc, field.name, Masked.new(token, field.name))
            end)

          {:cont, updated}

        {:error, reason} ->
          {:halt, Ash.Changeset.add_error(cs, field: :vault, message: "vault store failed: #{inspect(reason)}")}
      end
    end)
  end

  # Re-run the DECLARED logical type's `cast_input` on each SCALAR plaintext to vault.
  # Uses `Ash.Type.cast_input/2` — the SAME entry point Ash uses to cast an ordinary
  # (org-plaintext) attribute of that type, so it inits the type's constraints and
  # validates/normalizes identically: a vaulted `EmailAddress`/`PhoneNumber`/`URL`/…
  # value is REFUSED if the type rejects it, and STORED normalized (a phone reveals
  # `"+15550100100"`, byte-identical to the org-plaintext path — D3 parity).
  #
  # COMPOSITE fields (`FullName`/`Emails`/`Phones`) are deliberately left EXACTLY as
  # before — no cast gate, store the original value (`dump_plaintext` of what the caller
  # set). This D3 conformance fix is scoped to the confirmed gap (the H3 *scalar*
  # validating types; the T13 probe). Gating composites here is NOT safe within this
  # task's surface: shipped resources write composites in loose shapes their OWN
  # `cast_input` rejects (e.g. `Invitation.email` as a bare-string list
  # `["x@y.test"]`, which `Samen.Type.Emails` refuses) and reshaping the cast struct
  # (`[…]` → `{"entries":[…]}`) breaks every masking/reveal/render/CDC/blind-index
  # consumer that parses the stored composite. Composite validation-on-write for those
  # three types needs those loose writers cleaned up first — a cross-cutting change
  # beyond the two kernel files, tracked as a follow-up, not done silently here.
  #
  # `Samen.Type.Address` (ADR-036 H4/T14) is the ONE exception, and it is narrow and
  # explicit rather than a blanket flip of `field.composite?`: T14's binding directive
  # (the ADR-036 §10 addendum, post-T99) is to validate Address AT ITS OWN INPUT
  # BOUNDARY rather than land the writer-cleanup task T05 is concurrently working
  # against the Invitation/Emails surface. Address is BRAND NEW — no resource ships a
  # loose-shape Address writer to break — so it is safe to opt this ONE composite type
  # into the same cast-and-refuse treatment as the scalars, by module identity (not by
  # `composite?`), leaving FullName/Emails/Phones completely untouched.
  #
  # Returns `{:ok, {casted, clears}}` where `casted` is `[{field, value_to_store}]` and
  # `clears` is `[field]` for a value the type normalized to `nil` (e.g. an empty string)
  # — those clear the column rather than vaulting an empty row. Returns `{:error, field}`
  # on the FIRST value the declared type REJECTS so the write is refused.
  defp cast_declared_types(to_vault) do
    Enum.reduce_while(to_vault, {:ok, {[], []}}, fn {field, plaintext}, {:ok, {casted, clears}} ->
      cond do
        field.composite? and field.type != Samen.Type.Address ->
          # Preserve today's behavior byte-for-byte: no cast, store the original value.
          {:cont, {:ok, {[{field, plaintext} | casted], clears}}}

        true ->
          case Ash.Type.cast_input(field.type, plaintext) do
            {:ok, nil} -> {:cont, {:ok, {casted, [field | clears]}}}
            {:ok, normalized} -> {:cont, {:ok, {[{field, normalized} | casted], clears}}}
            _error -> {:halt, {:error, field}}
          end
      end
    end)
    |> case do
      {:ok, {casted, clears}} -> {:ok, {Enum.reverse(casted), Enum.reverse(clears)}}
      other -> other
    end
  end

  # A value the declared type normalized to nil clears the column (matches the
  # explicit-nil "clear the field" semantics; a leftover raw value here would trip
  # VaultField.dump_to_native's fail-closed refusal).
  defp apply_clears(changeset, clears) do
    Enum.reduce(clears, changeset, fn field, cs ->
      Ash.Changeset.force_change_attribute(cs, field.name, nil)
    end)
  end

  # A value the declared type REFUSES is rejected as a normal Ash changeset error on
  # the offending attribute. The rejected value is NEVER echoed — it is (or may be)
  # PII; the error names only the field and its declared type.
  defp reject_cast(changeset, field) do
    Ash.Changeset.add_error(changeset,
      field: field.name,
      message:
        "is invalid: failed #{inspect(field.type)} validation before vaulting " <>
          "(ADR-036 D3: a vaulted PII value is validated on input)"
    )
  end

  # The plaintext value the caller set for a field, if any. We read the CASTED
  # attribute value on the changeset (VaultField.cast_input wraps plaintext in a
  # redacting %Samen.Pii.Plaintext{}, unwrapped here — the ONE place it is opened),
  # distinguishing "set to nil" from "not set at all".
  defp fetch_plaintext(changeset, name) do
    case Ash.Changeset.fetch_change(changeset, name) do
      # VaultField.cast_input holds plaintext as a redacting %Samen.Pii.Plaintext{}.
      {:ok, value} -> {:set, Samen.Pii.Plaintext.unwrap(value)}
      :error -> :unset
    end
  end

  # Convert a plaintext value into the binary the vault encrypts. Composite PII
  # structs / maps are JSON-encoded so reveal can round-trip them; scalars are
  # stringified. (reveal returns the same binary; a host that needs the typed
  # value decodes it — the vault stores opaque bytes.)
  defp dump_plaintext(value) when is_binary(value), do: value

  defp dump_plaintext(%Date{} = d), do: Date.to_iso8601(d)
  defp dump_plaintext(%DateTime{} = d), do: DateTime.to_iso8601(d)

  defp dump_plaintext(value) when is_struct(value) do
    value |> Map.from_struct() |> Jason.encode!()
  end

  defp dump_plaintext(value) when is_map(value) or is_list(value), do: Jason.encode!(value)
  defp dump_plaintext(value), do: to_string(value)

  # subject_id = the resource's primary key value (the crypto-shred unit). On
  # create it may be unset (DB default gen_random_uuid()); we generate + force it
  # so the ciphertext and the domain row share the same subject.
  defp resolve_subject_id(changeset) do
    pk = pk_attr(changeset.resource)

    case Ash.Changeset.fetch_change(changeset, pk) do
      {:ok, value} when not is_nil(value) ->
        to_string(value)

      _ ->
        case Map.get(changeset.data || %{}, pk) do
          nil -> Ash.UUID.generate()
          existing -> to_string(existing)
        end
    end
  end

  # On create, force the generated pk so the row and its ciphertext share the
  # subject. On update the pk is already the data's pk (unchanged).
  defp ensure_subject_attr(changeset, subject_id) do
    pk = pk_attr(changeset.resource)

    cond do
      not is_nil(Map.get(changeset.data || %{}, pk)) ->
        changeset

      match?({:ok, v} when not is_nil(v), Ash.Changeset.fetch_change(changeset, pk)) ->
        changeset

      true ->
        Ash.Changeset.force_change_attribute(changeset, pk, subject_id)
    end
  end

  defp pk_attr(resource) do
    case Ash.Resource.Info.primary_key(resource) do
      [pk] -> pk
      [pk | _] -> pk
      [] -> :id
    end
  end

  defp repo!(changeset) do
    AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate) ||
      Samen.Repo.configured([:vault_repo]) ||
      raise "Samen.Vault.Change: could not resolve a repo for #{inspect(changeset.resource)}"
  end
end
