defmodule Samen.Notifications.Digest do
  @moduledoc """
  The C8 notification-digest scheduler (spec §C8; c11 ruling; T30) —
  vendor-generic, family-agnostic (INV-4): batches a recipient's UNREAD
  `Notification` rows into ONE email per due cadence window and sends it
  through the SAME `Samen.Delivery.Chokepoint` every other family uses.

  ## Cadence + timezone (c11: "Daily digest default, per-user cadence pref
  (off/daily/weekly), timezone-aware from existing user prefs")

  Read from the RESERVED `event_type == "__digest__"` sentinel row on
  `Samen.Scopes.Primitives.Blueprint`'s `NotificationPreference` (see that
  module's moduledoc for why it rides the existing preference resource rather
  than a new one). No row for a recipient means the c11 DEFAULT applies:
  `digest_cadence: :daily`, `digest_timezone: "Etc/UTC"`.

  The time zone is the recipient's own (`Samen.Identity.TimeZone`): what they chose, else the default of the organization, else the app's. A
  `digest_timezone` other than `"Etc/UTC"` comes before it.

  `due?/4` is PURE and time-travel testable — `run/2`'s `now` is an explicit
  argument (never `DateTime.utc_now/0` internally), so tests advance the clock
  instead of sleeping. `digest_last_sent_at` is the watermark: a digest is due when the last one was sent on an earlier day (`:daily`), or seven
  days ago (`:weekly`), or never, AND the recipient's LOCAL wall-clock hour has reached the send hour (08:00). Days are counted in the
  recipient's zone, so the digest stays at the same local hour when the clock changes.

  ## Batching -> ONE send (never per-notification)

  Exactly one `Samen.Delivery.Chokepoint.send/2` call per due recipient,
  regardless of how many unread notifications exist — the digest CONTENT lists
  bounded `event_type` + count pairs (e.g. `"invoice.created: 2"`), never the
  raw vaulted `rendered_body` of any individual notification (no per-item
  reveal-grant machinery needed; a recipient's own resolved address/name IS
  legitimately theirs to see on the send plane).

  ## Masked-render rules (INV-1)

  The digest body is built via `Samen.Delivery.Rendering.render_for_send/4` —
  the SAME masking seam every other C2/C3 send uses (never a bespoke plaintext
  path) — and `Samen.Delivery.RenderedEmail.provider_payload/1` (fail-closed:
  raises on a `%Samen.Masked{}` value or a `vt_` token) gates the outbound
  payload before it ever reaches the adapter config. A digest built for an
  operator-preview plane therefore masks exactly like every other C3 render;
  see `samen_core/test/delivery/digest_test.exs` for the green/red/sabotage
  three-proof.

  ## Configuration

  Reads `notification_module` / `preference_module` / `repo` from the SAME
  `config :samen_core, Samen.Notifications.Engine, ...` slot every host
  already wires (no duplicate config needed); `opts` may override any of
  them plus:

    * `:recipient_loader` — required, `fn(org_id, recipient_id) -> {:ok,
      %{struct: recipient, resource: resource_module}} | :error` (host-specific:
      only the host knows which resource a `recipient_id` names — mirrors the
      reference delivery adapter's `:resolve_recipient` injectable-glue
      precedent, ADR-038 §4.1).
    * `:fallback_adapter` / `:fallback_config` — threaded to `Chokepoint.send/2`
      exactly like every other C2 family.
    * `:env` — threaded to `Chokepoint.send/2` (`:test` enables the LocalSink
      fallback).
  """

  use Gettext, backend: Samen.Gettext

  require Ash.Query

  alias Samen.Delivery.{Chokepoint, Message, Rendering}
  alias Samen.Delivery.RenderedEmail
  alias Samen.Identity.{Reader, Suspended}
  alias Samen.TimeZones

  @send_local_hour 8

  @cadence_days %{"daily" => 1, "weekly" => 7}

  @doc "The moment on the clock of `timezone`; one that is no zone, or `nil`, is the app's default (`Samen.TimeZones`)."
  @spec to_local(DateTime.t(), String.t() | nil) :: DateTime.t()
  def to_local(%DateTime{} = at, timezone), do: TimeZones.shift(at, TimeZones.resolve([timezone]))

  @doc """
  PURE due-check (no I/O, no sleep — time-travel testable). `cadence` is
  `:off | :daily | :weekly` (or the equivalent string); `last_sent_at` nil
  means never sent.
  """
  @spec due?(atom() | String.t() | nil, String.t() | nil, DateTime.t() | nil, DateTime.t()) :: boolean()
  def due?(cadence, _timezone, _last_sent_at, _now) when cadence in [nil, "off", :off], do: false

  def due?(cadence, timezone, last_sent_at, %DateTime{} = now) do
    days = Map.fetch!(@cadence_days, to_string(cadence))
    local = to_local(now, timezone)
    local.hour >= @send_local_hour and (is_nil(last_sent_at) or Date.diff(local, to_local(last_sent_at, timezone)) >= days)
  end

  @doc """
  Run one digest pass at `now`. Returns a list of per-recipient outcomes:
  `{:sent, org_id, recipient_id, unread_count}` | `{:skipped, org_id,
  recipient_id, :not_due | :no_unread | :suspended}` | `{:error, org_id, recipient_id, reason}`.
  """
  @spec run(DateTime.t(), keyword()) :: [tuple()]
  def run(%DateTime{} = now, opts \\ []) do
    notification_mod = fetch!(opts, :notification_module)
    preference_mod = fetch!(opts, :preference_module)
    repo = fetch!(opts, :repo)
    recipient_loader = fetch!(opts, :recipient_loader)

    for {org_id, recipient_id} <- unread_recipients(notification_mod) do
      process_recipient(org_id, recipient_id, notification_mod, preference_mod, repo, recipient_loader, now, opts)
    end
  end

  # ---------------------------------------------------------------------------

  defp process_recipient(org_id, recipient_id, notification_mod, preference_mod, repo, recipient_loader, now, opts) do
    pref = digest_preference(preference_mod, org_id, recipient_id)
    cadence = pref_field(pref, :digest_cadence, :daily)
    last_sent_at = pref_field(pref, :digest_last_sent_at, nil)
    # how the recipient reads costs a query, and a digest that is off needs none
    reader = if cadence not in [nil, "off", :off], do: Reader.of_recipient(org_id, recipient_id)

    cond do
      is_nil(reader) or not due?(cadence, timezone(pref, reader), last_sent_at, now) ->
        {:skipped, org_id, recipient_id, :not_due}

      # nobody of a suspended organization can open what the digest names; the watermark stays, so the first one after it has everything
      (closed = Suspended.closed(org_id)) != {:ok, false} ->
        if closed == {:ok, true}, do: {:skipped, org_id, recipient_id, :suspended}, else: {:error, org_id, recipient_id, :suspension_unread}

      true ->
        unread = unread_notifications(notification_mod, org_id, recipient_id)

        if unread == [] do
          {:skipped, org_id, recipient_id, :no_unread}
        else
          case send_digest(org_id, recipient_id, reader, unread, recipient_loader, opts) do
            :ok ->
              advance_watermark(preference_mod, repo, org_id, recipient_id, pref, now)
              {:sent, org_id, recipient_id, length(unread)}

            {:error, reason} ->
              {:error, org_id, recipient_id, reason}
          end
        end
    end
  end

  # `Etc/UTC` is what the column holds for everybody who never chose.
  defp timezone(%{digest_timezone: chosen}, reader) when chosen not in [nil, "Etc/UTC"], do: if(TimeZones.known?(chosen), do: chosen, else: reader.time_zone)
  defp timezone(_pref, reader), do: reader.time_zone

  defp pref_field(nil, :digest_cadence, default), do: default
  defp pref_field(nil, :digest_last_sent_at, default), do: default
  defp pref_field(pref, field, _default), do: Map.get(pref, field)

  # `org_id`/`inserted_at`/`updated_at` are the Samen.Resource "core columns"
  # (`Samen.Transformers.CoreAttributes`) — NOT select-by-default (the
  # `Samen.RedPath`/`Samen.Identity.Invite`/`Samen.Auth.SessionCreate` house
  # idiom: `Ash.Query.select([:id, :org_id, ...])` whenever a caller genuinely
  # needs the value back, rather than relying on the default read).

  defp unread_recipients(notification_mod) do
    notification_mod
    |> Ash.Query.filter(status != :read)
    |> Ash.Query.select([:id, :org_id, :recipient_id])
    # authz-scope: system-plane digest fan-out sweep — cross-org BY DESIGN (the worker walks
    # every org's unread rows to fan out per-(org, recipient) digests); ids only, no PII
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.org_id, &1.recipient_id})
    |> Enum.uniq()
  end

  defp unread_notifications(notification_mod, org_id, recipient_id) do
    notification_mod
    |> Ash.Query.filter(org_id == ^org_id and recipient_id == ^recipient_id and status != :read)
    |> Ash.Query.select([:id, :org_id, :recipient_id, :event_type, :status])
    |> Ash.read!(authorize?: false)
  end

  defp digest_preference(preference_mod, org_id, recipient_id) do
    preference_mod
    |> Ash.Query.filter(org_id == ^org_id and recipient_id == ^recipient_id and event_type == "__digest__")
    |> Ash.Query.select([:id, :org_id, :recipient_id, :event_type, :digest_cadence, :digest_timezone, :digest_last_sent_at])
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp advance_watermark(preference_mod, _repo, org_id, recipient_id, nil, now) do
    preference_mod
    |> Ash.Changeset.for_create(:create, %{
      org_id: org_id,
      recipient_id: recipient_id,
      event_type: "__digest__",
      digest_last_sent_at: DateTime.truncate(now, :second)
    })
    |> Ash.create!(authorize?: false)
  end

  defp advance_watermark(_preference_mod, _repo, _org_id, _recipient_id, pref, now) do
    pref
    |> Ash.Changeset.for_update(:update, %{digest_last_sent_at: DateTime.truncate(now, :second)})
    |> Ash.update!(authorize?: false)
  end

  defp send_digest(org_id, recipient_id, reader, unread, recipient_loader, opts) do
    case recipient_loader.(org_id, recipient_id) do
      {:ok, %{struct: recipient, resource: resource}} ->
        message = %Message{send_id: Ash.UUID.generate(), org_id: org_id, to_subscriber_id: recipient_id}

        # `:render_opts` (NOT this module's own `:repo`, which names the
        # Ash/notification repo) threads `:repo`/`:vault`/`:grant` to the
        # PiiResolution seam — a distinct concept, kept in its own key so the
        # two never collide.
        render_opts = Keyword.get(opts, :render_opts, [])

        rendered =
          Rendering.render_for_send(
            message,
            recipient,
            resource,
            Keyword.merge(render_opts,
              template: &digest_template(unread, &1),
              language: reader.language,
              time_zone: reader.time_zone
            )
          )

        # Fail-closed INV-1 gate: raises on a %Masked{} value or a vt_ token —
        # a masked/unresolved render can NEVER reach the send config.
        payload = RenderedEmail.provider_payload(rendered)

        content = %{
          subject: payload.subject,
          text_body: payload.text_body,
          html_body: payload[:html_body],
          resolve_recipient: fn _msg -> {:ok, payload.to} end
        }

        case Chokepoint.send(message,
               fallback_adapter: Keyword.get(opts, :fallback_adapter),
               fallback_config: Keyword.get(opts, :fallback_config, %{}),
               content: content,
               env: Keyword.get(opts, :env, :prod)
             ) do
          {:ok, _receipt} -> :ok
          {:error, reason} -> {:error, reason}
        end

      :error ->
        {:error, :no_recipient}
    end
  end

  # Bounded event_type + count pairs ONLY — never a per-notification rendered
  # body (no PII beyond the recipient's own resolved to/name).
  defp digest_template(unread, %{to: to, name: name}) do
    counts = Enum.frequencies_by(unread, & &1.event_type)
    count = length(unread)
    hello = dgettext("mail", "Hello %{name},", name: name)
    sent_to = dgettext("mail", "This message was sent to %{address}.", address: to)
    unread = dngettext("mail", "You have %{count} unread notification:", "You have %{count} unread notifications:", count)

    lines_text = counts |> Enum.map(fn {type, n} -> "  - #{type}: #{n}" end) |> Enum.join("\n")

    # HTML body: every sentence, with the recipient/tenant-derived values (name, to) in it, AND the
    # event_type strings are escaped through the sanctioned `Phoenix.HTML.Safe`
    # seam (`Rendering.html_safe/1`) — the SAME protocol `%Samen.Masked{}`
    # implements, so plaintext is entity-encoded (F3 XSS fix, T111) and a masked
    # value still renders `••••`. Counts are integers (no escaping needed).
    lines_html =
      counts
      |> Enum.map_join("", fn {type, n} -> "<li>#{Rendering.html_safe(type)}: #{n}</li>" end)

    subject = dngettext("mail", "Your digest: %{count} update", "Your digest: %{count} updates", count)
    text_body = "#{hello}\n\n#{sent_to}\n#{unread}\n#{lines_text}\n"
    html_body = "<p>#{Rendering.html_safe(hello)}</p><p>#{Rendering.html_safe(sent_to)}</p><p>#{Rendering.html_safe(unread)}</p><ul>#{lines_html}</ul>"

    {subject, text_body, html_body}
  end

  defp fetch!(opts, key) do
    Keyword.get(opts, key) || Application.get_env(:samen_core, Samen.Notifications.Engine, [])[key] ||
      raise "Samen.Notifications.Digest: missing required #{inspect(key)} (pass as an opt or " <>
              "`config :samen_core, Samen.Notifications.Engine, #{key}: ...`)"
  end
end
