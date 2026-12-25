defmodule Samen.AI.Eval.Scorer do
  @moduledoc """
  How one expectation of a case is scored, from 0 to 1 (ADR-063 §3). Every built-in scorer is a plain comparison, so the same answer always
  gets the same score:

  | Scorer | `value` | 1 when |
  |---|---|---|
  | `equals` | text | the answer is this text; case and outer spaces do not count |
  | `any_of` | texts | the answer is one of them |
  | `contains` | text or texts | the answer holds each; a list gives the share it holds |
  | `not_contains` | text or texts | the answer holds none |
  | `max_words` | number | the answer has at most so many words |
  | `json` | object | the answer is JSON and has these keys with these values; a share when only some match |
  | `used_tool` | tool name | the agent ran this tool without an error |
  | `not_used_tool` | tool name | it did not |

  An app adds its own with this behaviour:

      config :samen_core, Samen.AI.Eval, scorers: %{"polite" => MyApp.PoliteScorer}

  `score/2` gets the answer (`%{text:, tools:}`) and the expectation as it stands in the dataset. `{:error, reason}`, an exception and a
  number outside 0..1 are a missing score, which never counts as a pass. A scorer that asks a model does so in the same lane as the
  feature: the same provider, cap and record.
  """

  @type output :: %{text: String.t(), tools: [String.t()] | nil}

  @callback score(output(), expectation :: map()) :: {:ok, number()} | {:error, term()}

  @texts ~w(any_of contains not_contains)
  @tools ~w(used_tool not_used_tool)
  @built_in ~w(equals max_words json) ++ @texts ++ @tools

  @doc "The names of the built-in scorers."
  @spec built_in() :: [String.t()]
  def built_in, do: @built_in

  @doc "Whether an expectation is well formed, and its scorer known: `:ok` or a sentence."
  @spec check(term()) :: :ok | {:error, String.t()}
  def check(%{"scorer" => name} = expectation) when is_binary(name) do
    min = Map.get(expectation, "min", 1)

    cond do
      not (is_number(min) and min > 0 and min <= 1) -> {:error, "min must be above 0 and at most 1"}
      name in @built_in and value?(name, expectation["value"]) -> :ok
      name in @built_in -> {:error, "the value of the scorer #{name} is missing or of the wrong kind"}
      own(name) != nil -> :ok
      true -> {:error, "names a scorer this app does not have"}
    end
  end

  def check(_other), do: {:error, "an expectation needs a scorer"}

  defp value?("equals", value), do: text?(value)
  defp value?("any_of", value), do: is_list(value) and texts?(value)
  defp value?(name, value) when name in @texts, do: texts?(value)
  defp value?("max_words", value), do: is_integer(value) and value > 0
  defp value?("json", value), do: is_map(value) and value != %{}
  defp value?(name, value) when name in @tools, do: text?(value)

  defp text?(value), do: is_binary(value) and String.trim(value) != ""
  defp texts?(value), do: value != [] and value |> List.wrap() |> Enum.all?(&text?/1)

  @doc "The score of `output`, or why there is none."
  @spec score(output(), map()) :: {:ok, float()} | {:error, atom()}
  def score(output, %{"scorer" => name} = expectation) do
    result = if name in @built_in, do: built_in(name, output, expectation["value"]), else: own(name).score(output, expectation)

    case result do
      {:ok, score} when is_number(score) and score >= 0 and score <= 1 -> {:ok, score / 1}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :scorer_gave_no_score}
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:ai_eval_scorer, nil, e)
      {:error, :scorer_failed}
  end

  defp own(name), do: :samen_core |> Application.get_env(Samen.AI.Eval, []) |> Keyword.get(:scorers, %{}) |> Map.get(name)

  defp built_in("equals", %{text: text}, value), do: whole(plain(text) == plain(value))
  defp built_in("any_of", %{text: text}, values), do: whole(plain(text) in Enum.map(values, &plain/1))
  defp built_in("contains", output, value), do: share(List.wrap(value), &holds?(output, &1))
  defp built_in("not_contains", output, value), do: whole(not Enum.any?(List.wrap(value), &holds?(output, &1)))
  defp built_in("max_words", %{text: text}, most), do: whole(length(String.split(text)) <= most)

  defp built_in("json", %{text: text}, value) do
    case Jason.decode(text) do
      {:ok, %{} = answer} -> share(Map.to_list(value), fn {key, wanted} -> Map.fetch(answer, key) == {:ok, wanted} end)
      _not_an_object -> {:ok, 0}
    end
  end

  defp built_in(name, %{tools: nil}, _value) when name in @tools, do: {:error, :tools_not_known}
  defp built_in("used_tool", %{tools: tools}, value), do: whole(value in tools)
  defp built_in("not_used_tool", %{tools: tools}, value), do: whole(value not in tools)

  defp whole(true), do: {:ok, 1}
  defp whole(false), do: {:ok, 0}
  defp share(items, fun), do: {:ok, Enum.count(items, fun) / length(items)}
  defp holds?(%{text: text}, value), do: String.contains?(String.downcase(text), String.downcase(value))
  defp plain(text), do: text |> String.trim() |> String.downcase()
end
