defmodule Demo.SuitesOffTest do
  @moduledoc """
  A suite that is off (`config :samen_core, Samen.Suites`, ADR-059) on the host without pages: what its API answers, and that no work comes in or
  goes out for it, on the real tables. Each refusal has its control.
  """
  use Demo.DataCase, async: false

  import Plug.Conn, only: [get_resp_header: 2]

  alias Samen.Scopes.Crm.Person
  alias Demo.SuiteApiFixture.{Endpoint, Router}
  alias Samen.Delivery.{FakeProvider, InboundMessage}
  alias Samen.Scopes.Support.{Conversation, CsatSurvey, Message, Ticket}
  alias Samen.Support.{Chat, Inbound}

  require Ash.Query

  @operator Ash.UUID.generate()

  defmodule Capture do
    @moduledoc "A provider that tells the test what it was asked to send."
    use Samen.Delivery.Provider
    @impl true
    def configured?(_config), do: true
    @impl true
    def deliver(message, config) do
      send(self(), {:mailed, config.text_body})
      {:ok, %{provider_id: message.send_id}}
    end
  end

  setup do
    before = for key <- [:delivery_provider, :operator_org_id], app <- [:samen_core, :demo], do: {app, key, Application.get_env(app, key)}
    Application.put_env(:demo, :operator_org_id, @operator)
    FakeProvider.reset()

    on_exit(fn ->
      on!()
      for {app, key, value} <- before, do: if(value, do: Application.put_env(app, key, value), else: Application.delete_env(app, key))
    end)

    {:ok, org: Ash.UUID.generate()}
  end

  defp off!(ids), do: Application.put_env(:samen_core, Samen.Suites, off: ids)
  defp on!, do: Application.delete_env(:samen_core, Samen.Suites)
  defp tickets(org), do: Ticket |> Ash.Query.filter(org_id == ^org) |> Ash.count!(authorize?: false)

  describe "the API" do
    setup do
      for table <- ["suitefx_book (id uuid)", "suitefx_case (id uuid, book_id uuid)"], do: Demo.Repo.query!("CREATE TABLE #{table}")
      :ok
    end

    defp ask(path, org) do
      :get
      |> Plug.Test.conn(path)
      |> Plug.Conn.put_req_header("accept", "application/vnd.api+json")
      |> Ash.PlugHelpers.set_actor(%{id: "u", org_id: org, role: :owner, kind: :tenant, plane: :tenant})
      |> Endpoint.call([])
    end

    defp answer(conn), do: {conn.status, conn.resp_body |> Jason.decode!() |> Map.fetch!("errors") |> Enum.map(&Map.drop(&1, ["id"])), get_resp_header(conn, "content-type")}

    test "RED: a path of the suite is a path that does not exist, also over a relationship and with a filter; CONTROL: on, it is there", %{org: org} do
      book = Ash.UUID.generate()
      Demo.Repo.query!("INSERT INTO suitefx_book VALUES ($1::text::uuid)", [book])
      unknown = answer(ask("/nothing_here", org))
      assert {404, [%{"code" => "no_route_found"}], _} = unknown
      under_books = answer(ask("/books/#{book}/nothing_here", org))
      paths = [{"/cases", unknown}, {"/cases/#{book}", unknown}, {"/cases?filter[nothing]=1", unknown}, {"/books/#{book}/cases", under_books}]
      assert ask("/cases", org).status == 200
      for {path, same} <- paths, do: refute(answer_or_ok(ask(path, org)) == same)

      off!([:support])
      for {path, same} <- paths, do: assert(answer(ask(path, org)) == same, "#{path} says something else than a path that is not there")
      assert ask("/books", org).status == 200
      # the operator organisation goes on with Support
      assert ask("/cases", @operator).status == 200

      off!([:billing])
      assert ask("/cases", org).status == 200
    end

    defp answer_or_ok(%{status: 200}), do: :ok
    defp answer_or_ok(conn), do: answer(conn)

    test "the published description leaves its routes out, and the relationship into it" do
      declared = fn -> for %{type: type, allowed: allowed} <- Samen.Api.Help.declared(Router), allowed != [], into: %{}, do: {type, length(allowed)} end
      assert %{"fx_case" => 2, "fx_book" => 2} = declared.()
      off!([:support])
      assert declared.() == %{"fx_book" => 1}
    end
  end

  describe "while Support is off" do
    defp inbound(from), do: %InboundMessage{provider: :fake, message_id: "in-#{System.unique_integer([:positive])}", from: from, subject: "Help", text_body: "Please", headers: %{}}

    defp mail(org, test) do
      Inbound.Config.new(
        org_id: org,
        repo: Demo.Repo,
        ticket_resource: Ticket,
        conversation_resource: Conversation,
        message_resource: Message,
        contact_resource: Person,
        our_domains: ["support.demo.test"],
        our_addresses: ["support@demo.test"],
        inbound_localpart: "support",
        auto_reply: fn _ -> send(test, :replied) end
      )
    end

    test "RED: a message that comes in makes no ticket and gets no answer; the operator's desk goes on; CONTROL: on, it does", %{org: org} do
      off!([:support])
      assert {:ok, %{disposition: :ignored, reason: :suite_off}} = Inbound.Ingest.ingest(inbound("a@customer.test"), mail(org, self()))
      assert tickets(org) == 0
      refute_received :replied

      assert {:ok, %{disposition: :created}} = Inbound.Ingest.ingest(inbound("b@customer.test"), mail(@operator, self()))
      assert_received :replied

      on!()
      assert {:ok, %{disposition: :created}} = Inbound.Ingest.ingest(inbound("a@customer.test"), mail(org, self()))
      assert_received :replied
      assert tickets(org) == 1
    end

    test "RED: a chat nobody answers makes no ticket and sends no email; CONTROL: on, both", %{org: org} do
      Application.put_env(:samen_core, :delivery_provider, {FakeProvider, %{configured: true}})

      config =
        Chat.Config.new(
          org_id: org,
          repo: Demo.Repo,
          ticket_resource: Ticket,
          conversation_resource: Conversation,
          message_resource: Message,
          contact_resource: Person,
          our_domains: ["support.demo.test"],
          our_addresses: ["support@demo.test"],
          inbound_localpart: "support",
          delivery_env: :prod,
          escalation_template_id: "chat.escalation.ack"
        )

      chat = %{
        thread_ref: "chat-1",
        reason: :no_agent_online,
        entries: [%{sender_type: :customer, sender_label: "Visitor", body: "hello?"}],
        requester: %{address: "v@customer.test", display_name: "Vic", subscriber_id: Ash.UUID.generate()}
      }

      off!([:support])
      assert Chat.Escalation.escalate(chat, config) == {:error, :suite_off}
      assert {tickets(org), FakeProvider.calls()} == {0, []}

      on!()
      assert {:ok, _} = Chat.Escalation.escalate(chat, config)
      assert tickets(org) == 1
      assert [{:deliver, _}] = FakeProvider.calls()
    end

    test "RED: a ticket cannot be closed, so no survey leaves; a survey link that was sent is not used up; CONTROL: on, both work", %{org: org} do
      before = Application.get_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker)
      on_exit(fn -> if before, do: Application.put_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker, before), else: Application.delete_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker) end)
      Application.put_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Capture, adapter_config: %{})

      member = %{id: "u", org_id: org, role: :member, kind: :tenant, plane: :tenant}
      new = fn -> Ticket |> Ash.Changeset.for_create(:create, %{org_id: org, subject: "s"}, authorize?: false) |> Ash.create!(authorize?: false) end
      close = fn ticket -> ticket |> Ash.Changeset.for_update(:update, %{status: :resolved}, actor: member) |> Ash.update() end
      [first, second] = [new.(), new.()]
      assert {:ok, _} = close.(first)
      assert_received {:mailed, text}
      [_, token] = Regex.run(~r{/support/csat/([A-Za-z0-9_-]+)}, text)
      survey = %{csat: Samen.Scopes.Support.Csat, csat_survey_token: Samen.Scopes.Support.CsatSurveyToken, repo: Demo.Repo}

      off!([:support])
      assert {:error, %Ash.Error.Forbidden{}} = close.(second)
      refute_received {:mailed, _}
      assert {:error, :invalid_token} = CsatSurvey.preview(survey, token)
      assert {:error, :invalid_token} = CsatSurvey.respond(survey, token, 5)

      on!()
      assert {:ok, _} = CsatSurvey.preview(survey, token)
      assert {:ok, _} = CsatSurvey.respond(survey, token, 5)
      assert {:ok, _} = close.(second)
      assert_received {:mailed, _}
    end

    test "RED: approving a change of its record is refused by the policy of the record, which the approval does not pass over; CONTROL: on, it is made", %{org: org} do
      ticket = Ticket |> Ash.Changeset.for_create(:create, %{org_id: org, subject: "s"}, authorize?: false) |> Ash.create!(authorize?: false)
      who = Ash.UUID.generate()
      approval = %{kind: Samen.Approvals.Gate.kind_for(Ticket, :update), subject_ref: "samen:#{Samen.Info.abbrev(Ticket)}:#{ticket.id}", org_id: org, requested_by: who}
      approve = fn -> Samen.Approvals.Gate.on_approve(approval, %{}) end

      off!([:support])
      assert {:error, {:gate_action_failed, %Ash.Error.Forbidden{}}} = approve.()
      on!()
      assert {:ok, %{executed: "update"}} = approve.()
    end
  end

  test "while Billing is off, usage is counted for what an organisation pays the app's company", %{org: org} do
    alias Samen.Scopes.Billing.{Usage, UsageEvent}
    off!([:billing])
    event = %{metric: :api_calls, quantity: 3, source_ref: "a", subscription_id: nil, occurred_at: DateTime.utc_now()}
    assert {:ok, :recorded} = Samen.Billing.Meter.record(org, event, resource: UsageEvent)
    assert [%{quantity: 3}] = UsageEvent |> Ash.Query.filter(org_id == ^org) |> Ash.read!(authorize?: false)
    # CONTROL: nobody of the organisation reads it
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Usage, actor: %{id: "u", org_id: org, role: :owner, kind: :tenant, plane: :tenant})
  end
end
