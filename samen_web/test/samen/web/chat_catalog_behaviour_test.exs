defmodule Samen.Web.ChatCatalogBehaviourTest do
  @moduledoc """
  Catalog text of the chat scope, pinned to behaviour: each test reads sentences from the mounted resources and, next to them, runs
  what they say. If the code stops doing it, the behaviour assertion fails; if the sentence is edited away from it, the wording does.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.Chat
  alias Samen.Web.Chat.{Identity, Reads}
  alias Samen.Web.Mount
  alias Samen.WebTest.Chat.{ChatDisclosureSetting, ChatMessage, ChatParticipant, ChatThread}

  setup do
    %{org: Ash.UUID.generate()}
  end

  defp said(resource, name), do: Ash.Resource.Info.attribute(resource, name).description
  defp table_said(resource), do: Ash.Resource.Info.description(resource)
  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}
  defp mount, do: Mount.new(:chat, Samen.WebTest.Chat, Samen.WebTest.Repo, plane: Samen.Web.Plane.tenant())
  defp operator_mount(org), do: Mount.new(:chat, Samen.WebTest.Chat, Samen.WebTest.Repo, plane: Samen.Web.Plane.operator("op-1", org, "s-1"))

  defp create(resource, org, attrs, role \\ :member),
    do: resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), actor: actor(org, role)) |> Ash.create()

  defp talk!(org, attrs \\ %{}) do
    {:ok, thread} = Chat.start_conversation(mount(), Mount.scope(mount(), org), Map.merge(%{org_id: org, subject: "Invoice", handle: "dana"}, attrs))
    thread
  end

  defp joined!(org, thread) do
    {:ok, participant} = create(ChatParticipant, org, %{thread_id: thread.id, handle: "dana"})
    participant
  end

  # whether support sees the name of the participant who started `thread`
  defp name_seen_by_support?(org, thread) do
    [participant | _] = Reads.participants(mount(), Mount.scope(mount(), org), thread.id)
    m = operator_mount(org)

    case Identity.resolve_participant(m, Mount.scope(m, org), thread, participant).full_name do
      %Samen.Masked{} -> false
      name -> inspect(name) =~ "Whitfield"
    end
  end

  test "every table and field of the chat scope says what it holds" do
    for resource <- [ChatThread, ChatParticipant, ChatMessage, ChatDisclosureSetting] do
      assert is_binary(table_said(resource))
      undescribed = Samen.CatalogMeaning.undescribed(elem(Samen.CatalogMeaning.introspect([resource]), 0))
      assert undescribed == []
    end
  end

  test "disclosure_mode: the setting is copied when a conversation starts, and a later change does not reach it", %{org: org} do
    assert said(ChatThread, :disclosure_mode) =~ "The organization's setting is copied when the conversation starts, and a later change of it does not reach here."
    scope = Mount.scope(mount(), org)

    before = talk!(org)
    {:ok, _} = Chat.set_disclosure_setting(mount(), scope, true)
    assert talk!(org).disclosure_mode == :tenant_wide
    # RED: the conversation of before keeps its rule
    assert Ash.get!(ChatThread, before.id, actor: actor(org, :member)).disclosure_mode == :masked
  end

  test "whose names support sees: everybody's under tenant_wide, else those who share theirs", %{org: org} do
    assert said(ChatThread, :disclosure_mode) =~ "tenant_wide for everybody's; masked, the default, and initiator_opt_in for those of participants who share theirs"
    assert said(ChatParticipant, :identity_shared) =~ "off by default"
    name = %Samen.Type.FullName{first: "Dana", last: "Whitfield"}

    # RED: nobody shares; CONTROL: the person shares, or the organization does
    refute name_seen_by_support?(org, talk!(org, %{full_name: name}))
    assert name_seen_by_support?(org, talk!(org, %{full_name: name, share_identity: true}))
    {:ok, _} = Chat.set_disclosure_setting(mount(), Mount.scope(mount(), org), true)
    assert name_seen_by_support?(org, talk!(org, %{full_name: name}))
  end

  test "the setting is an admin's to write, one conversation at a time stays a member's", %{org: org} do
    assert table_said(ChatDisclosureSetting) =~ "Writes need the admin role"
    assert table_said(ChatThread) =~ "Reads and writes need the member role"

    assert {:error, %Ash.Error.Forbidden{}} = create(ChatDisclosureSetting, org, %{expose_identity_to_support: true})
    assert {:ok, _} = create(ChatDisclosureSetting, org, %{expose_identity_to_support: true}, :admin)

    assert {:error, %Ash.Error.Forbidden{}} = create(ChatThread, org, %{subject: "S"}, :viewer)
    assert {:ok, thread} = create(ChatThread, org, %{subject: "S"})
    assert Ash.read!(ChatThread, actor: actor(org, :member)) |> Enum.map(& &1.id) == [thread.id]
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(ChatThread, actor: actor(org, :viewer))
  end

  test "a closed conversation still takes messages, and the status is open by default", %{org: org} do
    assert said(ChatThread, :status) =~ "open by default"
    assert said(ChatThread, :status) =~ "a closed one still takes messages"
    {:ok, thread} = create(ChatThread, org, %{subject: "S", status: :closed})
    assert {:ok, _} = create(ChatMessage, org, %{thread_id: thread.id, participant_id: joined!(org, thread).id, body: "Hello"})
    assert {:ok, %{status: :open}} = create(ChatThread, org, %{subject: "S"})
  end

  test "a participant and a message stay in the organization of their conversation", %{org: org} do
    {:ok, foreign} = create(ChatThread, Ash.UUID.generate(), %{subject: "Elsewhere"})
    {:ok, own} = create(ChatThread, org, %{subject: "Here"})

    for {resource, attrs} <- [{ChatParticipant, %{handle: "dana"}}, {ChatMessage, %{body: "Hello", participant_id: joined!(org, own).id}}] do
      assert Ash.Resource.Info.relationship(resource, :thread).description =~ "a write is refused unless it is in the same organization"
      assert {:error, _} = create(resource, org, Map.put(attrs, :thread_id, foreign.id))
      assert {:ok, _} = create(resource, org, Map.put(attrs, :thread_id, own.id))
    end
  end

  test "refs are the references found in the text when it was sent", %{org: org} do
    assert said(ChatMessage, :refs) =~ "References to objects found in the text when it was sent, in the form samen:key:id"
    thread = talk!(org)
    sender = joined!(org, thread)
    ref = "samen:crm.person:#{Ash.UUID.generate()}"
    scope = Mount.scope(mount(), org)
    assert {:ok, with_ref} = Chat.post_message(mount(), scope, %{org_id: org, thread_id: thread.id, participant_id: sender.id, body: "See #{ref} please"})
    assert with_ref.refs == [ref]
    assert {:ok, without} = Chat.post_message(mount(), scope, %{org_id: org, thread_id: thread.id, participant_id: sender.id, body: "See you"})
    assert without.refs in [nil, []]
  end
end
