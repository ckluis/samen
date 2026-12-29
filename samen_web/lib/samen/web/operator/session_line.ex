defmodule Samen.Web.Operator.SessionLine do
  @moduledoc false
  # The line on a page that an operator opened in a customer's name: who looks, why, and until when. `text` is the sentence, with `<operator/>`, `<reason/>` and
  # `<expires/>` where they stand (`Samen.UI.Sentence`).
  use Phoenix.Component

  attr :info, :map, required: true, doc: "the session: `operator_id`, `reason` and `expires_at`"
  attr :text, :string, required: true

  def session_line(assigns) do
    ~H"""
    <Samen.UI.sentence text={@text}>
      <:tag :let={words} name="b"><b style="color:inherit">{words}</b></:tag>
      <:tag name="operator"><span class="mono">{@info.operator_id}</span></:tag>
      <:tag name="reason"><span id="session-reason">{@info.reason}</span></:tag>
      <:tag name="expires"><span id="session-expiry">{Samen.UI.Value.show(@info.expires_at)}</span></:tag>
    </Samen.UI.sentence>
    """
  end
end
