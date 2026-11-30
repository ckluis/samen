defmodule Samen.Schema.TableCoverage do
  @moduledoc """
  Every table a framework module reads is owned by someone (ADR-055). It scans a source tree for the tables the
  framework defines, every Ecto `schema "..."` and every AshPostgres `table("...")` (a scope blueprint's
  `table("\#{abbrev}_thing")` is found as the pattern `{scope, "thing"}`), and says which are in NO list below. A
  table nobody lists is the defect this exists to stop: a generated app that never gets a table its framework code reads
  (suspension, audit chain, ledgers: nine of them, until the kernel delegate existed).

  A table is covered when it is

    1. **created by the `samen` schema component** (`Samen.Schema.tables/0`, the one version line); or
    2. a **substrate** table: still laid by the app's own substrate migrations (`priv/templates/m_*.eex`); it joins the
       component in a later step, and today the generator is what puts it in a generated app; or
    3. a **suite** table: a scope blueprint's tables, which join the component in a later step (the list is by scope
       directory); or
    4. **optional**, with the behaviour when it is absent written next to it.

  `scan/1` ignores `@moduledoc`/`@doc` heredocs (an example in a doc is not a table). `uncovered/2` and `stale/2` take the
  lists as an argument so a test can prove the check refutable with a fixture tree; `lists/0` is the real one.
  """

  @type found :: %{literal: %{String.t() => String.t()}, patterns: %{{String.t(), String.t()} => String.t()}}

  @doc "The real lists."
  @spec lists() :: map()
  def lists do
    %{
      component: Samen.Schema.tables(),
      substrate: substrate(),
      suites: suites(),
      web_suites: web_suites(),
      optional: optional()
    }
  end

  # Laid by the app's own migrations today (generator templates `m_vault`, `m_reveal`, `m_erasure`, `m_aud_event`,
  # `m_tnt_field`, `m_tnt_object_record`, `m_samen_replay`). They join the component in a later step; until then a
  # generated app gets them from those templates, and the three in-repo hosts from copied migrations.
  defp substrate do
    [
      "pii_vault",
      "rvq_reveal_request",
      "rvg_reveal_grant",
      "rvl_reveal_audit",
      "npi_non_pii",
      "era_erasure_report",
      "aud_event",
      "tnt_field",
      "tnt_object",
      "tnt_record",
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

  # OPTIONAL: tables whose absence a framework module is written to survive. The value is the behaviour when absent.
  defp optional do
    %{
      "ai_agent_kill" => "AI plane (`Samen.AI.Domain`) tables: nothing reads them unless the app mounts the domain; mounted without them the AI actions fail with a Postgres undefined_table error and nothing else is affected",
      "ai_agent_run" => "AI plane: as `ai_agent_kill`",
      "ai_agent_turn" => "AI plane: as `ai_agent_kill`",
      "ai_model_call" => "AI plane: as `ai_agent_kill`; the generator emits its migration only for an app that mounts `Samen.AI.Domain`",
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

    patterns =
      for {file, source} <- sources,
          [_, suffix] <- Regex.scan(~r/table\(\s*"#\{unquote\(abbrev\)\}_([a-z_0-9]+)"\s*\)/, source),
          into: %{},
          do: {{file |> Path.dirname() |> Path.basename(), suffix}, file}

    %{literal: literal, patterns: patterns}
  end

  defp strip_docs(source), do: Regex.replace(~r/@(?:moduledoc|doc)\s+"""\n.*?\n\s*"""/s, source, "")

  @doc "What `found` defines that no list covers: literal table names, and `scope/suffix` for a blueprint table."
  @spec uncovered(found(), map()) :: [String.t()]
  def uncovered(%{literal: literal, patterns: patterns}, lists) do
    owned = MapSet.new(lists.component ++ lists.substrate ++ Map.keys(lists.optional))
    scopes = MapSet.new(lists.suites ++ lists.web_suites)

    missing_literal = for {name, _} <- literal, not MapSet.member?(owned, name), do: name
    missing_pattern = for {{scope, suffix}, _} <- patterns, not MapSet.member?(scopes, scope), do: scope <> "/" <> suffix
    Enum.sort(missing_literal ++ missing_pattern)
  end

  @doc "List entries (`only:` a subset of the lists) that nothing in `found` defines: a list that has rotted."
  @spec stale(found(), map(), [atom()]) :: [String.t()]
  def stale(%{literal: literal, patterns: patterns}, lists, keys \\ [:substrate, :suites, :optional]) do
    scopes = patterns |> Map.keys() |> MapSet.new(&elem(&1, 0))

    Enum.sort(
      for(key <- keys, entry <- entries(lists, key), not defined?(key, entry, literal, scopes), do: "#{key}: #{entry}")
    )
  end

  defp entries(lists, :optional), do: Map.keys(lists.optional)
  defp entries(lists, key), do: Map.fetch!(lists, key)
  defp defined?(key, scope, _literal, scopes) when key in [:suites, :web_suites], do: MapSet.member?(scopes, scope)
  defp defined?(_key, table, literal, _scopes), do: Map.has_key?(literal, table)
end
