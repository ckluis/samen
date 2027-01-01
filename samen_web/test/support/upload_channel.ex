defmodule Samen.WebTest.UploadChannel do
  @moduledoc "Stands in for `Phoenix.LiveView.UploadChannel`: hands over the received file once."
  use GenServer

  def start_link(path), do: GenServer.start_link(__MODULE__, path)
  @impl true
  def init(path), do: {:ok, path}
  @impl true
  def handle_call(:consume_start, _from, path), do: {:reply, {:ok, %{path: path}}, path}
  def handle_call(:consume_done, _from, path), do: {:reply, :ok, path}
end
