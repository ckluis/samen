# ADR-064 — Languages: Gettext in the framework, and a check on new text

- **Status:** **ACCEPTED (2026-12-26); the plumbing and the check are BUILT.** The language of a user and of an organisation follows with version 12 of the schema.
- **Date:** 2026-12-26
- **Governs:** `Samen.Languages`, `Samen.Languages.Backend`, `Samen.Gettext`, `Samen.Web.Gettext`, `Samen.Lint.Text` and the modules under it, `mix samen.verify.text`, `mix samen.text.wrap`.
- **Builds on:** ADR-016 (the kit and its templates), ADR-062 (Samen as a dependency).

---

## 1. Context

The framework shows about 4,000 texts to people, in pages, mails and refusals, and all of them are English. An app whose customers speak another language can translate its own pages, and
not those of the framework. Translating them is work for the day a customer needs it. Keeping new texts translatable costs little from now on, and much later.

## 2. How a text is written

**D1. A text for a person goes through Gettext**, `{gettext("Save")}`, with the English as its key. It is what every Phoenix app does, the code stays readable, and `mix gettext.extract` finds
the texts. Rejected: a `~H` of our own that translates every text by itself. It would put LiveView's private parser into the compile step of every app, and cut sentences in the wrong place.

**D2. English stays the language of** logs, exceptions, mix tasks, audit details, the descriptions of the catalog, MCP, the REST API and what a model reads. What a tenant wrote is not translated.

**D3. The framework's backend is Gettext's own with its lookup wrapped** (`Samen.Languages.Backend`), so extraction and merging work as Gettext describes them. The wrapping adds two things: an app
replaces a text of the framework, in any language and in English, from files of its own (`words:`); and the pseudo-language of D5.

## 3. Which language

**D4. `Samen.Languages.resolve/1` takes what is known, the strongest first, and answers with the first language the app offers.** An app offers English alone unless it says otherwise, and with one
language there is nothing to choose. A language that is no longer offered counts as not set. A mistake in the configuration stops the boot. The language belongs to a process: whoever writes to
somebody from another process sets that person's language there. A language is written as Gettext names its directory (`pt_BR`), because its plural rules read that form; `tag/1` gives the one of HTML.

**D5. The pseudo-language `en_XA` is English in brackets**, made at run time. A word on a page without brackets did not come through Gettext. It is for development and tests, and samen_core
does not start with it in production.

## 4. The check

**D6. `mix samen.verify.text` counts the texts outside Gettext per file, and the counts only go down** (`priv/text_baseline.tsv`). A file that is not listed has none, so a new page is right from
its first day, and the texts that exist wait for their translation. Writing the baseline never raises the total, and a test compares the total with the one of the merge base.

**D7. It reads templates as a tree and code by names**: a flash, the parts of a mail, a message, a label, and a function or variable that is named after a text. It cannot see a sentence that a
function returns under another name; the pseudo-language shows it on the page. A line that must stay as it is says why (`# text: <why>`).

**D8. It is the one place that calls LiveView's private parser**, because LiveView has no public one for templates. When that parser changes, the check stops with an error, and no page of an app does.

**D9. `gettext/1` in a module attribute or a default is refused, whatever the baseline says**: it runs before anybody's language is known.

## 5. Bringing the existing texts over

**D10. A script changes what needs no judgement and names the rest** (`mix samen.text.wrap`): a text beside a value or an inline tag is part of a sentence, and a sentence is one text. The
sabotages are carried over it by `scripts/sabotage_rewrap.py`, which refuses a file that somebody also changed by hand.
