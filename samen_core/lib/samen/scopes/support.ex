defmodule Samen.Scopes.Support do
  @moduledoc """
  The **Support** universal scope (T3.6; doc §"The inherited 80%" scope table:
  `ticket · conversation · message🔒 · agent🔒 · sla · macro · csat`), plus the
  I6 (T79) `csat_survey_token` resource that closes the CSAT request→response
  loop (not in the original doc scope table — an infrastructure resource, no
  PII, see its own moduledoc).

  This module is the framework's own domain of the scope, a suite (`Samen.Suite`, ADR-058): it holds the eight resources
  `Samen.Scopes.Support.{Sla, Ticket, Conversation, Agent, Message, Macro, Csat, CsatSurveyToken}`, compiled on the app's repo and
  with the app's table names. They do nothing until the app lists the domain:

      config :samen_core, :host_domains, [MyApp.Crm, Samen.Scopes.Support]

  and step 5 of the framework schema (`Samen.Schema.V05`) has moved its tables. Step 15 (`Samen.Schema.V15`) adds two:
  `Samen.Scopes.Support.AccountNote`, what the operator organisation writes down about an account it serves (`Samen.Web.Operator.AccountActions`), and
  `Samen.Scopes.Support.Feedback`, what people of an organisation say about the app (`Samen.Web.Feedback`). Both go on while Support is switched off.

  ## Whose rows

  `org_id` says whose desk a row is on. An organisation answers its own customers here; what it files with the app's own company is on
  the desk of the operator organisation (`config :my_app, :operator_org_id`), and the ticket's `custom` says which organisation and
  which person asked. An organisation reads its own rows only (`Samen.Policy.OrgScope`), so never the operator's, also not the tickets
  it filed itself.

  An app that mounted the scope twice, for its organisations and for its operator, names both sets in the map. The rows of the second
  move into the first (`Samen.Schema.SuiteMerge`):

      config :samen_core, Samen.Scopes.Support,
        adopted_from: MyApp.Support,
        prefixes: [ticket: "mtk", conversation: "mtc", ...],
        merged_from: MyApp.Operator,
        merged_prefixes: [ticket: "mok", conversation: "moc", ...]

  ## PII — message🔒 and agent🔒

  Two resources carry 🔒 PII:

  - `message🔒` — `body` → vault `:pii_body` (scalar; column `pii_<abbrev>_body`).
    Free-text conversation content. See the blueprint moduledoc for the
    free-text-vs-composite tension documentation.

  - `agent🔒` — `full_name` → vault `:pii_name` (composite, no `pii_` prefix);
    `email` → vault `:pii_email` (scalar; column `pii_<abbrev>_email`).

  All other resources carry only opaque IDs, bounded enums, and numbers — no subject
  identity data.

  ## SLA breach detection — Oban cron

  The scope ships a dedicated Oban worker (`Samen.Scopes.Support.SlaBreachWorker`)
  that runs every minute (`:maintenance` queue, concurrency 1). Each tick scans
  `ticket` for rows where `sla_breach_at <= now()` and `breached == false`,
  marks them breached, and emits a `support.ticket.breached` `aud_event`.

  Add it to the cron of the app's Oban config; the default list does not have it:

      {Oban.Plugins.Cron,
        crontab: Samen.Jobs.default_crontab() ++ [{"* * * * *", Samen.Scopes.Support.SlaBreachWorker}]}

  An app that lists the suite configures nothing else: one run looks at the tickets of every organisation, the operator's too.

  ## Tier-0 config rows

  - `Sla` — per-org SLA policies (first-response / resolution targets in minutes per
    priority). Tenants configure their SLA promise without forking the product.
  - `Macro` — per-org reusable canned responses. Agents use macros to reply
    quickly to common ticket types.

  ## Mounting Support in a host's own domain (the older form)

  The older form stays valid: `use`-ing this module inside a host's Ash domain expands the same **library-authored blueprint**
  (ADR-004) into eight host-owned resources in the host's namespace, each a normal `use Samen.Resource` with the host's `otp_app`,
  `repo`, and `domain`.

      defmodule MyApp.Support do
        use Ash.Domain, validate_config_inclusion?: false

        use Samen.Scopes.Support,
          otp_app: :my_app,
          repo: MyApp.Repo,
          namespace: MyApp.Support
      end

  This defines, in the host's namespace:

    * `MyApp.Support.Ticket`       — the top-level ticket (SLA deadline, priority, status)
    * `MyApp.Support.Conversation` — a message thread on a ticket
    * `MyApp.Support.Message`      — 🔒 (body vault-routed; free-text)
    * `MyApp.Support.Agent`        — 🔒 (full_name/email vault-routed)
    * `MyApp.Support.Sla`          — Tier-0: SLA policies per org
    * `MyApp.Support.Macro`        — Tier-0: canned responses per org
    * `MyApp.Support.Csat`         — customer satisfaction response
    * `MyApp.Support.CsatSurveyToken` — I6 (T79): single-use survey link

  ## Abbrevs (permanent, registry-checked)

  Each resource carries a permanent 3-letter abbrev. These are the framework's own (`priv/samen/reserved_abbrevs.json`), which a new
  app uses: `Ticket` `stk`, `Conversation` `scv`, `Message` `smg`, `Agent` `sag`, `Sla` `ssl`, `Macro` `smc`, `Csat` `scs`,
  `CsatSurveyToken` `dsc`. A host's own mount passes `abbrevs:`, each reserved in the registry for the host's module.
  """

  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Support.Blueprint,
    # a table comes after those it refers to: the way back drops them in reverse
    resources: [
      sla: "ssl",
      ticket: "stk",
      conversation: "scv",
      agent: "sag",
      message: "smg",
      macro: "smc",
      csat: "scs",
      # the single-use link of the survey that a resolved ticket sends
      csat_survey_token: "dsc"
    ],
    # step 15 brings them: a mount in a domain of the app does not have them
    added: [account_note: "qar", feedback: "qas"]

  @doc false
  def default_abbrevs, do: Map.new(__samen_suite__().defaults ++ __samen_suite__().added_defaults)

  defmacro __using__(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app) |> Macro.expand(__CALLER__)
    repo = Keyword.fetch!(opts, :repo) |> Macro.expand(__CALLER__)
    namespace = Keyword.fetch!(opts, :namespace) |> Macro.expand(__CALLER__)
    domain = __CALLER__.module

    # Resolve abbrevs to a plain %{atom => string} map AT EXPANSION TIME so each
    # blueprint call receives a LITERAL abbrev string (the base macro validates abbrevs
    # caller-side and requires a compile-time literal — do NOT pass an `abbrevs.foo` AST
    # expression into the blueprint).
    abbrevs = resolve_abbrevs(Keyword.get(opts, :abbrevs), __CALLER__)

    ticket_mod = Module.concat(namespace, Ticket)
    conversation_mod = Module.concat(namespace, Conversation)
    message_mod = Module.concat(namespace, Message)
    agent_mod = Module.concat(namespace, Agent)
    sla_mod = Module.concat(namespace, Sla)
    macro_mod = Module.concat(namespace, Macro)
    csat_mod = Module.concat(namespace, Csat)
    csat_survey_token_mod = Module.concat(namespace, CsatSurveyToken)

    quote do
      require Samen.Scopes.Support.Blueprint

      # Register the eight Support resources in the host domain (I6/T79 added
      # `csat_survey_token` — the CSAT request→response loop's single-use link).
      resources do
        resource(unquote(ticket_mod))
        resource(unquote(conversation_mod))
        resource(unquote(message_mod))
        resource(unquote(agent_mod))
        resource(unquote(sla_mod))
        resource(unquote(macro_mod))
        resource(unquote(csat_mod))
        resource(unquote(csat_survey_token_mod))
      end

      # Materialize resource modules in the host namespace. Each is a normal Samen
      # resource; the blueprint threads the host's otp_app/repo/domain and the
      # resource's literal, registry-checked abbrev.
      Samen.Scopes.Support.Blueprint.define_sla(
        unquote(sla_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.sla)
      )

      Samen.Scopes.Support.Blueprint.define_ticket(
        unquote(ticket_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.ticket),
        unquote(sla_mod),
        unquote(conversation_mod),
        unquote(csat_survey_token_mod),
        unquote(csat_mod)
      )

      Samen.Scopes.Support.Blueprint.define_conversation(
        unquote(conversation_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.conversation),
        unquote(ticket_mod),
        unquote(message_mod)
      )

      Samen.Scopes.Support.Blueprint.define_agent(
        unquote(agent_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.agent)
      )

      Samen.Scopes.Support.Blueprint.define_message(
        unquote(message_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.message),
        unquote(conversation_mod),
        unquote(agent_mod)
      )

      Samen.Scopes.Support.Blueprint.define_macro(
        unquote(macro_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.macro)
      )

      Samen.Scopes.Support.Blueprint.define_csat(
        unquote(csat_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.csat),
        unquote(ticket_mod),
        unquote(agent_mod)
      )

      Samen.Scopes.Support.Blueprint.define_csat_survey_token(
        unquote(csat_survey_token_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.csat_survey_token),
        unquote(ticket_mod),
        unquote(agent_mod)
      )
    end
  end

  # Resolve the abbrev override (an AST map literal or nil) to a plain
  # %{atom => string} map, merged over the defaults. Fail closed if a caller passes
  # a non-map or a non-string abbrev.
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
          "use Samen.Scopes.Support, abbrevs: must be a compile-time map literal " <>
            "(%{ticket: \"stk\", ...}). Got: #{Macro.to_string(other)}"
  end
end
