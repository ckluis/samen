defmodule Samen.Web.IndexesForMuchDataTest do
  @moduledoc """
  The indexes of schema step V11 serve the reads they are there for, as those reads are written: the condition of a partial index and the
  order of its columns have to be the ones the page asks with.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Schema.{SuiteMove, V11}
  alias Samen.Web.{ListState, Mount}
  alias Samen.WebTest.{Crowd, Seeds}

  @crowd 400

  setup do
    seed = Seeds.seed_all()
    %{seed: seed, org: seed.org_id}
  end

  defp at(kind, org) do
    mount = build_mount(kind)
    {mount, Mount.scope(mount, org)}
  end

  defp ids(n), do: for(_ <- 1..n, do: Ash.UUID.generate())
  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds)

  # this host has Support and Billing in modules of its own, so the step leaves their tables alone: the same indexes, under its abbrevs
  defp built!(group, prefixes) do
    for index <- V11.indexes(group), do: index |> SuiteMove.render_index(prefixes) |> SuiteMove.index_sql("") |> Samen.WebTest.Repo.query!()
  end

  test "the leads are read in the order of their page, without the contacts beside them", ctx do
    person = ctx.seed.crm.person
    Crowd.copies!(person, @crowd, %{display_name: {:each, for(g <- 1..@crowd, do: "Contact #{g}")}, custom: %{}})
    Crowd.copies!(person, 5, %{display_name: "Lead", custom: %{"lifecycle_stage" => "lead"}})
    {mount, scope} = at(:crm, ctx.org)
    page = fn -> Samen.Web.CRM.Reads.leads_page(mount, scope, %ListState{sort: {:display_name, :asc}, page_size: 25}) end

    assert length(page.().items) >= 5
    assert Enum.any?(Crowd.indexes(page), &(&1 =~ ~r/person_leads_idx$/))
  end

  test "a conversation is found by its ticket, and its newest messages by the conversation", ctx do
    %{ticket: ticket, conversation: conversation, message: message} = ctx.seed.support
    others = Crowd.copies!(ticket, @crowd)
    Crowd.copies!(conversation, @crowd, %{ticket_id: {:each, others}})
    Crowd.copies!(message, @crowd, %{conversation_id: conversation.id})

    built!(:support, %{conversation: "wsc", message: "wsm"})
    {mount, scope} = at(:support, ctx.org)
    conversation_id = conversation.id

    used =
      Crowd.indexes(fn ->
        assert [%{id: ^conversation_id}] = Samen.Web.Support.Reads.conversations_for_ticket(mount, scope, ticket.id)
        assert {[_ | _], true} = Samen.Web.Support.Reads.messages_window_for_conversation(mount, scope, conversation.id)
      end)

    for index <- ["conversation_ticket_idx", "message_conversation_inserted_at_id_idx"], do: assert(Enum.any?(used, &String.ends_with?(&1, index)), "#{index} is not among #{inspect(used)}")
  end

  test "what is past due is found by its state and date", ctx do
    Crowd.copies!(ctx.seed.billing.invoice, @crowd, %{status: :paid, due_date: ago(30 * 86_400)})
    built!(:billing, %{invoice: "wbi", subscription: "wbs"})
    {mount, scope} = at(:billing, ctx.org)
    used = Crowd.indexes(fn -> assert {:ok, _} = Samen.Web.Billing.Dunning.overview_result(mount, scope) end)
    assert Enum.any?(used, &(&1 =~ ~r/invoice_org_status_due_date_idx$/)), inspect(used)
  end

  test "the newest event of an organisation is one lookup", ctx do
    Application.put_env(:samen_core, Samen.Analytics, product_event_resource: Samen.Scopes.Analytics.ProductEvent)
    on_exit(fn -> Application.delete_env(:samen_core, Samen.Analytics) end)

    event =
      Samen.Scopes.Analytics.ProductEvent
      |> Ash.Changeset.for_create(:append, %{org_id: ctx.org, event_name: :"record.created", event_kind: :record, occurred_at: ago(60)}, authorize?: false)
      |> Ash.create!()

    Crowd.copies!(event, @crowd, %{org_id: {:each, ids(@crowd)}})
    org = ctx.org
    assert %{^org => %DateTime{}} = Samen.Web.Operator.AccountStats.last_events!([org])
    assert Enum.any?(Crowd.indexes(fn -> Samen.Web.Operator.AccountStats.last_events!([org]) end), &(&1 =~ ~r/product_event_org_occurred_at_idx$/))
  end

  test "the newest webhook envelopes of each state are found by the state and the time" do
    repo = Samen.WebTest.Repo

    repo.query!("""
    INSERT INTO whk_event (whk_id, whk_provider, whk_event_id, whk_kind, whk_domain, whk_occurred_at, whk_status, whk_inserted_at)
    SELECT gen_random_uuid(), 'crowd', 'evt_' || g, 'paid', 'billing', now(), CASE WHEN g = 1 THEN 'dead' ELSE 'processed' END, now() - g * interval '1 minute' FROM generate_series(1, 3000) g
    """)

    list = fn -> Samen.Webhook.Event.list_for_operator(repo, limit: 10) end
    assert Enum.map(list.(), & &1.event_id) == for(g <- 1..10, do: "evt_#{g}")
    assert Crowd.indexes(list) == ["whk_event_status_inserted_at_index"]
  end
end
