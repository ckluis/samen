# text of this file: the form of iCalendar, which a program reads
defmodule Samen.Web.Ics do
  @moduledoc """
  Framework `.ics` (RFC-5545 `text/calendar`) export for a Calendar `Event`
  resource (F2; spec §F2/§F8 c8: "generated pure-Elixir (no dep); text/calendar
  endpoint, org-scoped, PII-masked per plane") — mirrors `Samen.Web.Csv` in
  shape (bounded read, per-plane masking, hand-rolled format, zero new dep).

  ## Export is a first-class MASKING surface (INV-1, NON-NEGOTIABLE)

  Every page of records is resolved through `Samen.Api.PiiResolution` on the
  acting scope's plane BEFORE any line is serialized — same seam CSV export
  uses (ADR-028), same guarantee: the `.ics` feed and the pixel show the SAME
  value on the same plane:

    * tenant own-org           → `ATTENDEE` lines carry the real address;
    * operator (impersonation) → attendees collapse to a SINGLE masked
      `X-SAMEN-ATTENDEES:••••` line — NEVER a plaintext address, NEVER a
      `vt_*` vault token, and no per-address `ATTENDEE:` line at all (a
      masked-but-present placeholder property, not a fake mailto);
    * operator API-key posture → `%Ash.ForbiddenField{}` → NO attendee
      property is emitted at all (mask-by-omission, matching `Samen.Web.Csv`'s
      empty-cell convention).

  This module never calls `Samen.Vault.reveal/3` and has no raw-row read
  path — export cannot leak what the UI wouldn't show.

  ## Export is BOUNDED

  Rows are read exclusively via `Samen.Web.Reads.page!/3` keyset iteration —
  the same bounded-read seam CSV export uses. There is no `Ash.read!` of the
  full set anywhere in this module. The file is built in memory, so an org with more events than `Samen.Web.Csv.max_export_rows/0` is refused,
  after one count and before any event is read.

  ## Recurrence — RRULE, not pre-expanded instances

  A recurring `Event` emits ONE `VEVENT` carrying an `RRULE` property (the
  standard iCalendar shape every real calendar client expects — Google/
  Outlook/Apple Calendar all expand `RRULE` client-side) rather than one
  `VEVENT` per occurrence. `Samen.Scopes.Calendar.Recurrence.cast_rule/1` is
  the single source of truth for what a legal rule is; `rrule_line/1` maps
  the SAME `{freq, interval, count, until}` shape to `FREQ=..;INTERVAL=..`
  etc. — no separate recurrence-format decision made here.

  ## Times, and the time zone of a repeating event

  A time is written in UTC (`...Z`), which every calendar shows in the zone of its reader. An event that repeats and has a zone other than UTC is
  written on the clock of that zone (`DTSTART;TZID=Europe/Amsterdam:...`), so that a calendar repeats it at the same local hour, and the file holds
  a `VTIMEZONE` with the changes of that clock from the first such event, but not from before 1970, until ten years from now.

  ## Format (hand-rolled RFC 5545, no new dependency — c8)

  `BEGIN:VCALENDAR` / `VERSION:2.0` / `PRODID` / one `BEGIN:VEVENT`...
  `END:VEVENT` per row (`UID`/`DTSTAMP`/`DTSTART`/`DTEND`/`SUMMARY`/
  `LOCATION`/`DESCRIPTION`/`RRULE`/`ATTENDEE`*) / `END:VCALENDAR`, CRLF line
  endings, `,;\\` and newlines escaped in text values per §3.3.11.
  """

  alias Samen.Web.Csv
  alias Samen.Web.ListState
  alias Samen.Web.Reads
  alias Samen.Scopes.Calendar.Recurrence
  alias Samen.TimeZones

  @mask "••••"
  @prodid "-//Samen//Calendar 1.0//EN"

  @doc """
  Export `resource` (a Calendar `Event`-shaped resource: `starts_at`/
  `ends_at`/`title`/`description`/`location`/`recurrence`/`attendees`) rows
  for `scope` as a `text/calendar` binary — `{:ok, ics}`, or `{:error, {:too_many_rows, max}}` / `{:error, :count_failed}`.

  Options:

    * `:repo`      — REQUIRED. The vault repo for `PiiResolution`.
    * `:page_size` — keyset page size (clamped by `Reads`; default
      `#{Reads.default_page_size()}`).
    * `:query`     — optional pre-scoped `Ash.Query` base (defaults to `resource`).
    * `:max_rows`  — the limit on events (default `Samen.Web.Csv.max_export_rows/0`).
  """
  def export(resource, scope, opts \\ []) do
    with {:ok, ics, _events} <- export_counted(resource, scope, opts), do: {:ok, ics}
  end

  @doc "`export/3` with the number of events in the file: `{:ok, ics, events}`."
  def export_counted(resource, scope, opts \\ []) do
    max_rows = Keyword.get(opts, :max_rows) || Csv.max_export_rows()
    with :ok <- Csv.within_limit(Keyword.get(opts, :query, resource), scope, max_rows), do: build(resource, scope, opts)
  end

  defp build(resource, scope, opts) do
    page_size = Keyword.get(opts, :page_size, Reads.default_page_size())
    base = Keyword.get(opts, :query, resource)
    cols = [:id, :kind, :title, :description, :starts_at, :ends_at, :location, :recurrence, :timezone, :attendees]

    events = export_rows(base, resource, scope, cols, page_size, opts, nil, [])

    ics =
      "BEGIN:VCALENDAR\r\n" <>
        "VERSION:2.0\r\n" <>
        "PRODID:#{@prodid}\r\n" <>
        "CALSCALE:GREGORIAN\r\n" <>
        vtimezones(events) <>
        Enum.map_join(events, "", &vevent/1) <>
        "END:VCALENDAR\r\n"

    {:ok, ics, length(events)}
  end

  # -- internals ---------------------------------------------------------------

  defp export_rows(base, resource, scope, cols, page_size, opts, cursor, acc) do
    state = %ListState{page_size: page_size, sort: {:id, :asc}, cursor: cursor}

    page =
      base
      |> Ash.Query.ensure_selected(cols)
      |> Reads.page!(state, scope: scope)

    resolved =
      Samen.Api.PiiResolution.resolve(
        page.items,
        resource,
        actor_of(scope),
        repo: Keyword.fetch!(opts, :repo)
      )

    acc = [resolved | acc]

    if page.has_more do
      export_rows(base, resource, scope, cols, page_size, opts, page.next_cursor, acc)
    else
      acc |> Enum.reverse() |> Enum.concat()
    end
  end

  defp actor_of(%Samen.Scope{actor: actor}), do: actor
  defp actor_of(actor) when is_map(actor), do: actor
  defp actor_of(_), do: %{}

  defp vevent(event) do
    "BEGIN:VEVENT\r\n" <>
      "UID:#{event.id}@samen\r\n" <>
      "DTSTAMP:#{basic_utc(DateTime.utc_now())}\r\n" <>
      time_line("DTSTART", event.starts_at, zone(event)) <>
      end_line(event, zone(event)) <>
      maybe_line("SUMMARY", present(event.title)) <>
      maybe_line("DESCRIPTION", present(event.description)) <>
      maybe_line("LOCATION", present(event.location)) <>
      rrule_line(event.recurrence) <>
      attendee_lines(event.attendees) <>
      "END:VEVENT\r\n"
  end

  defp present(nil), do: nil
  defp present(""), do: nil
  defp present(value) when is_binary(value), do: value

  defp maybe_line(_prop, nil), do: ""
  defp maybe_line(prop, value), do: "#{prop}:#{escape(value)}\r\n"

  defp basic_utc(%DateTime{} = dt) do
    # date: the form of iCalendar
    dt |> DateTime.shift_zone!("Etc/UTC") |> Calendar.strftime("%Y%m%dT%H%M%SZ")
  end

  # -- the time zone of a repeating event ------------------------------------------------------------------------

  @utc "Etc/UTC"
  @years 10
  @described_from ~U[1970-01-01 00:00:00Z]

  # The zone the times of an event are written in: its own when it repeats, else UTC.
  defp zone(%{recurrence: recurrence, timezone: zone}) do
    if match?({:ok, %{}}, Recurrence.cast_rule(recurrence)) and TimeZones.known?(zone), do: zone, else: @utc
  end

  defp time_line(_prop, nil, _zone), do: ""
  defp time_line(prop, at, @utc), do: "#{prop}:#{basic_utc(at)}\r\n"
  defp time_line(prop, at, zone), do: "#{prop};TZID=#{zone}:#{at |> TimeZones.shift(zone) |> basic_local()}\r\n"

  # Of a time that exists twice a calendar takes the first. Where that is not when the event starts or ends, the file says how long it lasts.
  defp end_line(%{starts_at: starts_at, ends_at: ends_at}, zone) do
    if is_nil(ends_at) or (read_back?(starts_at, zone) and read_back?(ends_at, zone)),
      do: time_line("DTEND", ends_at, zone),
      else: "DURATION:PT#{max(DateTime.diff(ends_at, starts_at), 0)}S\r\n"
  end

  defp read_back?(_at, @utc), do: true
  defp read_back?(at, zone), do: at |> TimeZones.shift(zone) |> DateTime.to_naive() |> TimeZones.to_utc(zone) |> DateTime.compare(at) == :eq

  defp vtimezones(events) do
    events
    |> Enum.group_by(&zone/1, & &1.starts_at)
    |> Map.delete(@utc)
    |> Enum.sort()
    |> Enum.map_join("", fn {zone, starts} -> vtimezone(zone, Enum.min(starts, DateTime)) end)
  end

  defp vtimezone(zone, from) do
    now = DateTime.utc_now()
    # an event in a mistyped year, such as 0026, does not make a long file
    from = Enum.max([from, @described_from], DateTime)
    until = DateTime.add(Enum.max([from, now], DateTime), @years * 366, :day)
    "BEGIN:VTIMEZONE\r\nTZID:#{zone}\r\n" <> (zone |> TimeZones.periods(DateTime.add(from, -1, :day), until) |> Enum.map_join("", &observance/1)) <> "END:VTIMEZONE\r\n"
  end

  # It begins at a time on the clock of before.
  defp observance(period) do
    kind = if period.summer?, do: "DAYLIGHT", else: "STANDARD"

    "BEGIN:#{kind}\r\n" <>
      "DTSTART:#{period.at |> DateTime.add(period.before) |> basic_local()}\r\n" <>
      "TZOFFSETFROM:#{offset(period.before)}\r\n" <>
      "TZOFFSETTO:#{offset(period.offset)}\r\n" <>
      "TZNAME:#{period.abbreviation}\r\n" <>
      "END:#{kind}\r\n"
  end

  defp offset(seconds) do
    minutes = div(abs(seconds), 60)
    sign = if seconds < 0, do: "-", else: "+"
    sign <> two(div(minutes, 60)) <> two(rem(minutes, 60))
  end

  defp two(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")

  # date: the form of iCalendar
  defp basic_local(at), do: Calendar.strftime(at, "%Y%m%dT%H%M%S")

  # RFC 5545 §3.3.11 text escaping: backslash, comma, semicolon, then newlines.
  defp escape(value) do
    value
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace(",", "\\,")
    |> String.replace(";", "\\;")
    |> String.replace("\r\n", "\\n")
    |> String.replace("\n", "\\n")
  end

  # -- recurrence -> RRULE ------------------------------------------------------

  defp rrule_line(nil), do: ""

  defp rrule_line(recurrence) do
    case Recurrence.cast_rule(recurrence) do
      {:ok, nil} -> ""
      {:ok, rule} -> "RRULE:#{rrule_value(rule)}\r\n"
      # A malformed persisted rule is a data bug, not a reason to fail the
      # WHOLE export — the event is still exported, just without an RRULE
      # (fail-soft here mirrors Samen.Web.Csv's unterminated-quote parse).
      {:error, _reason} -> ""
    end
  end

  defp rrule_value(%{freq: freq, interval: interval} = rule) do
    parts = ["FREQ=#{String.upcase(to_string(freq))}", "INTERVAL=#{interval}"]
    parts = if c = Map.get(rule, :count), do: parts ++ ["COUNT=#{c}"], else: parts
    parts = if u = Map.get(rule, :until), do: parts ++ ["UNTIL=#{basic_utc(u)}"], else: parts
    Enum.join(parts, ";")
  end

  # -- attendees (INV-1 masking) ------------------------------------------------

  # Present-but-masked (operator impersonation posture): a SINGLE placeholder
  # property, never a per-address ATTENDEE line, never the vt_* token.
  defp attendee_lines(%Samen.Masked{}), do: "X-SAMEN-ATTENDEES:#{@mask}\r\n"

  # Absent (operator API-key posture, AshJsonApi's omission convention):
  # mask-by-omission — no attendee property at all.
  defp attendee_lines(%Ash.ForbiddenField{}), do: ""

  defp attendee_lines(nil), do: ""

  # Clear (tenant own-org / operator-with-grant): PiiResolution's revealed
  # plaintext for a composite field is the JSON-encoded entries list (the
  # Samen.Vault.Change plaintext form for composite PII, ADR-036 §10 "left
  # exactly as before — the original value is stored byte-for-byte").
  defp attendee_lines(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, entries} when is_list(entries) ->
        Enum.map_join(entries, "", &attendee_line/1)

      _ ->
        ""
    end
  end

  defp attendee_lines(_other), do: ""

  defp attendee_line(%{"address" => address} = entry) do
    case Map.get(entry, "label") do
      nil -> "ATTENDEE:mailto:#{escape(address)}\r\n"
      label -> "ATTENDEE;CN=#{escape(label)}:mailto:#{escape(address)}\r\n"
    end
  end

  defp attendee_line(_other), do: ""
end
