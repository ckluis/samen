defmodule Samen.Web.Settings.RevealTrail do
  @moduledoc false
  # What the organisation's Security page and its approval queue say about a reveal besides the stored event (ADR-056 D4):
  # which operator it is about, which record, and what a grant covers.
  #
  # * The record is named by its ID, with a link to the organisation's own record screen (`links/4`). No field of the record
  #   is read here.
  # * The operator is the REQUESTER (`operators/3`): the event of a grant, a denial or an end stores who made that event, which
  #   is the approver or the system.

  import Ecto.Query, only: [from: 2]

  alias Samen.Reveal.{RevealGrant, RevealRequest}
  alias Samen.Web.{Mount, Records}
  alias Samen.Web.Reads.Guard

  @typedoc "A row of the Security page's reveal ledger."
  @type row :: %{
          label: String.t(),
          operator: String.t(),
          record: String.t(),
          path: String.t() | nil,
          detail: String.t(),
          by: String.t(),
          at: DateTime.t() | nil
        }

  @doc "The ledger rows of `events` (`Samen.AuditChain.reveal_events_result/2`, read for `org_id`), in their order."
  @spec rows(Mount.t(), Samen.Scope.t() | nil, String.t(), [map()]) :: [row()]
  def rows(%Mount{} = mount, scope, org_id, events) do
    links = links(mount, scope, org_id, Enum.map(events, & &1.subject_id))
    operators = operators(mount, org_id, Enum.map(events, & &1.correlation_id))

    for event <- events do
      {label, detail} = describe(event)

      %{
        label: label,
        operator: operator(label, event, operators),
        record: event.subject_id,
        path: Map.get(links, event.subject_id),
        detail: detail,
        by: event.actor_id,
        at: event.occurred_at
      }
    end
  end

  @doc """
  The record-screen path of each of `ids` that is a record of `org_id` on a screen the page's router mounts, as `%{id => path}`.
  An id with no entry is shown as text: no screen is mounted, it is no record of this organisation, or the lookup failed. The
  record screen is a tenant page, so a settings page on the operator plane links nothing.
  """
  @spec links(Mount.t(), Samen.Scope.t() | nil, String.t(), [String.t()]) :: %{String.t() => String.t()}
  def links(%Mount{plane: %{kind: :tenant}} = mount, %Samen.Scope{} = scope, org_id, ids) do
    mount
    |> Mount.label(Samen.UI.Nav.router_label(), nil)
    |> Samen.UI.Routes.for()
    |> Samen.UI.Routes.record_screens()
    |> Enum.reduce(%{}, fn %{path: path, mount: session}, found ->
      screen = Mount.from_session(session)

      ids = if Samen.Suites.on?(Mount.label(screen, :records_resource, nil)), do: ids, else: []

      for id <- Records.present(screen, scope, ids), into: found do
        {id, path <> "?" <> URI.encode_query([{"org", org_id}, {"focus", id}])}
      end
    end)
  end

  def links(_mount, _scope, _org_id, _ids), do: %{}

  @doc "What a grant covers, for the kernel's window: the sentence both pages use."
  @spec coverage(pos_integer()) :: String.t()
  def coverage(minutes \\ Samen.Reveal.Grants.default_window_minutes()),
    do: "all protected fields of this record, for #{minutes} #{if minutes == 1, do: "minute", else: "minutes"}"

  # The requester behind each correlation id (a request's own id, or its grant's), of this organisation's requests only.
  defp operators(mount, org_id, correlations) do
    ids = for id <- Enum.uniq(correlations), {:ok, uuid} <- [Guard.cast_id(id)], do: uuid

    Guard.run(:settings_reveal_operators, org_id, fn ->
      if ids == [] do
        %{}
      else
        requests = from(q in RevealRequest, where: q.org_id == ^org_id and q.id in ^ids, select: {q.id, q.requestor_id})

        grants =
          from(g in RevealGrant,
            join: q in RevealRequest,
            on: q.id == g.request_id,
            where: q.org_id == ^org_id and g.id in ^ids,
            select: {g.id, g.requestor_id}
          )

        Map.new(mount.repo.all(requests) ++ mount.repo.all(grants))
      end
    end)
  end

  # Who asked is in the request's own event. For the others it is looked up; a failed lookup is said, never left blank.
  defp operator("Reveal requested", event, _operators), do: event.actor_id
  defp operator(_label, event, {:ok, operators}), do: Map.get(operators, event.correlation_id, "not recorded")
  defp operator(_label, _event, {:error, _}), do: "temporarily unavailable"

  # The stored `detail` ("event=requested <reason>") as a label and a sentence.
  defp describe(%{detail: detail, occurred_at: at}) do
    case detail || "" do
      "event=requested" <> reason -> {"Reveal requested", String.trim(reason)}
      "event=granted" <> rest -> {"Reveal granted", granted(String.trim(rest), at)}
      "event=revoked" <> rest -> {"Reveal revoked", String.trim(rest)}
      "event=expired" <> rest -> {"Reveal window expired", expired(String.trim(rest))}
      "event=denied" <> rest -> {"Reveal denied", String.trim(rest)}
      other -> {"Reveal event", String.trim(other)}
    end
  end

  defp granted(rest, at) do
    case ends_at(rest) do
      %DateTime{} = ends -> "#{coverage(max(1, round(DateTime.diff(ends, at) / 60)))}, until #{utc(ends)}"
      nil -> rest
    end
  end

  defp expired(rest) do
    case ends_at(rest) do
      %DateTime{} = ends -> "the window ended #{utc(ends)}"
      nil -> rest
    end
  end

  defp ends_at(text) do
    with [_, iso] <- Regex.run(~r/expires_at=(\S+)/, text), {:ok, ends, _offset} <- DateTime.from_iso8601(iso), do: ends, else: (_ -> nil)
  end

  defp utc(at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
end
