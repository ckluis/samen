defmodule Samen.Scopes.Automation do
  @moduledoc """
  The **Automation** universal scope (ADR-039 §3.1 — the ninth scope; WS-E E1/E4/E5).
  This module is the framework's own domain of the scope, a suite (`Samen.Suite`, ADR-058): it holds
  `Samen.Scopes.Automation.{Workflow, Reminder, Escalation, Run, Transition}`, compiled on the app's repo and with the app's table names. They do nothing until the app lists the domain:

      config :samen_core, :host_domains, [MyApp.Records, Samen.Scopes.Automation]

  and the step of the framework schema that moves its tables (`Samen.Schema.V08`) has run. An app that has the tables from a mount of
  its own says so:

      config :samen_core, Samen.Scopes.Automation, adopted_from: MyApp.Automation, prefixes: [workflow: "abc", reminder: "abd", escalation: "abe", run: "abf", transition: "abg"]

  The engine finds the resources of a listed suite by itself: `workflow_module:` and the other lines of "Mounting" below are for a mount of
  the app's own. A line that names the app's former module means the same resource.

  A mount in an app's own domain, the older form, stays valid and is what the rest of this text describes.

  Ships as a library-authored blueprint (ADR-004): `use`-ing this module inside a
  host's Ash domain materializes the org-scoped `Workflow`, `Reminder`,
  `Escalation`, `Run` and `Transition` resources in the host's namespace, wired to the host's
  `otp_app`/`repo`/`domain`.

  ## What ships

    * `Workflow` (T39) — the E1 rule definition (trigger + conditions + actions)
      with the two-switch kill columns (§8.4) and the AshOban `:schedule_scan`
      trigger (§4.1).
    * `Reminder` (T41) — the E4 first-class reminder (`scheduled -> sent |
      cancelled`), AshOban `:reminder_due` trigger (§6.3).
    * `Escalation` (T41) — the E5 generic escalation primitive (AshStateMachine
      `open -> escalating -> resolved | exhausted | cancelled`), AshOban
      `:escalation_due` trigger (§7.3).
    * `Run` (T42) — the E8 run log (`queued -> running -> succeeded | failed |
      skipped`), written exclusively by the kernel pipeline
      (`Samen.Automation.RunRecord`); read by both the tenant per-workflow run
      list (T118) and the operator health view (T42).
    * `Transition` — the history of the runs, one append-only row for each move
      (ADR-061 §6), written by `Samen.Automation.Advance`.

  ## Mounting (the host side)

      defmodule Demo.AutomationScope do
        use Ash.Domain, validate_config_inclusion?: false

        use Samen.Scopes.Automation,
          otp_app: :demo,
          repo: Demo.Repo,
          namespace: Demo.AutomationScope
      end

  The host must also wire the engine seams + the Oban `:automation` /
  `:automation_timers` queues:

      config :samen_core, Samen.Automation,
        workflow_module: Demo.AutomationScope.Workflow,
        repo: Demo.Repo

      config :samen_core, Samen.Automation.Remind,
        reminder_module: Demo.AutomationScope.Reminder,
        repo: Demo.Repo

      config :samen_core, Samen.Automation.Escalate,
        escalation_module: Demo.AutomationScope.Escalation,
        repo: Demo.Repo

      config :samen_core, Samen.Automation,
        run_module: Demo.AutomationScope.Run,
        transition_module: Demo.AutomationScope.Transition

  The queues and the scans that make schedules, reminders and escalations fall due are
  installed by `Samen.Jobs.install_defaults/1` for every domain in `:host_domains`
  (`Samen.Jobs.Triggers`). Every abbrev is registry-checked (ADR-023) — the macro never
  invents one.
  """

  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Automation.Blueprint,
    resources: [workflow: "awf", reminder: "arm", escalation: "aes", run: "sar", transition: "atr"]

  @doc false
  def default_abbrevs, do: Map.new(__samen_suite__().defaults)

  defmacro __using__(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app) |> Macro.expand(__CALLER__)
    repo = Keyword.fetch!(opts, :repo) |> Macro.expand(__CALLER__)
    namespace = Keyword.fetch!(opts, :namespace) |> Macro.expand(__CALLER__)
    domain = __CALLER__.module

    abbrevs = resolve_abbrevs(Keyword.get(opts, :abbrevs), __CALLER__)

    workflow_mod = Module.concat(namespace, Workflow)
    reminder_mod = Module.concat(namespace, Reminder)
    escalation_mod = Module.concat(namespace, Escalation)
    run_mod = Module.concat(namespace, Run)
    transition_mod = Module.concat(namespace, Transition)

    quote do
      require Samen.Scopes.Automation.Blueprint

      resources do
        resource(unquote(workflow_mod))
        resource(unquote(reminder_mod))
        resource(unquote(escalation_mod))
        resource(unquote(run_mod))
        resource(unquote(transition_mod))
      end

      Samen.Scopes.Automation.Blueprint.define_workflow(
        unquote(workflow_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.workflow)
      )

      Samen.Scopes.Automation.Blueprint.define_reminder(
        unquote(reminder_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.reminder)
      )

      Samen.Scopes.Automation.Blueprint.define_escalation(
        unquote(escalation_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.escalation)
      )

      Samen.Scopes.Automation.Blueprint.define_run(
        unquote(run_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.run)
      )

      Samen.Scopes.Automation.Blueprint.define_transition(
        unquote(transition_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.transition)
      )
    end
  end

  defp resolve_abbrevs(nil, _caller), do: default_abbrevs()

  defp resolve_abbrevs({:%{}, _, pairs}, caller) do
    override =
      Map.new(pairs, fn {k, v} ->
        {Macro.expand(k, caller), Macro.expand(v, caller)}
      end)

    Map.merge(default_abbrevs(), override)
  end

  defp resolve_abbrevs(other, _caller) do
    raise ArgumentError,
          "use Samen.Scopes.Automation, abbrevs: must be a compile-time map literal " <>
            "(%{workflow: \"awf\"}). Got: #{Macro.to_string(other)}"
  end
end
