defmodule Samen.Scopes.Chat do
  @moduledoc """
  The **Chat** universal scope (ADR-012 §2) — the flagship cross-plane realtime chat model.

  This module is the framework's own domain of the scope, a suite (`Samen.Suite`, ADR-058): it holds
  `Samen.Scopes.Chat.{ChatThread, ChatParticipant, ChatMessage, ChatDisclosureSetting}`, compiled on the app's repo and with the app's table names. They do nothing until the app lists the domain:

      config :samen_core, :host_domains, [MyApp.Records, Samen.Scopes.Chat]

  and the step of the framework schema that moves its tables (`Samen.Schema.V08`) has run. An app that has the tables from a mount of
  its own says so:

      config :samen_core, Samen.Scopes.Chat, adopted_from: MyApp.Chat, prefixes: [chat_thread: "abc", chat_participant: "abd", chat_message: "abe", chat_disclosure_setting: "abf"]

  A mount in an app's own domain, the older form, stays valid and is what the rest of this text describes.

  Ships as a **library-authored blueprint** (ADR-004 shape). The pages, the search and the cards of a chat are `samen_web`'s
  (`Samen.Web.Chat`, `Samen.Scopes.Chat.Search`). `use`-ing this module inside a host's Ash domain expands into
  FOUR host-owned resources in the host's namespace — each a normal `use Samen.Resource` (the
  untouched kernel macro) with the host's `otp_app`, `repo`, and `domain`, so every resource
  inherits the SAME vault routing, PII verifiers, `OrgScope`, `SameOrgFk`, and catalog wiring
  as CRM/Billing/Support. Any vertical that mounts this scope inherits realtime chat + object
  unfurl + the 3-state identity model for free.

  ## The four resources (ADR-012 §2.2)

    * `<Host>.Chat.ChatThread`            — a conversation that may span two planes (no PII).
    * `<Host>.Chat.ChatParticipant`       — 🔒 membership + the cross-plane grant carrier
      (`full_name` vault-routed; `handle` the safe label).
    * `<Host>.Chat.ChatMessage`           — 🔒 a single message (`body` vault-routed, the
      Support.Message shape verbatim; `refs` the parsed object refs).
    * `<Host>.Chat.ChatDisclosureSetting` — Tier-0 per-org identity-disclosure config (no PII).

  ## Mounting the Chat scope (the host side)

      defmodule Driftwood.Chat do
        use Ash.Domain, validate_config_inclusion?: false

        use Samen.Scopes.Chat,
          otp_app: :driftwood,
          repo: Driftwood.Repo,
          namespace: Driftwood.Chat,
          abbrevs: %{thread: "dct", participant: "dcp", message: "dcm", disclosure_setting: "dcd"}
      end

  ## Abbrevs (permanent, registry-checked)

  Each resource carries a permanent 3-letter abbrev, reserved in
  `samen_core/priv/abbrev_registry.json` under the HOST module name. The framework defaults
  (`cth`/`chp`/`cmg`/`cds`, ADR-012 §11) are provided for the canonical mount; each host passes
  its own prefixed set (driftwood `dct/dcp/dcm/dcd`; the samen_web test host `wct/wcp/wcm/wcd`).
  The macro does NOT invent abbrevs.

  ## Soft-delete adoption (ADR-040 §5.9, T37e)

  `thread` is `archivable: true` and the cascade PARENT of `thread ▸cascade participant
  ▸cascade message` (§5.4): archiving a thread cascades to archive its participants and
  messages at the same instant; restoring the thread restores exactly the matched members.
  `participant`/`message` are ALSO `archivable: true` (substrate only — the cascade needs
  something to set/match/restore) but policy-locked against actor-driven independent
  archive/restore (§5.4 ¶ footnote — see `Samen.Scopes.Chat.Blueprint` moduledoc).
  `disclosure_setting` stays excluded (a live per-org config row — delete is delete).
  """

  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Chat.Blueprint,
    resources: [chat_thread: "cth", chat_participant: "chp", chat_message: "cmg", chat_disclosure_setting: "cds"]

  @doc false
  def default_abbrevs, do: Map.new(__samen_suite__().defaults)

  # what `abbrevs:` of a mount calls them
  @mount_abbrevs %{thread: "cth", participant: "chp", message: "cmg", disclosure_setting: "cds"}

  defmacro __using__(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app) |> Macro.expand(__CALLER__)
    repo = Keyword.fetch!(opts, :repo) |> Macro.expand(__CALLER__)
    namespace = Keyword.fetch!(opts, :namespace) |> Macro.expand(__CALLER__)
    domain = __CALLER__.module

    abbrevs = resolve_abbrevs(Keyword.get(opts, :abbrevs), __CALLER__)

    thread_mod = Module.concat(namespace, ChatThread)
    participant_mod = Module.concat(namespace, ChatParticipant)
    message_mod = Module.concat(namespace, ChatMessage)
    disclosure_mod = Module.concat(namespace, ChatDisclosureSetting)
    # The thread's archival signals (issue #96 D3), one module per mount.
    thread_signals = Module.concat(thread_mod, Archival)

    quote do
      require Samen.Scopes.Chat.Blueprint

      resources do
        resource(unquote(thread_mod))
        resource(unquote(participant_mod))
        resource(unquote(message_mod))
        resource(unquote(disclosure_mod))
      end

      defmodule unquote(thread_signals) do
        @moduledoc "The thread's `:archived`/`:restored` signals — `Samen.Archival.Signals`."
        use Samen.Archival.Signals
      end

      Samen.Scopes.Chat.Blueprint.define_chat_thread(
        unquote(thread_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.thread),
        unquote(participant_mod),
        unquote(message_mod),
        unquote(thread_signals)
      )

      Samen.Scopes.Chat.Blueprint.define_chat_participant(
        unquote(participant_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.participant),
        unquote(thread_mod)
      )

      Samen.Scopes.Chat.Blueprint.define_chat_message(
        unquote(message_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.message),
        unquote(thread_mod),
        unquote(participant_mod)
      )

      Samen.Scopes.Chat.Blueprint.define_chat_disclosure_setting(
        unquote(disclosure_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.disclosure_setting)
      )
    end
  end

  # Resolve the abbrev override (an AST map literal or nil) to a plain %{atom => string} map,
  # merged over the defaults. Fail closed if a caller passes a non-map or a non-string abbrev.
  defp resolve_abbrevs(nil, _caller), do: @mount_abbrevs

  defp resolve_abbrevs({:%{}, _, pairs}, caller) do
    override =
      Map.new(pairs, fn {k, v} ->
        {Macro.expand(k, caller), Macro.expand(v, caller)}
      end)

    Map.merge(@mount_abbrevs, override)
  end

  defp resolve_abbrevs(other, _caller) do
    raise ArgumentError,
          "use Samen.Scopes.Chat, abbrevs: must be a compile-time map literal " <>
            "(%{thread: \"cth\", ...}). Got: #{Macro.to_string(other)}"
  end
end
