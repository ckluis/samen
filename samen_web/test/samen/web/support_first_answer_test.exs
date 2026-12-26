defmodule Samen.Web.SupportFirstAnswerTest do
  # The ticket page shows how long the first answer took beside the target of the service level: the first message of an agent that is no note.
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.Support.TicketLive
  alias Samen.WebTest.Support.{Conversation, Message, Sla, Ticket}

  defp mk!(resource, org_id, attrs), do: resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org_id), authorize?: false) |> Ash.create!()

  defp message!(org_id, conversation, minutes, attrs) do
    message = mk!(Message, org_id, Map.merge(%{conversation_id: conversation.id, body: "Hello"}, attrs))
    set_start(message, minutes)
  end

  # moves the time a row was made: `minutes` after the ticket's, which is a day ago
  defp set_start(row, minutes) do
    at = DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.add(minutes, :minute)
    import Ecto.Query
    {1, _} = Samen.WebTest.Repo.update_all(from(r in row.__struct__, where: r.id == ^row.id), set: [inserted_at: at])
    row
  end

  defp shown(org_id, ticket) do
    socket =
      %Phoenix.LiveView.Socket{}
      |> Phoenix.Component.assign(samen_mount: build_mount(:support), samen_acting_as: false, return_to: nil, org_id: org_id, ticket_id: ticket.id, active_tab: "details")
      |> TicketLive.load(org_id, ticket.id)

    [_, text] = Regex.run(~r/id="first-answer"[^>]*>([^<]*)</, render_html(TicketLive, socket.assigns))
    String.trim(text)
  end

  test "the first message of an agent counts, in any conversation; a note, the customer and another ticket do not" do
    org_id = Seeds.seed_all().org_id
    level = mk!(Sla, org_id, %{name: "standard", first_response_minutes: 45})
    ticket = Ticket |> mk!(org_id, %{subject: "Printer", sla_id: level.id}) |> set_start(0)
    other = Ticket |> mk!(org_id, %{subject: "Other"}) |> set_start(0)
    [first, second, theirs] = for t <- [ticket, ticket, other], do: mk!(Conversation, org_id, %{ticket_id: t.id})

    assert shown(org_id, ticket) == "none yet (target 45 min)"
    message!(org_id, first, 1, %{sender_type: :customer})
    message!(org_id, first, 5, %{sender_type: :agent, message_type: :note})
    message!(org_id, theirs, 7, %{sender_type: :agent})
    assert shown(org_id, ticket) == "none yet (target 45 min)"

    message!(org_id, first, 90, %{sender_type: :agent})
    assert shown(org_id, ticket) == "after 90 min (target 45 min)"
    message!(org_id, second, 30, %{sender_type: :agent})
    assert shown(org_id, ticket) == "after 30 min (target 45 min)"
    assert shown(org_id, other) == "after 7 min"
  end

  test "a level that is not in use gives no target" do
    org_id = Seeds.seed_all().org_id
    level = mk!(Sla, org_id, %{name: "old", enabled: false})
    assert shown(org_id, mk!(Ticket, org_id, %{subject: "Printer", sla_id: level.id})) == "none yet"
  end
end
