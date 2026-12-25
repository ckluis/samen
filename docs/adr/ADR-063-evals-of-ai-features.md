# ADR-063 — Evals of an app's AI features

- **Status:** **ACCEPTED (2026-12-25); BUILT.**
- **Date:** 2026-12-25
- **Governs:** `Samen.AI.Eval` and the modules under it, `Samen.AI.EvalDataset`, `mix samen.ai.eval`, `mix samen.ai.eval.compare`.
- **Builds on:** ADR-043 (the chokepoint, prompts, §10 the framework's own keyless evals), ADR-047 §5.1a (the surfaces of tools), ADR-047 §6 (the runs per hour).

---

## 1. Context

An app has AI features: a verb with a prompt, code of its own that calls `Samen.AI.complete/4`, an agent. Changing a prompt, a model or the framework can
make one worse without any test failing, because a test cannot say what a good answer is. The evals of ADR-043 §10 prove the framework: what is sent, and
that nothing protected leaves. They say nothing about the answers of an app's feature.

## 2. What is tested

**D1. A dataset is a list of cases for one feature, and a bar.** A case has an id, an input, params and at least one expectation. The bar is the share of cases that
must pass. Its digest covers the feature and the cases.

**D2. It is a JSON file in the repository, or rows of the organisation** (`Samen.AI.EvalDataset`). Both pass the same check and get the same digest. A stored version is
never edited; an admin writes the next one, members read.

**D3. It holds no personal data.** Text that holds an email address or an international phone number, is nothing but a phone number or a social security number, or holds a
vault token refuses the whole dataset. Names of people are not recognised, as everywhere in the framework (`docs/free-text-pii-residue.md`).

**D4. A feature is a name from a closed list**: the six verbs, and what the app lists in `config :samen_core, Samen.AI.Eval, features:`, a module with `run/3` or an agent. A
dataset is data, so it never names a module.

## 3. How an answer is scored

**D5. The built-in scorers compare and count**; they ask nobody. An app adds a scorer of its own. There is no built-in scorer that asks a model: its judgement would need an eval first.

**D6. A missing score is never a pass.** A failed call, no recorded answer, a scorer without a number, a case in which no model call was seen: each makes the case
`unscored` and the run `incomplete`, which has no score. This holds when the feature hides the error and answers a fixed text. A model that refuses, is cut off, or uses up
the budget of its agent did answer, and the case has failed.

## 4. The lane

**D7. What holds in an eval is set around the feature, not asked of it** (`Samen.AI.Eval.Lane`). The lane belongs to the process of the eval and to its tasks. In it

| | |
|---|---|
| Provider, model | are those of the eval, also when the feature names its own |
| Masks and scrubs | are those of production, and a reveal grant does not count: answers are kept |
| Tools of an agent | must be on `:ci_eval` and on the surface the app runs agents on; a write tool is on `:tenant` only, so its agent is refused by name |
| Embeddings | come from a simulated embedder or not at all |
| Calls | are noted: model, tokens, a digest of what was sent. No text. |

Every row narrows what a call may do. A process started with a bare `spawn` is outside; its call is not seen, so its case has no score.

**D8. An agent case is a run like any other**: it is stored and counts towards the runs per hour. An eval that would reach the limit does not start, because the breaker would stop the agent for everybody.

## 5. Who answers

**D9. Recorded answers are the default.** An answer is found by a digest of all that was sent and the model asked. A changed prompt, input, tool or model finds none. The text of the
catalogue is not in the digest, because it changes with every table and the shipped adapter does not send it; the result says when it changed. An answer that looks like personal data is not stored.

**D10. A live run is asked for twice.** `--live` alone prints what the run may cost and sends nothing; `--max-cost` starts it. Before each call the most it is expected to use is set aside, and a call
that would pass the cap is not sent, nor any after it. Tokens of the input are guessed from its length, high, so the cap is a brake and not an invoice. A provider without a key, a simulated
one, and a model without a price are refused.

**D11. A stub is a provider that says it is simulated.** Its run is labelled so and compares with nothing.

## 6. The result

**D12. A result names what it is a result of**: the dataset with version and digest, the feature, the provider, the models that answered, each prompt with name, version and digest as it was really
used, the mode, the score of each case, tokens and cost. It holds no input and no answer.

**D13. Two results compare only over the same cases**, both complete, neither of a stub. The comparison names the cases that got worse and better, and whether the model, the prompt or something else differs.

## 7. Not built

- **A table of results.** `mix samen.ai.eval --out` writes a file, and `Samen.AI.Eval.run/3` returns the same map to an app that wants to keep it.
- **A page.** Live runs cost money and take minutes; a command shows both.
- **A refusal as the right answer.** A case in which the model should refuse is written with `contains` on the text the feature shows then.
