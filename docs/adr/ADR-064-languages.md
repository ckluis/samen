# ADR-064 — Languages: Gettext in the framework, and a check on new text

- **Status:** **ACCEPTED (2026-12-26); the plumbing, the check, the choice of a language, the mails and notices, the files of an app, and the pages of the framework are BUILT.**
- **Date:** 2026-12-26
- **Governs:** `Samen.Languages`, `Samen.Languages.Backend`, `Samen.Gettext`, `Samen.Web.Gettext`, `Samen.Identity.Language`, `Samen.Web.Language`, `Samen.Lint.Text` and the modules under it, `Samen.Languages.Files`, `mix samen.verify.text`, `mix samen.text.{wrap,language,merge,status}`.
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

**D11. A person chooses per organisation, and an organisation has a default** (`language` on `User` and `Org`, version 12 of the schema). The order is the person's own, the organisation's, the
app's. A person has a `User` in each organisation, so somebody can work in two languages. Neither column holds a default: empty means "as the organisation" or "as the app", and follows
when that changes. The columns are plain text about a setting and hold no personal data. Rejected: a language on the credential, which no page of an organisation could show or export.

**D12. The language is set where the page learns who looks at it**: in the three `on_mount` gates of the framework, because the first render and the live one are two processes. An operator's page
is in the operator's own language, on a customer's data too. Before sign-in it is what this browser chose earlier, then what it asks for; the first render hands that to the live one in the
session of the page. The choice is a plain form whose answer is a new page, because an open page keeps the texts it was made with.

**D13. A mail is in the language of who gets it.** The function that makes its text takes the language as a required argument, so a caller cannot leave it out, and the mailer derives it from
the recipient. An invitation goes to somebody without an account and is in the default of the organisation that invites. A mail to a customer or a subscriber, who
has no account either, is in the default of the organisation that writes. A notice is worded when it is stored, because its text is in the vault: the sender hands over a function, and the engine
calls it in the language of the recipient. Older notices keep their language.

**D14. A failed read of a language never stops a page or a mail.** It is reported and the app's default is used. With one language nothing is read.

**D15. `mix samen.verify.routes` names a page that does not set the language** in an app that offers more than one. An app with one language has nothing to do.

## 4. The check

**D6. `mix samen.verify.text` counts the texts outside Gettext per file, and the counts only go down** (`priv/text_baseline.tsv`). A file that is not listed has none, so a new page is right from
its first day, and the texts that exist wait for their translation. Writing the baseline never raises the total, and a test compares the total with the one of the merge base.

**D7. It reads templates as a tree and code by names**: a flash, the parts of a mail, a message, a label, and a function or variable that is named after a text. It cannot see a sentence that a
function returns under another name; the pseudo-language shows it on the page. A line that must stay as it is says why (`# text: <why>`), and so does a file that writes no text for people at all (`# text of this file: <why>`).

**D8. It is the one place that calls LiveView's private parser**, because LiveView has no public one for templates. When that parser changes, the check stops with an error, and no page of an app does.

**D9. `gettext/1` in a module attribute or a default is refused, whatever the baseline says**: it runs before anybody's language is known.

## 5. Bringing the existing texts over

**D10. A script changes what needs no judgement and names the rest** (`mix samen.text.wrap`): a text beside a value or an inline tag is part of a sentence, and a sentence is one text. The
sabotages are carried over it by `scripts/sabotage_rewrap.py`, which refuses a file that somebody also changed by hand.

**D19. samen_web is checked with `--every`**: each string that looks like words goes through Gettext or has a reason, whatever its name is. An app may choose it too. What is left to the pseudo-language is a single
word in lower case; a test opens the pages in it and finds every word that stands outside the brackets and comes from no record.

**D20. The value of a closed list is translated where it is shown, not where it is stored** (`Samen.UI.Names`, domain `names`). "past_due" stays the stored value, the parameter of an address and the class of a pill. A test
compares the list with the resources, so a new value cannot be forgotten. What a form says under a field is the domain `errors` (`Samen.UI.Errors`): the validations keep their English, which is the key.

**D21. A sentence with a link or a value in bold is one text with tags** (`Samen.UI.sentence/1`). The page says what each tag is; of a tag the page does not know only the words are shown, and every word is escaped.

## 6. The files of an app

**D16. An app translates the framework in files of its own, beside its own texts.** `priv/gettext` holds the texts of the app, `priv/samen_gettext` those of the framework, each a directory per language. They
are two directories because `mix gettext.extract` empties what the app's code does not use, and because Gettext takes every directory inside `priv/gettext` for a language.

**D17. A changed text is in English until somebody looked.** Gettext marks the translation of a text that changed a little as `fuzzy` and goes on using it, so "Delete this company?" could speak for
"Delete this contact?". `mix samen.text.merge` takes such a translation out of use and keeps it as a comment above the text. Rejected: a rule at run time that skips what is marked, because Gettext does not hand the mark on.

**D18. A generated app starts with an empty baseline.** Its pages, and the screens the generators add, pass through Gettext; the step in its `ci.sh` keeps it so. An app from before gets a backend with its first new screens and
decides itself when to begin with the check (`mix samen.verify.text --write-baseline`).
