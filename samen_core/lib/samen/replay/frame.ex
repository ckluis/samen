defmodule Samen.Replay.Frame do
  @moduledoc """
  One captured frame of a `Samen.Replay.Session` (ADR-052 §2.2). `payload` is JSONB — the
  ENCODED, schema-validated output of `Samen.Replay.Sanitizer` (`Samen.Replay.FrameSchema`): a
  tree with no bare string in it, scannable by the `no_plaintext_pii` DB tiers and the
  destruction oracle like any other column.
  """
  use Samen.Resource,
    framework: true,
    otp_app: :samen_core,
    domain: Samen.Replay.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "rpf"

  require Samen.Repo

  # what a person saw and did: read from the member role up (Samen.Transformers.SuiteReadRights)
  samen do
    read_role(:member)
  end

  resource do
    description(
      "One step of a recorded visit: a page drawn, something the person did, or the end. The framework writes it and nobody changes it. Reads need the member role in the actor's own organization."
    )
  end

  meaning do
    field(:at_ms, units: "milliseconds")
  end

  postgres do
    table("replay_frame")
    repo(Samen.Repo.compiled!(:samen_replay_repo))
  end

  attributes do
    attribute(:session_id, :uuid, public?: true, allow_nil?: false,
      description: "The recorded visit this step belongs to."
    )
    attribute(:seq, :integer, public?: true, allow_nil?: false,
      description: "Position of the step in its visit, counted from 1; a number may be missing where a step was left out."
    )

    attribute(:kind, :atom,
      public?: true,
      allow_nil?: false,
      constraints: [
        one_of: [:mount, :params, :event, :component_event, :render, :info, :exit, :truncated]
      ],
      description: "What the step is: the page opening, a change of its address, an event of the page or of a part of it, a redraw, a message from the system, the end, or the point where a limit stopped the recording."
    )

    # Milliseconds since the session opened.
    attribute(:at_ms, :integer, public?: true, allow_nil?: false,
      description: "Time from the start of the visit to this step."
    )
    attribute(:payload, :map, public?: true, allow_nil?: false, default: %{},
      description: "What the step holds, as checked data without readable text: records appear as references, which the player resolves with the rights of whoever watches."
    )
  end

  # The player reads a stored row through these, never through the typed `kind` / `payload`
  # attributes: a row written past `RowGuard` (raw SQL) with a kind outside the closed set or a
  # payload that is not an object would fail the typed cast and take the WHOLE session read
  # with it. As text, every row loads; `Samen.Replay.Decoder` then degrades a bad one to a
  # single `:invalid` frame (ADR-052 §2.4.1).
  calculations do
    calculate(:stored_kind, :string, expr(fragment("(?)::text", kind)))
    calculate(:stored_payload, :string, expr(fragment("(?)::text", payload)))
  end

  identities do
    identity(:session_seq, [:session_id, :seq])
  end

  actions do
    defaults([:read, :destroy])

    create :record do
      description("Persist one frame (kernel-only: Samen.Replay.Store).")
      accept([:org_id, :session_id, :seq, :kind, :at_ms, :payload])

      # The last line (ADR-052 §2.2.1 gate fix): every write, whoever makes it and whether or
      # not it is authorized, passes the replay row guard.
      validate({Samen.Replay.RowGuard, row: :frame})
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action_type([:create, :destroy]) do
      forbid_if(always())
    end
  end
end
