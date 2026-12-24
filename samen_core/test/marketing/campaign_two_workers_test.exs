defmodule Samen.Marketing.CampaignTwoWorkersTest do
  @moduledoc """
  Two workers at the same campaign, on real transactions (ADR-014 §7): each email is taken by one of them, and a person's pause waits
  until an email that is being taken is taken. The sandbox puts all processes of a test on one connection, where neither can be seen, so
  this file commits its rows and deletes them.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Samen.Marketing.{CampaignRun, Mount}
  alias SamenCore.Support.SuppressionFixture
  alias SamenCore.Support.SuppressionFixture.{Campaign, Send, Subscriber}
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.auto!(Repo)
    org = Ash.UUID.generate()
    on_exit(fn -> for resource <- [Send, Campaign, Subscriber], do: Repo.delete_all(from(r in resource, where: r.org_id == ^org)) end)

    now = DateTime.truncate(DateTime.utc_now(), :second)
    base = fn attrs -> Map.merge(%{id: Ash.UUID.generate(), org_id: org, inserted_at: now, updated_at: now}, attrs) end
    campaign = base.(%{name: "Spring", status: :sending, run: 1, audience_read_at: now})
    people = for _ <- 1..60, do: base.(%{status: :active})
    sends = for person <- people, do: base.(%{campaign_id: campaign.id, subscriber_id: person.id, status: :queued, run: 1})

    Repo.insert_all(Campaign, [campaign])
    Repo.insert_all(Subscriber, people)
    Repo.insert_all(Send, sends)

    {:ok, mount} = Mount.fetch(SuppressionFixture)
    ref = %{mount: mount, org_id: org, campaign_id: campaign.id, run: 1, streak: 0, last?: false}
    %{ref: ref, ids: Enum.map(sends, & &1.id)}
  end

  test "each email is taken by exactly one of them", %{ref: ref, ids: ids} do
    taken =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> for id <- ids, match?({:ok, {:send, _}}, CampaignRun.take(ref, id)), do: id end) end)
      |> Task.await_many(30_000)

    assert taken |> List.flatten() |> Enum.sort() == Enum.sort(ids)
    # not vacuous: more than one of them took something
    assert Enum.count(taken, &(&1 != [])) > 1
  end

  test "a pause cannot come between the check of the campaign and the taking of the email", %{ref: ref, ids: [id, next | _]} do
    test = self()

    worker =
      Task.async(fn ->
        Repo.transaction(fn ->
          taken = CampaignRun.take(ref, id)
          send(test, :taken)
          receive(do: (:commit -> taken))
        end)
      end)

    assert_receive :taken, 5_000
    pause = from(c in Campaign, where: c.id == ^ref.campaign_id)

    assert_raise Postgrex.Error, ~r/lock_not_available/, fn ->
      Repo.transaction(fn -> Repo.one!(from(c in pause, lock: "FOR UPDATE NOWAIT")) end)
    end

    send(worker.pid, :commit)
    assert {:ok, {:ok, {:send, _}}} = Task.await(worker)

    # the pause goes through now, and the next email is not taken
    assert {1, _} = Repo.update_all(pause, set: [status: :paused])
    assert {:error, :stopped} = CampaignRun.take(ref, next)
  end
end
