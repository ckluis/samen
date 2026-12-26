defmodule Samen.AI.Eval.Recorded do
  @moduledoc """
  The provider of an eval without a live call: it gives the answers an earlier live run stored (ADR-063 §5). An answer is found by a digest
  of exactly what is sent and the model asked. With another prompt, input, tool or model there is none, and the answer is
  `{:error, :no_recording}`: an old answer never stands for a new question.

  The file (`<dataset>.answers.json`) holds the text of each answer, its tool calls, model, tokens and day. An answer that holds an email
  address, a phone number, a social security number or a vault token is not stored.
  """

  @behaviour Samen.AI.Provider

  alias Samen.AI.Completion
  alias Samen.AI.Eval.{Dataset, Lane}
  alias Samen.AI.MaskedPayload

  @type file :: map()

  @impl true
  def complete(%MaskedPayload{} = payload, %{answers: answers} = config) do
    model = with %{model: model} when is_binary(model) <- payload.meta, do: model, else: (_ -> config[:model])

    case answers[Lane.key(payload, model)] do
      %{"error" => error} = found -> {:error, Enum.find(Lane.model_ends(), :no_recording, &(to_string(&1) == error)), usage(found)}
      %{"text" => text} = found -> {:ok, %Completion{text: text, model: found["model"], provider: :recorded, usage: usage(found), tool_calls: found["tool_calls"], meta: meta(found, config)}}
      nil -> {:error, :no_recording}
    end
  end

  @impl true
  def embed(%MaskedPayload{}, _config), do: {:error, :not_implemented}

  # It costs nothing now, so the cost page of the organisation does not count it.
  @impl true
  def simulated?, do: true

  @impl true
  def native_tools?, do: match?({_module, %{native_tools: true}}, Lane.provider())

  # A fourth number is how many of the input tokens were written to the cache.
  defp usage(%{"tokens" => [input, cached, output]}), do: %{input_tokens: input, cached_input_tokens: cached, output_tokens: output}
  defp usage(%{"tokens" => [input, cached, output, written]}), do: %{input_tokens: input, cached_input_tokens: cached, output_tokens: output, cache_write_input_tokens: written}
  defp meta(found, config), do: %{eval_provider: config.provider, eval_day: Date.from_iso8601!(found["day"]), eval_schema: found["schema"]}

  @doc "The content of a file, or a sentence."
  @spec read(Path.t()) :: {:ok, file()} | {:error, String.t()}
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"format" => 1, "provider" => provider, "answers" => %{} = answers} = file} when is_binary(provider) <- Jason.decode(text),
         true <- Enum.all?(Map.values(answers), &answer?/1) do
      {:ok, file}
    else
      {:error, :enoent} -> {:error, "there are no recorded answers at #{path}; a live run with --record writes them"}
      _other -> {:error, "#{path} is not a file of recorded answers"}
    end
  end

  defp answer?(%{"tokens" => [i, c, o | written], "day" => day} = answer)
       when is_integer(i) and is_integer(c) and is_integer(o) and is_binary(day) and (written == [] or (is_integer(hd(written)) and tl(written) == [])) do
    match?({:ok, _}, Date.from_iso8601(day)) and (is_binary(answer["error"]) or (is_binary(answer["text"]) and is_list(answer["tool_calls"])))
  end

  defp answer?(_other), do: false

  @doc "The provider that answers from a file."
  @spec provider(file()) :: {module(), map()}
  def provider(file) do
    {__MODULE__, %{answers: file["answers"], provider: file["provider"], native_tools: file["native_tools"] == true, model: file["model"]}}
  end

  @doc false
  # `file` (or nil) with the calls of a live run added, and how many could not be stored. `{:error, sentence}` when the file is another provider's.
  def add(file, {module, config}, calls) do
    name = inspect(module)
    file = file || %{"answers" => %{}}

    if file["provider"] in [nil, name] do
      stored = for call <- calls, entry = entry(call), do: {call.key, entry}
      native? = function_exported?(module, :native_tools?, 0) and module.native_tools?() == true
      answers = Map.merge(file["answers"], Map.new(stored))
      {:ok, %{"format" => 1, "provider" => name, "native_tools" => native?, "model" => config[:model], "answers" => answers}, length(calls) - length(stored)}
    else
      {:error, "the recorded answers are of the provider #{file["provider"]}; name another file with --answers"}
    end
  end

  defp entry(call) do
    common = %{"model" => call.model, "tokens" => Tuple.to_list(call.tokens), "day" => Date.to_iso8601(Date.utc_today()), "schema" => call.schema}

    cond do
      call.answer != nil and Dataset.unsafe(call.answer) == :ok and jason?(call.answer.tool_calls) ->
        Map.merge(common, %{"text" => call.answer.text, "tool_calls" => call.answer.tool_calls})

      call.answer == nil and call.error in Lane.model_ends() ->
        Map.put(common, "error", to_string(call.error))

      true ->
        nil
    end
  end

  defp jason?(term), do: match?({:ok, _}, Jason.encode(term))
end
