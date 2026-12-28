defmodule Demo.SupportCatalogBehaviourTest do
  @moduledoc """
  Catalog text of the support scope, pinned to behaviour.

  Each test reads sentences from demo's live catalog (`Samen.AI.Catalog.schema/0`) and, next to them, runs the real action through
  the real policy stack on demo's mounted resources. If the code stops doing what a sentence says, the behaviour assertion fails; if
  the sentence is edited away from the behaviour, the wording assertion fails. Every RED step pairs with a CONTROL.
  """
  use Demo.DataCase, async: false

  require Ash.Query

  alias Samen.Scopes.Support.{Agent, Conversation, Csat, CsatSurveyToken, Macro, Message, Sla, Ticket}
  alias Samen.Archival
  alias Samen.Scopes.Support.{CsatSurvey, SlaBreachWorker}
  alias Samen.AI.Catalog

  defp table(resource) do
    name = AshPostgres.DataLayer.Info.table(resource)
    Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == name))
  end

  defp field(resource, name), do: Enum.find(table(resource)["fields"], &(&1["logical_name"] == name))
  defp described(resource, name), do: field(resource, name)["description"]
  defp related(resource, name), do: Enum.find(table(resource)["relationships"], &(&1["name"] == name))["description"]
  defp resource_text(resource), do: table(resource)["description"]

  defp org, do: Ash.UUID.generate()
  defp actor(org_id, role), do: %{id: Ash.UUID.generate(), org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}

  defp create(resource, attrs, actor, action \\ :create),
    do: resource |> Ash.Changeset.for_create(action, attrs, actor: actor) |> Ash.create(actor: actor)

  defp upd(record, attrs, actor, action \\ :update),
    do: record |> Ash.Changeset.for_update(action, attrs, actor: actor) |> Ash.update(actor: actor)

  defp mk!(resource, org_id, attrs) do
    assert {:ok, row} = create(resource, Map.put(attrs, :org_id, org_id), actor(org_id, :admin))
    row
  end

  defp ids(resource, actor), do: resource |> Ash.read!(actor: actor) |> Enum.map(& &1.id)

  test "every table, field and relationship of the support scope says what it holds" do
    for resource <- [Agent, Conversation, Csat, CsatSurveyToken, Macro, Message, Sla, Ticket] do
      assert is_binary(resource_text(resource)), "#{inspect(resource)} has no text"

      own = Enum.reject(table(resource)["fields"], &(&1["logical_name"] in ~w(id org_id custom inserted_at updated_at archived_at archived_by_id)))
      refs = for r <- Ash.Resource.Info.relationships(resource), do: to_string(r.source_attribute)
      assert own != []
      for f <- own, f["logical_name"] not in refs, do: assert(is_binary(f["description"]), "#{inspect(resource)}.#{f["logical_name"]} has no text")
      for r <- table(resource)["relationships"], r["name"] != "paper_trail_versions", do: assert(is_binary(r["description"]), "#{inspect(resource)}.#{r["name"]} has no text")
    end
  end

  test "Writes need the role each table names and stay in the organization" do
    a = org()
    b = org()
    ticket = mk!(Ticket, a, %{subject: "Printer"})
    thread = mk!(Conversation, a, %{ticket_id: ticket.id})

    for {resource, lowest, refused, attrs} <- [
          {Ticket, :member, :viewer, %{subject: "Scanner"}},
          {Conversation, :member, :viewer, %{ticket_id: ticket.id}},
          {Csat, :member, :viewer, %{ticket_id: ticket.id, score: 4}},
          {Sla, :admin, :member, %{name: "standard"}},
          {Macro, :admin, :member, %{name: "Greeting"}},
          {Message, :member, :viewer, %{conversation_id: thread.id, body: "Hello"}},
          {Agent, :member, :viewer, %{handle: "ada"}}
        ] do
      assert resource_text(resource) =~ sentence(lowest)
      attrs = Map.put(attrs, :org_id, a)
      # RED: the role below, and another organization; CONTROL: the lowest role that may
      assert {:error, %Ash.Error.Forbidden{}} = create(resource, attrs, actor(a, refused))
      assert {:error, _} = create(resource, attrs, actor(b, :admin))
      assert {:ok, row} = create(resource, attrs, actor(a, lowest))
      assert row.id in ids(resource, actor(a, :viewer))
      refute row.id in ids(resource, actor(b, :admin))
    end
  end

  defp sentence(:admin), do: "Writes need the admin role; reads are limited to the actor's own organization"
  defp sentence(:member), do: "Writes need the member role; reads are limited to the actor's own organization"

  test "Ticket: resolved_at and closed_at follow the status, the deadline follows the service level, and the outside id is unique in the organization" do
    assert described(Ticket, "resolved_at") =~ "Filled when the status becomes resolved and it is still empty"
    assert described(Ticket, "closed_at") =~ "filled when the status becomes closed, unless the write says when, and emptied when the ticket is open again"
    assert described(Ticket, "sla_breach_at") =~ "the start of the ticket plus the resolve_minutes of the level. It follows a change of the level, unless somebody set it or it was missed. Empty means that no deadline is watched"
    assert described(Ticket, "external_id") =~ "No two tickets of one organization hold the same one"
    assert described(Ticket, "status") =~ "open by default"
    assert described(Ticket, "priority") =~ "normal by default"

    a = org()
    level = mk!(Sla, a, %{name: "standard"})
    assert {level.first_response_minutes, level.resolve_minutes} == {60, 480}
    assert described(Sla, "first_response_minutes") =~ "60 by default and at least 1"
    assert described(Sla, "resolve_minutes") =~ "480 by default and at least 1"
    assert field(Sla, "resolve_minutes")["units"] == "minutes"

    ticket = mk!(Ticket, a, %{subject: "Printer", external_id: "desk-7", sla_id: level.id})
    assert %{status: :open, priority: :normal, breached: false, resolved_at: nil} = ticket
    assert DateTime.diff(ticket.sla_breach_at, DateTime.utc_now(), :minute) in 479..480
    for minutes <- [0, -5], field <- [:resolve_minutes, :first_response_minutes], do: assert({:error, %Ash.Error.Invalid{}} = create(Sla, %{:org_id => a, :name => "x", field => minutes}, actor(a, :admin)))

    # a level linked later counts from the start of the ticket; its deadline follows another level; a given one stays; a level out of use sets none
    plain = mk!(Ticket, a, %{subject: "Later"})
    assert plain.sla_breach_at == nil
    Demo.Repo.query!("UPDATE stk_ticket SET stk_inserted_at = stk_inserted_at - interval '2 hours' WHERE stk_id = $1", [Ecto.UUID.dump!(plain.id)])
    {:ok, linked} = upd(plain, %{sla_id: level.id}, actor(a, :member))
    assert DateTime.diff(linked.sla_breach_at, DateTime.utc_now(), :minute) in 359..360
    quick = mk!(Sla, a, %{name: "quick", resolve_minutes: 5})
    assert {:ok, %{sla_breach_at: sooner} = moved} = upd(linked, %{sla_id: quick.id}, actor(a, :member))
    assert DateTime.diff(linked.sla_breach_at, sooner, :minute) == 475
    assert {:ok, %{sla_breach_at: nil, sla_id: nil}} = upd(moved, %{sla_id: nil}, actor(a, :member))
    given = ~U[2027-01-01 00:00:00Z]
    agreed = mk!(Ticket, a, %{subject: "Agreed", sla_id: level.id, sla_breach_at: given})
    assert agreed.sla_breach_at == given
    assert {:ok, %{sla_breach_at: ^given}} = upd(agreed, %{sla_id: quick.id}, actor(a, :member))
    # a deadline that was missed stays, and so does one the same write gives
    missed = a |> then(&mk!(Ticket, &1, %{subject: "Missed", sla_id: level.id})) |> breach()
    assert upd(missed, %{sla_id: quick.id}, actor(a, :member)) |> elem(1) |> Map.fetch!(:sla_breach_at) == missed.sla_breach_at
    both = mk!(Ticket, a, %{subject: "Both", sla_id: level.id})
    assert {:ok, %{sla_breach_at: ^given}} = upd(both, %{sla_id: quick.id, sla_breach_at: given}, actor(a, :member))
    unused = mk!(Sla, a, %{name: "old", enabled: false})
    assert mk!(Ticket, a, %{subject: "Old", sla_id: unused.id}).sla_breach_at == nil
    assert {:error, _} = create(Ticket, %{org_id: org(), subject: "Theirs", sla_id: level.id}, actor(a, :admin))

    {:ok, closed} = upd(ticket, %{status: :closed}, actor(a, :member))
    assert %{closed_at: %DateTime{}, resolved_at: nil} = closed
    {:ok, resolved} = upd(closed, %{status: :resolved}, actor(a, :member))
    assert %{resolved_at: %DateTime{}, closed_at: nil} = resolved
    past = ~U[2026-01-01 00:00:00Z]
    {:ok, open} = upd(resolved, %{status: :open, resolved_at: past}, actor(a, :member))
    assert {:ok, %{resolved_at: ^past}} = upd(open, %{status: :resolved}, actor(a, :member))

    # RED: the same outside id in the same organization; CONTROL: in another one
    assert {:error, _} = create(Ticket, %{org_id: a, subject: "Again", external_id: "desk-7"}, actor(a, :member))
    b = org()
    assert {:ok, _} = create(Ticket, %{org_id: b, subject: "Again", external_id: "desk-7"}, actor(b, :member))
  end

  # the worker writes the flag; no action takes it
  defp breach(ticket) do
    Demo.Repo.query!("UPDATE stk_ticket SET stk_breached = true WHERE stk_id = $1", [Ecto.UUID.dump!(ticket.id)])
    %{ticket | breached: true}
  end

  test "Sla: other minutes move the deadline of its open tickets, and of no other" do
    a = org()
    level = mk!(Sla, a, %{name: "standard"})
    other = mk!(Sla, a, %{name: "other"})
    given = ~U[2027-01-01 00:00:00Z]
    ticket = fn attrs -> mk!(Ticket, a, Map.merge(%{subject: "One", sla_id: level.id}, attrs)) end
    open = ticket.(%{})
    stay = [ticket.(%{sla_breach_at: given}), breach(ticket.(%{})), ticket.(%{status: :resolved}), ticket.(%{status: :closed}), ticket.(%{sla_id: other.id})]
    deadline = fn t -> Ash.get!(Ticket, t.id, authorize?: false).sla_breach_at end

    {:ok, level} = upd(level, %{resolve_minutes: 60}, actor(a, :admin))
    assert DateTime.diff(deadline.(open), open.sla_breach_at, :minute) == -420
    for t <- stay, do: assert(deadline.(t) == t.sla_breach_at)
    # CONTROL: a write that leaves the minutes alone moves nothing
    {:ok, _} = upd(level, %{label: "Standard"}, actor(a, :admin))
    assert DateTime.diff(deadline.(open), open.sla_breach_at, :minute) == -420
  end

  test "Ticket: the breach worker flags a ticket that was not resolved in time, and writes the audit event, in an app without escalations" do
    assert described(Ticket, "breached") =~ "false by default. Samen.Scopes.Support.SlaBreachWorker sets it, in an app that schedules it, for a ticket that was not resolved in time"
    assert described(Ticket, "breached") =~ "with the automation scope it opens an escalation in the same step"
    a = org()
    ago = fn minutes -> DateTime.add(DateTime.utc_now(:second), -minutes, :minute) end
    ticket = fn attrs -> mk!(Ticket, a, Map.merge(%{subject: "Late", sla_breach_at: ago.(60)}, attrs)) end

    late = [ticket.(%{}), ticket.(%{status: :on_hold}), ticket.(%{status: :resolved, resolved_at: ago.(30)}), ticket.(%{status: :closed, closed_at: ago.(30)})]
    archived = ticket.(%{})
    :ok = Ash.destroy(archived, actor: actor(a, :member))
    in_time = [ticket.(%{status: :resolved, resolved_at: ago.(90)}), ticket.(%{status: :closed, closed_at: ago.(90)}), ticket.(%{sla_breach_at: ago.(-60)}), ticket.(%{sla_breach_at: nil})]

    # demo mounts no escalations. With them mounted: samen_web's notifications_sources_test.exs (the witness is held in
    # Demo.AiGroundingCatalogTest)
    assert Application.get_env(:samen_core, Samen.Automation.Escalate, [])[:escalation_module] == nil
    run = fn -> SlaBreachWorker.perform(%Oban.Job{args: %{"repo" => "Demo.Repo", "ticket_abbrev" => "stk"}}) end
    assert :ok = run.()
    assert :ok = run.()

    breached = fn row -> (Ticket |> Ash.Query.filter(id == ^row.id) |> Ash.read_one!(authorize?: false)).breached end
    for row <- late, do: assert(breached.(row), "#{row.status} is not flagged")
    for row <- in_time, do: refute(breached.(row), "#{row.status} is flagged")

    written = fn row -> Demo.Repo |> Samen.AuditEvent.for_subject(row.id) |> Enum.count(&(&1.detail =~ "support.ticket.breached")) end
    assert Enum.map(late, written) == [1, 1, 1, 1]
    assert Enum.map([archived | in_time], written) == [0, 0, 0, 0, 0]
  end

  # A repo that says which table it was asked about, and finds nothing there.
  defmodule Asked do
    def query(sql, _params) do
      send(self(), {__MODULE__, Regex.run(~r/FROM (\w+)/, sql, capture: :all_but_first)})
      {:ok, %{rows: []}}
    end
  end

  defmodule AskedToo do
    def query(_sql, _params) do
      send(self(), {__MODULE__, :asked})
      {:ok, %{rows: []}}
    end
  end

  # The real repo, with a scan that found a ticket which another scan has marked since.
  defmodule Late do
    def query("SELECT" <> _, _params), do: {:ok, %{rows: [Process.get(__MODULE__)]}}
    def query(sql, params), do: Demo.Repo.query(sql, params)
    defdelegate query!(sql, params), to: Demo.Repo
    defdelegate insert(changeset), to: Demo.Repo
    defdelegate insert!(changeset), to: Demo.Repo
    defdelegate insert(changeset, opts), to: Demo.Repo
    defdelegate one(query), to: Demo.Repo
    defdelegate all(query), to: Demo.Repo
    defdelegate update_all(query, set), to: Demo.Repo
    defdelegate in_transaction?(), to: Demo.Repo
    defdelegate transaction(fun), to: Demo.Repo
    defdelegate rollback(reason), to: Demo.Repo
  end

  defp with_env(settings) do
    for {key, value} <- settings do
      before = Application.fetch_env(:samen_core, key)
      on_exit(fn -> with({:ok, was} <- before, do: Application.put_env(:samen_core, key, was)) == :error and Application.delete_env(:samen_core, key) end)
      if value == nil, do: Application.delete_env(:samen_core, key), else: Application.put_env(:samen_core, key, value)
    end
  end

  defp scanned(args \\ %{}) do
    assert :ok = SlaBreachWorker.perform(%Oban.Job{args: args})

    receive do
      {Asked, [table]} -> table
    after
      0 -> :another_repo
    end
  end

  test "the breach worker asks the repo and the table the job names, else the ones of the config, else the ones of the app" do
    asked = %{"repo" => inspect(Asked)}
    ["stk", "_ticket"] = Ticket |> AshPostgres.DataLayer.Info.table() |> String.split_at(3) |> Tuple.to_list()

    assert scanned(asked) == "stk_ticket"
    assert scanned(Map.put(asked, "ticket_abbrev", "abc")) == "abc_ticket"
    with_env(support_sla_ticket_abbrev: "env")
    assert scanned(asked) == "env_ticket"
    assert scanned(Map.put(asked, "ticket_abbrev", "abc")) == "abc_ticket"

    # an app that lists no suite with tickets
    with_env(host_domains: [Demo.Crm])
    assert scanned(asked) == "env_ticket"
    with_env(support_sla_ticket_abbrev: nil)
    assert scanned(asked) == "stk_ticket"

    # the repo of the config comes first; the one of the job queue is asked when there is none
    with_env(support_sla_breach_repo: Asked, "Elixir.Oban": [repo: AskedToo])
    assert scanned() == "stk_ticket"
    refute_received {AskedToo, :asked}
    with_env(support_sla_breach_repo: nil, reveal_grant_repo: nil, non_pii_repo: nil, verify_repo: nil, repo: nil)
    assert scanned() == :another_repo
    assert_received {AskedToo, :asked}
  end

  test "while Support is off and the app names no operator organisation, the breach worker marks no ticket and still ends well" do
    late = mk!(Ticket, org(), %{subject: "Late", sla_breach_at: DateTime.add(DateTime.utc_now(:second), -60, :minute)})
    run = fn -> SlaBreachWorker.perform(%Oban.Job{args: %{"repo" => "Demo.Repo", "ticket_abbrev" => "stk"}}) end
    breached = fn -> (Ticket |> Ash.Query.filter(id == ^late.id) |> Ash.read_one!(authorize?: false)).breached end

    assert Samen.Suites.operator_org_id(Demo.Repo) == nil
    with_env([{Samen.Suites, off: [:support]}])
    assert :ok = run.()
    refute breached.()
    # CONTROL: with Support on, the same run marks it
    with_env([{Samen.Suites, off: []}])
    assert :ok = run.()
    assert breached.()
  end

  test "a deadline counts as the one of the level up to a minute from it, and the full minute is another deadline" do
    start = ~U[2026-06-01 08:00:00Z]
    from? = &Samen.Scopes.Support.SlaDeadline.from_level?(DateTime.add(start, 5 * 60 + &1, :second), start, 5)
    assert Enum.map([-59, 0, 59], from?) == [true, true, true]
    assert Enum.map([-60, 60], from?) == [false, false]
  end

  test "a ticket that another scan marked in the meantime gets no second audit event" do
    a = org()
    late = mk!(Ticket, a, %{subject: "Late", sla_breach_at: DateTime.add(DateTime.utc_now(:second), -60, :minute)})
    Process.put(Late, [late.id, a, to_string(late.sla_breach_at), late.sla_breach_at])
    written = fn -> Demo.Repo |> Samen.AuditEvent.for_subject(late.id) |> Enum.count(&(&1.detail =~ "support.ticket.breached")) end
    run = fn -> SlaBreachWorker.perform(%Oban.Job{args: %{"repo" => inspect(Late), "ticket_abbrev" => "stk"}}) end
    # CONTROL: the first scan marks it
    assert :ok = run.()
    assert written.() == 1
    assert :ok = run.()
    assert written.() == 1
  end

  test "Ticket: the archive action takes the conversations and messages along, and restoring brings back exactly those" do
    assert resource_text(Ticket) =~ "Archiving it archives its conversations and messages too"
    assert related(Ticket, "conversations") =~ "archived and restored with it"
    assert related(Conversation, "messages") =~ "archived with the ticket"

    a = org()
    who = actor(a, :member)
    ticket = mk!(Ticket, a, %{subject: "Printer"})
    [one, two] = for _ <- 1..2, do: mk!(Conversation, a, %{ticket_id: ticket.id})
    message = mk!(Message, a, %{conversation_id: one.id, body: "Hello"})
    other = mk!(Conversation, a, %{ticket_id: mk!(Ticket, a, %{subject: "Other"}).id})
    {:ok, _} = Archival.archive(two, actor: who)

    {:ok, _} = Archival.archive(ticket, actor: who)
    assert ids(Conversation, who) == [other.id]
    refute message.id in ids(Message, who)

    archived = Ticket |> Ash.Query.for_read(:archived) |> Ash.read_one!(actor: who)
    {:ok, _} = Archival.restore(archived, actor: who)
    # RED: the one archived on its own before stays archived; CONTROL: the one archived with the ticket is back, with its message
    assert Enum.sort(ids(Conversation, who)) == Enum.sort([other.id, one.id])
    assert message.id in ids(Message, who)
  end

  test "a row of another organization is refused as ticket, conversation, agent or service level" do
    a = org()
    b = org()
    ticket = mk!(Ticket, a, %{subject: "Printer"})
    foreign = mk!(Ticket, b, %{subject: "Foreign"})
    thread = mk!(Conversation, a, %{ticket_id: ticket.id})

    for {resource, rel, base, own, other} <- [
          {Conversation, "ticket", %{}, ticket.id, foreign.id},
          {Csat, "ticket", %{score: 3}, ticket.id, foreign.id},
          {Message, "conversation", %{body: "x"}, thread.id, mk!(Conversation, b, %{ticket_id: foreign.id}).id},
          {Message, "agent", %{body: "x", conversation_id: thread.id}, mk!(Agent, a, %{handle: "a"}).id, mk!(Agent, b, %{handle: "b"}).id},
          {Csat, "agent", %{score: 3, ticket_id: ticket.id}, mk!(Agent, a, %{handle: "c"}).id, mk!(Agent, b, %{handle: "d"}).id},
          {Ticket, "sla", %{subject: "x"}, mk!(Sla, a, %{name: "s"}).id, mk!(Sla, b, %{name: "s"}).id}
        ] do
      assert related(resource, rel) =~ "a write is refused unless it is in the same organization"
      key = String.to_existing_atom(rel <> "_id")
      attrs = Map.put(base, :org_id, a)
      assert {:error, %Ash.Error.Invalid{}} = create(resource, Map.put(attrs, key, other), actor(a, :admin))
      assert {:ok, _} = create(resource, Map.put(attrs, key, own), actor(a, :admin))
    end
  end

  test "CsatSurveyToken: nobody reads or writes it, and a link works once, for 30 days, with a score from 1 to 5" do
    assert resource_text(CsatSurveyToken) =~ "a secret that works once and for 30 days, kept as a digest. No person can read or write these rows"
    assert described(CsatSurveyToken, "consumed_at") =~ "A link that has been answered is refused"
    assert described(CsatSurveyToken, "sent_at") =~ "empty when nothing was sent"
    assert described(CsatSurveyToken, "token_digest") =~ "the secret itself is not stored"
    assert described(Csat, "score") =~ "a whole number from 1 to 5"

    a = org()
    ticket = mk!(Ticket, a, %{subject: "Printer"})
    mods = %{csat_survey_token: CsatSurveyToken, csat: Csat}
    secret = "survey-secret-#{System.unique_integer([:positive])}"

    link = fn secret, expires_at ->
      CsatSurveyToken
      |> Ash.Changeset.for_create(:create, %{org_id: a}, authorize?: false)
      |> Ash.Changeset.force_change_attributes(%{ticket_id: ticket.id, token_digest: Samen.Auth.TokenMint.digest(secret), expires_at: expires_at})
      |> Ash.create!(authorize?: false)
    end

    in_a_day = DateTime.add(DateTime.utc_now(:second), 86_400)
    row = link.(secret, in_a_day)
    refute inspect(row) =~ secret

    # RED: the owner of the organization is refused; CONTROL: the row is there
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(CsatSurveyToken, actor: actor(a, :owner))
    assert {:error, %Ash.Error.Forbidden{}} = create(CsatSurveyToken, %{org_id: a}, actor(a, :owner))
    assert [%{consumed_at: nil, sent_at: nil}] = CsatSurveyToken |> Ash.Query.filter(ticket_id == ^ticket.id) |> Ash.read!(authorize?: false)

    assert {:error, :invalid_score} = CsatSurvey.respond(mods, secret, 6)
    assert {:error, :invalid_score} = CsatSurvey.respond(mods, secret, 0)
    for score <- [0, 6, -1], do: assert({:error, %Ash.Error.Invalid{}} = create(Csat, %{org_id: a, ticket_id: ticket.id, score: score}, actor(a, :member)))
    assert {:ok, _} = CsatSurvey.respond(mods, secret, 5, "Quick help")
    assert {:error, :invalid_token} = CsatSurvey.respond(mods, secret, 5)
    assert [%{score: 5, channel: :email, comments: "Quick help"}] = Ash.read!(Csat, actor: actor(a, :viewer)) |> Enum.filter(&(&1.ticket_id == ticket.id))

    link.("late", DateTime.add(DateTime.utc_now(:second), -1))
    assert {:error, :invalid_token} = CsatSurvey.respond(mods, "late", 5)

    # the term: the token a resolved ticket makes ends 30 days ahead
    {:ok, _} = upd(ticket, %{status: :resolved}, actor(a, :member))
    ends = CsatSurveyToken |> Ash.Query.filter(ticket_id == ^ticket.id) |> Ash.Query.sort(expires_at: :desc) |> Ash.Query.limit(1) |> Ash.read_one!(authorize?: false)
    assert DateTime.diff(ends.expires_at, DateTime.utc_now(), :day) in 29..30
  end

  test "Vault fields: a plain read is masked, and the actor's plane decides what resolving gives" do
    org_id = org()
    ticket = mk!(Ticket, org_id, %{subject: "Printer"})
    thread = mk!(Conversation, org_id, %{ticket_id: ticket.id})
    message = mk!(Message, org_id, %{conversation_id: thread.id, body: "Zelda cannot print"})
    agent = mk!(Agent, org_id, %{handle: "ada", full_name: %{first: "Zelda", last: "Quill"}, email: "zelda@example.test"})

    for {row, field, plain} <- [
          {message, :body, "Zelda cannot print"},
          {agent, :full_name, "Quill"},
          {agent, :email, "zelda@example.test"}
        ] do
      resource = row.__struct__
      text = described(resource, to_string(field))
      assert text =~ "vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution"
      assert text =~ "AI egress masks it"

      base = %{id: Ash.UUID.generate(), org_id: org_id, role: :admin, kind: :tenant}
      load = fn actor -> resource |> Ash.Query.filter(id == ^row.id) |> Ash.Query.ensure_selected([field]) |> Ash.read_one!(actor: actor) end
      resolve = fn actor -> [load.(actor)] |> Samen.Api.PiiResolution.resolve(resource, actor, repo: Demo.Repo) |> hd() |> Map.fetch!(field) end

      raw = Map.fetch!(load.(Map.put(base, :plane, :tenant)), field)
      assert %Samen.Masked{} = raw
      refute inspect(raw) =~ plain

      # CONTROL: the tenant plane gets clear text; RED: an operator without a grant gets nothing, an impersonating one the mask
      assert inspect(resolve.(Map.put(base, :plane, :tenant))) =~ plain
      assert %Ash.ForbiddenField{} = resolve.(Map.put(base, :plane, :operator))
      assert %Samen.Masked{} = resolve.(Map.merge(base, %{plane: :operator, impersonation: %{session_id: "s"}}))
    end
  end
end
