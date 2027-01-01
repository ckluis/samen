defmodule Samen.Web.AI.AskingTest do
  @moduledoc """
  An open page asks the AI beside itself: it says so, asks one question at a time, and shows the answer when it comes. The page of the
  agent runs looks again on its own while a run goes on.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.AI.{AgentLive, AnalyticsLive, Asking, CrmLive, SearchLive, SupportDraftLive, VerbsLive}
  alias Samen.Web.Mount
  alias Samen.WebTest.AgentFixture

  setup do
    %{org_id: Ash.UUID.generate()}
  end

  # a page whose browser is this process (`open`), or the first render, which has none
  defp page(view, org_id, transport, opts \\ []) do
    labels = %{ai_crm_resource: Samen.Scopes.Crm.Person, ai_aggregate_resource: Samen.Scopes.Crm.Company}
    mount = Mount.new(:ai, Samen.Scopes.Crm, Samen.WebTest.Repo, plane: plane(view, org_id), labels: labels)

    %Phoenix.LiveView.Socket{transport_pid: transport}
    |> Phoenix.Component.assign(samen_mount: mount, samen_acting_as: false)
    |> view.load(org_id, opts)
  end

  # the box for a question about the totals is offered to an operator alone
  defp plane(AnalyticsLive, org_id), do: Samen.Web.Plane.operator(Ash.UUID.generate(), org_id)
  defp plane(_view, _org_id), do: Samen.Web.Plane.tenant()

  defp event(view, name, params, socket), do: view.handle_event(name, params, socket) |> elem(1)
  defp html(view, socket), do: render_html(view, socket.assigns)

  # what LiveView does with the message of a question that ended
  defp answer(view, socket) do
    assert_receive {:phoenix, :async_result, {:start, {_ref, _cid, :ask, result}}}, 5_000
    {result, view.handle_async(:ask, result, socket) |> elem(1)}
  end

  @asks [
    {VerbsLive, "run", %{"verb" => "summarize", "input" => "A long note"}},
    {CrmLive, "run", %{"helper" => "summarize_timeline", "record_id" => "", "input" => "hello"}},
    {AnalyticsLive, "ask", %{"question" => "How many?"}},
    {SearchLive, "search", %{"q" => "grout"}},
    {SupportDraftLive, "compose", %{"instruction" => "Say hello"}}
  ]

  test "an open page says that it works, asks once, and shows the answer", %{org_id: org_id} do
    for {view, name, params} <- @asks do
      socket = event(view, name, params, page(view, org_id, self()))
      assert {view, socket.assigns.busy} == {view, true}
      html = html(view, socket)
      assert html =~ ~s(id="ai-asking")
      assert html =~ ~r/<button[^>]* disabled/

      # a second click while the first is on its way, also with another text in the box: what is asked is what is shown
      other = Map.new(params, fn {key, value} -> {key, if(key in ["verb", "helper"], do: value, else: value <> "!")} end)
      assert event(view, name, other, socket) == socket
      assert Asking.start(socket, fn -> flunk("asked twice") end, fn socket, _ -> socket end) == socket

      {result, socket} = answer(view, socket)
      assert {:ok, _} = result
      refute socket.assigns.busy
      refute html(view, socket) =~ ~s(id="ai-asking")
      refute_receive {:phoenix, :async_result, _}, 100

      # the page that was asked without a browser has the same answer
      dead = event(view, name, params, page(view, org_id, nil))
      refute dead.assigns.busy
      keys = [:result, :hits, :error, :outcome, :question, :q, :input, :instruction]
      assert Map.take(dead.assigns, keys) == Map.take(socket.assigns, keys)
    end
  end

  test "a question whose process failed ends the wait, and the page says so", %{org_id: org_id} do
    for {view, _name, _params} <- @asks do
      socket = page(view, org_id, self()) |> Phoenix.Component.assign(:busy, true)
      {:noreply, socket} = view.handle_async(:ask, {:exit, :killed}, socket)
      assert {view, socket.assigns.busy} == {view, false}
      assert html(view, socket) =~ ~r/Unavailable|unavailable|could not be saved/
    end
  end

  test "a question that was sent is finished when its page is closed" do
    test = self()

    page =
      spawn(fn ->
        socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{transport_pid: self()}, :busy, false)

        work = fn ->
          send(test, {:asked, self()})
          receive(do: (:go -> send(test, :finished)))
        end

        Asking.start(socket, work, fn socket, _ -> socket end)
        receive(do: (:close -> exit(:shutdown)))
      end)

    assert_receive {:asked, question}
    down = Process.monitor(page)
    send(page, :close)
    assert_receive {:DOWN, ^down, _, _, :shutdown}
    send(question, :go)
    assert_receive :finished
  end

  describe "the agent runs" do
    defp wait(socket), do: if(ref = socket.assigns.refresh_timer, do: Process.read_timer(ref))

    test "an open page looks again while the run goes on, and stops at its end", %{org_id: org_id} do
      run = AgentFixture.run!(org_id, agent: "support_triage", state: :running)
      socket = page(AgentLive, org_id, self(), run_id: run.id, outcome: {:ok, "Stopping after the current step."})
      assert wait(socket) in 1..3_000
      assert html(AgentLive, socket) =~ ~s(data-state="running")

      run |> Ash.Changeset.for_update(:succeed, %{}, authorize?: false) |> Ash.update!()
      {:noreply, socket} = AgentLive.handle_info(:refresh, socket)
      html = html(AgentLive, socket)
      assert html =~ ~s(data-state="succeeded")
      # what was said about the click stays
      assert html =~ "Stopping after the current step."
      assert socket.assigns.refresh_timer == nil
    end

    test "one that waits for a person is looked at less often, the first render never", %{org_id: org_id} do
      run = AgentFixture.run!(org_id, agent: "support_triage", state: :awaiting_approval)
      assert wait(page(AgentLive, org_id, self(), run_id: run.id)) in 3_001..15_000
      assert page(AgentLive, org_id, nil, run_id: run.id).assigns.refresh_timer == nil
    end

    test "the list looks again while one of its runs goes on, and has one timer", %{org_id: org_id} do
      AgentFixture.run!(org_id, agent: "done", state: :succeeded)
      assert page(AgentLive, org_id, self()).assigns.refresh_timer == nil
      AgentFixture.run!(org_id, agent: "new", state: :queued)
      socket = page(AgentLive, org_id, self())
      first = socket.assigns.refresh_timer
      again = AgentLive.load(socket, org_id)
      assert Process.read_timer(first) == false
      assert wait(again) in 1..3_000
    end
  end
end
