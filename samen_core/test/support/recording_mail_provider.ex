defmodule Samen.Test.RecordingMailProvider do
  @moduledoc """
  A delivery provider for tests: it sends what `deliver/2` was handed (the message and the merged provider config) to the
  process named by `config[:notify]`, and answers with a receipt. It performs no network call.
  """
  use Samen.Delivery.Provider

  @impl true
  def configured?(config), do: is_map(config) and is_pid(Map.get(config, :notify))

  @impl true
  def deliver(%Samen.Delivery.Message{} = message, config) do
    send(config.notify, {:recorded_delivery, message, config})
    {:ok, %{provider_message_id: "rec-#{message.send_id}"}}
  end
end
