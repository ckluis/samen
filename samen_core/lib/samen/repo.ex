defmodule Samen.Repo do
  @moduledoc """
  The app's repo, as the framework reads it. An app says it once, in `config/config.exs`:

      config :samen_core, :repo, MyApp.Repo

  The keys that name the repo of one part (`:vault_repo`, `:reveal_grant_repo`, `:tnt_record_repo` and the others) stay
  valid, and a part's own key wins over `:repo`: an app that sets them keeps them and changes nothing.

  ## At compile time

  The framework's own resources (custom objects, the AI plane, session replay) name their repo while `samen_core` compiles,
  with `compiled!/1`. It takes the first of these that is set:

    1. the key of the resource, for example `:samen_replay_repo`;
    2. `:repo`;
    3. a key every generated app has set for its whole database: `:vault_repo`, `:verify_repo`, `:reveal_grant_repo`,
       `:non_pii_repo`, in this order.

  With none of them the build stops, and the error says what to write. The value comes from `config/config.exs` (or the file
  it imports for the environment), never from `config/runtime.exs`, which is read after the build.

  ## At run time

  `configured/1` answers the first set key of the ones a part reads, then `:repo`, then `nil`.

  ## Keys that are also a switch

  `:samen_ai_model_call_repo` (the model-call store), `:samen_replay_repo` (the retention of recorded sessions),
  `:samen_ai_support_reply_draft_repo` (the support drafts) and `:samen_ai_agent_run_repo` (the operator's agent page) also say that the app has installed that part. `:repo` does not switch
  these on. The key store's binding reads `:vault_repo` itself, so an app keeps that key beside `:repo`.
  """

  @app_wide [:vault_repo, :verify_repo, :reveal_grant_repo, :non_pii_repo]

  @part_keys @app_wide ++
               ~w(impersonation_repo audit_chain_repo operator_suspension_repo query_budget_ledger_repo aud_event_repo webhook_repo
                  marketing_repo support_sla_breach_repo break_glass_anchor_repo tnt_record_repo samen_ai_support_reply_draft_repo
                  samen_ai_prompt_repo samen_ai_model_call_repo samen_ai_eval_dataset_repo samen_ai_agent_run_repo samen_ai_agent_turn_repo
                  samen_ai_agent_kill_repo samen_ai_agent_fold_source_repo samen_replay_repo)a

  @doc "The repo a framework resource compiles against (see the module documentation). Stops the build when the app names none."
  defmacro compiled!(key) when is_atom(key) do
    Enum.find_value([key, :repo | @app_wide], fn name ->
      Application.compile_env(__CALLER__, :samen_core, name, nil)
    end) || raise ArgumentError, missing(key)
  end

  @doc "The first of `keys` that is set, else the app's `:repo`, else `nil`."
  @spec configured([atom()]) :: module() | nil
  def configured(keys) when is_list(keys) do
    Enum.find_value(keys ++ [:repo], &Application.get_env(:samen_core, &1))
  end

  @doc "`configured/1`, raising with the line to write when nothing is set. `part` names who asks."
  @spec configured!([atom()], String.t()) :: module()
  def configured!(keys, part) when is_list(keys) do
    configured(keys) ||
      raise """
      #{part} needs a repo. Configure the app's repo in config/config.exs:

          config :samen_core, :repo, MyApp.Repo
      """
  end

  @doc "The part keys that are set to another repo than `:repo`; empty when `:repo` is not set."
  @spec differing() :: [{atom(), module()}]
  def differing do
    case Application.get_env(:samen_core, :repo) do
      nil -> []
      repo -> for key <- @part_keys, other = Application.get_env(:samen_core, key), other != repo, do: {key, other}
    end
  end

  defp missing(key) do
    """
    samen_core does not know the app's repo (asked for #{inspect(key)}). Add this line to the app's config/config.exs:

        config :samen_core, :repo, MyApp.Repo

    with the app's own repo module, then compile again (`mix deps.compile samen_core --force`). The framework's resources name their \
    repo while they compile, so config/runtime.exs is too late.
    """
  end
end
