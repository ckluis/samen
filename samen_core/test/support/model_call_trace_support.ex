# Doubles shared by the model-call trace tests (`model_call_trace_test.exs`, `model_call_store_test.exs`):
# test support, so each test file runs alone.
defmodule Samen.AI.ModelCallTraceAllowGrant do
  @moduledoc false
  @behaviour Samen.Reveal.Grant
  @impl true
  def granted?(_context), do: true
end

defmodule Samen.AI.ModelCallTraceVault do
  @moduledoc false
  # MUST match @canary in the test module below.
  def reveal(%Samen.Masked{}, _repo, _opts), do: {:ok, "canary-trace-3k4j5h@leak.example"}
end

defmodule Samen.AI.ModelCallTraceProvider do
  @moduledoc false
  # A raw provider that returns exactly what its config says (the chokepoint's own guards
  # are what is under test).
  @behaviour Samen.AI.Provider
  def complete(%Samen.AI.MaskedPayload{}, %{return: result} = config) do
    if on_call = Map.get(config, :on_call), do: on_call.()
    result
  end

  def embed(%Samen.AI.MaskedPayload{}, %{return: result}), do: result
end
