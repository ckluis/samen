defmodule Samen.Web.AI.Asking do
  @moduledoc false
  # A question to the AI from an open page. It is asked beside the page, which says so (`busy`) and stays usable: a browser gives an
  # event 30 seconds and then loads the page anew, and an answer can take longer. While one is on its way no second one is asked.
  #
  # A page that is not connected (the first render) has nobody to wait for, so there it is answered at once.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  require Phoenix.LiveView

  @type answered :: (Phoenix.LiveView.Socket.t(), term() -> Phoenix.LiveView.Socket.t())

  @doc "Ask with `work`; `answered` puts its result on the page, here or in the page's `handle_async(:ask, …)` through `done/3`."
  @spec start(Phoenix.LiveView.Socket.t(), (-> term()), answered()) :: Phoenix.LiveView.Socket.t()
  def start(%{assigns: %{busy: true}} = socket, _work, _answered), do: socket

  def start(socket, work, answered) do
    if Phoenix.LiveView.connected?(socket) do
      socket |> assign(:busy, true) |> Phoenix.LiveView.start_async(:ask, fn -> finish(work) end)
    else
      answered.(socket, work.())
    end
  end

  # Somebody who leaves the page does not cut off a question that was sent: what it cost is still counted.
  defp finish(work) do
    Process.flag(:trap_exit, true)
    work.()
  end

  @doc "The end of a question. One whose process failed is an answer too: `{:error, :unavailable}`."
  @spec done(Phoenix.LiveView.Socket.t(), {:ok, term()} | {:exit, term()}, answered()) :: Phoenix.LiveView.Socket.t()
  def done(socket, {:ok, answer}, answered), do: socket |> assign(:busy, false) |> answered.(answer)
  def done(socket, {:exit, _reason}, answered), do: socket |> assign(:busy, false) |> answered.({:error, :unavailable})

  attr :busy, :boolean, required: true

  def asking(assigns) do
    ~H"""
    <div :if={@busy} class="card" id="ai-asking" role="status" style="padding:12px;color:var(--muted);font-size:13px">
      {gettext("The AI is working on this. It can take a minute, and the answer appears here.")}
    </div>
    """
  end
end
