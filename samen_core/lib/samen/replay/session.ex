defmodule Samen.Replay.Session do
  @moduledoc """
  One captured tenant LiveView session (ADR-052 §2.2). Token-only: the org id, the actor as
  the P1 HMAC pseudonym (`actor_ref`, unlinkable once the subject's key is shredded — never a
  principal id or a name), the view MODULE name and its MD5 (P3's code-drift marker), timing,
  a bounded exit enum and counters. The captured content lives in `Samen.Replay.Frame` rows.

  Kernel-only writes (`Samen.Replay.Store`); tenant reads are org-scoped through
  `Samen.Policy.OrgScope`. TTL: `Samen.Replay.retention_specs/1` (default 14 days, max 90).
  """
  use Samen.Resource,
    framework: true,
    otp_app: :samen_core,
    domain: Samen.Replay.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "rps"

  require Samen.Repo

  # what a person saw and did: read from the member role up (Samen.Transformers.SuiteReadRights)
  samen do
    read_role(:member)
  end

  resource do
    description(
      "A recorded visit of one page, for replay, kept for 14 days unless the app sets another time up to 90. The framework writes it, in an organization that has recording switched on, and only if the person did something. Reads need the member role in the actor's own organization."
    )
  end

  postgres do
    table("replay_session")
    repo(Samen.Repo.compiled!(:samen_replay_repo))
  end

  attributes do
    # `HMAC(psk_S, subject_id)` (`Samen.WideEvent.for_subject/2`) — a pseudonym, never the id.
    attribute(:actor_ref, :string, public?: true,
      description: "Pseudonym of who was recorded, made with the key of that person. It is no id, and nothing links it to them once the key is destroyed."
    )
    # The LiveView module name — a code identifier.
    attribute(:view, :string, public?: true, allow_nil?: false,
      description: "Module name of the page that was recorded, such as MyAppWeb.ContactsLive."
    )
    # Hex MD5 of the view module at capture time.
    attribute(:view_md5, :string, public?: true,
      description: "Fingerprint of the page's code when it was recorded; the player compares it with today's to say that the page has changed since."
    )
    attribute(:started_at, :utc_datetime_usec, public?: true, allow_nil?: false,
      description: "When the recording began, which is when the page connected."
    )
    attribute(:ended_at, :utc_datetime_usec, public?: true,
      description: "When the recording was stored, shortly after the page was left."
    )

    attribute(:exit_reason, :atom,
      public?: true,
      constraints: [one_of: [:normal, :shutdown, :killed, :crash]],
      description: "How the page ended: normal and shutdown when it was left or closed, killed when the system stopped it, crash for an error."
    )

    attribute(:frame_count, :integer, public?: true, allow_nil?: false, default: 0,
      description: "Number of steps stored for this visit, the last one included."
    )
    attribute(:byte_count, :integer, public?: true, allow_nil?: false, default: 0,
      description: "Size of the steps as counted while recording, which the size limit of a visit is held against."
    )
    attribute(:interaction_count, :integer, public?: true, allow_nil?: false, default: 0,
      description: "Number of things the person did, such as clicks and submits. A visit without any is not stored."
    )
    # Frames the persist-time schema validator refused (never stored).
    attribute(:rejected_count, :integer, public?: true, allow_nil?: false, default: 0,
      description: "Number of steps left out because they did not pass the check that keeps readable text out of a recording."
    )
    attribute(:truncated, :boolean, public?: true, allow_nil?: false, default: false,
      description: "Whether recording stopped early because the visit reached the limit of steps or of size."
    )
  end

  actions do
    defaults([:read, :destroy])

    create :record do
      description("Persist a finished capture session (kernel-only: Samen.Replay.Store).")

      accept([
        :org_id,
        :actor_ref,
        :view,
        :view_md5,
        :started_at,
        :ended_at,
        :exit_reason,
        :frame_count,
        :byte_count,
        :interaction_count,
        :rejected_count,
        :truncated
      ])

      # The last line (ADR-052 §2.2.1 gate fix): every write, whoever makes it and whether or
      # not it is authorized, passes the replay row guard.
      validate({Samen.Replay.RowGuard, row: :session})
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(Samen.Policy.OrgScope)
    end

    # Kernel-only writes: the monitor's finalizer persists, the retention sweep deletes —
    # both run with `authorize?: false` under no tenant actor.
    policy action_type([:create, :destroy]) do
      forbid_if(always())
    end
  end
end
