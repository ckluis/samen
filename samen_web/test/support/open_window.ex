defmodule Samen.WebTest.OpenWindow do
  @moduledoc """
  Rate limits whose window cannot end during a test.

  `Samen.Web.RateLimit` counts in fixed windows of the clock (`div(now, window)`): a test that spends a budget "within a minute"
  finds it refilled when a minute ends between two of its requests, which a slow machine makes likely. `ms/0` is a window longer
  than the time since 1970, so its number is 0 before and after. The limit stays the shipped one: only the refill is gone.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Samen.Web.RateLimit

  @ms 31_536_000_000_000

  @doc "The window, in milliseconds."
  @spec ms() :: pos_integer()
  def ms, do: @ms

  @doc "Until the test ends, the shipped limits of `surfaces` count in the open window; every counter starts at zero."
  @spec pin!([atom()]) :: :ok
  def pin!(surfaces) do
    before = Application.get_env(:samen_web, RateLimit)
    limits = Map.new(surfaces, fn surface -> {surface, {surface |> RateLimit.limit_for() |> elem(0), @ms}} end)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_web, RateLimit, before), else: Application.delete_env(:samen_web, RateLimit)
      RateLimit.reset()
    end)

    Application.put_env(:samen_web, RateLimit, Keyword.put(before || [], :limits, Map.merge(Keyword.get(before || [], :limits, %{}), limits)))
    RateLimit.reset()
  end
end
