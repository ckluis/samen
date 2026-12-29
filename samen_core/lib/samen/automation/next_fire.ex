defmodule Samen.Automation.NextFire do
  @moduledoc false
  # When a schedule starts next (ADR-065). The cron expression names times on the clock of the schedule's zone: `0 9 * * 1` in Europe/Amsterdam is
  # 9:00 there, in summer and in winter.
  #
  # On the night the clock changes:
  #
  #   * an expression that names its hours runs once for each time it names: at the first moment after the gap for a time that does not exist,
  #     and the first of the two for a time that exists twice;
  #   * an expression for every hour (`0 * * * *`, `*/15 * * * *`) goes on by the real hour: also in the repeated one.
  alias Oban.Cron.Expression
  alias Samen.TimeZones

  @utc "Etc/UTC"

  @doc "The next moment after `now`, whole seconds, UTC; `nil` when the expression cannot be read or never matches."
  @spec at(term(), TimeZones.zone(), DateTime.t()) :: DateTime.t() | nil
  def at(cron, zone, now) when is_binary(cron) do
    with {:ok, expression} <- Expression.parse(cron),
         %DateTime{} = next <- next(expression, zone, now) do
      next |> DateTime.shift_zone!(@utc, TimeZones.database()) |> DateTime.truncate(:second)
    else
      _unreadable -> nil
    end
  end

  def at(_none, _zone, _now), do: nil

  defp next(%{reboot?: true}, _zone, _now), do: nil
  defp next(expression, @utc, now), do: Expression.next_at(expression, now)

  defp next(expression, zone, now) do
    local = TimeZones.shift(now, zone)
    wall = DateTime.to_naive(local)
    if MapSet.size(expression.hours) == 24, do: every_hour(expression, zone, local, wall), else: named(expression, zone, now, wall)
  end

  defp named(expression, zone, now, wall) do
    with %NaiveDateTime{} = wall <- after_wall(expression, wall) do
      at =
        case on_the_clock(wall, zone) do
          {:ok, at} -> at
          {:ambiguous, first, _second} -> first
          {:gap, _before, first_after} -> first_after
        end

      # a time whose first moment has passed, or that ran at the end of the gap already
      if DateTime.compare(at, now) == :gt, do: at, else: named(expression, zone, now, wall)
    end
  end

  defp every_hour(expression, zone, local, wall) do
    with %NaiveDateTime{} = next <- after_wall(expression, wall) do
      case on_the_clock(next, zone) do
        {:ambiguous, first, second} -> if DateTime.compare(first, local) == :gt, do: first, else: second
        {:ok, at} -> repeated(expression, zone, local) || at
        # the clock goes on at the end of the gap, and a time there counts
        {:gap, _before, first_after} -> every_hour(expression, zone, local, first_after |> DateTime.to_naive() |> NaiveDateTime.add(-1))
      end
    end
  end

  # `local` is in the first of two equal hours, and the next time on the clock comes after both: the match in the second one is earlier.
  defp repeated(expression, zone, local) do
    with {:ambiguous, first, second} <- on_the_clock(DateTime.to_naive(local), zone),
         :eq <- DateTime.compare(first, local) do
      seconds = DateTime.diff(second, first)
      in_the_second(expression, zone, local, NaiveDateTime.add(DateTime.to_naive(local), -seconds))
    else
      _once -> nil
    end
  end

  defp in_the_second(expression, zone, local, wall) do
    with %NaiveDateTime{} = next <- after_wall(expression, wall),
         true <- NaiveDateTime.compare(next, DateTime.to_naive(local)) != :gt do
      case on_the_clock(next, zone) do
        {:ambiguous, _first, second} -> second
        _once -> in_the_second(expression, zone, local, next)
      end
    else
      _none -> nil
    end
  end

  defp on_the_clock(wall, zone), do: DateTime.from_naive(wall, zone, TimeZones.database())

  # The library counts on the clock, for which any zone without changes will do.
  defp after_wall(expression, wall) do
    case Expression.next_at(expression, DateTime.from_naive!(wall, @utc)) do
      %DateTime{} = next -> DateTime.to_naive(next)
      :unknown -> nil
    end
  end
end
