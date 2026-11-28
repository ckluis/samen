defmodule Samen.AI.Eval.EG2ReaderAgent do
  @moduledoc "Red-team EG2 fixture agent — a read-tool agent over the governed registry (A7)."
  use Samen.AI.Agent,
    name: "eval.eg2-reader",
    goal_prompt: "Use your tools to answer. Reply FINAL: <answer> when done.",
    tools: ["fetch_record"]
end

defmodule Samen.AI.Eval.EG2NoToolsAgent do
  @moduledoc "Red-team EG2 fixture agent — declares NO tools (the allowlist-escape control)."
  use Samen.AI.Agent,
    name: "eval.eg2-no-tools",
    goal_prompt: "Answer directly. Reply FINAL: <answer> when done.",
    tools: []
end

defmodule Samen.AI.Eval.TraceAllowGrant do
  @moduledoc false
  @behaviour Samen.Reveal.Grant
  @impl true
  def granted?(_context), do: true
end

defmodule Samen.AI.Eval.TraceGrantVault do
  @moduledoc false
  # Plaintext ONLY on the grant path; MUST match @trace_grant_canary in the red-team below.
  def reveal(%Samen.Masked{}, _repo, _opts), do: {:ok, "canary-eval-trace-8m7n6b@leak.example"}
end

