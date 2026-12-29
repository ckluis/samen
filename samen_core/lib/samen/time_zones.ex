defmodule Samen.TimeZones do
  @moduledoc """
  Which time zone a page or a mail shows its times in. What is stored, exported or sent to a program is UTC.

      config :samen_core, Samen.TimeZones, default: "Europe/Amsterdam"

  | Key | Meaning | Default |
  |---|---|---|
  | `default:` | the zone when neither the person nor the organization chose one | `"Etc/UTC"` |
  | `database:` | the module with the rules of the zones, a `Calendar.TimeZoneDatabase` | `Tz.TimeZoneDatabase` |

  A zone is an IANA name, such as `"Europe/Amsterdam"`. The configuration is checked when samen_core starts, and a mistake in it stops the boot.

  ## Whose zone

  A page is in the zone of the person who looks at it: the person's own, else the organization's, else the app's
  (`Samen.Identity.TimeZone`). A mail or a notice is in the zone of who gets it. `resolve/1` answers with the first zone it knows; a stored name that the
  database does not know counts as not set.

  `put/1` sets the zone of the calling process, and `Samen.Format` reads it. **A process does not inherit it**: a task, a job or a process that writes to
  a person sets the zone of that person itself. Without it a time is in the app's default.

  ## The rules of the zones

  They come with the package `tz` and are compiled into the app, so nothing is read from the network. New rules, a few times a year, come with an update of that package.
  samen passes the database to each call and leaves the one of Elixir alone (`config :elixir, :time_zone_database`), so an app that uses `tzdata` can go on with it, and may
  name it here (`database: Tzdata.TimeZoneDatabase`).
  """

  @key :samen_time_zone
  @utc "Etc/UTC"
  @keys [:default, :database]

  @type zone :: String.t()

  @doc "The app's default zone."
  @spec default() :: zone()
  def default, do: Keyword.get(config(), :default, @utc)

  @doc "The module with the rules of the zones, for the calls of `DateTime` that take one."
  @spec database() :: Calendar.time_zone_database()
  def database, do: Keyword.get(config(), :database, Tz.TimeZoneDatabase)

  @doc "Whether the database knows this zone."
  @spec known?(term()) :: boolean()
  def known?(@utc), do: true
  def known?(zone) when is_binary(zone), do: match?({:ok, _}, DateTime.now(zone, database()))
  def known?(_zone), do: false

  @doc "The first of the candidates that the database knows, else the default."
  @spec resolve([zone() | nil]) :: zone()
  def resolve(candidates) when is_list(candidates), do: Enum.find(candidates, default(), &known?/1)

  @doc """
  Set the zone of the calling process. One that is not known sets the default.

  A function is called when the process first needs the zone, and once: a page that shows no time then reads nothing.
  """
  @spec put(zone() | nil | (-> zone() | nil)) :: :ok
  def put(zone) do
    Process.put(@key, if(is_function(zone, 0), do: zone, else: resolve([zone])))
    :ok
  end

  @doc "The zone of the calling process."
  @spec current() :: zone()
  def current do
    case Process.get(@key) do
      nil ->
        default()

      zone when is_binary(zone) ->
        zone

      ask ->
        zone = resolve([ask.()])
        Process.put(@key, zone)
        zone
    end
  end

  @doc "Run `fun` in `zone` and go back to the zone before. For a text to somebody else, such as a mail."
  @spec with_zone(zone() | nil | (-> zone() | nil), (-> result)) :: result when result: term()
  def with_zone(zone, fun) when is_function(fun, 0) do
    before = Process.get(@key)
    put(zone)

    try do
      fun.()
    after
      if before, do: Process.put(@key, before), else: Process.delete(@key)
    end
  end

  @doc "The moment in `zone`, by default that of the calling process. A `NaiveDateTime` is read as UTC, as the database stores it."
  @spec shift(DateTime.t() | NaiveDateTime.t(), zone()) :: DateTime.t()
  def shift(at, zone \\ current())
  def shift(%NaiveDateTime{} = at, zone), do: at |> DateTime.from_naive!(@utc) |> shift(zone)
  def shift(%DateTime{} = at, zone), do: DateTime.shift_zone!(at, zone, database())

  @doc "The day it is now in `zone`. `now` is the moment, for a test."
  @spec today(zone(), DateTime.t()) :: Date.t()
  def today(zone \\ current(), now \\ DateTime.utc_now()), do: now |> shift(zone) |> DateTime.to_date()

  @doc """
  The moment, in UTC, of a time on the clock in `zone`.

  In the night the clock goes forward some times do not exist: that is the first moment after them. In the night it goes back some exist
  twice: that is the first of the two.
  """
  @spec to_utc(NaiveDateTime.t(), zone()) :: DateTime.t()
  def to_utc(%NaiveDateTime{} = local, zone \\ current()) do
    at =
      case DateTime.from_naive(local, zone, database()) do
        {:ok, at} -> at
        {:ambiguous, first, _second} -> first
        {:gap, _before, first_after} -> first_after
      end

    DateTime.shift_zone!(at, @utc, database())
  end

  @doc "The moment, in UTC, at which a day begins in `zone`."
  @spec day_start(Date.t(), zone()) :: DateTime.t()
  def day_start(%Date{} = day, zone \\ current()), do: day |> NaiveDateTime.new!(~T[00:00:00]) |> to_utc(zone)

  @doc """
  The stretches of time in which `zone` has one difference from UTC, from `from` until `to`: each with the moment it begins (`from` for the
  first one), the difference in seconds before and during it, its abbreviation, and whether it is summer time.
  """
  @spec periods(zone(), DateTime.t(), DateTime.t()) :: [%{at: DateTime.t(), before: integer(), offset: integer(), abbreviation: String.t(), summer?: boolean()}]
  def periods(zone, %DateTime{} = from, %DateTime{} = to) do
    first = shift(from, zone)
    [period(first, offset(first)) | periods(zone, first, to, [])]
  end

  defp periods(zone, at, to, found) do
    # no zone changes twice within a day
    next = DateTime.add(at, 1, :day, database())

    cond do
      DateTime.compare(at, to) != :lt -> Enum.reverse(found)
      same?(at, next) -> periods(zone, next, to, found)
      true -> periods(zone, next, to, [at |> change(next) |> period(offset(at)) | found])
    end
  end

  # the first second of the new difference, between two moments that differ
  defp change(at, next) do
    case DateTime.diff(next, at) do
      seconds when seconds <= 1 ->
        next

      seconds ->
        middle = DateTime.add(at, div(seconds, 2), :second, database())
        if same?(at, middle), do: change(middle, next), else: change(at, middle)
    end
  end

  defp period(at, before),
    do: %{at: DateTime.shift_zone!(at, @utc, database()), before: before, offset: offset(at), abbreviation: at.zone_abbr, summer?: at.std_offset != 0}

  defp same?(a, b), do: {offset(a), a.zone_abbr} == {offset(b), b.zone_abbr}
  defp offset(at), do: at.utc_offset + at.std_offset

  # -- the names to choose from --------------------------------------------------------------------------------------

  # One name for each region that has its own time, and one for each country. The older names of the same places are known too, and not offered.
  # They are read from the files of the package when this module is compiled.
  @files :tz |> :code.priv_dir() |> to_string() |> Path.join("tzdata*") |> Path.wildcard() |> Enum.max()
  @regions ~w(Africa/ America/ Antarctica/ Asia/ Atlantic/ Australia/ Europe/ Indian/ Pacific/)
  for file <- ~w(africa antarctica asia australasia europe northamerica southamerica backward), do: @external_resource(Path.join(@files, file))

  @zones (
           zones =
             for file <- ~w(africa antarctica asia australasia europe northamerica southamerica),
                 [name] <- Regex.scan(~r/^Zone\s+(\S+)/m, File.read!(Path.join(@files, file)), capture: :all_but_first),
                 do: name

           [_, countries] = Regex.run(~r/^# Pre-2013 practice(.*?)^# Non-zone\.tab/ms, File.read!(Path.join(@files, "backward")))
           links = for [name] <- Regex.scan(~r/^Link\s+\S+\s+(\S+)/m, countries, capture: :all_but_first), do: name

           (zones ++ links) |> Enum.filter(&String.starts_with?(&1, @regions)) |> Enum.uniq() |> Enum.sort()
         )

  @doc "The zones a person can choose, UTC first and then by name."
  @spec names() :: [zone()]
  def names, do: [@utc | @zones]

  @doc "How a person reads a zone in a list: `\"Europe/Amsterdam (UTC+01:00)\"`, with the difference it has at `now`."
  @spec label(zone(), DateTime.t()) :: String.t()
  def label(zone, now \\ DateTime.utc_now())
  # text: UTC is written so in every language
  def label(@utc, _now), do: "UTC"

  def label(zone, now) do
    at = shift(now, zone)
    minutes = div(at.utc_offset + at.std_offset, 60)
    sign = if minutes < 0, do: "-", else: "+"
    "#{String.replace(zone, "_", " ")} (UTC#{sign}#{two(div(abs(minutes), 60))}:#{two(rem(abs(minutes), 60))})"
  end

  defp two(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")

  # -- the configuration --------------------------------------------------------------------------------------------

  @doc false
  # samen_core's start calls this.
  @spec validate!(keyword()) :: :ok
  def validate!(config \\ config()) do
    unless Keyword.keyword?(config), do: refuse!("it is a keyword list")

    case Keyword.keys(config) -- @keys do
      [] -> :ok
      unknown -> refuse!("#{Enum.map_join(unknown, ", ", &inspect/1)} is not a key of it; the keys are #{inspect(@keys)}")
    end

    database = Keyword.get(config, :database, Tz.TimeZoneDatabase)

    unless is_atom(database) and Code.ensure_loaded?(database) and function_exported?(database, :time_zone_period_from_utc_iso_days, 2),
      do: refuse!("`database:` is not a time zone database")

    default = Keyword.get(config, :default, @utc)
    unless is_binary(default) and match?({:ok, _}, DateTime.now(default, database)), do: refuse!("#{inspect(default)} is no zone of #{inspect(database)}; a zone is written as \"Europe/Amsterdam\"")
    :ok
  end

  defp refuse!(why), do: raise(ArgumentError, "config :samen_core, Samen.TimeZones: " <> why)

  defp config, do: Application.get_env(:samen_core, __MODULE__, [])
end
