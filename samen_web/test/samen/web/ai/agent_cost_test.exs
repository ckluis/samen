defmodule Samen.Web.AI.AgentCostTest do
  @moduledoc """
  The cost section of the operator's agent-health page (`Samen.Web.Operator.AgentHealthLive`, ADR-043 §3.2c): amounts per agent and per
  day for the one organisation of the page, and a call without a price, a token count or a record said in words, never as 0.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.AI.{ModelCall, Trace}
  alias Samen.Web.Operator.AgentHealthLive

  @prices [%{provider: "Acme.Llm", model: "model-a", from: ~D[2026-01-01], input: 3_000_000, cached_input: 300_000, output: 15_000_000}]

  setup do
    before = Application.get_env(:samen_core, Trace)
    repo = Application.get_env(:samen_core, :samen_ai_model_call_repo)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, Trace, before), else: Application.delete_env(:samen_core, Trace)
      Application.put_env(:samen_core, :samen_ai_model_call_repo, repo)
    end)

    Application.put_env(:samen_core, Trace, currency: "USD", prices: @prices)
    org_id = Ash.UUID.generate()
    operator_id = Ash.UUID.generate()
    open_impersonation!(operator_id, org_id)
    %{org_id: org_id, operator_id: operator_id}
  end

  defp call!(org_id, attrs) do
    %{org_id: org_id, kind: :complete, provider: "Acme.Llm", model: "model-a", input_tokens: 0, output_tokens: 0, latency_ms: 5, outcome: :ok, simulated: false}
    |> Map.merge(Map.new(attrs))
    |> then(&Ash.Changeset.for_create(ModelCall, :record, &1))
    |> Ash.create!(authorize?: false)
  end

  defp load(%{org_id: org_id, operator_id: operator_id}) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, build_operator_mount(operator_id))
    |> Phoenix.Component.assign(:samen_acting_as, false)
    |> with_operator_identity(operator_id)
    |> AgentHealthLive.load(org_id)
  end

  defp page(context), do: render_html(AgentHealthLive, load(context).assigns)

  # The cells of every row of `class`, by its first cell.
  defp rows(html, class) do
    for [_, row] <- Regex.scan(~r{<tr class="#{class}">(.*?)</tr>}s, html) do
      for [_, cell] <- Regex.scan(~r{<td[^>]*>(.*?)</td>}s, row), do: cell |> String.replace(~r{<[^>]+>}, "") |> String.split() |> Enum.join(" ")
    end
  end

  test "shows the cost of the organisation in total, per agent and per day", %{org_id: org_id} = context do
    call!(org_id, agent: "triage", input_tokens: 1_000_000, cached_input_tokens: 1_000_000, output_tokens: 100_000)
    call!(org_id, input_tokens: 500_000)
    call!(Ash.UUID.generate(), agent: "foreign_agent", input_tokens: 1_000_000)

    html = page(context)

    assert rows(html, "ai-cost-agent") == [
             ["triage", "4.8000 USD", "—", "1", "1000000/100000 +1000000 cached"],
             ["Outside an agent", "1.5000 USD", "—", "1", "500000/0"]
           ]

    assert rows(html, "ai-cost-total") == [["Total", "6.3000 USD", "—", "2", "1500000/100000 +1000000 cached"]]
    assert [[_day, "6.3000 USD", "—", "2", _tokens]] = rows(html, "ai-cost-day")
    refute html =~ "foreign_agent"
    refute html =~ "No price configured"
  end

  test "calls that do not say what they wrote to the prompt cache are counted beside the amounts, where that has a price of its own", %{org_id: org_id} = context do
    call!(org_id, agent: "triage", input_tokens: 1_000_000, cache_write_input_tokens: 500_000)
    prices = Enum.map(@prices, &Map.put(&1, :cache_write, 4_000_000))
    Application.put_env(:samen_core, Trace, currency: "USD", prices: prices)
    html = page(context)
    assert [["triage", "3.5000 USD" | _]] = rows(html, "ai-cost-agent")
    refute html =~ "ai-cost-cache-unknown"

    call!(org_id, agent: "triage", input_tokens: 1_000_000)
    html = page(context)
    assert [["triage", "6.5000 USD" | _]] = rows(html, "ai-cost-agent")
    assert html =~ "ai-cost-cache-unknown"
    assert html =~ "1 call did not record how many tokens were written to the prompt cache."

    # CONTROL: without the rate every call is priced alike
    Application.put_env(:samen_core, Trace, currency: "USD", prices: @prices)
    refute page(context) =~ "ai-cost-cache-unknown"
  end

  test "a call without a price says so by name, and is never shown as 0", %{org_id: org_id} = context do
    call!(org_id, agent: "triage", model: "model-new", input_tokens: 1_000)
    call!(org_id, agent: "triage", model: "model-new", input_tokens: 1_000)
    call!(org_id, agent: "triage", model: nil, provider: nil, input_tokens: 1_000)
    html = page(context)

    assert [["triage", "no price configured", "3 calls without a price", "3", "3000/0"]] = rows(html, "ai-cost-agent")
    assert [["Total", "no price configured" | _]] = rows(html, "ai-cost-total")
    assert html =~ "No price configured"
    assert html =~ "model-new"
    assert html =~ "model not known"
    refute html =~ "0.0000"

    # An amount beside it says how many calls it leaves out.
    call!(org_id, agent: "triage", input_tokens: 1_000_000)
    assert [["triage", "3.0000 USD", "3 calls without a price", "4", _]] = rows(page(context), "ai-cost-agent")
  end

  test "calls without a token count and simulated calls are said apart", %{org_id: org_id} = context do
    call!(org_id, agent: "embedder", kind: :embed)
    call!(org_id, agent: "pretend", simulated: true, input_tokens: 5)

    assert [["embedder", "not known", "1 call without a token count", "1", "0/0"], ["pretend", "none (simulated)", "1 call simulated", "1", "0/0"]] =
             rows(page(context), "ai-cost-agent")
  end

  test "no calls, not recorded, a price table that is not valid and a failed read are four different texts", context do
    html = page(context)
    assert html =~ "No AI calls in this period."
    assert rows(html, "ai-cost-total") == []

    Application.put_env(:samen_core, Trace, currency: "USD", prices: [:free])
    html = page(context)
    assert html =~ "price table of this host is not valid"
    refute html =~ "No AI calls in this period."
    Application.put_env(:samen_core, Trace, currency: "USD", prices: @prices)

    Application.delete_env(:samen_core, :samen_ai_model_call_repo)
    html = page(context)
    assert html =~ "does not record its model calls"
    refute html =~ "No AI calls in this period."
    Application.put_env(:samen_core, :samen_ai_model_call_repo, Samen.WebTest.Repo)

    ExUnit.CaptureLog.capture_log(fn ->
      Samen.WebTest.Repo.query!("ALTER TABLE ai_model_call RENAME TO ai_model_call_gone")
      html = page(context)
      assert html =~ "ai-cost-read-error"
      refute html =~ "No AI calls in this period."
      refute html =~ "does not record its model calls"
    end)
  end

  test "without an open session for the organisation nothing of its cost is loaded", %{org_id: org_id} = context do
    call!(org_id, agent: "triage", input_tokens: 1_000_000)
    assert {:ok, %{total: %{calls: 1}}} = load(context).assigns.costs

    socket = load(%{context | operator_id: Ash.UUID.generate()})
    assert socket.assigns.impersonation == :denied
    assert socket.assigns.costs == {:error, :unavailable}
    refute render_html(AgentHealthLive, socket.assigns) =~ "ai-cost"
  end
end