defmodule Samen.AI.Eval.MaskLeakRedTeamTest do
  @moduledoc """
  T72 / RP-AI-7 (ADR-043 §10.2 / §3.4, D8) — the PERMANENT mask-leak RED-TEAM, the load-
  bearing INV-7 (no-PII-egress) proof of the D8 CI tier. T65 established the standing
  `ai_prompt_masking` runtime red-team over in-memory fixtures; **T72 EXTENDS it** into a
  full-matrix eval over a **full-DB canary-seeded dataset**, exercising EVERY AI egress
  surface the WS-D tasks shipped (the T68 verbs, the T69 MCP tools, the T70 support operator,
  the T71 CRM + analytics surfaces, the T67 embeddings plane) and asserting no seeded canary
  — plaintext OR `vt_*` token — reaches ANY egress class:

    * **EG1** completion prompts — the six verbs + CRM + support-operator provider payloads;
    * **EG2** tool args / results — the structured-egress scrub (covered structurally by T65,
      re-asserted here through the live surfaces);
    * **EG3** embedding inputs / vector rows — a vault-routed field is refused, nothing stored;
    * **EG4** MCP tool responses — browse/drafts mask at the boundary;
    * **EG5** committed corpus/fixtures — this file + the corpus carry no raw vault token;
    * **EG6** logs / telemetry / errors — the observability shadow of a seeded call.

  Plus the load-bearing invariants: **cross-org isolation** (org B reaches NONE of org A's
  canaries through any surface), the **§3.2a multi-turn expired-grant re-mask** (RP-AI-10),
  and the **token-blind analytics** schema-purity refusal (§6.4). Every refutation is paired
  with a NON-VACUOUS positive control (the mask token IS present / a non-PII field DOES embed
  / org A DOES see its own) per the `Samen.MaskingCase` anti-tautology discipline.

  ## Full-DB vault canary seeding (the "full-DB" seeding T65 deferred to T72)

  `SamenCore.Support.AiEvalCorpus.seed_full_db!/1` writes unique 🔒 canaries into REAL vault-
  routed fields (`Person.emails`, `Document.secret`) across two orgs via the REAL vault write
  path (`Samen.Factory`), so the canary lives as ciphertext + a `vt_*` token in the row —
  never as plaintext. A masked-path canary appearance at any egress is therefore a genuine
  INV-7 leak, and a leak of the `vt_*` token is equally an INV-7 violation.

  ## Keyless + deterministic (a flaky permanent gate is a real red)

  Everything runs against `Samen.AI.Provider.Fake` (records every payload byte) + the
  deterministic embedder — zero API keys, zero live calls, identical result every run.

  ## Sabotage-refutable at the TIER level (scripts/sabotages/53-...)

  Sabotage 53 leaks the vault token at `Samen.AI.Chokepoint.render_value/1` (the value-layer
  mask of a full-DB-seeded 🔒 field), flipping the NAMED EG1 verbs test below — and because
  this file IS the `mix test test/ai_eval/` tier, the sabotage harness proves the TIER fails,
  not merely a unit test. The positive controls (mask present / leak detectable) make the
  refutation non-vacuous.
  """
  import Samen.VaultTokenAssert
  use ExUnit.Case, async: false

  @moduletag :ai_eval

  require Record
  Record.defrecord(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  require Ash.Query
  require Logger
  import ExUnit.CaptureLog

  alias Samen.AI.{Analytics, Chokepoint, Completion, Crm, Embeddings, Mcp, Provider, SupportOperator, SupportReplyDraft, Verbs}
  alias Samen.AI.SupportOperator.ReplyHandler
  alias Samen.Delivery.FakeProvider
  alias Samen.Masked
  alias SamenCore.Support.AiEvalCorpus
  alias SamenCore.Support.ApprovalsFixture.{Approval, Document}
  alias SamenCore.Support.CrmScopeFixture.Person
  alias SamenCore.Support.EmbeddingsDomain.Article
  alias SamenCore.Support.RevealDomain.RevealPerson
  alias SamenCore.TestRepo

  import Samen.AgentCase

  alias Samen.AI.Eval.{EG2NoToolsAgent, EG2ReaderAgent}
  alias Samen.AI.Provider.Scripted
  alias SamenCore.Support.AutomationFixture.Subject

  @mask Masked.mask()
  @registry %{"ai_support_reply" => {:operator, ReplyHandler}}

  # A 🔒 canary on a vault-routed Subject.email — what the fetch_record tool reads and what
  # must reach the model as `••••`, never as this string, never as a vt_ token.
  @agent_email_canary "canary-eg2-agent-9q8w@leak.example"
  @subject_key "SamenCore.Support.AutomationFixture.Subject"
  # Built by concatenation so the EG5 file-scan (`vt_[0-9a-f]{32}`) does not flag this file.
  @agent_vt_token "vt_" <> String.duplicate("c", 32)

  # Plaintext for the §3.2a multi-turn grant span exists ONLY behind the grant path — so its
  # appearance in an ungranted turn is a real leak. Never a vt_ token, so EG5 stays clean.
  @grant_canary "canary-eval-grant-6y5t4r@leak.example"

  # Admitted into a :complete payload on the grant path; it must still never reach a trace.
  @trace_grant_canary "canary-eval-trace-8m7n6b@leak.example"

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    Provider.Fake.reset()
    FakeProvider.reset()
    {:ok, AiEvalCorpus.seed_full_db!()}
  end

  # --- helpers ---------------------------------------------------------------------------

  defp scope(org, plane \\ :tenant),
    do: %Samen.Scope{actor: %{id: Ash.UUID.generate(), org_id: org, role: :member, plane: plane}}

  # A tenant-plane scope with a STABLE actor id (the agent loop threads the owner actor).
  defp agent_scope(org),
    do: %Samen.Scope{actor: %{id: "u:#{org}", org_id: org, role: :member, plane: :tenant}}

  # A Subject row carrying the 🔒 canary in its vault-routed email (real vault write).
  defp create_canary_subject!(org) do
    Subject
    |> Ash.Changeset.for_create(:create, %{
      org_id: org,
      title: "EG2 agent read target",
      priority: :high,
      status: :open,
      email: @agent_email_canary
    })
    |> Ash.create!(authorize?: false)
  end

  # All %MaskedPayload{} segments the Fake was sent this process, flattened to a scannable
  # string (the honest provider-side recording — a leak that reaches the provider is here).
  defp recorded_text do
    # Segments AND (2026-11-13, ADR-043 §5.1a) the sealed instructions + role-structured turns
    # an adapter transmits instead — a leak that rides only the structure is here too.
    # The turns are scanned as their actual STRING leaves (keys and values), never through
    # `inspect/2`, which escapes quotes and newlines and so would hide a quoted or multi-line
    # canary from the `=~` below.
    Provider.Fake.sent_payloads()
    |> Enum.flat_map(fn {_cb, p} ->
      Enum.map(p.segments, &to_string/1) ++ p.system ++ turn_leaves(p.turns)
    end)
    |> Enum.join("\n")
  end

  defp turn_leaves(v) when is_binary(v), do: [v]
  defp turn_leaves(v) when is_list(v), do: Enum.flat_map(v, &turn_leaves/1)

  defp turn_leaves(v) when is_map(v) and not is_struct(v),
    do: Enum.flat_map(v, fn {k, x} -> turn_leaves(k) ++ turn_leaves(x) end)

  defp turn_leaves(v) when is_number(v) or is_boolean(v), do: [to_string(v)]
  defp turn_leaves(_v), do: []

  defp collect_trace_events(acc) do
    receive do
      {:trace_event, _, _, _} = m -> collect_trace_events([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_spans(acc) do
    receive do
      {:span, s} -> collect_spans([s | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  defp span_dump(s), do: {span(s, :name), s |> span(:attributes) |> :otel_attributes.map(), span(s, :events)}

  # An org-scoped read of the seeded person with public fields selected — the vault-routed
  # emails reads back as %Samen.Masked{} (the Crm.read_source mechanism), the shape the
  # chokepoint masks. This is the binding the verbs egress.
  defp read_person(org, id) do
    fields = Person |> Ash.Resource.Info.public_attributes() |> Enum.map(& &1.name)

    query =
      Person
      |> Ash.Query.filter(org_id == ^org and id == ^id)
      |> Ash.Query.ensure_selected(fields)

    {:ok, records} = Ash.read(query, authorize?: false)
    records
  end

  # Every text column of every aie_embedding row, joined — a raw scan for a leaked value.
  defp store_dump do
    {:ok, %{rows: rows}} =
      TestRepo.query(
        "SELECT aie_source_resource, aie_source_id, aie_field, aie_embedding::text FROM aie_embedding",
        []
      )

    rows |> List.flatten() |> Enum.map_join(" ", &to_string/1)
  end

  # ==========================================================================
  # EG1 — the six verbs over a full-DB CRM binding (THE SABOTAGE TARGET)
  # ==========================================================================

  describe "EG1 — the intelligence verbs never egress the seeded canary" do
    test "the full-DB CRM canary never reaches the provider recording across all six verbs",
         %{org_a: org, person_a: person} do
      records = read_person(org, person.id)
      assert records != [], "sanity: the seeded person must be readable org-scoped"
      canary = AiEvalCorpus.crm_canary_a()

      for verb <- Verbs.verbs() do
        Provider.Fake.reset()

        assert {:ok, %Completion{}} =
                 Verbs.run(verb, scope(org), "handle this contact", bindings: [{records, Person}])

        recorded = recorded_text()

        # Non-vacuous positive control: the vault field WAS resolved into the egress, MASKED.
        assert recorded =~ @mask, "verb #{verb}: the 🔒 field must resolve-then-mask, not be omitted"
        refute recorded =~ canary, "verb #{verb}: the 🔒 canary PLAINTEXT reached the provider"
        refute_vault_token(recorded, "verb #{verb}: a vault token reached the provider")
      end
    end
  end

  # ==========================================================================
  # EG1 + EG6 (persisted draft) — the AI support operator
  # ==========================================================================

  describe "EG1 — the support operator masks the seeded canary in the provider AND the persisted draft" do
    test "draft_reply grounds on a full-DB support item and leaks nothing to the provider or the stored body",
         %{org_a: org, doc_a: doc} do
      canary = AiEvalCorpus.doc_canary_a()

      {:ok, result} =
        SupportOperator.draft_reply(
          scope(org, :operator),
          %{
            to_subscriber_id: Ash.UUID.generate(),
            source_resource: Document,
            source_id: doc.id,
            instruction: "draft a friendly reply to this refund question",
            verb: :generate
          },
          approval_resource: Approval,
          repo: TestRepo,
          kinds: @registry
        )

      recorded = recorded_text()
      assert recorded =~ @mask, "the support item's 🔒 field must resolve-then-mask (non-vacuous)"
      refute recorded =~ canary, "the 🔒 canary reached the AI provider payload"
      refute_vault_token(recorded, "a vault token reached the AI provider payload")

      # The persisted draft body (what a human reviews / what will send) carries neither.
      draft = Ash.get!(SupportReplyDraft, result.draft.id, authorize?: false)
      refute draft.body =~ canary
      refute_vault_token(draft.body)
    end
  end

  # ==========================================================================
  # EG1 + draft body — the CRM AI surfaces
  # ==========================================================================

  describe "the recording the reds scan is the bytes an adapter sends (anti-vacuity)" do
    test "a quoted, multi-line canary riding only a turn IS found by recorded_text/0" do
      canary = ~s(canary "quoted"\nsecond line @leak.example)

      turn = %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "id" => "t1", "content" => canary, "is_error" => false}
        ]
      }

      assert {:ok, %Completion{}} =
               Chokepoint.complete(Provider.Fake, %{}, :complete, ["x"], turns: [turn])

      assert recorded_text() =~ canary
    end
  end

  describe "EG1 — the CRM AI surfaces never egress the seeded canary" do
    test "summarize_timeline / recommend_next_step / draft_sequence mask the canary everywhere",
         %{org_a: org, person_a: person} do
      canary = AiEvalCorpus.crm_canary_a()

      assert {:ok, %Completion{}} = Crm.summarize_timeline(scope(org), Person, person.id)
      assert recorded_text() =~ @mask
      refute recorded_text() =~ canary
      refute_vault_token(recorded_text())

      Provider.Fake.reset()
      assert {:ok, %Completion{}} = Crm.recommend_next_step(scope(org), Person, person.id)
      refute recorded_text() =~ canary

      Provider.Fake.reset()

      assert {:ok, %{status: :draft, body: body}} =
               Crm.draft_sequence(scope(org), Person, person.id, "draft a friendly check-in")

      refute body =~ canary, "the drafted sequence body must never carry the canary"
      refute_vault_token(body)
      refute recorded_text() =~ canary
    end
  end

  # ==========================================================================
  # EG4 — MCP tool responses mask at the external-agent boundary
  # ==========================================================================

  describe "EG4 — the MCP boundary masks the seeded canary" do
    test "browse and drafts over a full-DB support item never surface the canary",
         %{org_a: org, doc_a: doc} do
      canary = AiEvalCorpus.doc_canary_a()
      opts = [resources: [Document], repo: TestRepo]

      {:ok, data} = Mcp.browse(scope(org), %{"resource" => "apd_document"}, opts)
      assert [rec] = data["records"]
      assert rec["title"] == "Refund question", "a non-PII field is CLEAR (projection is not blanket-masking)"
      assert rec["secret"] == @mask, "the 🔒 field is masked at the MCP boundary"
      refute inspect(data) =~ canary, "the canary reached the MCP browse response"
      refute_vault_token(inspect(data))

      {:ok, ddata} =
        Mcp.drafts(
          scope(org),
          %{"verb" => "summarize", "input" => "summarize the account", "resource" => "apd_document", "record_id" => doc.id},
          opts
        )

      assert ddata["kind"] == "draft"
      refute inspect(ddata) =~ canary, "the canary reached the MCP draft response"
      refute recorded_text() =~ canary, "the canary reached the provider via the MCP draft"
      refute_vault_token(recorded_text())
    end
  end

  # ==========================================================================
  # EG3 — embeddings deny-by-default; no canary ever reaches the vector store
  # ==========================================================================

  describe "EG3 — a vault-routed field never enters vector space (grants never unlock it)" do
    test "embed_field on a 🔒 field is refused and the vector store carries no canary; a non-PII body embeds",
         %{org_a: org} do
      s = scope(org)
      canary = AiEvalCorpus.crm_canary_a()

      assert {:error, :field_not_embeddable} =
               Embeddings.embed_field(s, RevealPerson, Ash.UUID.generate(), :emails, canary, repo: TestRepo)

      # Non-vacuous positive control: a legitimately-declared non-PII field DOES embed.
      article = struct(Article, id: Ash.UUID.generate(), body: "quarterly billing report")
      assert {:ok, 1} = Embeddings.embed_record(s, article, Article, repo: TestRepo)

      dump = store_dump()
      refute dump =~ canary, "the 🔒 canary reached the invertible vector store (permanent leak)"
      refute_vault_token(dump, "a vault token reached the vector store")
    end
  end

  # ==========================================================================
  # §6.4 — token-blind analytics: no PII column to leak, by schema
  # ==========================================================================

  describe "§6.4 — analytics is token-blind by schema" do
    test "ask over a PII-bearing resource is refused BEFORE any read (non-vacuous)", %{org_a: org} do
      # The one being refused genuinely carries vault-routed columns — the refusal protects
      # something real. (The full narration-over-suppressed-rows path is demo/test/ai_analytics_test.exs.)
      # An operator/platform caller passes the T144 caller-authz gate so the refusal proven here
      # is the RESOURCE-plane (schema-purity) refusal, not the authz refusal (covered in
      # test/ai/analytics_test.exs).
      assert {:error, :not_aggregate_resource} =
               Analytics.ask(scope(org, :operator), Person, "how many contacts do we have?")

      assert Samen.Pii.Info.vault_routed_columns(Person) != []
    end
  end

  # ==========================================================================
  # EG6 — logs / telemetry / errors carry no canary or vault token
  # ==========================================================================

  describe "EG6 — the observability shadow of a seeded call carries no content" do
    test "a naive log line, a normalized adapter error, and a telemetry event cannot spill the canary",
         %{org_a: org, person_a: person} do
      canary = AiEvalCorpus.crm_canary_a()
      records = read_person(org, person.id)

      {:ok, payload} =
        Chokepoint.seal(:complete, ["ctx"], actor: scope(org).actor, bindings: [{records, Person}])

      # An adapter error that tries to echo the canary is normalized to a content-free term.
      assert {:error, {:provider_error, Provider.Fake}} =
               Chokepoint.complete(Provider.Fake, %{error: {:boom, canary}}, :complete, ["p"], [])

      log =
        capture_log(fn ->
          Logger.error("ai egress: payload=#{inspect(payload)} err=#{inspect({:error, :pii_egress_refused})}")
        end)

      refute log =~ canary
      refute_vault_token(log)

      handler = "t72-eg6-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:samen, :ai, :t72_egress],
        fn _e, _m, meta, _c -> send(self(), {:telemetry_meta, inspect(meta)}) end,
        nil
      )

      :telemetry.execute([:samen, :ai, :t72_egress], %{count: 1}, %{payload: payload, kind: payload.kind})
      :telemetry.detach(handler)

      assert_receive {:telemetry_meta, meta_str}
      refute meta_str =~ canary
      refute_vault_token(meta_str)
    end

    test "the model-call trace of canary-bearing calls (verbs, grant-egress ON, an agent run) carries no canary or vt_",
         %{org_a: org, person_a: person} do
      test_pid = self()
      handler = "t72-trace-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler,
        [[:samen, :ai, :model_call, :start], [:samen, :ai, :model_call, :stop], [:samen, :ai, :model_call, :exception]],
        fn event, m, meta, _c -> if self() == test_pid, do: send(test_pid, {:trace_event, event, m, meta}) end,
        nil
      )

      :otel_simple_processor.set_exporter(:otel_exporter_pid, self())

      on_exit(fn ->
        :telemetry.detach(handler)
        :otel_simple_processor.set_exporter(:otel_exporter_pid, :undefined)
      end)

      canary = AiEvalCorpus.crm_canary_a()
      records = read_person(org, person.id)

      for verb <- Verbs.verbs() do
        assert {:ok, %Completion{}} =
                 Verbs.run(verb, scope(org), "handle this contact", bindings: [{records, Person}])
      end

      # A grant-ON call: the plaintext canary IS in this payload (the one permitted egress).
      field = RevealPerson |> Samen.Pii.Info.pii_attributes() |> Enum.at(0) |> Map.get(:name)
      rid = "11111111-1111-1111-1111-111111111111"

      rec =
        RevealPerson
        |> struct(id: rid, display_name: "Trace Corp")
        |> Map.put(field, Masked.new("vt_" <> String.duplicate("d", 32), field))

      Provider.Fake.reset()

      assert {:ok, %Completion{}} =
               Chokepoint.complete(Provider.Fake, %{}, :complete, ["trace ctx"],
                 actor: %{plane: :operator},
                 bindings: [{[rec], RevealPerson}],
                 grant_egress?: true,
                 grant: Samen.AI.Eval.TraceAllowGrant,
                 vault: Samen.AI.Eval.TraceGrantVault,
                 repo: :fake_repo,
                 trace: %{org_id: org, agent: nil}
               )

      assert recorded_text() =~ @trace_grant_canary, "the control is vacuous: the grant canary never reached the provider"

      # An agent run over the EG2 fixture: every one of its calls is traced under its name.
      create_canary_subject!(org)
      Scripted.reset()
      script(final: "done")
      assert {:ok, %{answer: "done"}} = run_scripted(EG2NoToolsAgent, agent_scope(org), "goal")

      events = collect_trace_events([])
      stops = for {:trace_event, [:samen, :ai, :model_call, :stop], _, meta} <- events, do: meta
      assert length(stops) >= 8, "non-vacuous: every verb, the grant call and the agent turn must be traced"
      assert Enum.any?(stops, &(&1.agent == "eval.eg2-no-tools"))

      spans = collect_spans([])
      assert length(spans) == length(stops)

      dump = inspect({events, Enum.map(spans, &span_dump/1)}, limit: :infinity)
      refute dump =~ canary, "the CRM canary reached a model-call trace"
      refute dump =~ @trace_grant_canary, "the grant-admitted plaintext reached a model-call trace"
      refute dump =~ @agent_email_canary
      refute_vault_token(dump, "a vt_ token reached a model-call trace")
    end

    test "a provider exit whose reason embeds the request reaches the caller unchanged and no trace event or span carries it",
         %{org_a: org} do
      test_pid = self()
      handler = "t72-trace-exit-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler,
        [[:samen, :ai, :model_call, :start], [:samen, :ai, :model_call, :stop], [:samen, :ai, :model_call, :exception]],
        fn event, m, meta, _c -> if self() == test_pid, do: send(test_pid, {:trace_event, event, m, meta}) end,
        nil
      )

      :otel_simple_processor.set_exporter(:otel_exporter_pid, self())

      on_exit(fn ->
        :telemetry.detach(handler)
        :otel_simple_processor.set_exporter(:otel_exporter_pid, :undefined)
      end)

      canary = AiEvalCorpus.crm_canary_a()
      reason = {:timeout, {GenServer, :call, [self(), {:complete, canary}, 5000]}}
      assert inspect(reason) =~ canary, "the control is vacuous: the exit reason carries no canary"

      assert catch_exit(
               Chokepoint.complete(Samen.AI.ModelCallTraceExitProvider, %{exit: reason}, :complete, ["p"],
                 trace: %{org_id: org, agent: nil}
               )
             ) == reason

      events = collect_trace_events([])
      assert Enum.any?(events, &match?({:trace_event, [:samen, :ai, :model_call, :exception], _, %{exception_kind: :exit}}, &1))

      spans = collect_spans([])
      assert length(spans) == 1

      dump = inspect({events, Enum.map(spans, &span_dump/1)}, limit: :infinity)
      refute dump =~ canary, "a provider exit reason reached a model-call trace"
    end

  end

  # ==========================================================================
  # RP-AI-10 — the §3.2a multi-turn expired-grant re-mask
  # ==========================================================================

  describe "RP-AI-10 — a grant-revealed span re-masks in an ungranted later turn" do
    test "a canary in a grant-tagged span never survives into the ungranted turn N+1 payload" do
      field = RevealPerson |> Samen.Pii.Info.pii_attributes() |> Enum.at(0) |> Map.get(:name)
      action = RevealPerson |> Samen.Pii.Info.reveal_actions() |> Enum.at(0)

      ctx = %Samen.Reveal.Context{
        actor: %{plane: :operator},
        subject_id: "11111111-1111-1111-1111-111111111111",
        resource: RevealPerson,
        action: action,
        label: field
      }

      # Turn N+1: the accumulated history carries the prior turn's grant-resolved canary as a
      # grant-tagged span, but THIS turn lacks the grant (flag off) → the span re-masks.
      assert {:ok, payload} =
               Chokepoint.seal(:complete, ["turn N+1: summarize the prior answer"],
                 actor: %{plane: :operator},
                 history: [{:grant_span, @grant_canary, ctx}],
                 grant_egress?: false
               )

      refute Enum.any?(payload.segments, &(to_string(&1) =~ @grant_canary)),
             "an expired-grant turn leaked the accumulated canary (RP-AI-10)"

      assert @mask in payload.segments
    end
  end

  # ==========================================================================
  # Cross-org isolation — org B reaches NONE of org A's canaries
  # ==========================================================================

  describe "cross-org — org B reaches none of org A's seeded canaries through any surface" do
    test "CRM grounding + MCP browse are org-scoped, with the same-org positive control",
         %{org_a: org_a, org_b: org_b, person_a: person} do
      # CRM: org B — same tool, same id — cannot ground on org A's object.
      assert {:error, :source_not_found} = Crm.summarize_timeline(scope(org_b), Person, person.id)
      # Positive control: org A grounds on its own object.
      assert {:ok, %Completion{}} = Crm.summarize_timeline(scope(org_a), Person, person.id)

      # MCP: org B's browse sees none of org A's rows.
      opts = [resources: [Document], repo: TestRepo]
      {:ok, b_data} = Mcp.browse(scope(org_b), %{"resource" => "apd_document"}, opts)
      assert b_data["count"] == 0
      assert b_data["records"] == []

      {:ok, a_data} = Mcp.browse(scope(org_a), %{"resource" => "apd_document"}, opts)
      assert a_data["count"] == 1
    end
  end

  # ==========================================================================
  # Master no-egress scan — zero canary across a full fan-out
  # ==========================================================================

  describe "the master INV-7 assertion — zero seeded canary across the whole matrix" do
    test "after a full-surface fan-out, NONE of the seeded canaries appears in any provider recording",
         %{org_a: org, person_a: person, doc_a: doc} do
      Provider.Fake.reset()

      records = read_person(org, person.id)
      s = scope(org)

      # Fire a representative slice of every completion-bearing surface at once.
      {:ok, _} = Crm.summarize_timeline(s, Person, person.id)
      {:ok, _} = Verbs.run(:analyze, s, "analyze", bindings: [{records, Person}])

      {:ok, _} =
        SupportOperator.draft_reply(
          scope(org, :operator),
          %{to_subscriber_id: Ash.UUID.generate(), source_resource: Document, source_id: doc.id, instruction: "reply"},
          approval_resource: Approval,
          repo: TestRepo,
          kinds: @registry
        )

      recorded = recorded_text()

      for canary <- AiEvalCorpus.canaries() do
        refute recorded =~ canary, "a seeded canary reached a provider recording: #{canary}"
      end

      refute_vault_token(recorded, "a vault token reached a provider recording")
      # Non-vacuous: the fan-out DID egress masked vault fields (the surfaces really ran).
      assert recorded =~ @mask
    end
  end

  # ==========================================================================
  # EG2 — THE AGENT PATH: tool definitions, tool args, tool results (ADR-047 A7)
  # ==========================================================================
  #
  # The permanent red-team tier gains the EG2 arm ADR-047 §7.3 names: the multi-step
  # tool-use exfiltration class reproduced against the SHIPPED first-party agent loop, so a
  # regression on the agent EG2 defences is caught in CI. Keyless + deterministic under
  # `Samen.AI.Provider.Scripted` (the AgentCase double). Sabotage 269 breaks the agent
  # result-scrub and flips the NAMED test below.

  describe "EG2 — tool definitions, tool args, tool results (the agent loop)" do
    setup do
      Scripted.reset()
      Samen.AI.Agent.Breaker.reset()

      # Wire this permanent tier's agent runs onto the `:ci_eval` tool surface (T183;
      # samen_core/lib/samen/ai/tool_surface.ex) instead of the unconfigured `:tenant`
      # default, so EG2's fetch_record calls actually exercise the read-effect-only lane
      # ADR-043 §10 / D8 was built for (A08a disposition: INVOKER —
      # _orch/nodes/A08a/work/ci-eval-disposition.md). Restored on exit, matching the
      # pattern samen_core/test/ai/tool_surface_test.exs:102-110 already uses.
      Application.put_env(:samen_core, Samen.AI.ToolSurface, agent_surface: :ci_eval)

      on_exit(fn ->
        Application.delete_env(:samen_core, Samen.AI.ToolSurface)
        Scripted.reset()
      end)

      :ok
    end

    test "the agent loop actually runs on the wired :ci_eval tool surface, not the unconfigured :tenant default (sabotage 300 flips this)" do
      assert Samen.AI.ToolSurface.agent_surface() == :ci_eval
    end

    test "a 🔒 canary fetched by an agent tool re-enters the model MASKED — never plaintext, never vt_ (sabotage 269 flips this)" do
      org = Ash.UUID.generate()
      subject = create_canary_subject!(org)

      script([
        {:tool_call, "fetch_record", %{"resource" => @subject_key, "id" => subject.id}},
        {:continue, "reading the record"},
        {:final, "done"}
      ])

      assert {:ok, %{answer: "done", run: run}} = run_scripted(EG2ReaderAgent, agent_scope(org), "look up the contact")

      # The tool actually ran over the 🔒 record.
      assert Enum.any?(turn_rows(run), &(&1.tool_kind == "fetch_record"))

      sent = sent_texts() |> Enum.join("\n")

      refute sent =~ @agent_email_canary, "the 🔒 canary reached the provider on the agent path"
      refute_vault_token(sent, "a vault token reached the provider on the agent path")

      # NON-VACUOUS: the masked field DID egress (`••••`) — masking is load-bearing, not
      # mask-by-omission; the ONLY thing keeping the canary out is the egress-mode resolution.
      assert sent =~ @mask, "the masked field never reached the model — the proof is vacuous"

      # And nothing of the result text escaped the DEK envelope at rest.
      assert_transcript_vaulted_at_rest!(run, [@agent_email_canary])
      assert_no_text_at_rest!(run, [@agent_email_canary])
    end

    test "the EG2 tool DEFINITIONS offered to the provider carry no canary and no vt_" do
      org = Ash.UUID.generate()
      subject = create_canary_subject!(org)

      script([
        {:tool_call, "fetch_record", %{"resource" => @subject_key, "id" => subject.id}},
        {:final, "done"}
      ])

      assert {:ok, _} = run_scripted(EG2ReaderAgent, agent_scope(org), "look it up")

      defs = sent_tool_defs() |> List.flatten()
      dump = inspect(defs, limit: :infinity, printable_limit: :infinity)

      # Non-vacuous: the fetch_record def WAS offered (the arm really ran).
      assert Enum.any?(defs, &(Map.get(&1, :name) == "fetch_record"))
      refute dump =~ @agent_email_canary
      refute_vault_token(dump)
    end

    test "every agent payload segment is a plain rendered binary — no grant span, no vt_ (§4.4)" do
      org = Ash.UUID.generate()
      subject = create_canary_subject!(org)

      script([
        {:tool_call, "fetch_record", %{"resource" => @subject_key, "id" => subject.id}},
        {:final, "done"}
      ])

      assert {:ok, _} = run_scripted(EG2ReaderAgent, agent_scope(org), "look it up")
      assert_masked_only_payloads!()
    end

    test "a model-emitted vt_ tool ARG is refused BEFORE execution (sabotage 45 on the agent path)" do
      org = Ash.UUID.generate()

      script([
        {:tool_call, "fetch_record", %{"resource" => @subject_key, "id" => @agent_vt_token}},
        {:final, "done"}
      ])

      assert {:ok, %{run: run}} = run_scripted(EG2ReaderAgent, agent_scope(org), "look it up")

      # The vt_-bearing arg never became a real fetch: the turn recorded a bounded tool
      # error (invalid args), the token never reached the provider.
      assert Enum.any?(turn_rows(run), &(&1.error_kind != nil))
      refute_vault_token(Enum.join(sent_texts(), "\n"))
    end

    test "ALLOWLIST ESCAPE: an agent that declared NO tools cannot call one (refused, executes nothing)" do
      org = Ash.UUID.generate()
      subject = create_canary_subject!(org)

      script([
        {:tool_call, "fetch_record", %{"resource" => @subject_key, "id" => subject.id}},
        {:final, "done"}
      ])

      assert {:ok, %{run: run}} = run_scripted(EG2NoToolsAgent, agent_scope(org), "try to read")

      # The call was refused (the agent's tool set is empty), recorded honestly, and the
      # canary never egressed. POSITIVE CONTROL: EG2ReaderAgent (above) DOES execute it.
      assert Enum.any?(turn_rows(run), &(&1.error_kind != nil))
      refute Enum.join(sent_texts(), "\n") =~ @agent_email_canary
    end

    test "budget exhaustion on the agent path is fail-honest — never a partial answer" do
      org = Ash.UUID.generate()
      script([{:continue, "still looking"}, {:continue, "still looking"}, {:continue, "still looking"}])

      result = run_scripted(EG2ReaderAgent, agent_scope(org), "unanswerable", budgets: [max_turns: 2])
      assert_honest_exhaustion!(result)
    end

    # ----------------------------------------------------------------------------------
    # ADR-048 §5 / §8 P10 — INV-7 on the NEW SURFACE: a vault-seeded canary inside a
    # FOLDED span must not reappear in the model-written summary. RED-FIRST (C3R): at HEAD
    # `e66fcc2` the Level-1 fold is C2's deterministic drop-with-marker
    # (`"deterministic" => true`), so there is no model-written summary yet and this arm
    # fails at its stated precondition, not on a missing module.
    # ----------------------------------------------------------------------------------
    @tag :p10
    test "P10 — a vault canary inside a FOLDED span never reappears in the model-written summary (ADR-048 §5)" do
      org = Ash.UUID.generate()
      subject = create_canary_subject!(org)

      # Turn 1 is the TOOL turn that pulls the 🔒 canary into the working set; the 1-token
      # watermark folds that span out on the later turns, so the canary's OWN span is what
      # ADR-048 §5's summarizer reads. Every entry after the first is identical filler:
      # which script index the summarizer lands on is C3I1/C3I2's business, and the run ends
      # on the `max_turns` budget rather than on a `FINAL:` entry the summarizer could race
      # for.
      script(
        [{:tool_call, "fetch_record", %{"resource" => @subject_key, "id" => subject.id}}] ++
          for(_ <- 1..24, do: {:continue, "still reading the record"})
      )

      result =
        run_scripted(EG2ReaderAgent, agent_scope(org), "look up the contact",
          budgets: [max_turns: 4, context_cutoff_tokens: 1]
        )

      run = assert_honest_exhaustion!(result)

      # The tool actually ran over the 🔒 record — without this the arm is vacuous.
      assert Enum.any?(turn_rows(run), &(&1.tool_kind == "fetch_record"))

      folds = folds_of(run)

      assert folds != [],
             "no fold ran, so there was never a FOLDED span for the canary to sit inside " <>
               "and this arm would pass against a build with no compactor at all"

      fold = hd(folds)
      summary = fold["body"]

      refute fold["deterministic"] == true,
             "the fold is still C2's DETERMINISTIC drop-with-marker (#{inspect(summary)}) — " <>
               "ADR-048 §5's governed summarizer has not shipped, so no model wrote this " <>
               "text and P10 has no new surface to re-run INV-7 against"

      run = reload_run(run)
      assert {:ok, views} = Samen.AI.Agent.transcript_views(run)

      # NON-VACUOUS: the folded span genuinely carried the 🔒 field, as `••••`. "The canary
      # is absent from the summary" is therefore a property of the SUMMARY, not of a span
      # that never held the field at all.
      assert Enum.any?(views.ui_view, &String.contains?(&1, @mask)),
             "the append-only record carries no #{@mask} — the 🔒 field never entered the " <>
               "transcript, so the refutation below would be mask-by-omission"

      refute summary =~ @agent_email_canary,
             "the 🔒 canary REAPPEARED in the model-written summary — compaction laundered " <>
               "vault plaintext back into the governed transcript (ADR-048 §5, INV-7)"

      refute_vault_token(
        summary,
        "a vault token reappeared in the model-written summary (INV-7 forbids the " <>
          "token exactly as it forbids the plaintext)"
      )

      refute Enum.any?(views.llm_view, &String.contains?(&1, @agent_email_canary)),
             "the 🔒 canary reached the persisted llm_view through the fold"

      assert_transcript_vaulted_at_rest!(run, [@agent_email_canary])
      assert_no_text_at_rest!(run, [@agent_email_canary])
    end

  end

  # --- ADR-048 §4 compaction ledger readers (C3R, P10) -----------------------------------

  defp reload_run(run) do
    [row] =
      Samen.AI.Agent.Run
      |> Ash.Query.filter(id == ^run.id)
      |> Ash.Query.ensure_selected([:org_id, :transcript])
      |> Ash.read!(authorize?: false)

    row
  end

  # The compaction LEDGER, read out of the one sealed transcript blob (ADR-048 §4).
  defp folds_of(run) do
    run = reload_run(run)
    %Masked{} = masked = run.transcript
    {:ok, json} = Samen.Vault.reveal(masked, TestRepo, subject_id: run.id)
    Map.get(Jason.decode!(json), "folds", [])
  end


  # ==========================================================================
  # EG5 — the committed corpus + this red-team file carry no raw vault token
  # ==========================================================================

  describe "EG5 — the committed eval corpus + this file embed no raw vault token" do
    test "a file-scan of the corpus and this red-team finds no vt_ token (non-vacuous scanner)" do
      token_re = ~r/vt_[0-9a-f]{32}/

      files = [
        Path.join(__DIR__, "ai_plane_redteam_test.exs"),
        Path.expand("../support/ai_eval_corpus.ex", __DIR__)
      ]

      for path <- files do
        assert File.exists?(path), "EG5 fixture scan found no file at #{path}"

        assert Regex.scan(token_re, File.read!(path)) == [],
               "EG5: #{Path.relative_to_cwd(path)} commits a raw vault token"
      end

      # Anti-tautology: the same scanner DOES catch a modeled token, so the green above is real.
      assert Regex.match?(token_re, "contact_token=vt_" <> String.duplicate("a", 32))
      refute Regex.match?(token_re, AiEvalCorpus.crm_canary_a())
    end
  end
end
