defmodule Samen.Delivery.ClaimTest do
  @moduledoc "The claim before the call (ADR-014 §7), on its own: what is taken, what an answer writes, and that it fits into a caller's transaction."
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import SamenCore.Support.MarketingEmailFixture, only: [template!: 1, subscriber!: 2, email!: 3]

  alias Samen.Delivery.Claim
  alias SamenCore.Support.SuppressionFixture.Send
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    org = Ash.UUID.generate()
    {send, _args} = email!(org, subscriber!(org, "p@example.test"), template!(org).id)
    %{spec: %{repo: Repo, rows: from(s in Send, where: s.org_id == ^org)}, id: send.id}
  end

  defp row(id), do: Repo.get!(Send, id)
  defp outcome(id), do: id |> row() |> then(&{&1.status, &1.reason})
  defp take(ctx, decision \\ {:send, 1}), do: Claim.take(ctx.spec, ctx.id, fn _row -> decision end)

  test "a row is taken once, refused, or left as it was", ctx do
    assert take(ctx, {:stop, :unreadable}) == {:error, :unreadable}
    assert Claim.take(ctx.spec, ctx.id, fn _ -> flunk("the row was read") end, fn -> :not_mine end) == {:error, :not_mine}
    assert outcome(ctx.id) == {:queued, nil}
    assert take(ctx) == {:ok, {:send, 1}}
    assert %{status: :sending, taken_at: %DateTime{}} = row(ctx.id)
    assert take(ctx) == {:ok, :gone}

    Claim.back(ctx.spec, ctx.id, :again)
    assert %{status: :queued, taken_at: nil} = row(ctx.id)
    assert take(ctx, {:refuse, :unsubscribed}) == {:ok, {:refused, :unsubscribed}}
    assert outcome(ctx.id) == {:suppressed, :unsubscribed}
  end

  test "each answer of a provider has its ending", ctx do
    for {answer, result, stored} <- [
          {{:ok, %{provider_message_id: 7}}, :delivered, {:delivered, nil}},
          {{:ok, %{}}, :delivered, {:delivered, nil}},
          {{:error, :suppressed}, {:refused, :suppression_list}, {:suppressed, :suppression_list}},
          {{:error, :not_configured}, {:back, :not_configured}, {:queued, nil}},
          {{:error, {:throttled, 30}}, {:back, {:wait, 30}}, {:queued, nil}},
          {{:error, :timeout}, {:failed, :provider_error}, {:failed, :provider_error}}
        ] do
      Repo.update_all(from(s in Send, where: s.id == ^ctx.id), set: [status: :queued, reason: nil])
      {:ok, {:send, 1}} = take(ctx)
      assert {answer, Claim.settle(ctx.spec, ctx.id, answer)} == {answer, result}
      assert {answer, outcome(ctx.id)} == {answer, stored}
    end
  end

  test "an answer is stored in the caller's transaction: with what follows from it, or not at all", ctx do
    {:ok, {:send, 1}} = take(ctx)

    settle_and = fn next ->
      Repo.transaction(fn ->
        :delivered = Claim.settle(ctx.spec, ctx.id, {:ok, %{provider_message_id: "m-1"}})
        next.()
      end)
    end

    assert settle_and.(fn -> Repo.rollback(:move_failed) end) == {:error, :move_failed}
    assert outcome(ctx.id) == {:sending, nil}
    assert settle_and.(fn -> :moved end) == {:ok, :moved}
    assert %{status: :delivered, provider_message_id: "m-1", sent_at: %DateTime{}} = row(ctx.id)
  end

  test "a spec can name another state for a taken row, and then only that one ends as interrupted", ctx do
    spec = Map.put(ctx.spec, :taken, :blocked)
    assert Claim.take(spec, ctx.id, fn _row -> {:send, 1} end) == {:ok, {:send, 1}}
    assert outcome(ctx.id) == {:blocked, nil}
    later = DateTime.add(DateTime.utc_now(), 60)
    assert Claim.interrupted(ctx.spec, later) == 0
    assert Claim.interrupted(spec, later) == 1
    assert outcome(ctx.id) == {:failed, :interrupted}
  end

  test "only a taken row that is old enough ends as interrupted, and only among the caller's rows", ctx do
    now = DateTime.utc_now()
    later = DateTime.add(now, 60)
    assert Claim.interrupted(ctx.spec, later) == 0
    {:ok, {:send, 1}} = take(ctx)
    assert Claim.interrupted(ctx.spec, DateTime.add(now, -60)) == 0
    assert Claim.interrupted(%{ctx.spec | rows: from(s in Send, where: s.org_id == ^Ash.UUID.generate())}, later) == 0
    # taken at that very second: not before it
    taken_at = Repo.one!(from(s in Send, where: s.id == ^ctx.id, select: s.taken_at))
    assert Claim.interrupted(ctx.spec, taken_at) == 0
    assert outcome(ctx.id) == {:sending, nil}
    assert Claim.interrupted(ctx.spec, later) == 1
    assert outcome(ctx.id) == {:failed, :interrupted}
  end
end
