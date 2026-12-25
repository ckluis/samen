defmodule Samen.Schema.TableCoverage do
  @moduledoc false
  # Every table a framework module reads is owned by someone (ADR-055). It scans a source tree for the tables the
  # framework defines or reads, every Ecto `schema "..."` and every AshPostgres `table("...")` (a scope blueprint's
  # `table("#{abbrev}_thing")` is found as the pattern `{scope, "thing"}`), and every table NAMED BY A MODULE ATTRIBUTE
  # that raw SQL interpolates (`@table "x"`, `@rollup_table "y"`, used as `FROM #{@table}`), and every table named
  # as a literal in SQL text (`FROM`, `JOIN`, `INTO` or `UPDATE` followed by a `abc_thing` name) or as an Ecto string
  # source (`from(r in "abc_thing")`), and says which are in NO list below. Those forms are exactly what it reads. A
  # table nobody lists is the defect this exists to stop: a generated app that never gets a table its framework code reads
  # (suspension, audit chain, ledgers: nine of them, until the kernel delegate existed).
  #
  # A table is covered when it is
  #
  #   1. **created by the `samen` schema component** (`Samen.Schema.tables/0`, the one version line), or by the component of the
  #      managed key store (`Samen.Kms.StoreSchema`, which an app installs when it chooses that store); or
  #   2. a **substrate** table: still laid by the app's own substrate migrations (`priv/templates/m_*.eex`); it joins the
  #      component in a later step, and today the generator is what puts it in a generated app; or
  #   3. a **suite** table: a scope blueprint's tables, which join the component in a later step (the list is by scope
  #      directory); or
  #   4. **optional**, with the behaviour when it is absent written next to it; or
  #   5. **runtime**: a table the framework creates and drops itself inside one operation (no migration lays it).
  #
  # `scan/1` ignores `@moduledoc`/`@doc` heredocs and comment lines (an example in a text is not a table).
  # `uncovered/2` and `stale/2` take the lists as an argument so a test can prove the check refutable with a fixture tree; `lists/0` is the real one.

  @type found :: %{literal: %{String.t() => String.t()}, patterns: %{{String.t(), String.t()} => String.t()}}

  @doc "The real lists."
  @spec lists() :: map()
  def lists do
    %{
      component: Samen.Schema.tables() ++ Samen.Kms.StoreSchema.tables(),
      substrate: substrate(),
      suites: suites(),
      web_suites: web_suites(),
      optional: optional(),
      runtime: runtime()
    }
  end

  @doc """
  The tables without an abbrev of the app that the framework's migrations lay in a host's database: the lists above, and
  two that no framework code reads by name (Oban's peers, the component's version line). `mix samen.verify.catalog_parity` does not call
  them hand-made.
  """
  @spec framework_tables() :: [String.t()]
  def framework_tables do
    lists().component ++ substrate() ++ Map.keys(optional()) ++ Map.keys(runtime()) ++ ["oban_peers", "samen_schema_version"]
  end

  # Laid by the app's own migrations today (generator templates `m_catalog`, `m_vault`, `m_reveal`, `m_erasure`,
  # `m_aud_event`, `m_kms_store_binding`, `m_tnt_field`, `m_tnt_object_record`, `m_samen_replay`, and the Oban migration the generator emits). They join the component in a later step; until then a
  # generated app gets them from those templates, and the in-repo hosts (demo, driftwood, pawchart, samen_web) from copied migrations.
  defp substrate do
    [
      "pii_vault",
      # the binding of the database to its key store (`m_kms_store_binding`): one row, written by the first key
      "kms_store_binding",
      "rvq_reveal_request",
      "rvg_reveal_grant",
      "rvl_reveal_audit",
      "npi_non_pii",
      "era_erasure_report",
      "aud_event",
      "tnt_field",
      "tnt_object",
      "tnt_record",
      "samen_migration_meta",
      # the catalog (`m_catalog`): the kernel steps write their catalog rows into these
      "tam_table",
      "fld_field",
      # Oban's own table, laid by the `Oban.Migrations.up()` migration the generator emits (the framework's jobs enqueue into it)
      "oban_jobs",
      # the DEFAULT partition of `aud_event` (a child of the partitioned table the `aud_event` migration lays)
      "aud_event_default",
      # web apps only (the replay migration is in the web set; a headless app has no capture storage)
      "replay_session",
      "replay_frame"
    ]
  end

  # SUITE TABLES: join the component in a later step. By scope directory under `samen_core/lib/samen/scopes/` (identity,
  # billing, primitives, approvals and the scope helpers are the kernel scopes of that step; the rest are suites). Their
  # tables carry the app's own abbrev, so the generator and the host migrations still create them.
  defp suites do
    ~w(identity billing primitives approvals scope assignment crm support marketing outreach automation analytics
       cms docs work calendar locations sales_ops mailbox views tags)
  end

  defp web_suites, do: ~w(chat)

  # RUNTIME: tables the framework creates and drops ITSELF, inside one operation (no migration lays them): the staging
  # tables of `Samen.AuditEvent.PartitionManager`'s partition move. The value says what creates them.
  defp runtime do
    %{
      "aud_event_move_month" => "staging table `PartitionManager` creates, fills and drops within one partition move",
      "aud_event_move_default" => "staging table `PartitionManager` creates, fills and drops within one DEFAULT-partition move"
    }
  end

  # OPTIONAL: tables whose absence a framework module is written to survive. The value is the behaviour when absent.
  defp optional do
    %{
      "aie_embedding" => "AI plane (`Samen.AI.Embeddings`, the support knowledge base's suggestions, AI search): only the surfaces an app mounts through `samen_ai_routes` / `mix samen.gen.agent` write or read it, and no default generated-app path does while no embedder is configured (`config :samen_core, Samen.AI, embedder:`; unconfigured outside test the embeddings calls answer `{:error, :not_configured}` before the table is read); with an embedder configured those calls fail without it with a Postgres undefined_table error and nothing else is affected (the generator emits no migration for it, the AI plane's own migrations create it)",
      "ai_agent_fold_source" => "AI plane (`Samen.AI.Agent.FoldSource`): every read and write checks `to_regclass` first; without the table erasure's provenance-withdrawal arm records `table: :absent` and withdraws nothing, and run-citing lookups answer `[]`, so an app without the AI plane erases exactly as before",
      "ai_agent_kill" => "AI plane (`Samen.AI.Domain`) tables: nothing reads them unless the app mounts the domain; mounted without them the AI actions fail with a Postgres undefined_table error, an agent start answers `:not_installed`, `mix samen.verify.agent_install` names them, and nothing else is affected; `mix samen.gen.agent` adds their migration (`Samen.AI.Migration`) with an app's first agent",
      "ai_agent_run" => "AI plane: as `ai_agent_kill`",
      "ai_agent_turn" => "AI plane: as `ai_agent_kill`",
      "ai_eval_dataset" => "AI plane: as `ai_agent_kill`; only `Samen.AI.EvalDataset` and `mix samen.ai.eval --dataset` read it",
      "ai_model_call" => "AI plane: as `ai_agent_kill`; `mix samen.gen.agent` adds its migration with the others",
      "ai_prompt" => "AI plane: as `ai_agent_kill`",
      "ai_support_reply_draft" => "AI plane: as `ai_agent_kill`"
    }
  end

  @doc "Tables defined under `roots` (lib directories): literal names, and `{scope_dir, suffix}` blueprint patterns."
  @spec scan([Path.t()]) :: found()
  def scan(roots) when is_list(roots) do
    sources =
      for root <- roots, file <- Path.wildcard(Path.join(root, "**/*.ex")), do: {file, strip_docs(File.read!(file))}

    literal =
      for {file, source} <- sources,
          regex <- [~r/^\s*schema\s+"([a-z_0-9]+)"/m, ~r/^\s*table\(\s*"([a-z_0-9]+)"\s*\)/m],
          [_, name] <- Regex.scan(regex, source),
          into: %{},
          do: {name, file}

    literal = Map.merge(literal_sql_tables(sources), Map.merge(attribute_tables(sources), literal))

    patterns =
      for {file, source} <- sources,
          [_, suffix] <- Regex.scan(~r/table\(\s*"#\{unquote\(abbrev\)\}_([a-z_0-9]+)"\s*\)/, source),
          into: %{},
          do: {{file |> Path.dirname() |> Path.basename(), suffix}, file}

    %{literal: literal, patterns: patterns}
  end

  # A module attribute holding a table name, that the module interpolates into a string (`"... FROM \#{@table} ..."`):
  # the attribute is what raw SQL reads the table through, and neither `schema` nor `table(...)` names it. Only an
  # attribute that is interpolated, and whose name says table or rollup, or that sits right after an SQL keyword.
  defp attribute_tables(sources) do
    keyword = ~r/\b(?:FROM|JOIN|INTO|UPDATE|TABLE)\s+\#\{@(\w+)\}/i

    for {file, source} <- sources,
        used = interpolated_attributes(source),
        sql_used = for([_, name] <- Regex.scan(keyword, source), do: name),
        [_, name, table] <- Regex.scan(~r/^\s*@(\w+)\s+"([a-z_0-9]+)"/m, source),
        name in used,
        name =~ ~r/table|rollup/ or name in sql_used,
        into: %{},
        do: {table, file}
  end

  # A table named as a literal where code reads or writes it: in SQL text (`FROM x_thing`, `JOIN`, `INTO`, `UPDATE`
  # in capitals, followed by a name that starts with a 2 to 4 letter abbrev and an underscore) and as an Ecto string source
  # (`from(r in "x_thing")`). Postgres's own catalogs (`pg_*`, `information_schema`) are not app tables. What this does not
  # see: a name built at run time, a name held in a list (`~w(...)`) or returned by a function, and a literal that is not
  # in one of those two positions.
  defp literal_sql_tables(sources) do
    sql = ~r/\b(?:FROM|JOIN|INTO|UPDATE)\s+([a-z]{2,4}_[a-z_0-9]+)\b/
    ecto = ~r/\bfrom\(\s*\w+\s+in\s+"([a-z]{2,4}_[a-z_0-9]+)"/

    for {file, source} <- sources,
        regex <- [sql, ecto],
        [_, name] <- Regex.scan(regex, source),
        not String.starts_with?(name, "pg_"),
        into: %{},
        do: {name, file}
  end

  defp interpolated_attributes(source), do: for([_, name] <- Regex.scan(~r/\#\{@(\w+)\}/, source), uniq: true, do: name)

  defp strip_docs(source) do
    source = Regex.replace(~r/@(?:moduledoc|doc)\s+"""\n.*?\n\s*"""/s, source, "")
    Regex.replace(~r/^\s*#(?!\{).*$/m, source, "")
  end

  @doc "What `found` defines that no list covers: literal table names, and `scope/suffix` for a blueprint table."
  @spec uncovered(found(), map()) :: [String.t()]
  def uncovered(%{literal: literal, patterns: patterns}, lists) do
    owned = MapSet.new(lists.component ++ lists.substrate ++ Map.keys(lists.optional) ++ Map.keys(Map.get(lists, :runtime, %{})))
    scopes = MapSet.new(lists.suites ++ lists.web_suites)

    missing_literal = for {name, _} <- literal, not MapSet.member?(owned, name), do: name
    missing_pattern = for {{scope, suffix}, _} <- patterns, not MapSet.member?(scopes, scope), do: scope <> "/" <> suffix
    Enum.sort(missing_literal ++ missing_pattern)
  end

  @doc "List entries (`only:` a subset of the lists) that nothing in `found` defines: a list that has rotted."
  @spec stale(found(), map(), [atom()]) :: [String.t()]
  def stale(%{literal: literal, patterns: patterns}, lists, keys \\ [:substrate, :suites, :optional, :runtime]) do
    scopes = patterns |> Map.keys() |> MapSet.new(&elem(&1, 0))

    Enum.sort(
      for(key <- keys, entry <- entries(lists, key), not defined?(key, entry, literal, scopes), do: "#{key}: #{entry}")
    )
  end

  defp entries(lists, :optional), do: Map.keys(lists.optional)
  defp entries(lists, :runtime), do: Map.keys(Map.get(lists, :runtime, %{}))
  defp entries(lists, key), do: Map.fetch!(lists, key)
  defp defined?(key, scope, _literal, scopes) when key in [:suites, :web_suites], do: MapSet.member?(scopes, scope)
  defp defined?(_key, table, literal, _scopes), do: Map.has_key?(literal, table)
end
