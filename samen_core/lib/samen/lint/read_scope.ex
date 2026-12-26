defmodule Samen.Lint.ReadScope do
  @moduledoc false
  # The DEFENSE-IN-DEPTH `authorize?: false` read-scope lint (T132, companion to T127).
  #
  # ## What T127 already closed, and the hole this backstops
  #
  # `Samen.Web.Reads.page!/3` now RAISES on `authorize?: false` (it refuses to drop
  # `OrgScope`) and `page_operator!/3` pins `org_id` by construction — so the *reads
  # layer* can no longer mount a cross-tenant read. But `authorize?: false` reads exist
  # DIRECTLY across the kernel (`samen_core`) and the web app (`samen_web`) too: the
  # operator plane's single-org sweeps, the identity/auth by-credential lookups, the
  # billing/notifications/automation system reads. Every one shipped today is
  # audited-safe — each carries an explicit narrowing filter (`org_id`, an `id`/PK, or a
  # unique credential key), is a by-id `Ash.get`, is a scalar aggregate, or is a
  # deliberately org-less system sweep.
  #
  # The latent P0 (T127 verify) is a FUTURE one: a new
  # `SomeResource |> Ash.read!(authorize?: false)` with NO narrowing returns EVERY org's
  # rows — `OrgScope` is a policy, and `authorize?: false` turns policy off. Nothing
  # structural stops that from being added. This lint makes the boundary
  # governed-by-construction rather than audited-safe-today: a bare, unnarrowed
  # `authorize?: false` read FAILS the gate.
  #
  # ## The rule
  #
  # A function clause performs a GOVERNED read when it calls `Ash.read`, `read!`,
  # `read_one`, `read_one!`, `stream!`, `get`, `get!`, `get_by`, `count`, `count!`,
  # `exists?`, `aggregate`, `sum!`, `avg!`, `min!` or `max!` **and** that call's own
  # arguments carry `authorize?: false` (directly, or spread via `[authorize?: false] ++
  # opts`). Such a read is PINNED — and passes — when ANY of the following holds:
  #
  #   * it is a by-primary-key lookup — the read fn is `get`/`get!`/`get_by` (the id is
  #     an argument; a single row the caller already holds the id for);
  #   * it is a scalar aggregate — `count`/`count!`/`exists?`/`aggregate`/`sum!`/…
  #     (transfers a scalar, never a cross-tenant row set — the aggregate plane);
  #   * its clause carries a genuine ORG/PK SCOPING filter — a narrowing call
  #     (`filter`, `filter_input`, or `for_read`, whether `Ash.Query.`-qualified or the
  #     bare imported form) whose OWN arguments reference `org_id`/`id` (the atom, or
  #     the `"org_id"`/`"id"` string key `filter_input` takes). Select-forcing and
  #     ordering calls (`ensure_selected`, `select`, `sort`, `distinct`, `load`,
  #     `limit`, …) NEVER count — `ensure_selected([:org_id])` forces `org_id` into the
  #     SELECT of every org's rows, it scopes nothing (the S15 defect this rule
  #     closed); nor does a filter on some OTHER field alone — the lint cannot prove a
  #     non-org/non-PK predicate bounds the read to one tenant, so it demands the
  #     sanction marker instead;
  #   * the read carries an explicit, greppable `# authz-scope:` SANCTION marker on or
  #     just above the read line — the principled exemption for reads that are safe for
  #     a reason a static org/PK check cannot see: a system-plane sweep (retention,
  #     digest fan-out, erasure), a pre-auth boot-path lookup keyed on a unique
  #     credential/token digest (sign-in, invite, API-key auth — org-less because the
  #     org is not KNOWN yet; the lookup IS the auth step), a webhook-ingest lookup
  #     keyed on a unique provider ref, or an FK-pinned cascade inside an already
  #     org-authorized parent write. The marker names WHY it is safe; the lint COUNTS
  #     every sanctioned read and reports the total, so a sanction is auditable, never
  #     a silent whitelist.
  #
  # A read with NONE of the above is FLAGGED: a bare, unnarrowed `authorize?: false`
  # read — the exact reintroduction T127 warns about. The failure names
  # `file:line — fun/arity` and tells the author to pin with an `org_id`/`id` filter
  # (or, if the read is deliberately org-less, add the `# authz-scope:` marker).
  #
  # ## Granularity: a pin/marker justifies EXACTLY its own read (Phase-4 addendum R3/R4/R5)
  #
  # The pin and the sanction marker are bound to the INDIVIDUAL read, never to the
  # whole clause — closing the three laundering paths the Phase-4 addendum recorded:
  #
  #   * **R3 (clause-scoped pin/marker launder — the addendum's "most plausible future
  #     laundering path").** A clause may hold several `authorize?: false` reads. A pin is
  #     credited to a read only when the scoping construct is in THAT read's own value
  #     (its pipe chain, its own args, or a variable it reads whose binding carries the
  #     pin — see below); a filter attached to a SIBLING read never launders it. A
  #     `# authz-scope:` marker sanctions EXACTLY ONE read — the first governed read at or
  #     below the marker line, within the clause; a second org-less sibling needs its own
  #     marker. So `scoped = q |> filter(org_id==^o) |> Ash.read!(...); all = Ash.read!(r,
  #     authorize?: false)` flags `all` (the pin belongs to `scoped`), and one marker over
  #     two org-less reads sanctions one and flags the other.
  #   * **R4 (opts-variable smuggling).** `authorize?: false` reaches a read either
  #     inline OR via a locally-bound opts variable (`opts = [authorize?: false] ++ …;
  #     Ash.read(q, opts)`). The lint constant-propagates such a variable INSIDE the
  #     clause, so the smuggled read is SEEN (governed) and must be pinned/marked like any
  #     other — it can no longer slip past by hiding `authorize?: false` behind a name.
  #     The clause-crossing case (opts arriving as a function PARAMETER) is
  #     un-static-analyzable and is the bounded residual — but it necessarily surfaces as
  #     an inline `authorize?: false` literal at some CALL site inside the swept trees,
  #     where R5's relaxed matcher (below) governs it.
  #   * **R5 (non-`Ash` read wrappers).** The read-verb matcher recognizes the read funs
  #     on ANY module segment, not only a literal `Ash.` — so an aliased-`Ash` call
  #     (`alias Ash, as: A; A.read!(…)`) or a same-named wrapper (`ScopedReads.read!(q,
  #     authorize?: false)`) is governed too, never silently unswept. The bounded residual
  #     is a wrapper whose name is NOT a read verb (`Reads.page!/3`): fundamentally
  #     un-static-analyzable from the call site — closed structurally instead, since
  #     `Samen.Web.Reads.page!/3` RAISES on `authorize?: false` (T127) and every real
  #     `authorize?: false` read ultimately reaches a matched read verb in the swept
  #     source, where the clause-local rules above apply.
  #
  # ## `authorize?: false` set while the query is built
  #
  # `R |> Ash.Query.for_read(:list, %{}, authorize?: false) |> Ash.read!()` turns the policy off just as well, so a read is
  # governed too when a `for_read`/`for_create`/`for_update`/`for_destroy`/`for_action` stage of its own pipe (or of a
  # variable that pipe starts from) carries the option.
  #
  # ## Writes and raw repo calls (`scan_calls/2`)
  #
  # Two more kinds of call pass by the tenant policy:
  #
  #   * **a write** (`create`, `update`, `destroy`, their `bulk_` and `!` forms, on any module segment) with
  #     `authorize?: false`, on the call or on the changeset stage it is piped from;
  #   * **a raw repo call** (`Repo.all`, `repo.query!`, `Ecto.Adapters.SQL.query!`, …): Ecto knows nothing of Ash policies.
  #     The receiver is a module whose last segment ends in `Repo` (or an `as:` alias of one), a variable, function or module
  #     attribute named `repo`/`…_repo`, `Ecto.Adapters.SQL` or `Postgrex`. `transaction` and the other calls that read or
  #     write no row are not raw calls.
  #
  # Neither has a pin the lint could check, so each needs a written reason: `# authz-scope: <why>` on or just above the call
  # (one marker, one call), or `# authz-scope-file: <why>` once in a file made of such calls (seeds, a rebuild of aggregate
  # tables). A file marker covers writes and raw calls only, never a read, and every call it covers still counts toward the
  # ceiling. A marker that covers no call is itself a finding. Not seen: a call through `apply/3` or a captured
  # function stored elsewhere, and a wrapper whose name is none of the verbs above.
  #
  # ## Scope & posture
  #
  # The lint reads SOURCE only — it never executes a query, never touches a record,
  # never resolves or reveals a field. This module is the ONE implementation; it lives in
  # `samen_core` so every host and every generated app can run it without `samen_web`:
  #
  #   * `mix samen.verify.read_scope` scans the CURRENT app's `lib/` tree (a host's
  #     `ci.sh`, and every generated app's `ci.sh`, run it as a gate step). An unreadable or
  #     unparseable file is a violation, never a pass; a tree with no `.ex` file at all is a
  #     violation too (it could not inspect anything).
  #   * `Samen.Web.Authz.ReadScopeLint` (samen_web) sweeps the five framework + vertical trees
  #     together — `samen_core/lib`, `samen_web/lib`, `demo/lib`, `driftwood/lib`,
  #     `pawchart/lib` (the S15 gap: the verticals carried ~150 `authorize?: false` sites no
  #     lint ever swept) — and skips only the seed / fixture harnesses (`factory.ex`,
  #     `red_path.ex`) whose reads run under a system actor at setup. New modules and new
  #     reads are swept in automatically — an unpinned read cannot go green by simply not
  #     being named in a test.
  #
  # This is a companion to `Samen.Web.Reads.Lint` (the unbounded-read completeness
  # scan): same AST-completeness discipline, a different invariant (scope, not bound).

  @read_funs [
    :read,
    :read!,
    :read_one,
    :read_one!,
    :stream!,
    :get,
    :get!,
    :get_by,
    :count,
    :count!,
    :exists?,
    :aggregate,
    :sum!,
    :avg!,
    :min!,
    :max!
  ]

  @by_id_funs [:get, :get!, :get_by]
  @aggregate_funs [:count, :count!, :exists?, :aggregate, :sum!, :avg!, :min!, :max!]
  @narrowing_funs [:filter, :filter_input, :for_read]
  @pin_atoms [:org_id, :id]
  # `filter_input` takes STRING keys (`%{"org_id" => …}`) — the same pin, input-typed.
  @pin_strings ["org_id", "id"]
  @sanction_marker "authz-scope:"
  @file_marker "authz-scope-file:"

  @write_funs ~w(create create! update update! destroy destroy! bulk_create bulk_create! bulk_update bulk_update!
                 bulk_destroy bulk_destroy!)a
  # Calls with `authorize?: false` this lint does not judge (a load follows the record's own relationships); a marker above one
  # is spent on it, so it neither reaches the next call nor counts as covering nothing.
  @other_funs ~w(load load! run_action run_action!)a

  # The builder stages that take `authorize?:` and hand it to the call that runs the query or changeset.
  @builder_funs ~w(for_read for_create for_update for_destroy for_action)a

  # Repo functions that read or write rows (not `transaction`, `rollback`, `config`, `start_link`, …).
  @repo_funs ~w(all all_by one one! get get! get_by get_by! exists? aggregate stream reload reload! preload insert insert!
                insert_all insert_or_update insert_or_update! update update! update_all delete delete! delete_all query
                query! query_many query_many!)a
  @sql_funs ~w(query query! query_many query_many! stream)a

  @doc """
  Scan one module's `source`. Returns `{violations, governed_count, sanctioned_count}`:

    * `violations` — `%{file:, fun:, arity:, line:}` for every `authorize?: false`
      read that is neither pinned nor sanctioned;
    * `governed_count` — every `authorize?: false` read seen (the non-vacuity counter:
      a scan that parses the module but matches zero governed reads must not green-
      light the gate);
    * `sanctioned_count` — reads that passed ONLY via a `# authz-scope:` marker (the
      audit surface: sanctions are reported, never silent).
  """
  def scan_source(source, file) do
    reads = source |> calls(file) |> Enum.filter(&(&1.kind == :read))

    violations =
      for %{status: :open} = c <- reads, do: Map.take(c, [:file, :fun, :arity, :line, :read_line])

    {violations, length(reads), Enum.count(reads, &(&1.status == :marked))}
  end

  @doc """
  The writes with `authorize?: false` and the raw repo calls of one module's `source`:

    * `calls` — `%{kind: :write | :raw, call:, file:, fun:, arity:, line:, read_line:, status:}`, `status` being `:open`
      (no reason written) or `:marked`;
    * `stale` — `%{file:, read_line:}` for every marker comment that covers no call at all.
  """
  @spec scan_calls(String.t(), Path.t()) :: %{calls: [map()], stale: [map()]}
  def scan_calls(source, file) do
    all = calls(source, file)
    {file_lines, line_markers} = marker_comments(source)
    spent = MapSet.new(Enum.flat_map(all, & &1.markers))

    direct =
      for %{kind: kind} = c <- all, kind in [:write, :raw] do
        if c.status == :open and file_lines != [], do: %{c | status: :marked}, else: c
      end

    stale_file = if direct == [], do: file_lines, else: []
    stale = Enum.reject(line_markers, &MapSet.member?(spent, &1)) ++ stale_file

    %{
      calls: Enum.map(direct, &Map.delete(&1, :markers)),
      stale: for(n <- Enum.sort(stale), do: %{file: file, read_line: n})
    }
  end

  # Every governed call of the module — reads, writes, raw repo calls — with the marker lines bound to it.
  #
  # R3: pins/markers bind to the INDIVIDUAL call, never the whole clause, and a marker is spent on the first call of
  # ANY kind at or below it: a marker written for a write must not sanction the read under it.
  defp calls(source, file) do
    ast = Code.string_to_quoted!(source, file: file)
    marker_lines = sanction_lines(source)
    total_lines = source |> String.split("\n") |> length()
    repo_aliases = repo_aliases(ast)

    ast
    |> collect_clauses()
    |> with_line_spans(total_lines)
    |> Enum.flat_map(fn {fun, arity, line, body, span} ->
      # R4: opts variables locally bound to a keyword list carrying `authorize?: false`
      # — so a read whose `authorize?: false` is smuggled through a name is still SEEN.
      authz_vars = authorize_false_vars(body)
      reads = authz_calls(body, authz_vars, @read_funs)
      writes = authz_calls(body, authz_vars, @write_funs)
      raws = raw_calls(body, repo_aliases)
      others = authz_calls(body, authz_vars, @other_funs)

      if reads == [] and writes == [] and raws == [] and others == [] do
        []
      else
        # `pinned_vars` = variables whose binding carries an org/PK scoping construct
        # (a cross-statement pin the read's own chain cannot show).
        pinned_vars = pinned_query_vars(body)
        clause_markers = clause_marker_lines(marker_lines, span)
        call_lines = Enum.map(reads ++ writes ++ raws ++ others, &elem(&1, 1))
        base = %{file: file, fun: fun, arity: arity, line: line}

        read_calls =
          for {name, read_line, ctx} <- reads do
            markers = bound_markers(clause_markers, call_lines, read_line)

            status =
              cond do
                name in @by_id_funs or name in @aggregate_funs or read_narrowed?(ctx, pinned_vars) -> :pinned
                markers != [] -> :marked
                true -> :open
              end

            Map.merge(base, %{kind: :read, call: to_string(name), read_line: read_line, status: status, markers: markers})
          end

        direct_calls =
          for {kind, found} <- [write: writes, raw: raws, other: others], {name, call_line, _ctx} <- found do
            markers = bound_markers(clause_markers, call_lines, call_line)
            status = if markers == [], do: :open, else: :marked
            Map.merge(base, %{kind: kind, call: to_string(name), read_line: call_line, status: status, markers: markers})
          end

        read_calls ++ direct_calls
      end
    end)
  end

  # Attach each clause's raw-source line span `{start, end}` — end is the line before the
  # NEXT clause starts (last clause runs to EOF) — so a `# authz-scope:` marker anywhere
  # inside the clause counts, regardless of how many lines the reason spans.
  defp with_line_spans([], _total_lines), do: []

  defp with_line_spans(clauses, total_lines) do
    sorted = Enum.sort_by(clauses, fn {_f, _a, line, _b} -> line || 0 end)
    starts = Enum.map(sorted, fn {_f, _a, line, _b} -> line || 0 end)
    ends = (tl(starts) |> Enum.map(&(&1 - 1))) ++ [total_lines]

    sorted
    |> Enum.zip(ends)
    |> Enum.map(fn {{fun, arity, line, body}, clause_end} ->
      start = line || 0
      {fun, arity, line, body, {start, max(clause_end, start)}}
    end)
  end

  @doc """
  Scan one file. `{:ok, {violations, governed, sanctioned}}` (as `scan_source/2`), or
  `{:error, reason}` when the file cannot be read or does not parse — the caller must treat
  that as a violation: a file the lint could not inspect is never a pass.
  """
  @spec scan_file(Path.t()) :: {:ok, {[map()], non_neg_integer(), non_neg_integer()}} | {:error, String.t()}
  def scan_file(file), do: inspect_file(file, &scan_source/2)

  defp inspect_file(file, scan) do
    case :prim_file.read_file(file) do
      {:ok, source} ->
        try do
          {:ok, scan.(source, file)}
        rescue
          # ANY failure to inspect — a syntax error, bad encoding, a walker crash — is an
          # error the caller reports as a violation: never a silent pass.
          e ->
            {:error, "could not be scanned: #{e |> Exception.message() |> String.split("\n") |> hd()}"}
        end

      {:error, reason} ->
        {:error, "cannot be read: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Scan every file in `files`. Returns `%{files:, violations:, errors:, governed_reads:,
  sanctioned_reads:, direct_calls:, stale_markers:}`: `violations` are the unpinned reads (see `scan_source/2`), `errors`
  are `{file, reason}` for every file that could not be inspected, `direct_calls` and `stale_markers` are what
  `scan_calls/2` finds. A caller passes only when `violations` and `errors` are empty; whether the other two are judged is
  the caller's to say (`mix samen.verify.read_scope` does with its two extra ceilings).
  """
  @spec scan_files([Path.t()]) :: map()
  def scan_files(files) do
    empty = %{violations: [], errors: [], governed_reads: 0, sanctioned_reads: 0, direct_calls: [], stale_markers: []}

    files
    |> Enum.reduce(empty, fn file, acc ->
      case inspect_file(file, &{scan_source(&1, &2), scan_calls(&1, &2)}) do
        {:ok, {{v, g, s}, %{calls: calls, stale: stale}}} ->
          %{
            acc
            | violations: acc.violations ++ v,
              governed_reads: acc.governed_reads + g,
              sanctioned_reads: acc.sanctioned_reads + s,
              direct_calls: acc.direct_calls ++ calls,
              stale_markers: acc.stale_markers ++ stale
          }

        {:error, reason} ->
          %{acc | errors: acc.errors ++ [{file, reason}]}
      end
    end)
    |> Map.put(:files, length(files))
  end

  @doc "One human-readable line for a violation: `file:line — fun/arity`."
  @spec format_violation(map()) :: String.t()
  def format_violation(v), do: "#{Path.relative_to_cwd(v.file)}:#{v.read_line} — #{v.fun}/#{v.arity}"

  @doc "The remediation text printed with a failure."
  @spec remedy() :: String.t()
  def remedy do
    "UNSCOPED `authorize?: false` READ(S) (T132 defense-in-depth): a direct read " <>
      "with `authorize?: false` turns OrgScope OFF and, unnarrowed, returns EVERY " <>
      "org's rows. Pin it with an explicit `org_id`/`id` filter (or a by-id Ash.get, " <>
      "or a scalar aggregate); if the read is DELIBERATELY org-less (a system sweep " <>
      "/ operator anchor), add a `# authz-scope: <why-safe>` marker on the read line."
  end

  @doc "One line for a write or raw call without a written reason: what it is and how to settle it."
  @spec format_call(map()) :: String.t()
  def format_call(%{kind: :write} = c) do
    "#{format_violation(c)}: `#{c.call}` with `authorize?: false` writes without the tenant policy — pass the actor and let " <>
      "the policy decide, or write why it is safe in `# authz-scope: <why>` above the call"
  end

  def format_call(%{kind: :raw} = c) do
    "#{format_violation(c)}: the repo call `#{c.call}` passes by every Ash policy and reaches every organisation's rows — use an " <>
      "Ash action with the actor, or write why it is safe in `# authz-scope: <why>` above the call"
  end

  # -- AST walking ---------------------------------------------------------------

  defp collect_clauses(ast) do
    {_ast, acc} =
      Macro.prewalk(ast, [], fn
        {def_kind, meta, [head, body]} = node, acc when def_kind in [:def, :defp] ->
          {fun, arity} = fun_arity(head)
          {node, [{fun, arity, meta[:line], body} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(acc)
  end

  defp fun_arity({:when, _, [head | _guards]}), do: fun_arity(head)
  defp fun_arity({fun, _, args}) when is_atom(fun) and is_list(args), do: {fun, length(args)}
  defp fun_arity({fun, _, _}) when is_atom(fun), do: {fun, 0}
  defp fun_arity(_), do: {:__unknown__, 0}

  # Every governed call of `funs` in `body`, as `{fun, line, ctx}`. A call is
  # governed when it names one of the funs AND its OWN args carry `authorize?: false` —
  # inline, spread (`[authorize?: false] ++ opts`), OR through a locally-bound opts
  # variable in `authz_vars` (R4) — or a builder stage of its own pipe carries it. `ctx` is the
  # call's OWN VALUE for the per-read pin
  # check (R3): the enclosing pipe when the read is a pipe RHS (so its upstream
  # `filter`/`for_read` stages count), else the bare call node (so a filter on a SIBLING
  # read never launders it).
  #
  # R5: the verb is matched on ANY `Module.` segment, not only a literal `Ash.` —
  # an aliased-Ash call or a same-named wrapper (`ScopedReads.read!(…)`) is governed too,
  # never silently unswept. (A wrapper whose NAME is not a read verb is the bounded
  # residual, closed structurally — see the moduledoc.)
  defp authz_calls(body, authz_vars, funs) do
    built_off = built_off_vars(body, authz_vars)

    # Map call node -> enclosing pipe node, for calls that are a pipe RHS.
    pipe_ctx =
      reduce_prewalk(body, %{}, fn
        {:|>, _, [lhs, rhs]} = pipe, acc ->
          case named_call(rhs, funs) do
            {fun, line, args} when is_integer(line) ->
              if authorize_off?(args, authz_vars) or built_off?(lhs, authz_vars, built_off),
                do: Map.put_new(acc, {fun, line}, pipe),
                else: acc

            _ ->
              acc
          end

        _node, acc ->
          acc
      end)

    body
    |> reduce_prewalk([], fn node, acc ->
      with {fun, line, args} <- named_call(node, funs),
           true <- Map.has_key?(pipe_ctx, {fun, line}) or authorize_off?(args, authz_vars) do
        [{fun, line, Map.get(pipe_ctx, {fun, line}, node)} | acc]
      else
        _ -> acc
      end
    end)
    |> Enum.reverse()
  end

  # `{fun, line, args}` when `node` is a `Module.<fun>(args)` call (any module segment — R5) of one of `funs`, else nil.
  defp named_call({{:., _, [{:__aliases__, _, [_ | _]}, fun]}, meta, args}, funs) when is_list(args) do
    if fun in funs, do: {fun, meta[:line], args}, else: nil
  end

  defp named_call(_node, _funs), do: nil

  # Does a builder stage in `ast` (or a variable built by one) carry `authorize?: false`?
  defp built_off?(ast, authz_vars, built_off) do
    walk_any?(ast, fn
      {{:., _, [{:__aliases__, _, [_ | _]}, fun]}, _, args} when fun in @builder_funs and is_list(args) ->
        authorize_off?(args, authz_vars)

      {name, _, ctx} when is_atom(name) and is_atom(ctx) ->
        MapSet.member?(built_off, name)

      _ ->
        false
    end)
  end

  defp built_off_vars(body, authz_vars) do
    bindings = collect_bindings(body)

    Enum.reduce(1..3, MapSet.new(), fn _i, acc ->
      Enum.reduce(bindings, acc, fn {name, rhs}, a ->
        if built_off?(rhs, authz_vars, a), do: MapSet.put(a, name), else: a
      end)
    end)
  end

  # Every raw repo call in `body`, as `{"Repo.all", line, node}`.
  defp raw_calls(body, repo_aliases) do
    body
    |> reduce_prewalk([], fn
      {{:., _, [receiver, fun]}, meta, args} = node, acc when is_atom(fun) and is_list(args) ->
        case raw_receiver(receiver, repo_aliases) do
          {:repo, name} when fun in @repo_funs -> [{"#{name}.#{fun}", meta[:line], node} | acc]
          {:sql, name} when fun in @sql_funs -> [{"#{name}.#{fun}", meta[:line], node} | acc]
          _ -> acc
        end

      _node, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp raw_receiver({:__aliases__, _, segs}, repo_aliases) do
    last = List.last(segs)
    name = Enum.map_join(segs, ".", &if(is_atom(&1), do: Atom.to_string(&1), else: "…"))

    cond do
      not is_atom(last) -> nil
      last in [:SQL, :Postgrex] -> {:sql, name}
      segs in repo_aliases or String.ends_with?(Atom.to_string(last), "Repo") -> {:repo, name}
      true -> nil
    end
  end

  # `repo` (a variable or a call without arguments), `repo()`, `@repo`.
  defp raw_receiver({:@, _, [{name, _, _}]}, _) when is_atom(name), do: repo_name(name, "@")

  defp raw_receiver({name, _, ctx}, _) when is_atom(name) and (is_atom(ctx) or ctx == []),
    do: repo_name(name, "")

  defp raw_receiver(_, _), do: nil

  defp repo_name(name, prefix) do
    text = Atom.to_string(name)
    if text == "repo" or String.ends_with?(text, "_repo"), do: {:repo, prefix <> text}
  end

  # `alias MyApp.Repo, as: R` → `[[:R]]`: the short names a repo goes by in this module.
  defp repo_aliases(ast) do
    reduce_prewalk(ast, [], fn
      {:alias, _, [{:__aliases__, _, segs}, [as: {:__aliases__, _, short}]]}, acc ->
        last = List.last(segs)
        if is_atom(last) and String.ends_with?(Atom.to_string(last), "Repo"), do: [short | acc], else: acc

      _node, acc ->
        acc
    end)
  end

  # Variables locally bound to a value whose AST carries `authorize?: false` (R4): the
  # `opts = [authorize?: false] ++ …` smuggle. Fixpoint so `a = [authorize?: false]; b =
  # a` also counts. Keyed on the bound value only — never widened past the clause.
  defp authorize_false_vars(body) do
    bindings = collect_bindings(body)

    Enum.reduce(1..3, MapSet.new(), fn _i, acc ->
      Enum.reduce(bindings, acc, fn {name, rhs}, a ->
        if authorize_off?([rhs], a), do: MapSet.put(a, name), else: a
      end)
    end)
  end

  # `authorize?: false` reachable from a call's args: the literal pair anywhere in the
  # arg AST (bare opt or `[authorize?: false] ++ opts`), OR a bare variable reference
  # whose name is a known authorize-false var (R4).
  defp authorize_off?(args, authz_vars) do
    walk_any?(args, fn
      {:authorize?, false} -> true
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> MapSet.member?(authz_vars, name)
      _ -> false
    end)
  end

  # Variables whose binding carries an org/PK SCOPING construct (R3 cross-statement pin:
  # `q = Resource |> Ash.Query.filter(org_id == ^o); Ash.read(q, …)`). A read that reads
  # such a variable is credited the pin; a read that does NOT reference it is not.
  # Fixpoint so `a = filter(...); b = a |> …` propagates.
  defp pinned_query_vars(body) do
    bindings = collect_bindings(body)

    Enum.reduce(1..3, MapSet.new(), fn _i, acc ->
      Enum.reduce(bindings, acc, fn {name, rhs}, a ->
        if read_narrowed?(rhs, a), do: MapSet.put(a, name), else: a
      end)
    end)
  end

  # `{var_name, rhs_ast}` for every simple `var = rhs` binding in `body`.
  defp collect_bindings(body) do
    body
    |> reduce_prewalk([], fn
      {:=, _, [{name, _, ctx}, rhs]}, acc when is_atom(name) and is_atom(ctx) ->
        [{name, rhs} | acc]

      _node, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  # A read's OWN value (`ctx`) is NARROWED when it carries a genuine SCOPING construct:
  # a narrowing call (`filter`/`filter_input`/`for_read` — `Ash.Query.`-qualified or the
  # bare imported form) whose OWN args reference the tenant/PK pin (`org_id`/`id`), OR a
  # reference to a `pinned_var` (a variable whose binding carries such a pin — R3
  # cross-statement pin). Because `ctx` is the read's own value (its pipe chain / args),
  # a pin on a SIBLING read is invisible here and cannot launder this read.
  #
  # S15 (luminary panel-2) closed here: the pre-S15 rule ALSO accepted (a) any
  # filter/for_read call regardless of what it filtered on, and (b) an `org_id`/`id`
  # mention inside ANY `Ash.Query.*` call — so `Ash.Query.ensure_selected([:org_id])`
  # (select-FORCING: it puts org_id in the SELECT of every org's rows and scopes
  # NOTHING) counted as an org pin. The pin atoms must sit inside a call that actually
  # CONSTRAINS the row set; everything else needs the `# authz-scope:` sanction marker.
  defp read_narrowed?(ctx, pinned_vars) do
    walk_any?(ctx, fn
      {{:., _, [{:__aliases__, _, [_ | _] = segs}, fun]}, _, args}
      when fun in @narrowing_funs and is_list(args) ->
        List.last(segs) == :Query and args_reference_pin?(args)

      {fun, _, args} when fun in @narrowing_funs and is_list(args) ->
        args_reference_pin?(args)

      {name, _, ctx} when is_atom(name) and is_atom(ctx) ->
        MapSet.member?(pinned_vars, name)

      _ ->
        false
    end)
  end

  defp args_reference_pin?(args) do
    walk_any?(args, fn
      atom when is_atom(atom) -> atom in @pin_atoms
      str when is_binary(str) -> str in @pin_strings
      {atom, _, ctx} when is_atom(atom) and is_atom(ctx) -> atom in @pin_atoms
      _ -> false
    end)
  end

  # -- sanction markers (raw source) ---------------------------------------------

  # 1-based line numbers carrying a `# authz-scope:` marker.
  defp sanction_lines(source) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {line, _n} -> String.contains?(line, @sanction_marker) end)
    |> Enum.map(fn {_line, n} -> n end)
    |> MapSet.new()
  end

  # The sorted `# authz-scope:` marker lines lying within a clause's raw-source span.
  defp clause_marker_lines(marker_lines, {clause_start, clause_end}) do
    marker_lines
    |> Enum.filter(fn n -> n >= clause_start and n <= clause_end end)
    |> Enum.sort()
  end

  # The marker comments of a source (real comments: a marker named in a string or a doc is not one):
  # `{file_marker_lines, call_marker_lines}`.
  defp marker_comments(source) do
    {_ast, comments} = Code.string_to_quoted_with_comments!(source)
    marked = fn marker -> for %{line: n, text: t} <- comments, String.contains?(t, marker), do: n end
    {marked.(@file_marker), marked.(@sanction_marker)}
  end

  # R3 (marker granularity): a marker binds to EXACTLY ONE call — the first governed
  # call at or below the marker line. The markers bound to the call on `line` are those in its
  # immediate preceding gap `(prev, line]`, where `prev` is the nearest
  # governed call strictly above it (or 0). A marker already "spent" on an earlier call
  # cannot reach a later sibling, and a marker below a call cannot reach back up to it —
  # so one marker over two org-less reads sanctions one and leaves the other FLAGGED.
  defp bound_markers(clause_markers, call_lines, line) do
    prev =
      call_lines
      |> Enum.filter(&(&1 < line))
      |> Enum.max(fn -> 0 end)

    Enum.filter(clause_markers, fn m -> m > prev and m <= line end)
  end

  defp walk_any?(ast, pred) do
    {_ast, found} =
      Macro.prewalk(ast, false, fn node, found -> {node, found or pred.(node)} end)

    found
  end

  # `Macro.prewalk/3` that only threads an accumulator (node is never rewritten).
  defp reduce_prewalk(ast, acc, fun) do
    {_ast, acc} = Macro.prewalk(ast, acc, fn node, a -> {node, fun.(node, a)} end)
    acc
  end
end
