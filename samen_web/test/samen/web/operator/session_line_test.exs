defmodule Samen.Web.Operator.SessionLineTest do
  @moduledoc "The line on a page that an operator opened in a customer's name: who looks, why and until when, in the order of the sentence."
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.Web.Operator.SessionLine

  @info %{operator_id: "op-1", reason: "<i>ticket 12</i>", expires_at: ~U[2026-12-26 14:05:00Z]}

  defp line(text), do: render_component(&SessionLine.session_line/1, info: @info, text: text)

  test "each value stands where the sentence names it, and what an operator typed is escaped" do
    html = line("<b>Seen</b> by <operator/>: <reason/>, until <expires/>")
    assert html =~ ~r/Seen<\/b> by .*op-1.*&lt;i&gt;ticket 12&lt;\/i&gt;.*2026-12-26 14:05 UTC/s
    refute html =~ "<i>"
  end

  test "a translation may put them in another order" do
    assert line("Tot <expires/> kijkt <operator/> mee (<reason/>)") =~ ~r/2026-12-26 14:05 UTC.*op-1.*ticket 12/s
  end
end
