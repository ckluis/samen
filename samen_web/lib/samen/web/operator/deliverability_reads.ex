defmodule Samen.Web.Operator.DeliverabilityReads do
  @moduledoc false
  # Operator per-tenant deliverability read layer (R2, T114; `_orch/ux/dogfood-report.md`
  # R3 — P4 job-test 3, "why didn't this tenant get their email?"). Surfaces the T28/T30
  # delivery substrate: `Samen.Delivery.EmailEvent` (`dlv_email_event` — the webhook-
  # confirmed delivery/bounce/complaint/open/click history) and `Samen.Delivery.Suppression`
  # (`dlv_suppression` — the current suppression fact) for ONE tenant org, cross-tenant
  # (an operator drilling into ANY tenant org, not just the operator's own book).
  #
  # ## Recipient resolution — the ONLY new masking-relevant code this task adds
  #
  # Both `dlv_email_event` and `dlv_suppression` are, BY DESIGN, token-blind: no PII
  # column exists on either (ADR-038 §4.4 / the `Suppression` moduledoc). Every
  # recipient reference is an opaque `subscriber_id`. Resolving "who" for display
  # looks the id up as an `Identity.User` in the SAME org (the identity blueprint
  # every host mounts — the only family this framework-level surface can resolve
  # generically; a marketing/CRM-family subscriber_id that isn't a User row
  # resolves to `nil` and renders by its bounded id, NEVER fabricated) and then runs
  # it through `Samen.Api.PiiResolution.resolve/4` — the SAME chokepoint every other
  # framework read uses. This module holds no masking logic of its own.
  #
  # ## The operator actor (mirrors `Samen.Delivery.Rendering.operator_plane_actor/0`)
  #
  # This is a CROSS-TENANT lookup (the operator can view ANY tenant org's delivery
  # state, not only its own book), so it does not ride `Samen.Web.Operator.scope/1`
  # (which is the operator ORG's own tenant-plane scope). Instead it uses the SAME
  # "operator previewing tenant PII without a live impersonation session" actor
  # shape `Samen.Delivery.Rendering` already ships for operator message previews:
  # `plane: :operator` + an impersonation marker — masked-but-PRESENT (`••••`) by
  # default, PLAINTEXT the moment a live `Samen.Reveal` grant covers the specific
  # subscriber (the SAME T1.6 reveal-grant model every other operator PII read
  # honors). No new masking rule is invented here.

  require Ash.Query

  alias Samen.Delivery.{EmailEvent, StoppedAddress, Suppression}
  alias Samen.Web.Mount
  alias Samen.Web.Reads.Guard

  @lookup_limit 200

  @doc """
  Assemble ONE tenant org's delivery/suppression state. Returns
  `%{events:, suppressions:, suppressed_subscriber_ids:, unfinished_addresses:}` — `events`/`suppressions`
  rows carry a `:__recipient__` key (`%{name:, email:}`, each possibly `%Masked{}`,
  or `nil` when the subscriber_id does not resolve to a known `Identity.User`).
  `suppressed_subscriber_ids` is a `MapSet` of every currently-suppressed
  subscriber, so a delivery-timeline row can flag itself "suppressed" without a
  second read. A pane whose read FAILED is empty in the map but named in the additive `:failed` key
  (a subset of `[:events, :suppressions, :unfinished_addresses]`): the two panes are read — and fail — independently, so the
  screen can say "couldn't load" for one without blanking the other, and never prints "No delivery
  events" for an outage. When `:suppressions` failed the per-event "suppressed" flag is unknown.
  `unfinished_addresses` is how many persons are on a list while their addresses are not stopped yet (`Samen.Delivery.StoppedAddress`).
  """
  @spec deliverability(Mount.t(), map(), String.t(), keyword()) :: map()
  def deliverability(mount, actor, org_id, opts \\ []) do
    events =
      Guard.run(:operator_deliverability_events, org_id, fn ->
        mount.repo
        |> EmailEvent.list_for_org(org_id, limit: @lookup_limit)
        |> Enum.map(&with_recipient(&1, mount, actor, opts))
      end)

    suppressions =
      Guard.run(:operator_deliverability_suppressions, org_id, fn ->
        mount.repo
        |> Suppression.list_for_org(org_id, limit: @lookup_limit)
        |> Enum.map(&with_recipient(&1, mount, actor, opts))
      end)

    unfinished = Guard.run(:operator_deliverability_stopped_addresses, org_id, fn -> StoppedAddress.unfinished(mount.repo, org_id) end)

    suppressions_list = Guard.value(suppressions, [])

    %{
      events: Guard.value(events, []),
      suppressions: suppressions_list,
      suppressed_subscriber_ids: MapSet.new(suppressions_list, & &1.subscriber_id),
      unfinished_addresses: Guard.value(unfinished, 0),
      failed: for({key, result} <- [events: events, suppressions: suppressions, unfinished_addresses: unfinished], Guard.unavailable?(result), do: key)
    }
  end

  defp with_recipient(row, mount, actor, opts) do
    case resolve_recipient_result(mount, actor, row.org_id, row.subscriber_id, opts) do
      {:ok, recipient} -> row |> Map.put(:__recipient__, recipient) |> Map.put(:__recipient_failed__, false)
      # A failed lookup is NOT an unknown recipient: the row says "couldn't load" (not "unknown").
      {:error, :unavailable} -> row |> Map.put(:__recipient__, nil) |> Map.put(:__recipient_failed__, true)
    end
  end

  @doc """
  Resolve `subscriber_id` (opaque, org-scoped) to its display identity — a
  `%{name:, email:}` map whose values are plaintext (operator-with-grant),
  `%Samen.Masked{}` (operator-without-grant, renders `••••`), or absent fields
  per the SAME `Samen.Api.PiiResolution` rules every framework read follows.
  `nil` when no `Identity.User` matches (honest "cannot resolve", never a
  fabricated identity). `opts` (`:repo`/`:grant`/`:vault`) pass straight to the
  resolver — production callers pass none (the real configured
  `Samen.Reveal` grant checker decides); tests inject a grant stub.
  """
  @spec resolve_recipient(Mount.t(), map(), String.t(), String.t() | nil, keyword()) :: map() | nil
  def resolve_recipient(mount, actor, org_id, subscriber_id, opts) do
    case resolve_recipient_result(mount, actor, org_id, subscriber_id, opts) do
      {:ok, recipient} -> recipient
      {:error, :unavailable} -> nil
    end
  end

  @doc """
  `resolve_recipient/5` with the failure kept apart from "unknown": `{:ok, nil}` is an honest unresolvable
  recipient (no such user), `{:error, :unavailable}` is a lookup that FAILED (reported by name and
  exception module). Fail-CLOSED either way: never plaintext, never a guessed identity.
  """
  @spec resolve_recipient_result(Mount.t(), map(), String.t(), String.t() | nil, keyword()) ::
          {:ok, map() | nil} | {:error, :unavailable}
  def resolve_recipient_result(_mount, _actor, _org_id, nil, _opts), do: {:ok, nil}

  def resolve_recipient_result(mount, actor, org_id, subscriber_id, opts) do
    case find_user(mount, org_id, subscriber_id) do
      nil ->
        {:ok, nil}

      user ->
        [resolved] =
          Samen.Api.PiiResolution.resolve(
            [user],
            Mount.resource(mount, User),
            actor,
            Keyword.put_new(opts, :repo, mount.repo)
          )

        {:ok, %{name: resolved.full_name, email: resolved.emails}}
    end
  rescue
    e ->
      # Per-row enrichment, fail-CLOSED: an unresolvable recipient renders as unresolved ("—"),
      # never as plaintext and never as a guessed identity. The failure is reported by name and
      # exception module (the row itself — the delivery fact — still renders).
      Guard.report(:operator_deliverability_recipient, org_id, e)
      {:error, :unavailable}
  end

  defp find_user(mount, org_id, subscriber_id) do
    Mount.resource(mount, User)
    |> Ash.Query.ensure_selected([:id, :org_id, :full_name, :emails])
    |> Ash.Query.filter(id == ^subscriber_id and org_id == ^org_id)
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end
end
