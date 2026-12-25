defmodule SamenCore.Support.AnsweringMailProvider do
  @moduledoc "Records each email as `{address, content}` and answers with the function the test set."
  use Samen.Delivery.Provider

  def start, do: Agent.start_link(fn -> %{sent: [], answer: fn _address, _n -> :ok end} end, name: __MODULE__)
  def answer(fun), do: Agent.update(__MODULE__, &%{&1 | answer: fun})
  def sent, do: Agent.get(__MODULE__, &Enum.reverse(&1.sent))
  def addresses, do: Enum.map(sent(), &elem(&1, 0))

  @impl true
  def configured?(config), do: Map.get(config, :configured, true)
  @impl true
  def capabilities, do: [:headers]
  @impl true
  def redact_payload(_payload), do: %{}
  @impl true
  def verify_and_parse_event(_, _, _), do: {:error, :not_implemented}
  @impl true
  def parse_inbound(_, _, _), do: {:error, :not_implemented}

  @impl true
  def deliver(message, config) do
    {:ok, address} = config.resolve_recipient.(message)

    {answer, n} =
      Agent.get_and_update(__MODULE__, fn state ->
        sent = [{address, Map.take(config, [:subject, :text_body, :html_body, :from, :headers])} | state.sent]
        {{state.answer, length(sent)}, %{state | sent: sent}}
      end)

    # called here, not in the agent: an answer may write to the database, raise or exit
    case answer.(address, n) do
      :ok -> {:ok, %{provider_message_id: "msg-#{n}"}}
      other -> other
    end
  end
end
