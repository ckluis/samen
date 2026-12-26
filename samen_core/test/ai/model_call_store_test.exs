defmodule Samen.AI.ModelCallStoreTest do
  @moduledoc """
  Plan O1 step 2 (ADR-043 §3.2b amendment) — the stored half of the model-call trace: one
  `ai_model_call` row per call `Samen.AI.Chokepoint` dispatched, written best-effort after the
  call returns, only when `config :samen_core, :samen_ai_model_call_repo` names a repo.

  Like the event and the span, a row holds an org id, code-constant keys, a pattern-checked model
  id, integers and closed-set values — no content column exists. The canary test scans the raw
  table; its CONTROL shows the canary was in the payload the provider received.
  """
  use ExUnit.Case, async: false

  import Samen.VaultTokenAssert

  require Ash.Query

  alias Samen.AI.{Chokepoint, Completion, ModelCall, Provider}
  alias Samen.AI.ModelCallTraceProvider, as: Raw
  alias Samen.Masked
  alias SamenCore.TestRepo

  @res SamenCore.Support.RevealDomain.RevealPerson
  @canary "canary-trace-3k4j5h@leak.example"
  @vt_token "vt_" <> String.duplicate("c", 32)

  @events [
    [:samen, :ai, :model_call, :start],
    [:samen, :ai, :model_call, :stop],
    [:samen, :ai, :model_call, :exception],
    [:samen, :ai, :model_call, :row_skipped]
  ]

  setup do
    # Rows are written only OUTSIDE a database transaction (the sandbox is one), so these tests run
    # unsandboxed: what they commit is deleted again below.
    Samen.TestSandbox.auto!(TestRepo)
    started = DateTime.utc_now()

    # Registered right after `auto!/1`, so it runs while the pool still has unsandboxed connections.
    on_exit(fn -> TestRepo.query!("DELETE FROM ai_model_call WHERE sam_inserted_at >= $1", [started]) end)
    Provider.Fake.reset()

    prev = Application.get_env(:samen_core, :samen_ai_model_call_repo)
    Application.put_env(:samen_core, :samen_ai_model_call_repo, TestRepo)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:samen_core, :samen_ai_model_call_repo, prev),
        else: Application.delete_env(:samen_core, :samen_ai_model_call_repo)
    end)

    test_pid = self()
    id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach_many(
      id,
      @events,
      fn event, m, meta, _c -> if self() == test_pid, do: send(test_pid, {:trace, event, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    field = @res |> Samen.Pii.Info.pii_attributes() |> Enum.at(0) |> Map.get(:name)

    rec =
      @res
      |> struct(id: "11111111-1111-1111-1111-111111111111", display_name: "Canary Corp")
      |> Map.put(field, Masked.new(@vt_token, field))

    grant_on = [
      grant_egress?: true,
      grant: Samen.AI.ModelCallTraceAllowGrant,
      vault: Samen.AI.ModelCallTraceVault,
      repo: :fake_repo
    ]

    %{org: Ash.UUID.generate(), rec: rec, grant_on: grant_on}
  end

  defp rows(org) do
    ModelCall |> Ash.Query.filter(org_id == ^org) |> Ash.Query.sort(inserted_at: :asc) |> Ash.read!(authorize?: false)
  end

  defp trace(org), do: [trace: %{org_id: org, agent: nil}]

  defp stop_events do
    receive do
      {:trace, [:samen, :ai, :model_call, :stop], _, meta} -> [meta | stop_events()]
    after
      0 -> []
    end
  end

  defp table_dump do
    %{rows: rows} = TestRepo.query!("SELECT t::text FROM ai_model_call t", [])
    rows |> List.flatten() |> Enum.join("\n")
  end

  defp drain_queries do
    receive do
      {:query, q} -> [q | drain_queries()]
    after
      0 -> []
    end
  end

  # A NOT VALID check constraint refuses every NEW row and leaves existing rows alone. Dropped on exit.
  defp break_inserts! do
    TestRepo.query!("ALTER TABLE ai_model_call ADD CONSTRAINT zz_refuse_rows CHECK (false) NOT VALID", [])
    on_exit(fn -> TestRepo.query!("ALTER TABLE ai_model_call DROP CONSTRAINT IF EXISTS zz_refuse_rows", []) end)
  end

  defp usage(i, c, o), do: %{input_tokens: i, cached_input_tokens: c, output_tokens: o}

  test "a row says how much of the input was written to the cache, and stays empty when the provider does not say it", %{org: org} do
    for usage <- [Map.put(usage(10, 0, 1), :cache_write_input_tokens, 4), Map.put(usage(10, 0, 1), :cache_write_input_tokens, 0), usage(10, 0, 1)] do
      assert {:ok, _} = Chokepoint.complete(Raw, %{return: {:ok, %Completion{text: "t", model: "m-1", usage: usage}}}, :complete, ["p"], trace(org))
    end

    assert org |> rows() |> Enum.map(& &1.cache_write_input_tokens) |> Enum.sort() == [0, 4, nil]
  end

  describe "the canary" do
    test "RED: with grant egress ON a plaintext canary in the payload is absent from the row; CONTROL: the Fake provider got it",
         %{org: org, rec: rec, grant_on: grant_on} do
      actor = %{id: "actor-id-4d2c8e", org_id: org, plane: :operator}

      assert {:ok, %Completion{}} =
               Chokepoint.complete(
                 Provider.Fake,
                 %{},
                 :complete,
                 ["prompt-text-zq81"],
                 [actor: actor, bindings: [{[rec], @res}]] ++ trace(org) ++ grant_on
               )

      [{:complete, sent}] = Provider.Fake.sent_payloads()
      assert Enum.any?(sent.segments, &(to_string(&1) =~ @canary)), "the control is vacuous: no canary was sent"

      assert [row] = rows(org)
      dump = table_dump()
      assert dump =~ org, "non-vacuous: the dump must contain the row it is scanning"
      refute dump =~ @canary
      refute dump =~ "prompt-text-zq81"
      refute dump =~ "actor-id-4d2c8e"
      refute_vault_token(dump, "a vt_ token reached the ai_model_call row")

      # The row is the call the event named.
      assert [%{call_id: call_id}] = stop_events()
      assert row.id == call_id
    end
  end

  describe "rows" do
    test "RED: a provider error still writes one row with outcome error and its token usage", %{org: org} do
      assert {:error, :context_overflow} =
               Chokepoint.complete(Raw, %{return: {:error, :context_overflow, usage(11, 3, 5)}}, :complete, ["p"], trace(org))

      assert [row] = rows(org)
      assert row.outcome == :error
      assert row.error_kind == "context_overflow"
      assert {row.input_tokens, row.cached_input_tokens, row.output_tokens} == {11, 3, 5}
      assert is_integer(row.latency_ms) and row.latency_ms >= 0

      # CONTROL: a success writes outcome ok, no error kind, its model and provider.
      assert {:ok, _} =
               Chokepoint.complete(
                 Raw,
                 %{return: {:ok, %Completion{text: "t", model: "claude-haiku-5-5", usage: usage(7, 0, 2)}}},
                 :complete,
                 ["p"],
                 trace(org)
               )

      assert [_, ok] = rows(org)
      assert ok.outcome == :ok and ok.error_kind == nil
      assert ok.model == "claude-haiku-5-5"
      assert ok.provider == "Samen.AI.ModelCallTraceProvider"
      assert {ok.input_tokens, ok.output_tokens} == {7, 2}
    end

    test "RED: a refused seal writes no row; CONTROL: an accepted call writes one", %{org: org} do
      assert {:error, :pii_egress_refused} = Chokepoint.complete(Provider.Fake, %{}, :complete, [@vt_token], trace(org))
      assert rows(org) == []

      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["fine"], trace(org))
      assert [_] = rows(org)
    end

    test "RED: every dispatched completion and embed writes exactly one row", %{org: org} do
      for n <- 1..3, do: assert({:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["c#{n}"], trace(org)))
      for n <- 1..2, do: assert({:ok, _} = Chokepoint.embed(Provider.Fake, %{}, ["e#{n}"], trace(org)))

      rows = rows(org)
      assert length(rows) == 5
      assert rows |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 5
      assert Enum.count(rows, &(&1.kind == :complete)) == 3
      assert Enum.count(rows, &(&1.kind == :embed)) == 2

      # One row per stop event, under the same id.
      assert stop_events() |> Enum.map(& &1.call_id) |> Enum.sort() == rows |> Enum.map(& &1.id) |> Enum.sort()
    end

    test "RED: a model id outside the identifier pattern is stored as nil", %{org: org} do
      assert {:ok, _} =
               Chokepoint.complete(Raw, %{return: {:ok, %Completion{text: "t", model: "not a model " <> @canary}}}, :complete, ["p"], trace(org))

      assert [row] = rows(org)
      assert row.model == nil
      refute table_dump() =~ @canary
    end

    test "a system call (no org) is stored with a nil org" do
      before = TestRepo.query!("SELECT count(*) FROM ai_model_call WHERE sam_org_id IS NULL", []).rows
      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["sys"], trace: %{org_id: nil, agent: nil})
      after_ = TestRepo.query!("SELECT count(*) FROM ai_model_call WHERE sam_org_id IS NULL", []).rows
      assert after_ == [[hd(hd(before)) + 1]]
    end

    test "the row names the agent and the simulated flag", %{org: org} do
      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["x"], trace: %{org_id: org, agent: "support.reply"})
      assert [row] = rows(org)
      assert row.agent == "support.reply"
      assert row.simulated == true
      assert row.provider == "Samen.AI.Provider.Fake"
    end
  end

  describe "the store is best-effort and never changes a call" do
    test "RED: a failing trace store never changes the completion result", %{org: org} do
      counter = :counters.new(1, [])

      # Every insert is refused by the database for this test (a committed constraint, dropped on exit).
      break_inserts!()

      provider_result = {:ok, %Completion{text: "t", model: "m-1", usage: usage(1, 0, 1)}}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %Completion{text: "t"}} =
                   Chokepoint.complete(Raw, %{return: provider_result, on_call: fn -> :counters.add(counter, 1, 1) end}, :complete, ["p"], trace(org))
        end)

      assert :counters.get(counter, 1) == 1, "the provider must run exactly once"
      assert log =~ "write=ai_model_call_trace"
      # One stop event, no exception event: the call was fine and is reported as fine.
      assert [%{outcome: :ok}] = stop_events()
      refute_received {:trace, [:samen, :ai, :model_call, :exception], _, _}
    end

    test "no store configured: telemetry still fires, no row is written and no query runs", %{org: org} do
      Application.delete_env(:samen_core, :samen_ai_model_call_repo)
      refute Samen.AI.Trace.store_configured?()

      test_pid = self()
      handler = {__MODULE__, :queries, System.unique_integer([:positive])}

      :telemetry.attach(
        handler,
        [:samen_core, :test_repo, :query],
        fn _e, _m, meta, _c -> if self() == test_pid, do: send(test_pid, {:query, meta.query}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["x"], trace(org))
      assert [%{outcome: :ok}] = stop_events()
      refute_received {:query, _}

      # CONTROL: configured, the same call runs a query (the insert).
      Application.put_env(:samen_core, :samen_ai_model_call_repo, TestRepo)
      assert Samen.AI.Trace.store_configured?()
      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["y"], trace(org))
      assert Enum.any?(drain_queries(), &(&1 =~ "INSERT INTO \"ai_model_call\""))
      assert [_] = rows(org)
    end
  end

  describe "a caller's open transaction" do
    test "RED: a call made inside a real transaction writes no row, poisons nothing and is counted; CONTROL: outside one the row is written",
         %{org: org} do
      # The insert would FAIL: before the fix it aborted the caller's transaction, so the statement after the call raised.
      break_inserts!()

      assert {:ok, :caller_finished} =
               TestRepo.transaction(fn ->
                 assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["in a txn"], trace(org))
                 assert %{rows: [[1]]} = TestRepo.query!("SELECT 1", [])
                 :caller_finished
               end)

      assert rows(org) == []
      assert [%{call_id: call_id}] = stop_events()

      assert_received {:trace, [:samen, :ai, :model_call, :row_skipped], %{count: 1},
                       %{call_id: ^call_id, kind: :complete, reason: :in_transaction} = skipped}

      assert Map.keys(skipped) |> Enum.sort() == [:call_id, :kind, :reason]
      refute_received {:trace, [:samen, :ai, :model_call, :exception], _, _}

      # CONTROL: the same call outside a transaction writes its row and skips nothing. (Inserts work again.)
      TestRepo.query!("ALTER TABLE ai_model_call DROP CONSTRAINT zz_refuse_rows", [])
      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["no txn"], trace(org))
      assert [_] = rows(org)
      refute_received {:trace, [:samen, :ai, :model_call, :row_skipped], _, _}
    end

    test "RED: a rolled-back transaction leaves no row of its call; an embed in a transaction is skipped too", %{org: org} do
      assert {:error, :caller_rolled_back} =
               TestRepo.transaction(fn ->
                 assert {:ok, _} = Chokepoint.embed(Provider.Fake, %{}, ["e"], trace(org))
                 TestRepo.rollback(:caller_rolled_back)
               end)

      assert rows(org) == []
      assert_received {:trace, [:samen, :ai, :model_call, :row_skipped], _, %{kind: :embed, reason: :in_transaction}}
    end
  end

  describe "reads" do
    test "RED: only an admin of the org reads its rows; CONTROL: the admin does", %{org: org} do
      assert {:ok, _} = Chokepoint.complete(Provider.Fake, %{}, :complete, ["x"], trace(org))
      other = Ash.UUID.generate()

      actor = fn org_id, role -> %{id: Ash.UUID.generate(), org_id: org_id, role: role, plane: :tenant} end

      assert [_] = Ash.read!(ModelCall, actor: actor.(org, :admin))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(ModelCall, actor: actor.(org, :member))
      assert Ash.read!(ModelCall, actor: actor.(other, :admin)) == []
    end

    test "RED: a tenant admin actor cannot create or destroy a row; CONTROL: the kernel can", %{org: org} do
      admin = %{id: Ash.UUID.generate(), org_id: org, role: :admin, plane: :tenant}
      attrs = %{org_id: org, kind: :complete, outcome: :ok, latency_ms: 1, simulated: true}

      assert {:error, %Ash.Error.Forbidden{}} =
               ModelCall |> Ash.Changeset.for_create(:record, attrs, actor: admin) |> Ash.create()

      assert rows(org) == []

      # RED: a request without an actor is no way in either. CONTROL: the kernel's own write says authorize?: false.
      assert {:error, %Ash.Error.Forbidden{}} = ModelCall |> Ash.Changeset.for_create(:record, attrs) |> Ash.create()
      assert {:ok, row} = ModelCall |> Ash.Changeset.for_create(:record, attrs) |> Ash.create(authorize?: false)
      assert [_] = rows(org)

      # The admin's read works (an admin may read) but a destroy by the same actor is refused and the row stays.
      assert [_] = Ash.read!(ModelCall, actor: admin)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(row, actor: admin)
      assert [_] = rows(org)

      # CONTROL: the kernel destroys.
      assert :ok = Ash.destroy(row, authorize?: false)
      assert rows(org) == []
    end

    test "the resource has no content column: its attributes are the closed trace field set" do
      names = ModelCall |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name) |> Enum.sort()

      assert names ==
               Enum.sort(~w(id org_id kind agent provider model input_tokens cached_input_tokens cache_write_input_tokens output_tokens latency_ms outcome error_kind simulated inserted_at updated_at)a)
    end
  end
end
