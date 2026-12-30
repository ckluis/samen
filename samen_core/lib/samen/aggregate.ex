defmodule Samen.Aggregate do
  @moduledoc """
  The **token-blind aggregate plane** runtime (T4.2; doc §control "Two planes, two
  operator paths").

  > Cross-tenant views (MRR, queues) run on a separate token-blind actor whose
  > resources have no pii_ columns at all. The two paths are mutually exclusive.

  This is the SEPARATE operator path from masked impersonation (T4.1). Where
  impersonation reaches ONE tenant org's real rows (masked by default), the
  aggregate plane runs CROSS-TENANT and token-blind: the `operator_aggregate` actor
  (`Samen.Aggregate.Actor`, no `org_id`) reads a **vault-excluded projection** — the
  `rol_*`/summary tables where `pii_` columns physically don't exist.

  ## What this module does

    1. `read/2` — read an aggregate-plane resource with the singleton aggregate
       actor. The resource's default-deny policy (`Samen.Policy.AggregateActorOnly`)
       admits ONLY that actor; the read carries no org boundary because there is no
       org — it spans all tenants. Because the resource is a `use
       Samen.Aggregate.Resource` (C7-verified) projection over a `rol_*` table, no
       PII is reachable.

    2. **Mutual exclusion, both directions** — `Samen.Aggregate` is deliberately the
       ONLY surface the aggregate actor can use:

         * `Samen.Reveal.reveal/5` refuses an `:operator_aggregate` actor
           structurally (aggregate ⟂ reveal — T4.2), so the aggregate actor can
           never cross the reveal seam.
         * `Samen.Policy.OrgScope` filters an org-less actor to ZERO rows, so the
           aggregate actor can never read a tenant-plane resource.
         * `Samen.Policy.AggregateActorOnly` refuses every non-aggregate actor, so a
           tenant / impersonation / api_key actor can never read the aggregate plane.

  ## Cross-tenant MRR / queue-depth reads

  Operator dashboards call `Samen.Aggregate.read/2` (or `read_all/2`) to get
  cross-tenant MRR (from Billing rollups) and support-queue depths (from the T2.3
  event rollups). Those are the two doc examples: "Cross-tenant views (MRR, queues)".
  Each reads a bounded projection (tier / count / cents) — never a subject.

  ## Aggregate-privacy floors + query budget (T4.5 + T6.6)

  `read_all/2` is the ONLY read surface the token-blind aggregate actor can use, so it
  is where the **output-privacy floors** are enforced and where the **query budget** is
  accounted and (opt-in) enforced — you cannot read a raw, unsuppressed aggregate value
  "as the aggregate actor" through the domain, because this chokepoint routes every row
  set through the pipeline before returning it:

    1. **Query-budget accounting + enforcement** — every returned cohort is recorded in
       `Samen.Aggregate.QueryBudget`, keyed by cohort (NOT by actor). By default this is
       accounting-only (WARN-not-enforce, T4.5). When `:query_budget_enforce` is on
       (T6.6), a cohort whose per-cohort (or the global) budget is spent within the window
       has its value REPLACED by `%Samen.Aggregate.Suppressed{reason: :query_budget}` —
       the CROSS-QUERY defence (repeated-overlap / differencing / collusion), keyed
       per-cohort so two colluding actors share ONE budget. Recording is best-effort; the
       enforcement CHECK fails open (the floors, which fail closed, are the independent
       single-query defence).

    2. **k-anonymity + l-diversity floors (ENFORCED)** — the row set passes through
       `Samen.Aggregate.Privacy.apply/3` using the resource's `aggregate_cohort_spec/0`
       (`Samen.Aggregate.CohortSpec`). Any cell whose cohort count is `< k`
       (count-of-one included) or whose distinct-sensitive count is `< l` (a homogeneous
       cohort) has its value REPLACED by `%Samen.Aggregate.Suppressed{}` (T4.5 clauses
       (a)+(b)). Fail closed: a resource with NO cohort spec returns
       `{:error, :no_cohort_spec}` — an aggregate cell whose cohort size cannot be
       established is not released.

  Order matters: the budget is accounted+checked FIRST (it bounds how many QUERIES a
  cohort may receive, independent of a single query's shape), then the floors run (they
  bound a single query's OUTPUT). A cohort suppressed by the budget is not re-suppressed
  by the floors — the FIRST suppression that fires (budget, then k-anon, then l-div) wins.

  A caller can pass `suppress: false` ONLY on internal control paths (the ledger rebuild
  reads its own raw rows) — the operator dashboard NEVER does; suppression is the default
  and the demo dashboard depends on it.
  """

  alias Samen.Aggregate.{Actor, CohortSpec, Dp, Privacy, QueryBudget, Suppressed}
  alias Samen.RowSecurity

  @doc """
  Read every row of an aggregate-plane resource with the singleton token-blind
  aggregate actor. Returns `{:ok, rows}` or `{:error, reason}`.

  The read is authorized (`authorize?: true`) against the resource's default-deny
  policy — so this only succeeds because the actor IS the aggregate actor. A read
  attempted with any other actor (or actor-less) returns zero rows / forbidden.

  Refuses (`{:error, :not_aggregate_resource}`) if the resource did not opt into the
  aggregate plane (`use Samen.Aggregate.Resource`) — fail closed: you cannot read a
  tenant-plane resource "as the aggregate actor" through here.

  Options:
    * `:actor` — override the actor (tests use this to prove a NON-aggregate actor is
      refused). Defaults to `Samen.Aggregate.Actor.new/0`.
    * `:query` — a preset `Ash.Query` (e.g. a filter/sort over bounded columns).
    * `:suppress` — apply the k-anon / l-diversity floors (T4.5). Defaults to `true`
      (the enforced default; the operator dashboard relies on it). `false` is an
      internal control-path escape for callers that read their own raw rows (the ledger
      rebuild) — it does NOT route through the domain's operator-facing path.
    * `:account` — record the read in the query-budget ledger (T4.5 clause (c)) AND run
      the opt-in enforcing budget check (T6.6). Defaults to `true`. `false` suppresses
      both for internal/no-op reads.
    * `:k` / `:l` — override the floors (tests use this; production reads config).
    * `:epsilon` / `:sensitivity` — override the opt-in DP noise parameters (T6.6; only
      applied when `:dp_enabled` is on). Production reads `:dp_epsilon` from config.
  """
  @spec read_all(module(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def read_all(resource, opts \\ []) when is_atom(resource) do
    if Samen.Aggregate.Info.aggregate_plane?(resource) do
      actor = Keyword.get(opts, :actor, Actor.new())
      query = Keyword.get(opts, :query, resource)

      case RowSecurity.across("totals of every organization, for the aggregate actor", fn -> Ash.read(query, actor: actor, authorize?: true) end) do
        {:ok, rows} ->
          # The read passed the default-deny policy (so the actor IS the aggregate
          # actor). Now route the rows through the output-privacy pipeline:
          # (1) account every cohort (per-cohort, never per-actor), then check the
          #     ENFORCING budget (T6.6, opt-in) — a cohort past budget is suppressed;
          # (2) enforce the k-anon / l-diversity FLOORS (T4.5) on what survives.
          # Both keyed off the resource's cohort spec.
          spec = CohortSpec.spec_for(resource)

          # Budget accounting + (opt-in) enforcement. Returns a map of cohort_key =>
          # deny-info for cohorts the enforcing budget DENIES this read (empty when
          # enforcement is off).
          denied =
            if Keyword.get(opts, :account, true) do
              account_and_enforce(resource, rows, spec, actor)
            else
              %{}
            end

          if Keyword.get(opts, :suppress, true) do
            case rows
                 |> budget_suppress(spec, denied)
                 |> Privacy.apply(spec, Keyword.take(opts, [:k, :l])) do
              # DP noise (opt-in, T6.6) is applied LAST — only to value cells that
              # survived suppression (a %Suppressed{} cell carries no number to noise).
              {:ok, floored} -> {:ok, dp_noise(floored, spec, opts)}
              {:error, reason} -> {:error, reason}
            end
          else
            {:ok, rows}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :not_aggregate_resource}
    end
  end

  # Account each returned cohort in the query-budget ledger, keyed by COHORT (not actor),
  # then apply the (opt-in) ENFORCING budget check per cohort. Returns a MAP of
  # cohort_key => deny-info (`%{limit:, observed:, scope:}`) for cohorts the budget DENIES
  # (empty when enforcement is off — the T4.5 accounting-only path).
  #
  # Recording is best-effort (QueryBudget.record/1 never raises the caller). The
  # enforcement check fails OPEN (QueryBudget.check/2 rescues to :ok) — the floors, which
  # fail closed, are the independent single-query defence. A nil cohort spec means no
  # cohort key: accounting is skipped and nothing is budget-denied (the floors still
  # fail-close the read downstream via {:error, :no_cohort_spec}).
  defp account_and_enforce(_resource, _rows, nil, _actor), do: %{}

  defp account_and_enforce(resource, rows, %CohortSpec{} = spec, actor) do
    actor_id = actor_id(actor)

    Enum.reduce(rows, %{}, fn row, denied ->
      ck = cohort_key(row, spec)

      # Record FIRST (so the count reflects this read — a rate-limiter counts the current
      # request), then check whether the budget is now spent for this cohort.
      QueryBudget.record(%{resource: resource, cohort_key: ck, cell_count: 1, actor_id: actor_id})

      case QueryBudget.check(%{resource: resource, cohort_key: ck}) do
        {:deny, info} -> Map.put(denied, ck, info)
        :ok -> denied
      end
    end)
  end

  # Replace the value columns of every budget-DENIED cohort row with a query-budget
  # Suppressed sentinel, BEFORE the k-anon / l-diversity floors run. A row already
  # budget-suppressed is left as-is by Privacy.apply (its value column is no longer a
  # releasable number — the FIRST suppression wins). When `denied` is empty (enforcement
  # off, or nothing over budget), this is an identity pass.
  defp budget_suppress(rows, nil, _denied), do: rows
  defp budget_suppress(rows, _spec, denied) when map_size(denied) == 0, do: rows

  defp budget_suppress(rows, %CohortSpec{} = spec, denied) do
    Enum.map(rows, fn row ->
      ck = cohort_key(row, spec)

      case Map.get(denied, ck) do
        %{limit: limit, observed: observed} ->
          replace_values(row, spec, Suppressed.query_budget(limit, observed))

        nil ->
          row
      end
    end)
  end

  # Replace every releasable value column with the given Suppressed sentinel (mirrors
  # Privacy.replace_values — kept here so the budget layer does not reach into Privacy's
  # internals). The metric columns are left intact (they justify the suppression).
  defp replace_values(row, %CohortSpec{value_columns: value_columns}, %Suppressed{} = sup) do
    Enum.reduce(value_columns, row, fn col, acc ->
      cond do
        Map.has_key?(acc, col) -> Map.put(acc, col, sup)
        is_atom(col) and Map.has_key?(acc, Atom.to_string(col)) -> Map.put(acc, Atom.to_string(col), sup)
        true -> acc
      end
    end)
  end

  # OPT-IN differential-privacy noise (T6.6). When `:dp_enabled` is off (default), this is
  # the identity — the exact value passes through (the floors + budget are the enforced
  # defences; DP is an ADDITIONAL layer). When on, add Laplace noise (`Samen.Aggregate.Dp`)
  # to each surviving INTEGER value cell. A %Suppressed{} cell is skipped (no number to
  # noise). NOTE (honest edge): this noises a single query; a formal ε-budget composed
  # across queries is NOT implemented — see the Dp moduledoc. Only reached with a non-nil
  # spec (Privacy.apply returns {:error, :no_cohort_spec} for nil, short-circuiting here).
  defp dp_noise(rows, %CohortSpec{value_columns: value_columns}, opts) do
    if Dp.enabled?() do
      dp_opts = Keyword.take(opts, [:epsilon, :sensitivity])

      Enum.map(rows, fn row ->
        Enum.reduce(value_columns, row, fn col, acc ->
          case fetch_col(acc, col) do
            {key, v} when is_integer(v) -> Map.put(acc, key, Dp.maybe_noisy_count(v, dp_opts))
            _ -> acc
          end
        end)
      end)
    else
      rows
    end
  end

  # Fetch a value column supporting atom or string keys; returns {actual_key, value}.
  defp fetch_col(row, col) do
    cond do
      Map.has_key?(row, col) -> {col, Map.get(row, col)}
      is_atom(col) and Map.has_key?(row, Atom.to_string(col)) -> {Atom.to_string(col), Map.get(row, Atom.to_string(col))}
      true -> :error
    end
  end

  # Build the cohort key string from the spec's cohort_key_columns, e.g. "tier=Pro".
  # This is the accounting granularity — the cohort being queried.
  defp cohort_key(row, %CohortSpec{cohort_key_columns: cols}) do
    cols
    |> Enum.map(fn col ->
      value = Map.get(row, col) || Map.get(row, to_string(col))
      "#{col}=#{value}"
    end)
    |> Enum.join("&")
  end

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_), do: "unknown"

  @doc """
  Read an aggregate-plane resource and reduce its rows to a single aggregate value
  via `reducer` (e.g. sum the `mrr_cents` column for total cross-tenant MRR).

  Convenience over `read_all/2` for the dashboard's common "one number" case.
  Returns `{:ok, value}` or `{:error, reason}`.

  Rows are suppressed by the T4.5 floors before the reduce (via `read_all/2`), so the
  reducer only sees released rows. A row whose `value_columns` were suppressed carries
  a `%Samen.Aggregate.Suppressed{}` in place of the value — the reducer must handle it
  (or return a non-number). This helper does NOT auto-skip suppressed rows because it
  cannot know which of the row's fields the reducer reads; callers that sum a single
  value column should guard with `Samen.Aggregate.Suppressed.suppressed?/1` (the demo
  `OperatorDashboard.mrr/0` shows the pattern — a suppressed cell is withheld from the
  total, never zeroed or summed).
  """
  @spec read(module(), (map() -> number()), keyword()) :: {:ok, number()} | {:error, term()}
  def read(resource, reducer, opts \\ []) when is_atom(resource) and is_function(reducer, 1) do
    case read_all(resource, opts) do
      {:ok, rows} -> {:ok, Enum.reduce(rows, 0, fn row, acc -> acc + reducer.(row) end)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Read an **org-scoped** aggregate-plane resource as the tenant's OWN org actor — the
  P17 intra-org analytics path (ADR-045 §3). Returns `{:ok, floored_rows}` or
  `{:error, reason}`.

  This is the SEPARATE, org-scoped sibling of `read_all/2` — it is NOT a relaxation of
  T144 and NOT the token-blind cross-tenant plane. Three structural differences make it
  the "separate org-scoped path" ADR-045 §3 demands rather than a weakening of the gate:

    1. **It runs as the caller's OWN org actor**, not the org-less
       `Samen.Aggregate.Actor`. The resource guards reads with `Samen.Policy.OrgScope`
       (a `FilterCheck`), so the read is narrowed to `org_id == actor.org_id` — a
       foreign org's rows are INVISIBLE (not merely forbidden). Cross-org is impossible
       by construction, the same mechanism the tenant plane already relies on.

    2. **It refuses an org-LESS actor, fail closed** (`{:error, :org_scope_required}`),
       BEFORE any row is read. So the token-blind cross-tenant `Aggregate.Actor` (no
       `org_id`) can never reach the org-scoped plane through here, and an
       unauthenticated/org-less caller reads nothing — defense-in-depth ABOVE OrgScope's
       own zero-rows filter.

    3. **It refuses a non-org-scoped aggregate resource** (`{:error,
       :not_org_scoped_aggregate}`) — you cannot read a cross-tenant
       (`AggregateActorOnly`) projection "as an org actor" through here. The resource
       must opt in via `org_scoped_aggregate?/0` (verified to carry a non-null `org_id`
       partition by the org-scoped arm of `mix samen.verify.aggregate_privacy`).

  Everything downstream REUSES the shipped output-privacy floor unchanged: the rows pass
  through `Samen.Aggregate.Privacy.apply/3` using the resource's `aggregate_cohort_spec/0`
  (`Samen.Aggregate.CohortSpec`). A cohort whose count is `< k` (count-of-one included) or
  whose distinct-sensitive count is `< l` has its value columns REPLACED by
  `%Samen.Aggregate.Suppressed{}` — so a lower-privilege, `••••`-masked tenant role that
  can enumerate a cohort key cannot reconstruct a suppressed value or re-identify a
  count-of-one cohort. A resource with NO cohort spec fails closed (`:no_cohort_spec`).
  The C7 `NoPiiColumns` compile-time refusal (via `use Samen.Aggregate.Resource`)
  guarantees no vault/`pii_` column is projectable in the first place.

  Options:
    * `:actor` is NOT taken here — the org actor is the required 2nd argument (a
      `%Samen.Scope{}` or a plain actor map carrying `:org_id`).
    * `:query` — a preset `Ash.Query` over bounded columns (still OrgScope-narrowed).
    * `:k` / `:l` — override the floors (tests use this to prove the floor is
      load-bearing; production reads config, default k=5 / l=2).

  There is deliberately NO `suppress: false` escape on the org-scoped path (unlike the
  internal control path on `read_all/2`): an org-facing analytics read ALWAYS floors.
  """
  @spec read_all_for_org(module(), map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def read_all_for_org(resource, org_actor, opts \\ []) when is_atom(resource) do
    actor = unwrap_actor(org_actor)

    cond do
      not Samen.Aggregate.Info.aggregate_plane?(resource) ->
        {:error, :not_aggregate_resource}

      not Samen.Aggregate.Info.org_scoped?(resource) ->
        {:error, :not_org_scoped_aggregate}

      is_nil(org_id(actor)) ->
        # Fail closed: the org-scoped plane is NEVER readable org-less. This refuses the
        # token-blind Aggregate.Actor (no org_id) and any unauthenticated caller BEFORE a
        # row is read — the cross-org guard, above OrgScope's own zero-rows filter.
        {:error, :org_scope_required}

      true ->
        query = Keyword.get(opts, :query, resource)

        case Ash.read(query, actor: actor, authorize?: true) do
          {:ok, rows} ->
            # OrgScope has already narrowed rows to actor.org_id. Route through the EXACT
            # shipped floor (reuse, never reimplement) — fail closed on a nil cohort spec.
            Privacy.apply(rows, CohortSpec.spec_for(resource), Keyword.take(opts, [:k, :l]))

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # Accept either a %Samen.Scope{} (unwrap its actor) or a bare actor map.
  defp unwrap_actor(%{__struct__: Samen.Scope, actor: actor}), do: actor
  defp unwrap_actor(actor), do: actor

  defp org_id(actor) when is_map(actor), do: Map.get(actor, :org_id)
  defp org_id(_), do: nil

  @doc """
  The singleton token-blind aggregate actor. Sugar over
  `Samen.Aggregate.Actor.new/0` so callers don't reach into the Actor module.
  """
  @spec actor() :: Actor.t()
  def actor, do: Actor.new()
end
