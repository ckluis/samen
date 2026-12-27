defmodule Samen.Web.TicketDeadlinesTest do
  @moduledoc "The scan of the ticket deadlines over more tickets than one run takes: in batches, without a wait between them."
  use Samen.WebTest.DataCase, async: false
  use Oban.Testing, repo: Samen.WebTest.Repo

  alias Samen.Scopes.Support.SlaBreachWorker
  alias Samen.WebTest.{Crowd, Seeds}

  @args %{"ticket_abbrev" => "wsk", "repo" => "Samen.WebTest.Repo"}

  setup do
    Application.put_env(:samen_core, :support_sla_batch, 5)
    Application.put_env(:samen_core, Samen.Automation.Escalate, escalation_module: Samen.WebTest.Automation.Escalation, repo: Samen.WebTest.Repo)

    on_exit(fn ->
      Application.delete_env(:samen_core, :support_sla_batch)
      Application.delete_env(:samen_core, Samen.Automation.Escalate)
    end)

    %{ticket: Seeds.seed_all().support.ticket}
  end

  defp due!(ticket, n), do: Crowd.copies!(ticket, n, %{status: :open, breached: false, sla_breach_at: {:each, for(g <- 1..n, do: DateTime.add(DateTime.utc_now(), -3_600 * (n - g + 1)))}})
  defp breached(ids), do: Repo.query!("SELECT wsk_id::text FROM wsk_ticket WHERE wsk_breached AND wsk_id = ANY($1)", [Enum.map(ids, &Ecto.UUID.dump!/1)]).rows |> List.flatten()
  defp next, do: Enum.map(all_enqueued(worker: SlaBreachWorker), & &1.args)

  test "one run takes the tickets that are due the longest, and queues the next at once", %{ticket: ticket} do
    ids = due!(ticket, 12)
    assert :ok = perform_job(SlaBreachWorker, @args)
    assert Enum.sort(breached(ids)) == Enum.sort(Enum.take(ids, 5))
    assert next() == [Map.put(@args, "after", Enum.at(ids, 4))]

    assert %{success: 2, failure: 0} = Oban.drain_queue(queue: :maintenance, with_recursion: true)
    assert Enum.sort(breached(ids)) == Enum.sort(ids)
  end

  test "a run that finds fewer than a batch queues nothing", %{ticket: ticket} do
    ids = due!(ticket, 4)
    assert :ok = perform_job(SlaBreachWorker, @args)
    assert length(breached(ids)) == 4 and next() == []
  end

  test "tickets that cannot be marked do not keep the later ones waiting, and the crontab begins with them again", %{ticket: ticket} do
    ids = due!(ticket, 7)
    {stuck, later} = Enum.split(ids, 5)
    # the escalations of the first five cannot be opened
    Repo.query!("ALTER TABLE wes_escalation ADD CONSTRAINT stuck CHECK (wes_dedupe_key <> ALL (ARRAY[#{Enum.map_join(stuck, ",", &"'#{&1}'")}]))")

    ExUnit.CaptureLog.capture_log(fn ->
      assert :ok = perform_job(SlaBreachWorker, @args)
      assert breached(ids) == []
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :maintenance, with_recursion: true)
    end)

    assert Enum.sort(breached(ids)) == Enum.sort(later)
    Repo.query!("ALTER TABLE wes_escalation DROP CONSTRAINT stuck")
    assert :ok = perform_job(SlaBreachWorker, @args)
    assert Enum.sort(breached(ids)) == Enum.sort(ids)
  end
end
