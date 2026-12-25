defmodule Samen.Schema.SupportMoveTest do
  @moduledoc """
  An app that had Support twice, for its organisations and for its operator, moves both into the framework's suite (`Samen.Schema.V05`,
  ADR-058). The suite under test is `SamenCore.Support.MovedSuites.Support`: `PawChart.Support` stays, `PawChart.Operator` moves in
  (`test/support/old_app_mounts.ex`). The rows are written by the modules the app has before the move, and read by the framework's afterwards.

  Three things must hold: an organisation never reads the operator's desk, not even the ticket it filed there; a message and an agent
  are clear on their own plane only; and what runs by itself goes on for both desks: the deadline scan, the survey links that are
  already in somebody's mailbox, and the archive of a ticket with its messages.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase


  alias Samen.ObjectKey
  alias Samen.Schema.{AdoptionError, Introspect}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.Support.{CsatSurvey, SlaBreachWorker}
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.Support, as: Suite
  alias SamenCore.TestRepo

  @old_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @v1 20_300_911_000_000
  @v2 20_300_912_000_000
  @operator "99999999-9999-4999-8999-999999999999"
  @org "11111111-1111-4111-8111-111111111111"
  @other "22222222-2222-4222-8222-222222222222"
  @past ~U[2026-12-01 09:00:00Z]

  # V05, for the suite compiled with the old app's names
  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.{SuiteMove, V05}

    @suites [support: SamenCore.Support.MovedSuites.Support]

    defdelegate create_sql(group), to: V05
    defdelegate indexes(group), to: V05
    defdelegate shape(group), to: V05
    defdelegate meta, to: V05

    def tables, do: Enum.flat_map(@suites, fn {_, suite} -> SuiteMove.tables(suite) end)
    def needed?, do: true
    def pending_groups(repo, component), do: for({group, suite} <- SuiteMove.unrecorded(@suites, repo, component), do: {group, SuiteMove.tables(suite)})
    def plan(ctx, group), do: SuiteMove.plan(ctx, {group, @suites[group]}, __MODULE__)
    def up(ctx), do: SuiteMove.up(ctx, @suites, __MODULE__)
    def down(ctx), do: SuiteMove.down(ctx, @suites)

    @doc "The tables of `prefixes` as a deployed app has them, without the indexes the step may build."
    def build!(prefixes, repo) do
      for sql <- V05.create_sql(:support), do: repo.query!(SuiteMove.render(sql, prefixes))
      repo.query!(SuiteMove.render("CREATE UNIQUE INDEX {csat_survey_token}_csat_survey_token_digest_idx ON {csat_survey_token}_csat_survey_token ({csat_survey_token}_token_digest)", prefixes))
    end
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.SupportMoveTest.Step]
  end

  defmodule One do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Two do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Fields do
    use Samen.Migration
    def up, do: create_tnt_field_table()
    def down, do: drop(table(:tnt_field))
  end

  setup_all do
    Scratch.start_all!("support")
    :ok
  end

  setup do
    before = Application.get_env(:samen_core, :operator_org_id)
    Application.put_env(:samen_core, :operator_org_id, @operator)
    dynamic = TestRepo.get_dynamic_repo()

    on_exit(fn ->
      TestRepo.put_dynamic_repo(dynamic)
      if before, do: Application.put_env(:samen_core, :operator_org_id, before), else: Application.delete_env(:samen_core, :operator_org_id)
    end)

    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @old_migrations, :up, to_exclusive: 20_260_709_000_000)
    Scratch.migrate(repo(), [{20_260_709_000_000, Fields}, {@v1, One}])
    Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(repo(), Date.utc_today(), 1)
    # the resources are compiled on the test repo: here it is the scratch database
    TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))
    MovedSuites.run!([PawChart.Support, PawChart.Operator])
    entry = Suite.__samen_suite__()
    Step.build!(entry.prefixes, repo())
    Step.build!(entry.merged_prefixes, repo())

    {:ok, _} = Samen.CustomFields.define_field(%{org_id: @operator, table_name: "pqk_ticket", field_name: "requester_org_id", type: :string}, repo())

    %{
      own: desk(PawChart.Support, @org, "Broken latch", %{}, "The latch at 12 Elm Street is broken"),
      filed: desk(PawChart.Operator, @operator, "Cannot sign in", %{"requester_org_id" => @org}, "Ada Lovelace cannot sign in")
    }
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp make!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
  defp fetch!(resource, id), do: Ash.get!(resource, id, authorize?: false)
  defp resources(namespace), do: Map.new(~w(Sla Ticket Conversation Agent Message Macro Csat CsatSurveyToken)a, &{&1, Module.concat(namespace, &1)})
  defp survey(namespace), do: %{csat: Module.concat(namespace, Csat), csat_survey_token: Module.concat(namespace, CsatSurveyToken)}

  # one row of every resource, on the desk of `org`; the deadline of the ticket has passed
  defp desk(namespace, org, subject, custom, body) do
    r = resources(namespace)
    sla = make!(r[:Sla], %{org_id: org, name: "Standard"})
    ticket = make!(r[:Ticket], %{org_id: org, subject: subject, custom: custom, sla_id: sla.id, sla_breach_at: @past})
    conversation = make!(r[:Conversation], %{org_id: org, ticket_id: ticket.id})
    agent = make!(r[:Agent], %{org_id: org, handle: "grace", full_name: "Grace Hopper", email: "grace@example.test"})
    message = make!(r[:Message], %{org_id: org, conversation_id: conversation.id, agent_id: agent.id, body: body})
    make!(r[:Macro], %{org_id: org, name: "Greeting"})
    make!(r[:Csat], %{org_id: org, ticket_id: ticket.id, score: 4})

    r[:CsatSurveyToken]
    |> Ash.Changeset.for_create(:create, %{org_id: org}, authorize?: false)
    |> Ash.Changeset.force_change_attributes(%{ticket_id: ticket.id, token_digest: Samen.Auth.TokenMint.digest("link-" <> org <> subject), expires_at: ~U[2040-01-01 00:00:00Z]})
    |> Ash.create!()

    %{ticket: ticket, conversation: conversation, agent: agent, message: message}
  end

  defp move do
    MovedSuites.run!([Suite])
    Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}])
  end

  defp back do
    Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}], :down, to_exclusive: @v1)
    MovedSuites.run!([PawChart.Support, PawChart.Operator])
  end

  defp tables, do: Enum.sort(for table <- Introspect.table_names(repo()), table =~ ~r/\A(vs[a-g]|psc|pq[a-z])_/, do: table)
  defp everything, do: Map.new(tables(), &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY to_jsonb(t)::text")})

  # the indexes on the digest of a survey link, each with whether it is unique
  defp digest_indexes(table) do
    q("SELECT i.relname::text, x.indisunique FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid WHERE x.indrelid = $1::text::regclass AND pg_get_indexdef(i.oid) LIKE '%token_digest)' ORDER BY 1", [table])
  end

  defp person(org, role \\ :owner), do: %Samen.Scope{actor: %{id: Ecto.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}}
  defp seen(resource, org, role \\ :owner), do: resource |> Ash.read!(scope: person(org, role)) |> Enum.map(& &1.id) |> Enum.sort()

  describe "who reads what" do
    setup do
      move()
      :ok
    end

    test "RED: an organisation reads nothing of the operator's desk, not even the ticket it filed; CONTROL: its own desk, and the operator its own", %{own: own, filed: filed} do
      for resource <- Ash.Domain.Info.resources(Suite), resource != Suite.CsatSurveyToken do
        assert [_ | _] = theirs = seen(resource, @operator), inspect(resource)
        for org <- [@org, @other], role <- [:owner, :admin, :member], id <- theirs, do: refute(id in seen(resource, org, role), "#{inspect(resource)} as #{role}")
      end

      assert seen(Suite.Ticket, @org) == [own.ticket.id]
      assert seen(Suite.Message, @org) == [own.message.id]
      assert seen(Suite.Ticket, @operator) == [filed.ticket.id]
      assert fetch!(Suite.Ticket, filed.ticket.id).custom == %{"requester_org_id" => @org}
    end

    test "RED: an organisation cannot write to a ticket of the operator's desk; CONTROL: to its own it can", %{own: own, filed: filed} do
      reply = fn id -> Suite.Conversation |> Ash.Changeset.for_create(:create, %{org_id: @org, ticket_id: id}, scope: person(@org)) |> Ash.create() end
      assert {:error, _} = reply.(filed.ticket.id)
      assert {:ok, _} = reply.(own.ticket.id)
    end

    test "a message and an agent are clear for the organisation whose desk it is, and masked on the operator's plane", %{own: own, filed: filed} do
      for {desk, body} <- [{own, "The latch at 12 Elm Street is broken"}, {filed, "Ada Lovelace cannot sign in"}] do
        message = Suite.Message |> fetch!(desk.message.id) |> Ash.load!([:body], authorize?: false)
        agent = Suite.Agent |> fetch!(desk.agent.id) |> Ash.load!([:full_name, :email], authorize?: false)
        [clear, masked] = for plane <- [:tenant, :operator], do: {resolve_on_plane(message, Suite.Message, plane, repo: repo()), resolve_on_plane(agent, Suite.Agent, plane, repo: repo())}
        assert_two_plane!(elem(clear, 0).body, elem(masked, 0).body, body)
        assert_two_plane!(elem(clear, 1).full_name, elem(masked, 1).full_name, "Grace Hopper")
        assert_two_plane!(elem(clear, 1).email, elem(masked, 1).email, "grace@example.test")
        # POSITIVE CONTROL of the mask: the clear value is found where it is shown
        assert_leak_detected!(inspect(elem(clear, 0).body), body)
      end
    end
  end

  describe "the scan of the deadlines" do
    setup do
      before = Application.get_env(:samen_core, :support_sla_ticket_abbrev)
      on_exit(fn -> if before, do: Application.put_env(:samen_core, :support_sla_ticket_abbrev, before), else: Application.delete_env(:samen_core, :support_sla_ticket_abbrev) end)
      Application.delete_env(:samen_core, :support_sla_ticket_abbrev)
    end

    defp scan(args \\ %{}), do: SlaBreachWorker.perform(%Oban.Job{args: Map.put(args, "repo", "Samen.SchemaScratch.Repo")})
    defp breached(own, filed), do: {fetch!(Suite.Ticket, own.ticket.id).breached, fetch!(Suite.Ticket, filed.ticket.id).breached}

    test "one run looks at the tickets of every organisation and of the operator, and needs no config", %{own: own, filed: filed} do
      move()
      assert breached(own, filed) == {false, false}
      assert :ok = scan()
      assert breached(own, filed) == {true, true}
      assert Enum.sort(q("SELECT aud_subject_id FROM aud_event WHERE aud_detail LIKE 'support.ticket.breached %'")) == Enum.sort([[own.ticket.id], [filed.ticket.id]])
    end

    test "a job, or a config, that names the operator's former table means the one there is; CONTROL: before the move it scans that table only", %{own: own, filed: filed} do
      assert :ok = scan(%{"ticket_abbrev" => "pqk"})
      assert {false, true} == {fetch!(PawChart.Support.Ticket, own.ticket.id).breached, fetch!(PawChart.Operator.Ticket, filed.ticket.id).breached}

      move()
      assert :ok = scan(%{"ticket_abbrev" => "pqk"})
      assert breached(own, filed) == {true, true}

      q("UPDATE vsa_ticket SET vsa_breached = false")
      Application.put_env(:samen_core, :support_sla_ticket_abbrev, "pqk")
      assert :ok = scan()
      assert breached(own, filed) == {true, true}
    end

    test "a job that names another table still means that one" do
      move()
      assert {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} = scan(%{"ticket_abbrev" => "zzz"})
    end
  end

  describe "a survey" do
    test "a link sent before the move is answered after it, once, on the desk it came from", %{own: own, filed: filed} do
      move()

      for {org, desk} <- [{@org, own}, {@operator, filed}] do
        ticket = desk.ticket.id
        link = "link-" <> org <> desk.ticket.subject
        assert {:ok, %{token: %{ticket_id: ^ticket}}} = CsatSurvey.preview(survey(Suite), link)
        assert {:ok, %{id: answer}} = CsatSurvey.respond(survey(Suite), link, 5)
        assert %{ticket_id: ^ticket, score: 5} = fetch!(Suite.Csat, answer)
        assert answer in seen(Suite.Csat, org)
        assert CsatSurvey.respond(survey(Suite), link, 5) == {:error, :invalid_token}
      end
    end

    test "a ticket that is resolved after the move makes a link of its own organisation", %{filed: filed} do
      move()
      before = q("SELECT count(*) FROM psc_csat_survey_token WHERE psc_org_id = $1::text::uuid", [@operator])
      Suite.Ticket |> fetch!(filed.ticket.id) |> Ash.Changeset.for_update(:update, %{status: :resolved}, authorize?: false) |> Ash.update!()
      assert before == [[1]]
      assert q("SELECT count(*) FROM psc_csat_survey_token WHERE psc_org_id = $1::text::uuid AND psc_ticket_id = $2::text::uuid", [@operator, filed.ticket.id]) == [[2]]
    end
  end

  test "a ticket still archives and restores its conversations and messages", %{own: own, filed: filed} do
    move()
    live = fn -> {seen(Suite.Ticket, @org), seen(Suite.Conversation, @org), seen(Suite.Message, @org)} end
    all = {[own.ticket.id], [own.conversation.id], [own.message.id]}
    assert live.() == all

    archived = Suite.Ticket |> fetch!(own.ticket.id) |> Ash.Changeset.for_destroy(:archive, %{}, scope: person(@org)) |> Ash.destroy!(return_destroyed?: true)
    assert live.() == {[], [], []}
    # CONTROL: the other desk is not touched
    assert seen(Suite.Message, @operator) == [filed.message.id]

    archived |> Ash.Changeset.for_update(:restore, %{}, scope: person(@org)) |> Ash.update!()
    assert live.() == all
  end

  test "rows about a ticket are filed under the key of either desk: a new one under that of the organisations, a reader finds both" do
    move()
    assert ObjectKey.key_for(Suite.Ticket) == "support.ticket"
    assert ObjectKey.same("support.ticket") == ["support.ticket", "operator.ticket"]
    assert ObjectKey.same("operator.ticket") == ["operator.ticket", "support.ticket"]
    # RED: another resource of the same desk, and one of no suite, have none of a ticket's
    assert ObjectKey.same("operator.message") == ["operator.message", "support.message"]
    assert ObjectKey.same("crm.person") == ["crm.person"]
  end

  describe "the way back" do
    test "gives every row as it was, and the move can run again" do
      before = everything()
      assert map_size(before) == 16
      move()
      assert length(tables()) == 8
      back()
      assert everything() == before
      move()
      back()
      assert everything() == before
    end

    test "a ticket filed since the move is on the operator's own desk again, with its message readable" do
      move()
      %{ticket: ticket, message: message} = desk(Suite, @operator, "Export is slow", %{"requester_org_id" => @other}, "Alan Turing waits for the export")
      back()
      assert %{subject: "Export is slow", custom: %{"requester_org_id" => @other}} = fetch!(PawChart.Operator.Ticket, ticket.id)
      row = PawChart.Operator.Message |> fetch!(message.id) |> Ash.load!([:body], authorize?: false)
      assert_plane_clear!(resolve_on_plane(row, PawChart.Operator.Message, :tenant, repo: repo()).body, "Alan Turing waits for the export")
      assert q("SELECT count(*) FROM vsa_ticket WHERE vsa_org_id = $1::text::uuid", [@operator]) == [[0]]
    end
  end

  describe "what stops the move" do
    test "RED: two tickets of the operator for one chat, which the one table takes once; CONTROL: settled, both desks move, and the table refuses a third", %{filed: filed} do
      twin = make!(PawChart.Operator.Ticket, %{org_id: @operator, subject: "Cannot sign in", external_id: "chat:1"})
      q("UPDATE pqk_ticket SET pqk_external_id = 'chat:1' WHERE pqk_id = $1::text::uuid", [filed.ticket.id])
      before = everything()

      error = assert_raise AdoptionError, fn -> move() end
      assert error.message =~ "pqk_ticket" and error.message =~ "chat:1"
      assert everything() == before

      q("UPDATE pqk_ticket SET pqk_external_id = NULL WHERE pqk_id = $1::text::uuid", [twin.id])
      move()
      assert filed.ticket.id in seen(Suite.Ticket, @operator)
      assert {:error, _} = Suite.Ticket |> Ash.Changeset.for_create(:create, %{org_id: @operator, subject: "Again", external_id: "chat:1"}, authorize?: false) |> Ash.create()
    end

    test "RED: a table of survey links with only the plain index on the digest; CONTROL: with the unique one it moves" do
      links = "psc_csat_survey_token"
      q("DROP INDEX #{links}_digest_idx")
      q("CREATE INDEX #{links}_digest_idx ON #{links} (psc_token_digest)")
      before = {everything(), digest_indexes(links)}

      error = assert_raise AdoptionError, fn -> move() end
      assert error.message =~ "#{links}_digest_idx"
      assert {everything(), digest_indexes(links)} == before

      # what the migration of `mix samen.gen.csat_token_digest_unique` does
      q("CREATE UNIQUE INDEX #{links}_token_digest_uidx ON #{links} (psc_token_digest)")
      q("DROP INDEX #{links}_digest_idx")
      move()
      assert digest_indexes(links) == [["#{links}_token_digest_uidx", true]]
    end

    test "RED: a table of survey links with the plain index beside the unique one; CONTROL: without the plain one it moves" do
      links = "psc_csat_survey_token"
      q("DROP INDEX #{links}_digest_idx")
      q("CREATE INDEX #{links}_digest_idx ON #{links} (psc_token_digest)")
      q("CREATE UNIQUE INDEX #{links}_token_digest_uidx ON #{links} (psc_token_digest)")
      before = {everything(), digest_indexes(links)}

      error = assert_raise AdoptionError, fn -> move() end
      assert error.message =~ "#{links}_digest_idx"
      assert {everything(), digest_indexes(links)} == before

      q("DROP INDEX #{links}_digest_idx")
      move()
      assert digest_indexes(links) == [["#{links}_token_digest_uidx", true]]
    end

    test "RED: a ticket of the operator among the organisations' own; CONTROL: without it both desks move", %{own: own} do
      q("UPDATE vsa_ticket SET vsa_org_id = $2::text::uuid WHERE vsa_id = $1::text::uuid", [own.ticket.id, @operator])
      before = everything()
      error = assert_raise AdoptionError, fn -> move() end
      assert error.message =~ "vsa_ticket" and error.message =~ own.ticket.id
      assert everything() == before

      q("UPDATE vsa_ticket SET vsa_org_id = $2::text::uuid WHERE vsa_id = $1::text::uuid", [own.ticket.id, @org])
      move()
      refute "pqk_ticket" in tables()
    end
  end
end
