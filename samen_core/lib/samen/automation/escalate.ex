defmodule Samen.Automation.Escalate do
  @moduledoc """
  The E5 generic escalation primitive's public API (ADR-039 §7.2 — binding
  signatures; T40's `escalate` action builds directly on this). Host-wired seam,
  the `Notifications.Engine`/`Samen.Approvals` convention:

      config :samen_core, Samen.Automation.Escalate,
        escalation_module: Demo.AutomationScope.Escalation,
        repo: Demo.Repo

  An app that lists the framework's suite (`Samen.Scopes.Automation`) needs no such line (`Samen.Automation.resource/2`).

  Unwired ⇒ fail-closed `{:error, :no_automation_module}`.

  ## Client adoption (ADR-039 §7.4 — binding for T41)

  SLA-breach (`Samen.Scopes.Support.SlaBreachWorker`) and dunning
  (`Samen.Billing.Dunning`) are this primitive's first CLIENTS. Neither's domain
  logic changes: SLA breach keeps its scan + `breached` flip + `aud_event`; its
  ONLY bespoke attention path (the inline `Notifications.Engine.emit/1` call) is
  replaced by `open/2`. Dunning keeps its gate/watermark/mirror/entitlement logic
  verbatim, ADDITIONALLY opening/advancing (`reconcile/2`) and resolving
  (`recover/2`) an escalation alongside its existing best-effort lifecycle email —
  the escalation call is best-effort too (never re-decides, never aborts the main
  path, mirrors `Samen.Billing.Dunning`'s own posture).
  """

  require Ash.Query
  import Ash.Query

  @doc """
  Open (or advance) an escalation. **Idempotent-by-dedupe** (§7.2): an existing
  non-terminal escalation for the same `{org_id, kind, dedupe_key}` is advanced
  (deadline re-mirrored), never duplicated.

  `attrs`: `%{org_id: id, subject_ref: String.t(), kind: String.t(), dedupe_key:
  String.t(), deadline_at: DateTime.t(), chain: [step] | nil}` — `chain: nil` ⇒
  the default single-step org chain. `{:error, :suite_off}` while Automation is off (`Samen.Suites`): nobody is told.
  """
  @spec open(map(), keyword()) :: {:ok, struct()} | {:error, term()}
  def open(attrs, opts \\ []) do
    with :ok <- if(Samen.Suites.on?(:automation), do: :ok, else: {:error, :suite_off}), {:ok, {res, _repo}} <- wiring(opts) do
      org_id = fetch(attrs, :org_id)
      kind = fetch(attrs, :kind)
      dedupe_key = fetch(attrs, :dedupe_key)
      deadline_at = fetch(attrs, :deadline_at)

      cond do
        is_nil(org_id) or not is_binary(kind) or kind == "" ->
          {:error, :invalid_attrs}

        not is_binary(dedupe_key) or dedupe_key == "" ->
          {:error, :invalid_attrs}

        not match?(%DateTime{}, deadline_at) ->
          {:error, :invalid_attrs}

        true ->
          case existing_active(res, org_id, kind, dedupe_key) do
            {:ok, escalation} -> refresh(escalation, deadline_at)
            :none -> create(res, attrs, org_id, kind, dedupe_key, deadline_at)
            # A lookup that FAILED is not "no active escalation": opening on it would duplicate one that exists.
            {:error, :unavailable} = unavailable -> unavailable
          end
      end
    end
  end

  @doc """
  Resolve (or cancel) an escalation, ending the chain walk (§7.1: a
  resolved/cancelled/exhausted case never walks further steps). Accepts either
  the escalation id or the dedupe triple `{org_id, kind, dedupe_key}`.
  """
  @spec resolve(term() | {String.t(), String.t(), String.t()}, :resolved | :cancelled, keyword()) ::
          {:ok, struct()} | {:error, :not_found | term()}
  def resolve(ref, outcome, opts \\ []) when outcome in [:resolved, :cancelled] do
    with {:ok, {res, _repo}} <- wiring(opts),
         {:ok, escalation} <- fetch_escalation(res, ref) do
      action = if outcome == :resolved, do: :resolve, else: :cancel

      escalation
      |> Ash.Changeset.for_update(action, %{}, authorize?: false)
      |> Ash.update()
    end
  end

  # ---------------------------------------------------------------------------

  defp create(res, attrs, org_id, kind, dedupe_key, deadline_at) do
    create_attrs = %{
      org_id: org_id,
      kind: kind,
      dedupe_key: dedupe_key,
      subject_ref: fetch(attrs, :subject_ref),
      deadline_at: deadline_at,
      chain: fetch(attrs, :chain)
    }

    res
    |> Ash.Changeset.for_create(:open, create_attrs, authorize?: false)
    |> Ash.create()
  end

  defp refresh(escalation, deadline_at) do
    escalation
    |> Ash.Changeset.for_update(:refresh, %{deadline_at: deadline_at}, authorize?: false)
    |> Ash.update()
  end

  defp existing_active(res, org_id, kind, dedupe_key) do
    res
    |> filter(org_id == ^org_id and kind == ^kind and dedupe_key == ^dedupe_key)
    |> filter(state in [:open, :escalating])
    |> limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [escalation]} -> {:ok, escalation}
      {:ok, []} -> :none
      {:error, reason} ->
        Samen.Observability.Failure.report(:escalate_existing_active, org_id, reason)
        {:error, :unavailable}
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:escalate_existing_active, org_id, e)
      {:error, :unavailable}
  end

  defp fetch_escalation(res, {org_id, kind, dedupe_key}) do
    res
    |> filter(org_id == ^org_id and kind == ^kind and dedupe_key == ^dedupe_key)
    |> limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [escalation]} -> {:ok, escalation}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_escalation(res, escalation_id) do
    # `:not_found` is ONLY a row that is not there; a failed read returns its reason (see `Remind.fetch_reminder/3`).
    case Ash.get(res, escalation_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, escalation} -> {:ok, escalation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))

  @doc "Whether this app has a table for escalations: its config names one, or it lists the framework's suite."
  @spec configured?() :: boolean()
  def configured?, do: match?({:ok, _}, wiring([]))

  @spec wiring(keyword()) :: {:ok, {module(), module()}} | {:error, :no_automation_module}
  defp wiring(opts) do
    res = Samen.Automation.resource(opt(opts, :escalation_module), :escalation)
    repo = opt(opts, :repo) || Samen.Automation.repo_of(res)

    cond do
      is_nil(res) -> {:error, :no_automation_module}
      is_nil(repo) -> {:error, :no_automation_module}
      true -> {:ok, {res, repo}}
    end
  end

  defp opt(opts, key) do
    Keyword.get(opts, key) || Keyword.get(config(), key)
  end

  defp config, do: Application.get_env(:samen_core, __MODULE__, [])
end
