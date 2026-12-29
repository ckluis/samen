# Lynx: a trial of proofs in Lean

Date: 2026-12-26. Lynx 0.4.0 (Hex, 2026-12-16, Apache-2.0, <https://github.com/josevalim/lynx>), Lean 4.36.0,
Elixir 1.20.4, OTP 29.1.1, Apple silicon.

**Result: it works on our code. We do not adopt it for 1.0.** Nothing in this repository depends on it.

## What it does

A law is an Elixir expression (`requires:`, `ensures:`). Lynx translates the compiled modules, with everything they call,
to Lean; the proof is written in Lean and checked by Lean's kernel. An accepted law holds for every input its `requires:`
admits, as far as the translation and the model of the Erlang functions are right.

## What we proved

| Law | Code it is about | Check |
|---|---|---|
| For every binary, `Samen.Web.ReturnPath.safe/2` answers the default, or it answers the path itself, and then the path is one `/` followed by a byte that is no `/`, with no backslash, line feed or carriage return anywhere | the compiled module as it ships, with `Phoenix.URL` and `String` | under 1 s |
| Of two tokens with different ids, exactly one comes before the other in (mint instant, id); no token comes before itself | the rule written again as a predicate over integers | under 1 s |

The first law fails, as it should, when the call to Phoenix's rule is taken out, and when Phoenix's own list loses
`\r` or its `//` clause.

The second law says nothing about the shipped query. `Samen.Auth.TokenConsume.revoke_unused/4` gives the order to
PostgreSQL as an Ash filter, and Lynx cannot see a database.

## What it costs

- Lean is 3.0 GB on disk and Lynx's own library 0.7 GB, built once in 3 min 19 s. A gate would keep both in a cache.
- With both in place the two laws take 20 s from a cold start.
- The proof of the first law is about 150 lines. It names the functions inside `String` and `Phoenix.URL` that the
  code runs through, so a new Elixir or Phoenix can break it while the law still holds, and someone then writes Lean.

## Why not now

- The first law says more than the tests, the sabotages and the mutation gate: they try chosen inputs and chosen
  changes, and the law covers every input and Phoenix's part too. It is one function of 6 lines.
- Most of what this framework guarantees lives in Ash policies, database constraints and rendered pages, which Lynx
  does not reach.
- Lynx is young, and its README says to expect bugs and limits.

## When to look again

When there is a pure function whose inputs cannot be listed and whose failure is a security matter (a parser, a token
format, a canonical form), or when Lynx's proofs outlast an Elixir release. Start from the law, not from the tool.
