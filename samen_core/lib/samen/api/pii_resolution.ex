defmodule Samen.Api.PiiResolution do
  @moduledoc """
  The API/webhook PII-resolution rule for the two key classes (T3.11; doc
  §external-surface). Given a resource's loaded records and the acting `%Samen.Scope{}`
  actor, it rewrites each vault-routed field to its plane-correct serialized value —
  the SAME rule the doc states:

    * a masked value serializes as `••••` (the `%Masked{}` default — untouched here);
    * a **tenant** key over its OWN org reads that PII in CLEAR, with NO reveal grant
      (the tenant owns its customers' PII; the reveal seam is operator-scoped and does
      not sit between a tenant and its own records);
    * an **operator** / cross-tenant key is masked by default: a vaulted field is
      **ABSENT** unless a live reveal grant covers the subject. "Absent" is real
      omission, not `••••` — the doc's "vaulted field is absent unless a reveal grant
      covers it." We implement absence by setting the field to `%Ash.ForbiddenField{}`,
      which the AshJsonApi serializer omits from the payload entirely.
    * an **impersonation** scope (T4.1; `plane: :operator` + an `:impersonation`
      marker) is masked but **PRESENT** — a vaulted field renders `••••` (`%Masked{}`),
      NOT omitted, because the doc's impersonation seam (§control) states "the operator
      opens a tenant and sees its real UI, but the session carries no reveal grant, so
      personal data renders •••• by default." So under impersonation the operator sees
      the tenant's REAL data shape with `••••` where PII would be, rather than the
      field vanishing. A live second-party reveal grant on top produces plaintext, the
      same as any operator path.

  ## Where this runs

  This is a pure function called from a read's `after_action` (the resource threads
  it — see the demo's `Demo.Api.PiiResolvePrep`). Running it at the RECORD level (not
  the JSON body) means the vault token is still present as `%Masked{token: …}`, so a
  granted read can decrypt through the single vault chokepoint (`Samen.Vault.reveal/3`)
  and a forbidden read never touches the vault at all (fail closed: no grant → no
  decrypt, field omitted).

  ## Plane resolution

  The plane comes off the actor map's `:plane` key (`:tenant | :operator`), set by the
  api_key auth resolver. An actor with no `:plane` (e.g. the internal UI scope) is
  treated as the default masked posture — vaulted fields stay `%Masked{}` (`••••`).
  This keeps the rule fail-safe: an unrecognised actor never gets plaintext.

  ## Subject + grant

  The grant is checked per subject = the record's own id (the data subject a User /
  Contact row is about), against the resource's declared reveal action and the field's
  label. The configured `Samen.Reveal.Grant` (default `DenyAll`) is the authority —
  the same T1.6 grant model the operator UI reveal uses. No approving grant ⇒ absent.
  """

  use Ash.Resource.Preparation

  require Logger

  alias Samen.Masked
  alias Samen.Pii.Info
  alias Samen.Reveal
  alias Samen.Vault

  # --- Ash preparation face -------------------------------------------------

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def prepare(query, opts, context) do
    actor = context.actor
    resource = query.resource
    opts = if egress_context?(query), do: Keyword.put(opts, :egress, true), else: opts

    Ash.Query.after_action(query, fn _q, records ->
      resolved = resolve(records, resource, actor, resolve_opts(resource, opts))
      {:ok, resolved}
    end)
  end

  @egress_context_key :samen_pii_egress

  @doc """
  The query context key that puts a read in egress mode: `context: %{samen_pii_egress: true}`. A read that carries it
  resolves every vault-routed field as the AI egress does (`%Masked{}` on every plane, a tenant key over its own
  organization included, and no grant ever applies). Only a literal `true` counts. The key lives in Ash's query
  context, which code that builds the query sets; a client request has no way to set it.
  """
  @spec egress_context_key() :: :samen_pii_egress
  def egress_context_key, do: @egress_context_key

  defp egress_context?(%{context: %{} = context}), do: Map.get(context, @egress_context_key) === true
  defp egress_context?(_query), do: false

  # Resolve the vault repo: explicit `:repo` opt wins; else the resource's own
  # AshPostgres repo; else the configured `:vault_repo`. Fail closed by leaving the
  # value masked if no repo (reveal_plaintext returns nil → keeps `%Masked{}`).
  defp resolve_opts(resource, opts) do
    repo =
      Keyword.get(opts, :repo) ||
        ash_postgres_repo(resource) ||
        Application.get_env(:samen_core, :vault_repo)

    Keyword.put(opts, :repo, repo)
  end

  defp ash_postgres_repo(resource) do
    if function_exported?(AshPostgres.DataLayer.Info, :repo, 2) do
      try do
        AshPostgres.DataLayer.Info.repo(resource, :read)
      rescue
        _ -> nil
      end
    end
  end

  @doc """
  Resolve the vault-routed fields on a list of records for `actor`.

  Options:
    * `:repo`   — REQUIRED for a plaintext path (decrypt). The masked (default) path needs
      no repo — it never touches the vault.
    * `:vault`  — the vault module (defaults to `Samen.Vault`; injectable for tests).
    * `:grant`  — override the grant checker module (defaults to
      `Samen.Reveal.grant_checker()`; injectable for tests).
    * `:egress` — when `true`, use the **AI-egress** resolution (ADR-043 §3.2/§6.1): every
      vault-routed field is `%Masked{}` (`••••`) on EVERY plane (masked-by-default, stricter
      than the tenant own-org-clear read), PRESENT never absent. Default `false` (the ordinary
      UI/API serialization rule above).
    * `:grant_egress?` — egress-mode-only host opt-in (ADR-043 §6.1, default `false`): when
      `true` AND a live reveal grant covers subject+label, egress resolves plaintext into the
      (ephemeral, `:complete`) payload — the one deliberately-permitted PII egress to the
      third-party provider. The caller (`Samen.AI.Chokepoint`) passes it ONLY for `:complete`,
      never `:embed`/`:mcp` (persisted/external egress — grants never apply, INV-7).

  Returns the records with each vault field set to its plane-correct value:
  plaintext (tenant own-org / operator-with-grant), `%Masked{}` (default), or
  `%Ash.ForbiddenField{}` (operator without grant → omitted by the serializer).

  ## Tier-1 `pii_declared` custom-bag keys (ADR-046 §4.2 · D3)

  A Tier-1 custom field declared `pii_declared: true` stores **plaintext PII in the
  `custom` jsonb bag** (never vault-routed — the honest seam, `custom_fields/schema.ex`).
  The bag is `public?: true`, so without resolution it would flow to the operator in the
  CLEAR on every generic surface (CSV / JSON:API / kit). This function ALSO resolves those
  bag keys through the SAME plane model, mask-by-omission: the value of a `tnt_pii_declared`
  bag key is replaced with a `%Masked{}` (`••••` — never the plaintext, never a token) on the
  operator-without-grant plane (and on the unknown/default and AI-egress planes), while the
  tenant plane (and operator-WITH-grant) keeps the plaintext. The set of pii_declared keys is
  a RUNTIME per-org fact read from the org's `tnt_field` catalog (`Samen.CustomFields`), so the
  masking is data-driven and generic — every resource carrying a `:custom` bag is masked
  by-construction, no per-resource wiring. (Unlike a vault field, a bag key is NOT vault-routed:
  there is no token to reveal, so the masked bag value carries `token: nil` and the
  operator-without-grant posture is present-but-`••••`, not omitted.)
  """
  @bag_attr :custom

  @spec resolve(list(struct()), module(), map() | nil, keyword()) :: list(struct())
  def resolve(records, resource, actor, opts) when is_list(records) do
    fields = Info.pii_attributes(resource)
    reveal_action = resource |> Info.reveal_actions() |> Enum.at(0)
    plane = plane_of(actor)
    opts = prefetch(records, resource, actor, opts)
    bag_ctx = Keyword.fetch!(opts, :__bag_ctx)

    Enum.map(records, fn record ->
      record
      |> resolve_pii_fields(fields, plane, resource, reveal_action, actor, opts)
      |> resolve_bag_keys(bag_ctx, plane, resource, reveal_action, actor, opts)
    end)
  end

  @doc """
  Read, ONCE for all of `records`, what resolving them needs from the database
  (ADR-052 §2.4.1 — no N+1): the grant decision for every vault-routed `%Masked{}` value on
  a plane that consults grants (one `granted_many/1` call when the grant checker implements
  it — `Samen.Reveal.Grants` does: one suspension check + one grant read — else one
  `granted?/1` per value, as before), the vault rows (CIPHERTEXT only — never plaintext) of
  every value the plane will decrypt (one `prefetch_rows/2` read when the vault module
  implements it), and the custom-bag catalog context. Returns `opts` carrying them; every
  decision is still made per value by `resolve/4`, and plaintext is still produced per value
  by the vault chokepoint (`Samen.Vault.reveal/3` over the prefetched row).

  Deny-on-read is unchanged: the result lives only in the returned `opts` — no table, no
  process state — so the NEXT call (the next frame batch, the next page) reads again, and a
  grant revoked or an operator suspended in between takes effect there. `resolve/4` calls
  this itself; a caller that resolves the same `records` one at a time (the replay resolver,
  inside a per-record reveal span) prefetches once and passes the returned `opts` to each
  call WITHIN THE SAME FUNCTION CALL. Idempotent on already-prefetched `opts`.

  CONTRACT: the returned `opts` are SINGLE-USE. They carry raw DEKs (`Samen.Vault.DekMemo`) and
  the ciphertext rows. Use them only inside the function that called `prefetch/4`, for the
  `resolve/4` calls of the same batch. Never put them in a LiveView assign, process or
  GenServer state, ETS, a job argument or a cache, and never hand them to another process or
  across a call boundary: the shred check is the unwrap, so stored opts would keep serving
  plaintext for a subject shredded after they were built. Call `prefetch/4` again per batch.
  `Samen.VaultDekCallSiteScanTest` pins the allowed call sites.
  """
  @spec prefetch(list(struct()), module(), map() | nil, keyword()) :: keyword()
  def prefetch(records, resource, actor, opts) when is_list(records) do
    if Keyword.get(opts, :__prefetched, false) do
      opts
    else
      fields = Info.pii_attributes(resource)
      reveal_action = resource |> Info.reveal_actions() |> Enum.at(0)
      plane = plane_of(actor)

      masked =
        for record <- records,
            %Samen.Pii.Attribute{name: name} <- fields,
            %Masked{} = value <- [Map.get(record, name)],
            do: {record, name, value}

      grants = grant_decisions(masked, plane, resource, reveal_action, actor, opts)
      vaults = Map.new(fields, fn %Samen.Pii.Attribute{name: name, vault: vault} -> {name, to_string(vault)} end)

      decrypting =
        for {record, name, %Masked{token: token}} <- masked,
            is_binary(token),
            decrypts?(plane, record, name, grants, opts),
            do: {token, expected_binding(resource, vaults, record, name), {subject_of(resource, record), name}}

      tokens = decrypting |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      rows = vault_rows(tokens, actor, opts)

      # A token binds only to the {subject, vault, field} of the record/field that holds it. Only
      # rows matching what the holder expects reach the DEK memo, so a foreign subject's key is
      # never unwrapped; `reveal/3` re-checks the same binding per value (defence in depth).
      expected = Enum.group_by(decrypting, &elem(&1, 0), &elem(&1, 1))

      admitted =
        Map.filter(rows, fn {token, row} ->
          Enum.any?(Map.get(expected, token, []), fn {subject, vault_field} -> Vault.bound?(row, subject, vault_field) end)
        end)

      report_unbound(rows, decrypting, actor, resource)

      Keyword.merge(opts,
        __prefetched: true,
        __grants: grants,
        __vault_rows: rows,
        __vault_deks: vault_deks(admitted, opts),
        __vault_vaults: vaults,
        __reveal_reported: :atomics.new(1, []),
        __bag_ctx: bag_context(resource, records, plane, actor, opts)
      )
    end
  end

  # The grant verdict for each masked value, keyed `{subject_id, label}` — only on a plane
  # whose resolution consults grants (operator render; egress with the host opt-in). The
  # verdicts are the checker's RAW answers (the egress path's `=== true` strictness applies
  # to them unchanged).
  defp grant_decisions(masked, plane, resource, reveal_action, actor, opts) do
    egress? = Keyword.get(opts, :egress, false)

    consults? =
      reveal_action != nil and masked != [] and
        ((not egress? and plane == :operator) or
           (egress? and Keyword.get(opts, :grant_egress?, false)))

    if consults? do
      grant = Keyword.get(opts, :grant, Reveal.grant_checker())

      contexts =
        masked
        |> Enum.map(fn {record, name, _} ->
          %Reveal.Context{
            actor: actor,
            subject_id: Map.get(record, :id),
            resource: resource,
            action: reveal_action,
            label: name
          }
        end)
        |> Enum.uniq_by(&{&1.subject_id, &1.label})

      verdicts =
        if Code.ensure_loaded?(grant) and function_exported?(grant, :granted_many, 1),
          do: grant.granted_many(contexts),
          else: Enum.map(contexts, &grant.granted?/1)

      contexts
      |> Enum.zip(verdicts)
      |> Map.new(fn {ctx, verdict} -> {{ctx.subject_id, ctx.label}, verdict} end)
    else
      %{}
    end
  end

  # Will this plane decrypt this value? (The same rule `resolve_field/8` applies.)
  defp decrypts?(plane, record, name, grants, opts) do
    egress? = Keyword.get(opts, :egress, false)
    verdict = Map.get(grants, {Map.get(record, :id), name})

    cond do
      egress? -> Keyword.get(opts, :grant_egress?, false) and verdict === true
      plane == :tenant -> true
      plane == :operator -> verdict not in [nil, false]
      true -> false
    end
  end

  defp vault_rows([], _actor, _opts), do: %{}

  # A failed prefetch only costs the per-value read it would have saved (`Vault.reveal/3` reads the row itself when
  # the prefetched map does not hold it), so the call carries on, but the failure is REPORTED, once per call, by name.
  # The report is value-free (`Failure`: the operation, the org, the exception module): no token, no value.
  defp vault_rows(tokens, actor, opts) do
    vault = Keyword.get(opts, :vault, Samen.Vault)
    repo = Keyword.get(opts, :repo)

    if repo != nil and Code.ensure_loaded?(vault) and function_exported?(vault, :prefetch_rows, 2),
      do: vault.prefetch_rows(tokens, repo),
      else: %{}
  rescue
    e ->
      Samen.Observability.Failure.report(:pii_resolution_vault_rows, actor, e)
      %{}
  end

  # One KMS unwrap per SUBJECT of the rows this call will decrypt (ARCH-2). `rows` holds only
  # tokens `decrypts?/5` admitted, so a denied field never unwraps. The memo lives in this
  # call's `opts` and nowhere else; a failed unwrap is held as an error (see the vault).
  defp vault_deks(rows, _opts) when map_size(rows) == 0, do: nil

  defp vault_deks(rows, opts) do
    vault = Keyword.get(opts, :vault, Samen.Vault)

    if Code.ensure_loaded?(vault) and function_exported?(vault, :unwrap_subjects, 1),
      do: vault.unwrap_subjects(rows),
      else: nil
  end

  defp resolve_pii_fields(record, fields, plane, resource, reveal_action, actor, opts) do
    Enum.reduce(fields, record, fn %Samen.Pii.Attribute{name: name}, acc ->
      current = Map.get(acc, name)
      resolved = resolve_field(current, name, plane, acc, resource, reveal_action, actor, opts)
      Map.put(acc, name, resolved)
    end)
  end

  # Only a %Masked{} value is subject to plane resolution — a nil field stays nil.
  defp resolve_field(%Masked{} = masked, label, plane, record, resource, reveal_action, actor, opts) do
    # AI-egress mode (ADR-043 §3.2 step 1 / §6.1, the T65 chokepoint resolver). Egress is a
    # DIFFERENT trust boundary than a UI render: a UI renders to the data owner, an AI call
    # transmits to a third-party provider. So egress mode is masked-but-present on EVERY plane
    # (stricter than the tenant own-org-clear posture) — a vaulted field stays `%Masked{}`
    # (`••••`) regardless of plane, with exactly one exception: plaintext under a LIVE reveal
    # grant AND the host's `grant_plaintext_egress` opt-in (threaded here as `:grant_egress?`,
    # default off; the caller — `Samen.AI.Chokepoint` — passes it only for `:complete`, never
    # for `:embed`/`:mcp` per INV-7's persisted-egress rule). Never `%Ash.ForbiddenField{}`
    # (absence): egress wants the field PRESENT-but-`••••`, not vanished.
    if Keyword.get(opts, :egress, false) do
      resolve_egress(masked, label, record, resource, reveal_action, actor, opts)
    else
      resolve_render(masked, label, plane, record, resource, reveal_action, actor, opts)
    end
  end

  defp resolve_field(other, _label, _plane, _record, _resource, _reveal_action, _actor, _opts),
    do: other

  # The AI-egress resolution (ADR-043 §6.1). Default masked-but-present; plaintext ONLY when
  # BOTH the host opt-in (`:grant_egress?`) is on AND a live reveal grant covers subject+label
  # — the same grant model/authority/audit as the operator-UI reveal, but the destination is
  # the third-party provider. Fail-safe: a decrypt failure keeps `%Masked{}`, never raises.
  defp resolve_egress(masked, label, record, resource, reveal_action, actor, opts) do
    # T137: require a LITERAL `true` from the grant checker (same strictness as
    # `Samen.AI.Chokepoint.granted?/2` and `Samen.Reveal.granted?/2`). A host-injected grant
    # checker is adversarial input: one returning a truthy NON-true verdict (`:yes`, a map, a
    # PID, …) must NOT admit plaintext into the egress payload by accident. Anything but `true`
    # keeps the value masked (`••••`) — fail-closed, no plaintext egress.
    if Keyword.get(opts, :grant_egress?, false) and
         operator_granted?(record, label, resource, reveal_action, actor, opts) === true do
      reveal_plaintext(masked, binding_of(resource, record, label, opts), actor, opts) || masked
    else
      masked
    end
  end

  # The original per-plane serialization resolution (unchanged — the UI/API/webhook rule).
  defp resolve_render(masked, label, plane, record, resource, reveal_action, actor, opts) do
    case plane do
      :tenant ->
        # Tenant owns its own org's PII → clear, no grant. Fail closed on shred/KMS:
        # a failed decrypt leaves the masked value (`••••`), never raises a leak.
        reveal_plaintext(masked, binding_of(resource, record, label, opts), actor, opts) || masked

      :operator ->
        cond do
          operator_granted?(record, label, resource, reveal_action, actor, opts) ->
            reveal_plaintext(masked, binding_of(resource, record, label, opts), actor, opts) ||
              masked_or_forbidden(masked, label, actor)

          # IMPERSONATION UI posture (T4.1; doc §control: "personal data renders ••••
          # by default"): under an impersonation session the operator sees the tenant's
          # REAL UI with the field PRESENT-but-masked (`••••`), NOT omitted. The API
          # operator-KEY posture below is different — a cross-tenant key omits the field.
          impersonated?(actor) ->
            masked

          # Operator API-KEY posture (T3.11; doc §external-surface: "a vaulted field is
          # absent unless a reveal grant covers it"). No grant → ABSENT (the serializer
          # omits %Ash.ForbiddenField{}).
          true ->
            forbidden(label)
        end

      _ ->
        # Unknown/absent plane → default masked posture (`••••`). Never plaintext.
        masked
    end
  end

  defp plane_of(actor) when is_map(actor), do: Map.get(actor, :plane)
  defp plane_of(_), do: nil

  # Is this actor an impersonation scope (T4.1)? The impersonation scope builder
  # (`Samen.Impersonation.Scope`) sets a `:impersonation` marker on the actor map. A
  # plain operator API-KEY actor has no such marker.
  defp impersonated?(actor) when is_map(actor) do
    case Map.get(actor, :impersonation) do
      %{session_id: _} -> true
      _ -> false
    end
  end

  defp impersonated?(_), do: false

  # On a granted read whose decrypt failed: an impersonation UI keeps `%Masked{}`
  # (`••••`, never absent); an operator API key omits the field (forbidden). Fail-safe
  # either way — no plaintext.
  defp masked_or_forbidden(masked, label, actor) do
    if impersonated?(actor), do: masked, else: forbidden(label)
  end

  @reveal_denials [:shredded, :not_found, :subject_mismatch, :field_mismatch]

  defp reveal_plaintext(%Masked{} = masked, {subject_id, vault_field}, actor, opts) do
    vault = Keyword.get(opts, :vault, Samen.Vault)

    case Keyword.get(opts, :repo) do
      nil ->
        # No repo → cannot decrypt. Fail closed: keep the value masked.
        nil

      repo ->
        case vault.reveal(masked, repo, vault_opts(opts, subject_id, vault_field)) do
          {:ok, plaintext} ->
            plaintext

          # A denial that is a fact about the DATA (the subject was shredded, the row is gone, the token belongs to
          # another subject or field; the foreign-token cases are also reported by `report_unbound/4`): masked, not a failure.
          {:error, reason} when reason in @reveal_denials ->
            nil

          # Anything else (a KMS outage, a decrypt failure, an unknown error) is a failed read: the value stays masked
          # (never revealed), and the failure is reported once per call, by name, carrying only the reason atom.
          other ->
            report_reveal_failure(opts, actor, other)
            nil
        end
    end
  end

  # ONE report per prefetched call (an atomics flag in the call's opts), however many values fail: a KMS outage on a
  # 1000-row page is one log line, not 3000. The reason is reported by `Failure` as an atom name or "unknown" — never
  # a value, never a token.
  defp report_reveal_failure(opts, actor, other) do
    # (`prefetch/4` always sets the flag; a fresh one reports, so a caller without it is never silent)
    flag = Keyword.get(opts, :__reveal_reported) || :atomics.new(1, [])

    if :atomics.compare_exchange(flag, 1, 0, 1) == :ok do
      # an atom reason reports its name, an error struct its MODULE name (`Failure.causes/1`, never the message), else "unknown"
      reason =
        case other do
          {:error, reason} when is_atom(reason) -> reason
          {:error, %{__struct__: _} = error} -> error
          _ -> :unknown
        end

      Samen.Observability.Failure.report(:pii_resolution_reveal, actor, reason)
    end

    :ok
  end

  # Every reveal asserts the subject (the holding record's primary key) and the field (its
  # declared vault + logical name): a token minted for another subject or field is refused by the
  # vault BEFORE any key is unwrapped, and renders as the masked/absent value on every plane.
  defp vault_opts(opts, subject_id, vault_field) do
    bind = [subject_id: subject_id, field: vault_field]

    case Keyword.get(opts, :__vault_rows) do
      rows when is_map(rows) and map_size(rows) > 0 ->
        case Keyword.get(opts, :__vault_deks) do
          nil -> [prefetched: rows] ++ bind
          deks -> [prefetched: rows, deks: deks] ++ bind
        end

      _ ->
        bind
    end
  end

  # {subject_id, {vault_name, field_name}} the holding record expects for `label`.
  defp binding_of(resource, record, label, opts) do
    vaults =
      case Keyword.get(opts, :__vault_vaults) do
        %{} = vaults -> vaults
        _ -> resource |> Info.pii_attributes() |> Map.new(fn %Samen.Pii.Attribute{name: n, vault: v} -> {n, to_string(v)} end)
      end

    expected_binding(resource, vaults, record, label)
  end

  defp expected_binding(resource, vaults, record, name) do
    {subject_of(resource, record), {Map.get(vaults, name), to_string(name)}}
  end

  # The vault subject of a record is its primary key (`Samen.Vault.Change` mints under it).
  defp subject_of(resource, record) do
    pk =
      case Ash.Resource.Info.primary_key(resource) do
        [pk | _] -> pk
        [] -> :id
      end

    to_string(Map.get(record, pk))
  end

  # One report per distinct {reason, record, field} per call, at most @max_unbound_reports PER REASON (a cap
  # across reasons let 20 `foreign_subject` hide the only `field_mismatch`), so an operator can find the row
  # without running the verifier: the log line carries resource, field and record id (the record's primary key,
  # i.e. its vault subject). Never a token, never a value. Anything cut by the cap is itself reported, once per
  # reason: a `vault_token_unbound_truncated` log line and telemetry event whose count is the suppressed number.
  @max_unbound_reports 20

  defp report_unbound(rows, decrypting, actor, resource) do
    decrypting
    |> Enum.flat_map(fn {token, {subject, vault_field}, {record_id, field}} ->
      case Map.get(rows, token) do
        nil -> []
        row -> if Vault.bound?(row, subject, vault_field), do: [], else: [{unbound_reason(row, subject), record_id, field}]
      end
    end)
    |> Enum.uniq()
    |> Enum.group_by(fn {reason, _record_id, _field} -> reason end)
    |> Enum.sort_by(fn {reason, _triples} -> reason end)
    |> Enum.each(fn {reason, triples} ->
      {reported, suppressed} = Enum.split(triples, @max_unbound_reports)

      Enum.each(reported, fn {reason, record_id, field} ->
        Samen.Observability.Failure.report(:read, :vault_token_unbound, actor, reason,
          locate: [resource: resource, field: field, record: record_id]
        )
      end)

      report_truncated(resource, reason, length(suppressed))
    end)
  end

  defp report_truncated(_resource, _reason, 0), do: :ok

  defp report_truncated(resource, reason, suppressed) do
    Logger.error(
      "[Samen.Core] read failed read=vault_token_unbound_truncated resource=#{inspect(resource)} " <>
        "cause=#{reason} suppressed=#{suppressed} cap=#{@max_unbound_reports}"
    )

    :telemetry.execute([:samen, :core, :read, :error], %{count: suppressed}, %{
      read: :vault_token_unbound_truncated,
      cause: Atom.to_string(reason)
    })
  end

  defp unbound_reason(%{subject_id: subject}, subject), do: :field_mismatch
  defp unbound_reason(_row, _subject), do: :foreign_subject

  # The verdict `prefetch/4` read for this value in THIS call, else ask the checker now.
  defp operator_granted?(record, label, resource, reveal_action, actor, opts) do
    grants = Keyword.get(opts, :__grants, %{})

    case Map.fetch(grants, {Map.get(record, :id), label}) do
      {:ok, verdict} -> reveal_action != nil and verdict
      :error -> ask_granted?(record, label, resource, reveal_action, actor, opts)
    end
  end

  defp ask_granted?(record, label, resource, reveal_action, actor, opts) do
    grant = Keyword.get(opts, :grant, Reveal.grant_checker())
    subject_id = Map.get(record, :id)

    # A resource with no declared reveal action can never be operator-revealed.
    reveal_action != nil and
      grant.granted?(%Reveal.Context{
        actor: actor,
        subject_id: subject_id,
        resource: resource,
        action: reveal_action,
        label: label
      })
  end

  defp forbidden(label) do
    %Ash.ForbiddenField{field: label, type: :attribute}
  end

  # --- Tier-1 pii_declared custom-bag resolution (ADR-046 §4.2 · D3) ----------

  # Decide the bag-resolution posture for this resolve call, once. Returns:
  #   * `:skip`      — nothing to do: a NON-masking plane (tenant / non-egress — bag
  #     plaintext is legitimately allowed), OR the resource has no `:custom` bag, OR the
  #     org's catalog was read successfully and declares NO pii_declared bag key (a
  #     determinate "nothing to mask" — the bag rides along clear, no over-mask).
  #   * `{:bag, %{org => MapSet}, actor_org}` — determinate: mask exactly the org's
  #     pii_declared keys, per-key.
  #   * `:mask_all`  — FAIL-CLOSED: a MASKING plane (operator / unknown / AI-egress) with
  #     a `:custom` bag whose pii_declared key set is INDETERMINATE (no repo/table, or the
  #     org could not be resolved, or the catalog query FAILED). A masking resolver that
  #     cannot enumerate which keys are pii_declared must not emit ANY bag value in the
  #     clear — so it masks the WHOLE bag. (On a non-masking plane this branch is never
  #     reached, so the tenant/grant planes are never over-masked.)
  defp bag_context(resource, records, plane, actor, opts) do
    egress? = Keyword.get(opts, :egress, false)
    masking? = egress? or plane != :tenant

    cond do
      not masking? ->
        :skip

      not has_bag_attr?(resource) ->
        :skip

      true ->
        # The org whose `tnt_field` catalog governs these records. On an org-scoped read
        # every record shares the acting scope's org, which the actor reliably carries
        # (`org_id`, the tenant boundary — set for tenant AND operator/impersonation
        # planes). `org_id` is NOT select-by-default on a resource, so the record often
        # does not carry it — the actor is the reliable source; per-record org (when
        # loaded) is a fallback for ad-hoc/multi-org batches.
        repo = Keyword.get(opts, :repo)
        table = table_name(resource)
        actor_org = actor_org_id(actor)

        org_ids =
          [actor_org | Enum.map(records, &org_id_of/1)]
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        cond do
          # INDETERMINATE on a masking plane → fail closed (mask the whole bag).
          is_nil(repo) or is_nil(table) or org_ids == [] ->
            :mask_all

          true ->
            case pii_declared_keys(repo, table, org_ids, actor) do
              # The catalog query FAILED — we cannot enumerate the key set → fail closed.
              :error -> :mask_all
              # Determinate: the org declares no pii_declared bag key → nothing to mask.
              declared when map_size(declared) == 0 -> :skip
              declared -> {:bag, declared, actor_org}
            end
        end
    end
  end

  defp has_bag_attr?(resource) do
    match?(%{type: Ash.Type.Map}, Ash.Resource.Info.attribute(resource, @bag_attr))
  end

  defp table_name(resource) do
    AshPostgres.DataLayer.Info.table(resource)
  rescue
    _ -> nil
  end

  # Returns `%{org_id => MapSet.t(key)}` (possibly empty — a DETERMINATE "no pii_declared
  # keys") on success, or `:error` when the catalog could not be read — the caller fails
  # CLOSED on `:error`, never conflating "read it, none declared" with "could not read".
  defp pii_declared_keys(repo, table, org_ids, actor) do
    Enum.reduce(org_ids, %{}, fn org_id, acc ->
      keys =
        org_id
        |> Samen.CustomFields.list_fields(table, repo)
        |> Enum.filter(& &1.tnt_pii_declared)
        |> MapSet.new(& &1.tnt_field_name)

      if MapSet.size(keys) == 0, do: acc, else: Map.put(acc, org_id, keys)
    end)
  rescue
    # The catalog could not be read: the caller masks the WHOLE bag (fail closed), and the failure is reported by name
    # (value-free), once per resolve call, so a masked bag is never mistaken for a deliberate one.
    e ->
      Samen.Observability.Failure.report(:pii_resolution_declared_keys, actor, e)
      :error
  end

  defp resolve_bag_keys(record, :skip, _plane, _resource, _reveal_action, _actor, _opts), do: record

  # FAIL-CLOSED whole-bag mask (ADR-046 §4.2 D3): reached ONLY on a masking plane where
  # the pii_declared key set is indeterminate (see `bag_context/5`). No bag value may be
  # emitted in the clear, and grants cannot be evaluated without knowing the labels, so
  # EVERY non-nil key is masked — routed through the same `%Masked{}` path (never
  # hand-masked). This never runs on the tenant/grant determinate path, so those planes
  # keep the bag clear.
  defp resolve_bag_keys(record, :mask_all, _plane, _resource, _reveal_action, _actor, _opts) do
    case Map.get(record, @bag_attr) do
      bag when is_map(bag) ->
        masked = Map.new(bag, fn {k, v} -> {k, if(is_nil(v), do: v, else: bag_mask(k))} end)
        Map.put(record, @bag_attr, masked)

      _ ->
        record
    end
  end

  defp resolve_bag_keys(record, {:bag, declared, actor_org}, plane, resource, reveal_action, actor, opts) do
    org_id = org_id_of(record) || actor_org
    keys = org_id && Map.get(declared, org_id)
    bag = Map.get(record, @bag_attr)

    if is_nil(keys) or not is_map(bag) do
      record
    else
      new_bag =
        Enum.reduce(keys, bag, fn key, acc ->
          case Map.fetch(acc, key) do
            {:ok, value} when not is_nil(value) ->
              Map.put(acc, key, resolve_bag_value(value, key, plane, record, resource, reveal_action, actor, opts))

            _ ->
              acc
          end
        end)

      Map.put(record, @bag_attr, new_bag)
    end
  end

  # Plane-resolve ONE pii_declared bag value. The value is PLAINTEXT-in-bag (no
  # token to reveal), so masking replaces it with a `%Masked{}` (`••••`) rather than
  # decrypting anything:
  #   * AI-egress (any plane)          → `%Masked{}` (INV-7: bag PII must not egress;
  #     no bag grant-egress path — fail-closed masked-but-present).
  #   * tenant                         → plaintext (the tenant owns its org's PII).
  #   * operator WITH a live grant     → plaintext (same grant model as a vault reveal).
  #   * operator WITHOUT a grant       → `%Masked{}` (`••••`).
  #   * unknown/absent plane           → `%Masked{}` (fail-safe default).
  defp resolve_bag_value(value, key, plane, record, resource, reveal_action, actor, opts) do
    cond do
      Keyword.get(opts, :egress, false) ->
        bag_mask(key)

      plane == :tenant ->
        value

      plane == :operator ->
        if operator_granted?(record, key, resource, reveal_action, actor, opts),
          do: value,
          else: bag_mask(key)

      true ->
        bag_mask(key)
    end
  end

  # A masked bag value: a `%Masked{}` with NO token (a bag key is not vault-routed —
  # there is nothing to reveal). It stringifies / JSON-encodes to `••••` everywhere
  # (`Samen.Masked`), so no serialization path (DOM/CSV/JSON:API/export) can emit the
  # plaintext or a `vt_*` token. The label carries the (tenant-defined) key STRING —
  # never minted to an atom.
  defp bag_mask(key), do: %Masked{token: nil, label: to_string(key)}

  # The record's org id as a canonical string, or nil when it is absent or NOT loaded
  # (a bag key can only be resolved against its org's catalog; every framework read
  # surface loads `org_id`, so this is nil only for an unloaded ad-hoc record).
  defp org_id_of(record), do: normalize_org(Map.get(record, :org_id))

  # The acting scope's org (the tenant boundary), reliably carried on the actor map
  # for both the tenant and operator/impersonation planes (`Samen.Web.Plane.scope/2`).
  defp actor_org_id(actor) when is_map(actor), do: normalize_org(Map.get(actor, :org_id))
  defp actor_org_id(_), do: nil

  defp normalize_org(nil), do: nil
  defp normalize_org(%Ash.NotLoaded{}), do: nil
  defp normalize_org(value), do: to_string(value)
end
