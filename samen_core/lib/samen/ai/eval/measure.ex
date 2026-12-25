defmodule Samen.AI.Eval.Measure do
  @moduledoc false
  # Answers a word and sends nothing: the estimate of `Samen.AI.Eval` runs a feature against it to see what it would send.
  @behaviour Samen.AI.Provider

  alias Samen.AI.{Completion, MaskedPayload}

  @impl true
  def complete(%MaskedPayload{}, _config), do: {:ok, %Completion{text: "estimate", provider: :estimate}}

  @impl true
  def embed(%MaskedPayload{}, _config), do: {:error, :not_implemented}

  @impl true
  def simulated?, do: true
end
