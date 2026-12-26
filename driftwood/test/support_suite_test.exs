defmodule Driftwood.SupportSuiteTest do
  @moduledoc """
  Driftwood uses the framework's Support on the tables `Driftwood.Support` made, and the operator's desk is in them as the rows of the operator
  organisation (ADR-058, `Samen.Schema.V05`). The router goes on naming `Driftwood.Support` and `Driftwood.Operator`; what each of the two reads is a
  question of whose rows they are.
  """
  use Driftwood.DataCase, async: false

  alias Driftwood.Repo
  alias Samen.Scopes.Support
  alias Samen.Scopes.Support.SlaBreachWorker
  alias Samen.Web.{AccountHealth, Mount, Plane, Tags}
  alias Samen.Web.Support.Reads

  @operator Application.compile_env!(:driftwood, :operator_org_id)
  @former ~w(dqk_ticket dqc_conversation dqm_message dqg_agent dql_sla dqn_macro dqs_csat dco_csat_survey_token)

  setup do
    org = Ash.UUID.generate()
    {:ok, _} = Samen.CustomFields.define_field(%{org_id: @operator, table_name: "fsk_ticket", field_name: "requester_org_id", type: :string}, Repo)
    {:ok, org: org, own: ticket!(org, "Broken latch", %{}), filed: ticket!(@operator, "Cannot sign in", %{"requester_org_id" => org})}
  end

  defp make!(resource, org, attrs), do: resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), authorize?: false) |> Ash.create!()

  defp ticket!(org, subject, custom) do
    ticket = make!(Support.Ticket, org, %{subject: subject, custom: custom, sla_breach_at: ~U[2026-01-01 00:00:00Z]})
    conversation = make!(Support.Conversation, org, %{ticket_id: ticket.id})
    agent = make!(Support.Agent, org, %{handle: "grace", full_name: "Grace Hopper", email: "grace@example.test"})
    make!(Support.Message, org, %{conversation_id: conversation.id, agent_id: agent.id, body: "About: " <> subject})
    %{id: ticket.id, conversation_id: conversation.id}
  end

  defp mount(namespace, plane \\ Plane.tenant()), do: Mount.new(:support, namespace, Repo, plane: plane)
  defp console, do: Mount.new(:operator, Driftwood.Operator, Repo, plane: Plane.tenant())
  defp tickets(mount, org), do: mount |> Reads.tickets(Mount.scope(mount, org)) |> Enum.map(& &1.id)

  test "both former names mean the one resource, and the operator's tables are gone" do
    for name <- [Ticket, Conversation, Message, Agent, Sla, Macro, Csat, CsatSurveyToken], namespace <- [Driftwood.Support, Driftwood.Operator] do
      assert Mount.resource(mount(namespace), name) == Module.concat(Support, name)
    end

    assert Samen.Catalog.table_name(Support.Ticket) == "fsk_ticket"
    for table <- @former, do: assert(Repo.query!("SELECT to_regclass($1)::text", [table]).rows == [[nil]])
    assert Repo.query!("SELECT to_regclass('fsk_ticket')::text").rows == [["fsk_ticket"]]
  end

  test "RED: an organisation does not read the operator's desk in the same table, nor the operator the organisation's; CONTROL: each reads its own", %{org: org, own: own, filed: filed} do
    for namespace <- [Driftwood.Support, Driftwood.Operator] do
      assert tickets(mount(namespace), org) == [own.id]
      assert filed.id in tickets(mount(namespace), @operator)
      refute own.id in tickets(mount(namespace), @operator)
      assert Reads.get_ticket_result(mount(namespace), Mount.scope(mount(namespace), org), filed.id) == {:error, :not_found}
    end

    desk = Samen.Web.Operator.Reads.desk(console(), Mount.scope(console(), @operator))
    assert [%{subject: "Cannot sign in", __requester_org_id__: ^org}] = Enum.filter(desk, &(&1.id == filed.id))
    refute Enum.any?(desk, &(&1.id == own.id))
  end

  test "the operator's plane without a grant sees an organisation's message and agent masked; the organisation sees them clear", %{org: org, own: own} do
    own_plane = mount(Driftwood.Support)
    assert [%{body: "About: Broken latch", __agent__: %{full_name: "Grace Hopper"}}] = Reads.messages_for_conversation(own_plane, Mount.scope(own_plane, org), own.conversation_id)

    operator = mount(Driftwood.Support, Plane.operator("op-support-suite", org, "session"))
    assert [%{body: body, __agent__: %{full_name: name, email: email}}] = Reads.messages_for_conversation(operator, Mount.scope(operator, org), own.conversation_id)
    Samen.MaskingCase.assert_plane_masked!(body, "About: Broken latch")
    Samen.MaskingCase.assert_plane_masked!(name, "Grace Hopper")
    Samen.MaskingCase.assert_plane_masked!(email, "grace@example.test")
  end

  test "a tag is found under the key of each desk, whichever of the two it was filed under; RED: a tag of another ticket is not", %{org: org, own: own, filed: filed} do
    tag! = fn org, name, key, id ->
      tag = make!(Samen.Scopes.Tags.Tag, org, %{name: name})
      make!(Samen.Scopes.Tags.Tagging, org, %{tag_id: tag.id, subject_key: key, subject_id: id})
      tag
    end

    tag!.(org, "hardware", "support.ticket", own.id)
    sign_in = tag!.(@operator, "sign-in-suite", "operator.ticket", filed.id)
    support = mount(Driftwood.Support)
    scope = Mount.scope(console(), @operator)

    assert Reads.ticket_tag_names(support, Mount.scope(support, org), own.id) == ["hardware"]
    assert Reads.ticket_tag_names(console(), scope, filed.id) == ["sign-in-suite"]
    assert [%{tags: ["sign-in-suite"]}] = console() |> Samen.Web.Operator.Reads.desk(scope) |> Enum.filter(&(&1.id == filed.id))
    assert Reads.ticket_tag_names(support, Mount.scope(support, org), filed.id) == []

    # taken off by the key a new tag gets, whatever key it was filed under, and also when it was filed under both
    make!(Samen.Scopes.Tags.Tagging, @operator, %{tag_id: sign_in.id, subject_key: "support.ticket", subject_id: filed.id})
    assert Tags.detach(console(), scope, Samen.Scopes.Tags.Tagging, sign_in.id, %Samen.Web.ObjectRef{key: "support.ticket", id: filed.id}) == :ok
    assert Reads.ticket_tag_names(console(), scope, filed.id) == []
  end

  test "archiving a ticket reaches its conversation and message, through the listeners this app consolidated; restoring brings them back", %{own: own} do
    dispatch = Ash.Signals.Registry.dispatch_module(Support.Ticket.Archival)
    assert Code.ensure_loaded?(dispatch) and File.regular?(Application.app_dir(:driftwood, "ebin/#{dispatch}.beam"))
    for package <- [:samen_core, :samen_web], do: assert(Path.wildcard(Application.app_dir(package, "ebin/Elixir.Ash.Signals.Dispatch.*")) == [])

    live? = fn -> match?({:ok, %{}}, Ash.get(Support.Conversation, own.conversation_id, authorize?: false)) end
    assert live?.()
    archived = Support.Ticket |> Ash.get!(own.id, authorize?: false) |> Ash.Changeset.for_destroy(:archive, %{}, authorize?: false) |> Ash.destroy!(return_destroyed?: true)
    refute live?.()
    archived |> Ash.Changeset.for_update(:restore, %{}, authorize?: false) |> Ash.update!()
    assert live?.()
  end

  test "one run of the scan of the deadlines, without config, looks at both desks", %{own: own, filed: filed} do
    assert Application.get_env(:samen_core, :support_sla_ticket_abbrev) == nil
    assert :ok = SlaBreachWorker.perform(%Oban.Job{args: %{"repo" => inspect(Repo)}})
    for %{id: id} <- [own, filed], do: assert(Ash.get!(Support.Ticket, id, authorize?: false).breached)
  end

  test "the health of a CRM page counts the organisation's own tickets, and not the one it filed with the operator", %{org: org} do
    crm = Mount.new(:crm, Driftwood.Crm, Repo, plane: Plane.tenant())
    assert %{support_available?: true, open_tickets: 1} = AccountHealth.snapshot(crm, Mount.scope(crm, org))
  end
end
