# Languages

An app starts in English. This guide adds a second language: for the app's own pages, and for the pages and mails that come from samen. samen has no translations
of its own yet, so your app brings those of the framework's texts too. The decisions behind it are in [ADR-064](../adr/ADR-064-languages.md).

## Write a text so that it can be translated

```elixir
use Gettext, backend: MyApp.Gettext

~H"""
<h1>{gettext("Contacts")}</h1>
<p>{gettext("Renews on %{date}.", date: @date)}</p>
<p>{ngettext("%{count} contact", "%{count} contacts", @count)}</p>
"""
```

A sentence is one text, with its values inside. Two halves with a value between them cannot be translated, because another language puts the words in another order.

`mix samen.verify.text` names a text that does not pass through Gettext. A generated app runs it in `ci.sh`. An app that begins later writes down what it has with
`mix samen.verify.text --write-baseline`, and the number only goes down. `mix samen.text.wrap --backend MyApp.Gettext lib/my_app_web` does the plain ones for you and prints the rest.

A sentence with a link or a word in bold is one text too. The page says what each tag is:

```elixir
<Samen.UI.sentence text={gettext("Read <a>the terms</a> first.")}>
  <:tag :let={words} name="a"><.link navigate={~p"/terms"}>{words}</.link></:tag>
</Samen.UI.sentence>
```

A value of a list that a page shows, such as a status, is translated with `Samen.UI.Names`: `name/1` keeps it as it is stored (`past_due`), `words/1` writes it out (`Past due`). It knows the values of the
framework. Your app's own values are shown in English until your files have them.

A file that writes no text for people says so once: `# text of this file: <why>`. `mix samen.verify.text --every` asks more than the plain check: every string that looks like words, whatever its name is. samen_web is checked that way.

A mail or a notice is written by a job or by somebody else's request, so it says whose language it is in:

```elixir
language = Samen.Identity.Language.of_recipient(org_id, user_id)
Samen.Languages.with_language(language, fn -> gettext("Your trial ends soon.") end)
```

A notice takes the function itself: `rendered_body: fn -> gettext("Your trial ends soon.") end`.

## Dates, times and numbers

A page shows a time in the zone of the person who looks at it: the one they chose on the profile page, else the default of the organization, else the app's (`config :samen_core, Samen.TimeZones, default: "Europe/Amsterdam"`, UTC
unless set). `Samen.Format` writes it in that zone and in the reader's language:

```elixir
Samen.Format.datetime(order.paid_at)                  # 2026-12-26 14:05, in Dutch 26-12-2026 14:05
Samen.Format.datetime(run.started_at, zone_name: true) # 2026-12-26 14:05 CET
Samen.Format.date(order.due_on)                       # a date has no time and is never shifted
Samen.Format.number(order.weight, group: true)        # 1,234.5, in German 1.234,5
Samen.TimeZones.today()                               # the day it is for the reader
```

What a program reads stays as it is stored, in UTC: exports, the API, logs, the arguments of a job. A mail or a notice is in the zone of who gets it:

```elixir
reader = Samen.Identity.Reader.of_recipient(org_id, user_id)
Samen.Identity.Reader.as(reader, fn -> gettext("Your trial ends on %{date}.", date: Samen.Format.date(ends_at)) end)
```

In a form, `<.form_field type="datetime-local" in_zone />` shows and asks for a time in the reader's zone; call `Samen.UI.Form.params(params)` in the events of the form before it reads them. Without `in_zone` the field means UTC. In a
form of your own, a `datetime-local` field shows `Samen.Format.input(at)`, and `Samen.Format.parse_input(value)` reads what it sent. `mix samen.verify.dates` names a date that a page or a mail writes by hand; an app that begins with it later writes down
what it has with `--write-baseline`. The decisions are in [ADR-065](../adr/ADR-065-time-zones.md).

## Add a language

1. An app that was not generated with it needs a backend for the framework's texts, and the line that names it:

   ```elixir
   defmodule MyApp.SamenWords do
     use Gettext.Backend, otp_app: :my_app, priv: "priv/samen_gettext"
   end

   config :samen_core, Samen.Languages, default: "en", offered: ["en"], words: MyApp.SamenWords, names: ["My App"]
   ```

2. `mix samen.text.language nl` writes the files, every text empty:

   | File | What is in it |
   |---|---|
   | `priv/gettext/nl/LC_MESSAGES/default.po` | the texts of your app |
   | `priv/samen_gettext/nl/LC_MESSAGES/default.po` | the pages and notices of samen |
   | `priv/samen_gettext/nl/LC_MESSAGES/names.po` | the values of its lists and the names of its fields, such as `past_due` |
   | `priv/samen_gettext/nl/LC_MESSAGES/errors.po` | what a form says under a field |
   | `priv/samen_gettext/nl/LC_MESSAGES/mail.po` | the mails of samen |

3. Translate them: fill in each `msgstr`. Any editor for `.po` files works, and so does a translation service. Keep what stands in `%{…}` as it is.
4. Add `"nl"` to `offered:`. A person can now choose it on the profile page, and an admin as the default of the organization.

A text without a translation is in English. `mix samen.text.status` says how many there are, `--list` which, and `--check` fails when a language you offer misses one.

## After an update

`mix samen.text.merge` brings the new texts of samen and of your app into every language. Translations stay. When the English of a text changed, its translation is no longer used and stands in a
comment above the text, so that somebody can look whether it still fits. Use it in place of `mix gettext.merge`, which goes on using the old translation.

## Say it differently

To change a word of samen, in English too, write only that entry in `priv/samen_gettext/en/LC_MESSAGES/default.po`:

```
msgid "Contacts"
msgstr "People"
```

When samen changes the text, the entry does nothing any more, and `mix samen.text.status` names it.

## See what is missing on a page

In `config/dev.exs`, `config :samen_core, Samen.Languages, offered: ["en", "en_XA"]` adds a language that is English in brackets. Choose it on the profile page: a word without brackets does not
come from Gettext. samen_core refuses to start with it in production.
