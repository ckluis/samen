defmodule Samen.AI.Eval.Dataset do
  @moduledoc """
  A set of examples for one AI feature, checked (ADR-063 §2). `new/1` takes the content of a JSON file (`read/1`) or of a stored
  version (`Samen.AI.EvalDataset`): both pass the same checks and get the same digest.

      {
        "name": "support.triage", "version": 3, "feature": "classify", "bar": 0.9,
        "cases": [
          {"id": "late-parcel",
           "input": "My parcel has not come and it was promised for Monday.",
           "params": {"labels": "billing, delivery, other"},
           "expect": [{"scorer": "equals", "value": "delivery"}]}
        ]
      }

  `bar` is the share of cases that must pass, above 0 and at most 1 (default 0.9). `params` fill the `{{key}}` places of a prompt.
  `expect` names at least one scorer (`Samen.AI.Eval.Scorer`); a case passes when each reaches its `min`, 1.0 unless it says less.

  ## No personal data

  A dataset is kept as plain text, in a repository or in a column no erasure reaches. Text anywhere in it that holds an email address or an
  international phone number, is nothing but a phone number or a social security number (`Samen.PiiReasonScan`), or holds a vault token
  is refused. Names of people are not recognised: write invented ones.
  """

  alias Samen.AI.Eval.Scorer
  alias Samen.AI.VtSentinel

  @enforce_keys [:name, :version, :feature, :bar, :cases, :digest]
  defstruct @enforce_keys

  @type t :: %__MODULE__{name: String.t(), version: pos_integer(), feature: String.t(), bar: float(), cases: [map()], digest: String.t()}

  @default_bar 0.9
  @max_cases 500
  @max_input 20_000
  @max_bytes 1_000_000
  @label ~r/\A[a-zA-Z0-9][a-zA-Z0-9_.\-]{0,99}\z/
  @keys ~w(name version feature bar cases)
  @case_keys ~w(id input params expect)

  @doc "The dataset of a JSON file."
  @spec read(Path.t()) :: {:ok, t()} | {:error, String.t()}
  def read(path) do
    with {:file, {:ok, text}} <- {:file, File.read(path)},
         {:json, {:ok, content}} <- {:json, Jason.decode(text)} do
      new(content)
    else
      {:file, {:error, reason}} -> {:error, "#{path} cannot be read (#{:file.format_error(reason)})"}
      {:json, _error} -> {:error, "#{path} is not JSON"}
    end
  end

  @doc "The checked dataset, or a sentence that says what is wrong with it. No sentence repeats a text of the dataset that was refused."
  @spec new(term()) :: {:ok, t()} | {:error, String.t()}
  def new(%{} = content) when not is_struct(content) do
    bar = Map.get(content, "bar", @default_bar)

    with :ok <- known_keys(content, @keys, "the dataset"),
         :ok <- check(label?(content["name"]), "name: must be a short name of letters, digits, dots, dashes and underscores"),
         :ok <- check(is_integer(content["version"]) and content["version"] > 0, "version: must be a number from 1"),
         :ok <- check(label?(content["feature"]), "feature: must name the feature to run"),
         :ok <- check(is_number(bar) and bar > 0 and bar <= 1, "bar: must be above 0 and at most 1"),
         :ok <- cases(content["cases"]),
         :ok <- no_personal_data(content["cases"]) do
      {:ok,
       %__MODULE__{
         name: content["name"],
         version: content["version"],
         feature: content["feature"],
         bar: bar / 1,
         cases: content["cases"],
         digest: digest([content["feature"], content["cases"]])
       }}
    end
  end

  def new(_other), do: {:error, "the dataset must be a JSON object"}

  @doc "The SHA-256 of a JSON value, the same whatever the order of the keys."
  @spec digest(term()) :: String.t()
  def digest(term), do: :crypto.hash(:sha256, canonical(term)) |> Base.encode16(case: :lower)

  defp canonical(struct) when is_struct(struct), do: struct |> Map.from_struct() |> canonical()

  defp canonical(%{} = map) do
    pairs = map |> Enum.map(fn {key, value} -> {to_string(key), value} end) |> Enum.sort_by(&elem(&1, 0))
    [?{, Enum.map(pairs, fn {key, value} -> [Jason.encode!(key), ?:, canonical(value), ?,] end), ?}]
  end

  defp canonical(list) when is_list(list), do: [?[, Enum.map(list, &[canonical(&1), ?,]), ?]]
  defp canonical(leaf), do: Jason.encode!(leaf)

  @doc "`:ok`, or what kind of text `term` holds that may not be kept: the check of `new/1`, for the recorded answers too."
  @spec unsafe(term()) :: :ok | {:unsafe, :email | :phone | :ssn | :vault_token}
  def unsafe(term) do
    term
    |> VtSentinel.leaves()
    |> Enum.find_value(:ok, fn {_path, text} ->
      if VtSentinel.in_string?(text) do
        {:unsafe, :vault_token}
      else
        with {:pii_shaped, shape} <- Samen.PiiReasonScan.scan(text), do: {:unsafe, shape}, else: (:ok -> nil)
      end
    end)
  end

  defp cases(cases) when is_list(cases) and cases != [] and length(cases) <= @max_cases do
    ids = Enum.map(cases, &(is_map(&1) && &1["id"]))

    with :ok <- check(byte_size(Jason.encode!(cases)) <= @max_bytes, "cases: more than #{@max_bytes} bytes"),
         :ok <- check(ids == Enum.uniq(ids), "cases: two have the same id") do
      Enum.find_value(cases, :ok, fn one -> with(:ok <- one_case(one), do: nil) end)
    end
  end

  defp cases(_other), do: {:error, "cases: must be a list of 1 to #{@max_cases} cases"}

  defp one_case(%{"id" => id, "input" => input, "expect" => [_ | _] = expect} = one) do
    params = Map.get(one, "params", %{})

    with :ok <- check(label?(id), "cases: an id must be a short name of letters, digits, dots, dashes and underscores"),
         :ok <- known_keys(one, @case_keys, "case #{id}"),
         :ok <- check(is_binary(input) and String.trim(input) != "" and byte_size(input) <= @max_input, "case #{id}: input must be a text of at most #{@max_input} bytes"),
         :ok <- check(is_map(params) and not Map.has_key?(params, "input") and Enum.all?(Map.values(params), &is_binary/1), "case #{id}: params must be texts, and none can be called input") do
      Enum.find_value(expect, :ok, fn one -> with({:error, why} <- Scorer.check(one), do: {:error, "case #{id}: #{why}"}, else: (:ok -> nil)) end)
    end
  end

  defp one_case(%{"id" => id}) when is_binary(id), do: {:error, "a case needs an input and at least one expectation"}
  defp one_case(_other), do: {:error, "cases: each needs an id, an input and at least one expectation"}

  defp no_personal_data(cases) do
    Enum.find_value(cases, :ok, fn one ->
      with {:unsafe, kind} <- unsafe(one), do: {:error, "case #{one["id"]}: holds #{kind_text(kind)}, which a dataset may not keep"}, else: (:ok -> nil)
    end)
  end

  defp kind_text(:email), do: "an email address"
  defp kind_text(:phone), do: "a phone number"
  defp kind_text(:ssn), do: "a social security number"
  defp kind_text(:vault_token), do: "a vault token"

  defp known_keys(map, keys, what) do
    check(Map.keys(map) -- keys == [], "#{what} has a key that is not one of #{Enum.join(keys, ", ")}")
  end

  defp label?(value), do: is_binary(value) and value =~ @label and unsafe(value) == :ok

  defp check(true, _why), do: :ok
  defp check(false, why), do: {:error, why}
end
