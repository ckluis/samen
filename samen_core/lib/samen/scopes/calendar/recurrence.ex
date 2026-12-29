defmodule Samen.Scopes.Calendar.Recurrence do
  @moduledoc """
  Pure recurrence-rule expansion (F2; spec §F2/§F8) — the
  substrate `Samen.Scopes.Calendar.Event.recurrence` map is expanded into a
  BOUNDED list of occurrence start instants over a caller-supplied window.

  ## The time zone of an event

  An event that repeats stays at the same time on the clock of its zone (`time_zone:`, the event's `timezone`): 9:00 in New York is 9:00 there
  in January and in July, and another moment in UTC. The calendar date steps forward (day, week, month or year, per `:freq`) on the clock of that zone.
  A time that does not exist in the night the clock goes forward is the first moment after the gap, and of a time that exists twice it is the first
  (`Samen.TimeZones.to_utc/2`). The first occurrence is `starts_at` itself, whichever of the two that is. What comes back is UTC, as an event stores it.

  Without `time_zone:`, and for `"Etc/UTC"`, the default of an event, or a name that is no zone, the clock is that of UTC.

  ## Bounded expansion (done-criterion 1 — no infinite expansion)

  `expand/4,5` ALWAYS terminates: candidates stop at the first of —
  `window_to`, `rule[:until]`, `rule[:count]` occurrences, or the hard safety
  cap `:max_occurrences` (default 366 — one non-leap year of daily
  occurrences). A caller cannot construct a rule/window pair that hangs this
  function; the cap applies even to a rule with neither `:count` nor
  `:until` and an unbounded-looking window.
  """

  alias Samen.TimeZones

  @default_max_occurrences 366
  @freqs [:daily, :weekly, :monthly, :yearly]

  @type freq :: :daily | :weekly | :monthly | :yearly
  @type rule :: %{
          optional(:freq) => freq(),
          optional(:interval) => pos_integer(),
          optional(:count) => pos_integer(),
          optional(:until) => DateTime.t()
        }

  @doc "The supported `:freq` atoms, in order — the closed-world set `cast_rule/1` accepts."
  def freqs, do: @freqs

  @doc """
  Validate + normalize a user-supplied rule map (string or atom keys/values,
  as arrives from a form/API) into the canonical internal shape, or
  `{:error, reason}`. `nil` is a valid "not recurring" rule.
  """
  @spec cast_rule(map() | nil) :: {:ok, rule() | nil} | {:error, term()}
  def cast_rule(nil), do: {:ok, nil}

  def cast_rule(%{} = raw) do
    with {:ok, freq} <- fetch_freq(raw),
         {:ok, interval} <- fetch_interval(raw),
         {:ok, count} <- fetch_count(raw),
         {:ok, until} <- fetch_until(raw) do
      {:ok,
       %{freq: freq, interval: interval}
       |> maybe_put(:count, count)
       |> maybe_put(:until, until)}
    end
  end

  def cast_rule(_other), do: {:error, :invalid_rule}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp fetch_freq(raw) do
    case get(raw, :freq) do
      nil -> {:error, :missing_freq}
      v when is_atom(v) -> if v in @freqs, do: {:ok, v}, else: {:error, {:invalid_freq, v}}
      v when is_binary(v) ->
        try do
          atom = String.to_existing_atom(v)
          if atom in @freqs, do: {:ok, atom}, else: {:error, {:invalid_freq, v}}
        rescue
          ArgumentError -> {:error, {:invalid_freq, v}}
        end

      other ->
        {:error, {:invalid_freq, other}}
    end
  end

  defp fetch_interval(raw) do
    case get(raw, :interval) do
      nil -> {:ok, 1}
      n when is_integer(n) and n > 0 -> {:ok, n}
      other -> {:error, {:invalid_interval, other}}
    end
  end

  defp fetch_count(raw) do
    case get(raw, :count) do
      nil -> {:ok, nil}
      n when is_integer(n) and n > 0 -> {:ok, n}
      other -> {:error, {:invalid_count, other}}
    end
  end

  defp fetch_until(raw) do
    case get(raw, :until) do
      nil -> {:ok, nil}
      %DateTime{} = dt -> {:ok, dt}
      s when is_binary(s) ->
        case DateTime.from_iso8601(s) do
          {:ok, dt, _offset} -> {:ok, dt}
          {:error, reason} -> {:error, {:invalid_until, reason}}
        end

      other ->
        {:error, {:invalid_until, other}}
    end
  end

  defp get(map, key) when is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  @doc """
  Expand `starts_at` (a UTC `DateTime`) under `rule` (see `cast_rule/1`; `nil`
  = not recurring) into a bounded, ascending, deduplicated list of UTC
  occurrence-start instants within `[window_from, window_to]` (inclusive).

  Options:

    * `:time_zone` — the zone on whose clock the event stays at the same time, the event's `timezone` (default `"Etc/UTC"`).
    * `:max_occurrences` — the hard safety cap (default #{@default_max_occurrences}).

  ALWAYS returns a plain list (bounded — see moduledoc). A non-recurring
  event (`rule == nil`) yields `[starts_at]` iff `starts_at` falls in the
  window, else `[]`.

  `rule` is normalized through `cast_rule/1` BEFORE expansion — a raw,
  string-keyed map (exactly the shape `Event.recurrence` round-trips as after
  a Postgres jsonb read: Postgrex always decodes jsonb object keys as
  strings, never atoms) works transparently, same as the already-cast
  canonical shape. An invalid rule raises `ArgumentError` (fail-honest — a
  malformed persisted rule is a bug to surface, not silently swallow).
  """
  @spec expand(DateTime.t(), rule() | map() | nil, DateTime.t(), DateTime.t(), keyword()) :: [
          DateTime.t()
        ]
  def expand(%DateTime{} = starts_at, rule, window_from, window_to, opts \\ []) do
    case cast_rule(rule) do
      {:ok, nil} ->
        if in_window?(starts_at, window_from, window_to), do: [starts_at], else: []

      {:ok, normalized} ->
        do_expand(starts_at, normalized, window_from, window_to, opts)

      {:error, reason} ->
        raise ArgumentError,
              "Samen.Scopes.Calendar.Recurrence.expand/5: invalid recurrence rule " <>
                "#{inspect(rule)} (#{inspect(reason)})"
    end
  end

  defp do_expand(starts_at, %{freq: freq, interval: interval} = rule, window_from, window_to, opts) do
    max = Keyword.get(opts, :max_occurrences, @default_max_occurrences)
    count_limit = Map.get(rule, :count)
    until = Map.get(rule, :until)

    step_date = date_stepper(freq, interval)
    zone = if TimeZones.known?(opts[:time_zone]), do: opts[:time_zone], else: "Etc/UTC"
    local = TimeZones.shift(starts_at, zone)
    time = DateTime.to_time(local)
    date0 = DateTime.to_date(local)

    0
    |> Stream.iterate(&(&1 + 1))
    |> Stream.take(max)
    |> Stream.map(fn
      0 -> starts_at
      n -> step_date.(date0, n) |> NaiveDateTime.new!(time) |> TimeZones.to_utc(zone)
    end)
    |> Stream.take_while(fn dt -> not past_bound?(dt, window_to, until) end)
    |> Enum.take(count_limit || max)
    |> Enum.filter(&in_window?(&1, window_from, window_to))
  end

  defp past_bound?(dt, window_to, until) do
    DateTime.compare(dt, window_to) == :gt or
      (not is_nil(until) and DateTime.compare(dt, until) == :gt)
  end

  defp in_window?(dt, from, to) do
    DateTime.compare(dt, from) != :lt and DateTime.compare(dt, to) != :gt
  end

  defp date_stepper(:daily, interval), do: fn date, n -> Date.add(date, n * interval) end
  defp date_stepper(:weekly, interval), do: fn date, n -> Date.add(date, n * interval * 7) end
  defp date_stepper(:monthly, interval), do: fn date, n -> add_months(date, n * interval) end
  defp date_stepper(:yearly, interval), do: fn date, n -> add_months(date, n * interval * 12) end

  # Calendar-correct month stepping (no dependency): total-month arithmetic,
  # day-of-month CLAMPED to the target month's actual length (Jan 31 + 1
  # month -> Feb 28/29, never an invalid date / never rolls into March).
  defp add_months(%Date{year: year, month: month, day: day}, delta_months) do
    total = year * 12 + (month - 1) + delta_months
    new_year = div(total, 12)
    new_month = rem(total, 12) + 1
    last_day = :calendar.last_day_of_the_month(new_year, new_month)
    Date.new!(new_year, new_month, min(day, last_day))
  end
end
