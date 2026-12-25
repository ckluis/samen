defmodule Samen.AI.Install do
  @moduledoc """
  What an app needs before one of its agents can run, held once: `mix samen.gen.agent` writes it, `mix
  samen.verify.agent_install` checks it, and `Samen.AI.Agent.Breaker.check_start/2` asks `absent?/1` to name a refusal.

  An app with an agent needs

    1. `Samen.AI.Domain` in its own `ash_domains` and in `config :samen_core, :host_domains`;
    2. one repo key per resource of that domain (`repo_keys/0`), naming a repo of the app. `samen_core` reads them when it
       compiles, so a changed key takes effect once `samen_core` is recompiled;
    3. every table of the domain with every column (`Samen.AI.Migration`).
  """

  alias AshPostgres.DataLayer.Info

  @repo_keys [
    {Samen.AI.Prompt, :samen_ai_prompt_repo},
    {Samen.AI.SupportReplyDraft, :samen_ai_support_reply_draft_repo},
    {Samen.AI.Agent.Run, :samen_ai_agent_run_repo},
    {Samen.AI.Agent.Turn, :samen_ai_agent_turn_repo},
    {Samen.AI.Agent.Kill, :samen_ai_agent_kill_repo},
    {Samen.AI.Agent.FoldSource, :samen_ai_agent_fold_source_repo},
    {Samen.AI.ModelCall, :samen_ai_model_call_repo},
    {Samen.AI.EvalDataset, :samen_ai_eval_dataset_repo}
  ]

  @type host :: %{
          required(:ash_domains) => [module()],
          required(:host_domains) => [module()],
          required(:repos) => [module()],
          optional(:repo_of) => (module() -> module()),
          optional(:configured) => (atom() -> module() | nil)
        }

  @doc "Every resource of `Samen.AI.Domain` with the `:samen_core` config key that names its repo."
  @spec repo_keys() :: [{module(), atom()}]
  def repo_keys, do: @repo_keys

  @doc "The tables of `Samen.AI.Domain`."
  @spec tables() :: [String.t()]
  def tables, do: Enum.map(@repo_keys, fn {resource, _key} -> Info.table(resource) end)

  @doc "The agent modules (`use Samen.AI.Agent`) compiled into `otp_app`."
  @spec agents(atom()) :: [module()]
  def agents(otp_app) do
    for module <- Application.spec(otp_app, :modules) || [],
        Code.ensure_loaded?(module),
        behaviour <- Keyword.get_values(module.module_info(:attributes), :behaviour),
        Samen.AI.Agent in behaviour,
        uniq: true,
        do: module
  end

  @doc "What `otp_app` configures, as the `host` that `problems/1` reads."
  @spec host(atom()) :: host()
  def host(otp_app) do
    %{
      ash_domains: Application.get_env(otp_app, :ash_domains, []),
      host_domains: Application.get_env(:samen_core, :host_domains, []),
      repos: Application.get_env(otp_app, :ecto_repos, [])
    }
  end

  @doc """
  Every missing item of the installation, each with its fix; `[]` when the app can run an agent. The tables are read
  from the app's own repo (the first of `:repos`, which must be running), so a wrong repo key does not hide them.
  """
  @spec problems(host()) :: [String.t()]
  def problems(host), do: domain_problems(host) ++ repo_problems(host) ++ table_problems(host)

  @doc """
  Is the storage of `resource` absent, as opposed to unreadable? `true` when its repo is not running or its table does
  not exist. A database that cannot answer is `false`: that is an outage of something installed.
  """
  @spec absent?(module()) :: boolean()
  def absent?(resource) do
    repo = Info.repo(resource, :mutate)

    if running?(repo) do
      match?({:ok, %{rows: [[nil]]}}, repo.query("SELECT to_regclass($1)::text", [Info.table(resource)], log: false))
    else
      true
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:agent_install_probe, nil, e)
      false
  end

  defp running?(repo), do: Code.ensure_loaded?(repo) and is_pid(Process.whereis(repo))

  defp domain_problems(host) do
    for {list, name} <- [{host.ash_domains, "the app's own `ash_domains`"}, {host.host_domains, "`config :samen_core, :host_domains`"}],
        Samen.AI.Domain not in list do
      "Samen.AI.Domain is not in #{name}: add it to that list in config/config.exs."
    end
  end

  defp repo_problems(%{repos: []}), do: ["the app configures no `ecto_repos`: the agent tables have no database."]

  defp repo_problems(%{repos: [repo | _] = repos} = host) do
    repo_of = Map.get(host, :repo_of, &Info.repo(&1, :mutate))
    configured = Map.get(host, :configured, &Application.get_env(:samen_core, &1))

    for {resource, key} <- @repo_keys, compiled = repo_of.(resource), compiled not in repos do
      if configured.(key) in repos do
        "#{inspect(resource)} was compiled for #{inspect(compiled)} and `#{inspect(key)}` now names " <>
          "#{inspect(configured.(key))}: recompile with `mix deps.compile samen_core --force`."
      else
        "#{inspect(resource)} uses #{inspect(compiled)}, which is not a repo of this app: add " <>
          "`config :samen_core, #{inspect(key)}, #{inspect(repo)}` to config/config.exs, then run " <>
          "`mix deps.compile samen_core --force`."
      end
    end
  end

  defp table_problems(%{repos: []}), do: []

  defp table_problems(%{repos: [repo | _]}) do
    Enum.flat_map(@repo_keys, fn {resource, _key} ->
      table = Info.table(resource)

      case columns(repo, table) do
        [] ->
          [
            "table #{table} (#{inspect(resource)}) does not exist in #{inspect(repo)}: run `mix ecto.migrate`. An app without " <>
              "a migration for the AI tables adds the two-line one shown in `Samen.AI.Migration`; an app that has some of " <>
              "them adds a migration for this table."
          ]

        present ->
          for column <- expected_columns(resource), column not in present do
            "column #{table}.#{column} (#{inspect(resource)}) does not exist in #{inspect(repo)}: add a migration for it, " <>
              "with the type and default `Samen.AI.Migration` gives it, then run `mix ecto.migrate`."
          end
      end
    end)
  end

  defp expected_columns(resource) do
    resource |> Ash.Resource.Info.attributes() |> Enum.map(&to_string(&1.source || &1.name)) |> Enum.sort()
  end

  # Through `to_regclass`, so the search path decides which table is meant, as it does for the resource's own queries.
  defp columns(repo, table) do
    sql = "SELECT attname::text FROM pg_attribute WHERE attrelid = to_regclass($1) AND attnum > 0 AND NOT attisdropped"
    repo.query!(sql, [table]).rows |> List.flatten()
  end
end
