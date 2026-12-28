defmodule Samen.Scopes.Calendar.Blueprint do
  @moduledoc false
  # Resource-definition macro for the **Calendar** scope (F2; spec §F2/§F8).
  #
  # One resource: **`Event`** — an Event/Meeting (`kind` distinguishes the two,
  # mirroring `Samen.Scopes.Work.Task.kind`'s `:meeting` value — a Calendar
  # `Event` with `kind: :meeting` IS the "Meeting" the spec names, not a second
  # resource) with start/end, a 🔒 vaulted attendee list, a location string, and
  # an optional recurrence rule (`Samen.Scopes.Calendar.Recurrence`).
  #
  # ## PII map (INV-1)
  #
  # | Attribute | Classification | Vault? |
  # |---|---|---|
  # | `attendees` | PII (composite `Samen.Type.Emails`) | **yes** — `vault :pii_attendees` |
  # | `kind`, `title`, `description`, `location`, `timezone` | freeform/bounded, non-PII | no |
  # | `starts_at`, `ends_at`, `recurrence`, `custom`, `owner_id`, ids/timestamps | non-PII | no |
  #
  # `location`/`description` are freeform authored content (Work `Task.title`/
  # `.body` parity) — default-deny-CDC-excluded, not vaulted; a vertical whose
  # location genuinely identifies a natural person's home address should route
  # through `Samen.Type.Address` + `vault :pii_address` at ITS OWN mount (H4),
  # same posture as the H3 URL "personal-profile" caveat — out of this
  # substrate scope, which ships a plain string location (spec F2 names
  # "location" as a bare field, not the H4 composite).
  #
  # ## Recurrence (F2 "recurrence rule")
  #
  # `recurrence` is a plain `:map` (`Samen.Scopes.Calendar.Recurrence.rule()`
  # shape once cast) — not persisted as a computed occurrence list. Expansion
  # (`Recurrence.expand/4,5`) is a PURE, BOUNDED, deterministic function of
  # `(starts_at, recurrence, window)` — see that module's moduledoc for the
  # DST-safety design (deliberately NOT the digest fixed-offset shape).
  #
  # ## Soft-delete (ADR-040 §5.9)
  #
  # `archivable: true` — a Calendar `Event` is a user-managed noun (class-(L)/
  # (M)/(A) exclusions don't apply). No cascade children (single-resource scope).
  #
  # ## Storage-name discipline
  #
  # Every column is `<abbrev>_<name>`; the vaulted composite `attendees`
  # materializes with NO `pii_` prefix (composite convention, ADR-036 D4/H4 —
  # same as `full_name`/`emails` elsewhere), so its physical column is
  # `<abbrev>_attendees`.

  defmacro define_event(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Calendar.Event — an Event or Meeting (`kind` distinguishes; F2). Start/end,
        a 🔒 vaulted attendee list (`Samen.Type.Emails`, `vault: :pii_attendees`),
        a plain-string location, and an optional recurrence rule expanded via
        `Samen.Scopes.Calendar.Recurrence.expand/4,5` (never persisted as an
        occurrence list — a single row IS the series). Org-scoped. Archivable
        (ADR-040 §5.9).

        `timezone` is an IANA zone name, `"Etc/UTC"` by default. An event that repeats stays at the same time on the clock of
        that zone: pass it to the expansion as `time_zone:`. The calendar file names it for such an event.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "A calendar event or meeting with start and end times, a vault-routed attendee list and an optional repeat rule held on the one row. Archivable. Creating, updating and destroying need the member role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["calendar entry"])
          field(:starts_at, synonyms: ["start time"])
          field(:ends_at, synonyms: ["end time"])
        end

        postgres do
          table("#{unquote(abbrev)}_event")
          repo(unquote(repo))
        end

        attributes do
          attribute(:kind, :atom,
            public?: true,
            default: :event,
            constraints: [one_of: [:event, :meeting]],
            description: "Tells a plain event from a meeting that people attend; event is the default."
          )

          attribute(:title, :string,
            public?: true,
            description: "Short name shown in lists and exported as the calendar SUMMARY."
          )

          attribute(:description, :string,
            public?: true,
            description: "Longer free-text notes about the event, exported as the calendar DESCRIPTION."
          )

          attribute(:starts_at, :utc_datetime_usec,
            public?: true,
            allow_nil?: false,
            description: "When the event begins, as a UTC instant; required. A recurring event repeats at this same UTC time of day."
          )

          attribute(:ends_at, :utc_datetime_usec,
            public?: true,
            description: "When the event ends, as a UTC instant; optional, and exported as the calendar end. A write that puts it before the start is refused."
          )

          attribute(:location, :string,
            public?: true,
            description: "Where the event happens, as free text such as a room, building or meeting link, exported as the calendar LOCATION; not a link to a Location record."
          )

          # The zone a repeating event stays at the same local time in (`time_zone:` of Recurrence.expand/5).
          attribute(:timezone, :string,
            public?: true,
            default: "Etc/UTC",
            description: "Time zone of the event, such as Europe/Amsterdam; Etc/UTC by default. A repeating event stays at the same local time in it, in summer and in winter. The stored times are UTC."
          )

          # Samen.Scopes.Calendar.Recurrence.rule() shape once cast, or nil
          # (not recurring). Non-PII (bounded freq/interval/count/until scalars).
          attribute(:recurrence, :map,
            public?: true,
            description: "Optional repeat rule for the series this one row stands for: freq (daily, weekly, monthly or yearly), interval (1 by default), and optional count and until. A create or update with a malformed rule is refused; one expansion lists at most 366 occurrences."
          )

          attribute(:custom, :map, public?: true)

          # Plain uuid — mirrors Samen.Scopes.Work.Task.owner_id (no cross-scope
          # coupling to a specific Identity module shape at mount time).
          attribute(:owner_id, :uuid,
            public?: true,
            description: "Id of the user who owns the event, stored as a plain uuid rather than a link to a user row; the person who writes or an active member of the organization."
          )
        end

        pii do
          vault(:pii_attendees)
          # Composite PII: attendees routes by vault name (no pii_ prefix on column).
          pii_attribute(:attendees, Samen.Type.Emails,
            vault: :pii_attendees,
            description: "Email addresses of the people invited, each with an optional label; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
        end

        # The owner is the person who writes, or an active member of the organization (Samen.Policy.OwnerInOrg).
        changes do
          change(Samen.Policy.OwnerInOrg)
        end

        validations do
          # Fail-honest at write time (see Samen.Scopes.Calendar.Recurrence
          # moduledoc) — a malformed rule is refused here, never silently
          # persisted to surface as a raised error at the first ICS export.
          validate(Samen.Scopes.Calendar.RecurrenceGuard, on: [:create, :update])
          # An event never ends before it starts (an update is compared against the stored other instant).
          validate(Samen.Scopes.Calendar.EndsAfterStarts, on: [:create, :update])
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
            authorize_if(always())
          end
        end
      end
    end
  end
end
