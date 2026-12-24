defmodule Samen.Kms.Wrapper.Together do
  @moduledoc """
  Several `Samen.Kms.Wrapper`s in use at once, as `config :samen_core, :kms_wrapper` lists them:

      config :samen_core, :kms_wrapper, [SamenKmsAws.Wrapper, Samen.Kms.Wrapper.Local]

  The first wraps new keys; its current version is the current version of the store. The others open what was wrapped under
  theirs. A rotation then moves every key to the first (`Samen.Kms.Rotation`), and the other order moves them back.

  A version belongs to one of them. A name that two of them hold is refused, `:master_key_duplicate`, because nothing would say
  which one a key was wrapped under. When one of them cannot say what it holds, none is used.
  """
  @behaviour Samen.Kms.Wrapper

  alias Samen.Kms.Wrapper

  @impl true
  def wrap(subject_id, dek) do
    with {:ok, [{_version, wrapper} | _]} <- held(), do: wrapper.wrap(subject_id, dek)
  end

  @impl true
  def unwrap(subject_id, version, wrapped) do
    with {:ok, held} <- held() do
      case List.keyfind(held, version, 0) do
        {_version, wrapper} -> wrapper.unwrap(subject_id, version, wrapped)
        nil -> {:error, :unknown_version}
      end
    end
  end

  @impl true
  def versions, do: with({:ok, held} <- held(), do: {:ok, Enum.map(held, &elem(&1, 0))})

  @impl true
  def readiness(opts) do
    with nil <- Enum.find_value(Wrapper.in_use(), &refusal(&1.readiness(opts))),
         {:ok, _held} <- held() do
      :ok
    else
      {:error, :not_configured} -> {:error, :not_configured, "The list `config :samen_core, :kms_wrapper` names no wrapper."}
      {:error, cause} -> {:error, cause, "Two wrappers of `config :samen_core, :kms_wrapper` hold a master key of the same name, or one of them changed meanwhile (#{cause})."}
      {:error, _cause, _message} = refusal -> refusal
    end
  end

  defp refusal(:ok), do: nil
  defp refusal(refusal), do: refusal

  # `[{version, wrapper}]` in order
  defp held do
    Enum.reduce_while(Wrapper.in_use(), {:ok, []}, fn wrapper, {:ok, held} ->
      case wrapper.versions() do
        {:ok, versions} -> {:cont, {:ok, held ++ Enum.map(versions, &{&1, wrapper})}}
        {:error, cause} -> {:halt, {:error, cause}}
      end
    end)
    |> case do
      {:ok, []} -> {:error, :not_configured}
      {:ok, held} -> if Enum.uniq_by(held, &elem(&1, 0)) == held, do: {:ok, held}, else: {:error, :master_key_duplicate}
      error -> error
    end
  end
end
