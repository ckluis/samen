defmodule Samen.AI.Provider do
  @moduledoc """
  The core-defined AI-provider contract (ADR-043 §5.1; D1, T64) — hand-built, NOT
  `ash_ai` (ADR-037 §5.6 REJECT: its dependency shape puts `req_llm` vendor clients into
  core against INV-4, it has no chokepoint concept, and `load:` reaches private
  attributes). `samen_core` defines this behaviour, the `Samen.AI.MaskedPayload` /
  `Samen.AI.Completion` structs, and the honest `Samen.AI.Provider.Fake` test double; it
  references NO vendor module and pulls NO HTTP client. Every vendor SDK/HTTP dependency
  lives in a separate first-party-but-separate adapter package (the reference adapter, on the
  first-party-but-separate delivery/billing adapter layout precedent, §8.1), per INV-4.

  ## Two callbacks, both accepting ONLY the sealed payload (the INV-7 seam)

  Both callbacks take a `Samen.AI.MaskedPayload.t()` as their first argument. This is the
  load-bearing by-construction gate (ADR-043 §3.2): an adapter implementation
  pattern-matches `%Samen.AI.MaskedPayload{} = payload` in its function head, so a raw
  string/map cannot reach it — it refuses by `FunctionClauseError` (the runtime
  clause-refusal posture `Samen.Type.VaultField.dump_to_native/2` ships). `Samen.AI.Chokepoint`
  is the sanctioned mint site; an out-of-chokepoint `MaskedPayload` construction — static
  literal OR dynamic (`struct/2`, `struct!/2`, `Kernel.struct/2`, `apply(Kernel, :struct, ...)`,
  `%{__struct__: ...}`) — is DETECTED by the `Samen.AI.ChokepointAntiBypassProbeTest` AST scan
  (§3.2 single-mint). Elixir does not statically type behaviour-callback arguments, so this is
  a **runtime** clause guarantee plus a **CI-enforced detection** guarantee — not a
  type-impossibility (the honest residual: runtime-computed metaprogramming is beyond static
  AST detection).

  ## Instructions apart from data (ADR-043 §5.1a, 2026-11-13)

  The sealed payload carries, besides the flat `:segments`, an INSTRUCTION channel
  (`:system` — kernel/host-authored text) and a ROLE-STRUCTURED conversation (`:turns` —
  user/assistant turns whose blocks are text, tool calls and tool results). An adapter whose
  vendor has a system parameter and roles SHOULD send `:system` there and `:turns` as the
  conversation, so tenant data and tool results reach the model as data and never merged into
  instruction text. An adapter that ignores both still receives `:segments` exactly as before,
  so the extension is backward compatible. Both fields are minted only by
  `Samen.AI.Chokepoint.seal/3`, through the same allowlist scrub.

  ## The call budget (`config[:call_budget_ms]`, 2026-11-13)

  `Samen.AI.complete/4` may put `:call_budget_ms` (a positive integer) into the config map it
  hands an adapter: the wall-clock time ONE `complete/2` may take, every retry and every wait
  between retries included. An adapter that retries or waits MUST finish — returning its last
  result — within it, and SHOULD cap each attempt's own timeouts to the time left. The agent
  loop sets it below its in-flight watchdog (`Samen.AI.Agent.provider_call_budget_ms/0`), so a
  turn that is still in its provider call is never re-selected by the watchdog and called a
  second time.

  ## The fail-honest contract (ADR-014/024/026 shape, binding — ADR-043 §4)

  An unconfigured adapter (no API key wired) NEVER returns `{:ok, _}` for work it did not
  do — it returns `{:error, :not_configured}`. A capability the adapter genuinely lacks
  (e.g. a provider with no embeddings endpoint) returns `{:error, :not_implemented}`. A
  canned `{:ok, _}` from a keyless adapter is the exact lie the sabotage harness exists to
  catch (CLAUDE.md fail-honest contract; `Samen.Delivery.Smtp` / `Samen.Files.Storage.S3`
  precedents).

  ## Provider resolution (host config — the `Samen.Delivery.Chokepoint.decide/3` mirror)

      config :samen_core, Samen.AI, provider: {MyProvider, %{api_key: "..."}}

  Unwired in `:test` resolves to `Samen.AI.Provider.Fake` (the keyless CI lane, §4);
  unwired in any other env returns `{:error, :not_configured}` (blocked, never faked) —
  see `Samen.AI.provider_for/2`.
  """

  @doc """
  Generate a completion for a sealed payload. Returns `{:ok, %Samen.AI.Completion{}}`
  ONLY when a configured provider genuinely produced output; `{:error, :not_configured}`
  when unconfigured (fail-honest); `{:error, term()}` on a provider-side failure. A failure
  that still spent tokens (a context overflow is a real call) MAY be reported as
  `{:error, term(), usage}`, `usage` a map with `:input_tokens` / `:cached_input_tokens`
  (input served from the prompt cache, issue #74) / `:output_tokens`, and, where the vendor says it,
  `:cache_write_input_tokens`: how many of the `:input_tokens` were written to the prompt cache (leave it
  out when it is not known). The chokepoint normalizes the reason and scrubs the usage to those integers. MUST
  accept ONLY `%Samen.AI.MaskedPayload{}` (§3.2 — refuse anything else by function clause).
  """
  @callback complete(Samen.AI.MaskedPayload.t(), config :: map()) ::
              {:ok, Samen.AI.Completion.t()}
              | {:error, :not_configured | term()}
              | {:error, term(),
                 %{
                   optional(:input_tokens) => non_neg_integer(),
                   optional(:cached_input_tokens) => non_neg_integer(),
                   optional(:output_tokens) => non_neg_integer(),
                   optional(:cache_write_input_tokens) => non_neg_integer()
                 }}

  @doc """
  Embed a sealed payload's input, returning one vector per input segment. Same
  MaskedPayload-only + fail-honest contract as `complete/2`. (The embeddings plane — the
  deterministic CI embedder, pgvector, the embeddable-field allowlist — is T67; a provider
  with no embeddings endpoint returns `{:error, :not_implemented}` honestly.)
  """
  @callback embed(Samen.AI.MaskedPayload.t(), config :: map()) ::
              {:ok, [[float()]]} | {:error, :not_configured | term()}

  @doc """
  OPTIONAL: does this provider produce SIMULATED output (a keyless/deterministic test
  double), rather than a live model result? (ADR-043 §4 keyless posture; T152.)

  A provider that omits this callback is treated as **live** (`false`) — the fail-honest
  default: only a provider that explicitly declares itself simulated is stamped
  `simulated: true`. `Samen.AI.Chokepoint` reads this at the single provider-invocation
  site and stamps `%Samen.AI.Completion{simulated:}` **by construction** — a UI never has
  to parse the legacy `"fake-completion:"` text prefix to know a result is fake.
  `Samen.AI.Provider.Fake` and `Samen.AI.Embedder.Deterministic` return `true`; a live
  reference adapter leaves it unimplemented (⇒ `false`), keeping core vendor-free (INV-4).
  """
  @callback simulated?() :: boolean()

  @doc """
  OPTIONAL: does this provider map `MaskedPayload.tools` onto its vendor's NATIVE tool-use
  channel, and map the vendor's tool calls back into `%Samen.AI.Completion{tool_calls:}`?
  (ADR-043 §5.1a / ADR-047 §5.2, the 2026-11-13 amendment.)

  A provider that omits it is treated as NOT supporting native tools (`false`): the agent
  loop then teaches the bounded `TOOL: {...}` text envelope in its instructions and parses
  it out of `Completion.text`. Declaring `true` is a promise in both directions — the
  definitions are sent as real tool definitions, and the calls come back as `tool_calls`,
  each `%{"id" => id, "name" => name, "args" => map}`.
  """
  @callback native_tools?() :: boolean()

  @optional_callbacks simulated?: 0, native_tools?: 0
end
