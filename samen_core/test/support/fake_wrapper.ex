defmodule SamenCore.Support.FakeWrapper do
  @moduledoc """
  A `Samen.Kms.Wrapper` whose master keys live in an agent, as a stand-in for a key service: `rotate/1` adds a version and
  makes it the current one, `drop/1` takes one away, `outage/1` makes the service unreachable. It proves that the store and
  the wrapper contract depend on nothing of `Samen.Kms.Wrapper.Local`.
  """
  @behaviour Samen.Kms.Wrapper

  # what a key service gives back has a form of its own
  @form "fake-service:"

  use Agent

  alias Samen.Kms.Crypto

  def start_link([_ | _] = versions) do
    Agent.start_link(fn -> %{keys: Enum.map(versions, &{&1, Crypto.generate_dek()}), outage: false} end, name: __MODULE__)
  end

  def rotate(version), do: Agent.update(__MODULE__, &%{&1 | keys: [{version, Crypto.generate_dek()} | &1.keys]})
  def drop(version), do: Agent.update(__MODULE__, &%{&1 | keys: List.keydelete(&1.keys, version, 0)})
  def outage(on?), do: Agent.update(__MODULE__, &%{&1 | outage: on?})

  @impl true
  def wrap(subject_id, dek) do
    with {:ok, [{version, key} | _]} <- keys(), do: {:ok, version, @form <> Crypto.wrap_bound(key, dek, subject_id, version)}
  end

  @impl true
  def unwrap(subject_id, version, wrapped) do
    with {:ok, keys} <- keys() do
      case {List.keyfind(keys, version, 0), wrapped} do
        {{_, key}, @form <> sealed} -> Crypto.unwrap_bound(key, sealed, subject_id, version)
        {{_, _key}, _other} -> {:error, :decrypt_failed}
        {nil, _} -> {:error, :unknown_version}
      end
    end
  end

  @impl true
  def versions, do: with({:ok, keys} <- keys(), do: {:ok, Enum.map(keys, &elem(&1, 0))})

  @impl true
  def readiness(_opts) do
    case keys() do
      {:ok, _} -> :ok
      {:error, cause} -> {:error, cause, "The key service does not answer."}
    end
  end

  defp keys, do: Agent.get(__MODULE__, &if(&1.outage, do: {:error, :unavailable}, else: {:ok, &1.keys}))
end
