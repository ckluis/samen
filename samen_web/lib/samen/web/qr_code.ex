defmodule Samen.Web.QrCode do
  @moduledoc false
  # A QR code (ISO/IEC 18004) of a text, for the page that sets up two-step sign-in: byte mode, error correction level M, versions 1 to 20
  # (up to 666 bytes). Written here so that the secret stays in the app: nothing of it goes to a service that draws codes.
  import Bitwise

  @most_version 20
  # for level M, by version: the error correction codewords of one block, and the number of blocks
  @ecc_per_block {10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26}
  @blocks {1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16}

  # exponents and logarithms of the field with 256 elements the error correction counts in (x^8 + x^4 + x^3 + x^2 + 1)
  @exp Enum.scan(1..254, 1, fn _, x -> if x * 2 > 255, do: bxor(x * 2, 0x11D), else: x * 2 end) |> then(&List.to_tuple([1 | &1]))
  @log @exp |> Tuple.to_list() |> Enum.with_index() |> Map.new()

  @type rows :: [[0 | 1]]

  @doc "The rows of the code, `1` for a dark module, without the quiet zone around it. `:too_long` for a text that does not fit."
  @spec rows(String.t()) :: {:ok, rows()} | {:error, :too_long}
  def rows(text) when is_binary(text) do
    case Enum.find(1..@most_version, &(bits_needed(text, &1) <= data_codewords(&1) * 8)) do
      nil -> {:error, :too_long}
      version -> {:ok, draw(text, version)}
    end
  end

  @doc "The dark modules as the `d` of an SVG path, each one unit wide, and the side of the square with the quiet zone of four modules."
  @spec path(rows()) :: {String.t(), pos_integer()}
  def path(rows) do
    d = for {row, y} <- Enum.with_index(rows, 4), {1, x} <- Enum.with_index(row, 4), into: "", do: "M#{x} #{y}h1v1h-1z"
    {d, length(rows) + 8}
  end

  # -- the data ----------------------------------------------------------------

  defp bits_needed(text, version), do: 4 + count_bits(version) + 8 * byte_size(text)
  defp count_bits(version), do: if(version <= 9, do: 8, else: 16)

  defp all_codewords(version), do: div(raw_modules(version), 8)
  defp data_codewords(version), do: all_codewords(version) - elem(@ecc_per_block, version - 1) * elem(@blocks, version - 1)

  # the modules that are left for data and error correction
  defp raw_modules(1), do: 208

  defp raw_modules(version) do
    align = div(version, 7) + 2
    modules = (16 * version + 128) * version + 64 - ((25 * align - 10) * align - 55)
    if version >= 7, do: modules - 36, else: modules
  end

  defp codewords(text, version) do
    size = data_codewords(version)
    bits = <<4::4, byte_size(text)::size(count_bits(version)), text::binary>>
    # up to four zeros end the text, more fill the byte
    closed = min(size * 8, bit_size(bits) + 4)
    closed = closed + rem(8 - rem(closed, 8), 8)
    data = :binary.bin_to_list(<<bits::bitstring, 0::size(closed - bit_size(bits))>>)
    data ++ Enum.take(Stream.cycle([0xEC, 0x11]), size - length(data))
  end

  # The data in blocks, each with its error correction, and then one codeword of every block in turn.
  defp interleaved(text, version) do
    count = elem(@blocks, version - 1)
    ecc = elem(@ecc_per_block, version - 1)
    short = div(all_codewords(version), count) - ecc
    shorts = count - rem(all_codewords(version), count)

    {blocks, []} = Enum.map_reduce(1..count, codewords(text, version), &Enum.split(&2, if(&1 <= shorts, do: short, else: short + 1)))
    divisor = divisor(ecc)
    in_turn(blocks) ++ in_turn(Enum.map(blocks, &remainder(&1, divisor)))
  end

  defp in_turn(blocks), do: for(i <- 0..(blocks |> List.last() |> length()) - 1, block <- blocks, word = Enum.at(block, i), do: word)

  defp divisor(degree) do
    Enum.reduce(0..(degree - 1), [1], fn i, poly ->
      root = elem(@exp, i)
      Enum.zip_with(poly ++ [0], [0 | Enum.map(poly, &times(&1, root))], &bxor/2)
    end)
    |> tl()
  end

  @doc false
  def remainder(data, divisor) do
    Enum.reduce(data, List.duplicate(0, length(divisor)), fn byte, [first | rest] ->
      factor = bxor(byte, first)
      Enum.zip_with(rest ++ [0], divisor, &bxor(&1, times(&2, factor)))
    end)
  end

  defp times(0, _b), do: 0
  defp times(_a, 0), do: 0
  defp times(a, b), do: elem(@exp, rem(@log[a] + @log[b], 255))

  # -- the picture -------------------------------------------------------------

  defp draw(text, version) do
    size = version * 4 + 17
    fixed = fixed(version, size)
    data = place(interleaved(text, version), fixed, size)

    0..7
    |> Enum.map(fn mask ->
      masked = Map.new(data, fn {{x, y}, bit} -> {{x, y}, if(mask?(mask, x, y), do: 1 - bit, else: bit)} end)
      all = fixed |> Map.merge(format(mask, size)) |> Map.merge(masked)
      for y <- 0..(size - 1), do: for(x <- 0..(size - 1), do: Map.fetch!(all, {x, y}))
    end)
    |> Enum.min_by(&penalty/1)
  end

  # The modules that are the same for every text of this version, and the places of the format bits.
  defp fixed(version, size) do
    timing = for i <- 0..(size - 1), at <- [{i, 6}, {6, i}], into: %{}, do: {at, 1 - rem(i, 2)}
    finders = for {cx, cy} <- [{3, 3}, {size - 4, 3}, {3, size - 4}], dx <- -4..4, dy <- -4..4, in?(cx + dx, size), in?(cy + dy, size), into: %{}, do: {{cx + dx, cy + dy}, ring(dx, dy, [2, 4])}
    places = alignment(version, size)
    last = size - 7
    marks = for cx <- places, cy <- places, {cx, cy} not in [{6, 6}, {6, last}, {last, 6}], dx <- -2..2, dy <- -2..2, into: %{}, do: {{cx + dx, cy + dy}, ring(dx, dy, [1])}

    timing |> Map.merge(marks) |> Map.merge(finders) |> Map.merge(format(0, size)) |> Map.merge(version_bits(version, size))
  end

  defp in?(i, size), do: i >= 0 and i < size
  defp ring(dx, dy, light), do: if(max(abs(dx), abs(dy)) in light, do: 0, else: 1)

  defp alignment(1, _size), do: []

  defp alignment(version, size) do
    count = div(version, 7) + 2
    step = div(version * 4 + count * 2 + 1, count * 2 - 2) * 2
    [6 | for(i <- 0..(count - 2), do: size - 7 - i * step)]
  end

  # Level M is `00`; the mask and ten bits that protect it, twice.
  defp format(mask, size) do
    bits = bxor(mask <<< 10 ||| bch(mask, 10, 0x537), 0x5412)
    bit = &(bits >>> &1 &&& 1)
    first = for i <- 0..14, into: %{}, do: {format_place(i), bit.(i)}
    second = for i <- 0..14, into: %{}, do: {if(i < 8, do: {size - 1 - i, 8}, else: {8, size - 15 + i}), bit.(i)}
    first |> Map.merge(second) |> Map.put({8, size - 8}, 1)
  end

  defp format_place(i) when i < 6, do: {8, i}
  defp format_place(6), do: {8, 7}
  defp format_place(7), do: {8, 8}
  defp format_place(8), do: {7, 8}
  defp format_place(i), do: {14 - i, 8}

  defp version_bits(version, _size) when version < 7, do: %{}

  defp version_bits(version, size) do
    bits = version <<< 12 ||| bch(version, 12, 0x1F25)
    for i <- 0..17, {a, b} = {size - 11 + rem(i, 3), div(i, 3)}, at <- [{a, b}, {b, a}], into: %{}, do: {at, bits >>> i &&& 1}
  end

  defp bch(value, degree, polynomial) do
    Enum.reduce(1..degree, value, fn _, rest -> bxor(rest <<< 1, (rest >>> (degree - 1)) * polynomial) end)
  end

  # Two columns at a time from the right, up and down in turn; what no codeword reaches stays light.
  defp place(codewords, fixed, size) do
    bits = for word <- codewords, i <- 7..0//-1, do: word >>> i &&& 1

    free =
      for {right, turn} <- Enum.with_index(Enum.to_list((size - 1)..8//-2) ++ [5, 3, 1]),
          step <- 0..(size - 1),
          x <- [right, right - 1],
          at = {x, if(rem(turn, 2) == 0, do: size - 1 - step, else: step)},
          not is_map_key(fixed, at),
          do: at

    free |> Enum.zip(bits ++ List.duplicate(0, length(free) - length(bits))) |> Map.new()
  end

  defp mask?(0, x, y), do: rem(x + y, 2) == 0
  defp mask?(1, _x, y), do: rem(y, 2) == 0
  defp mask?(2, x, _y), do: rem(x, 3) == 0
  defp mask?(3, x, y), do: rem(x + y, 3) == 0
  defp mask?(4, x, y), do: rem(div(x, 3) + div(y, 2), 2) == 0
  defp mask?(5, x, y), do: rem(x * y, 2) + rem(x * y, 3) == 0
  defp mask?(6, x, y), do: rem(rem(x * y, 2) + rem(x * y, 3), 2) == 0
  defp mask?(7, x, y), do: rem(rem(x + y, 2) + rem(x * y, 3), 2) == 0

  # How hard a picture is to read: long runs, blocks of one colour, what looks like a corner mark, and much more of one colour than of the other.
  defp penalty(rows) do
    lines = Enum.map(rows ++ Enum.zip_with(rows, & &1), &Enum.join/1)
    dark = rows |> Enum.map(&Enum.sum/1) |> Enum.sum()
    total = length(rows) ** 2

    Enum.sum(Enum.map(lines, &(runs(&1) + 40 * corner_marks(&1)))) + 3 * squares(rows) + 10 * div(abs(dark * 20 - total * 10), total)
  end

  defp runs(line), do: ~r/0{5,}|1{5,}/ |> Regex.scan(line) |> Enum.map(fn [run] -> byte_size(run) - 2 end) |> Enum.sum()
  defp corner_marks(line), do: length(Regex.scan(~r/(?=10111010000|00001011101)/, line))

  defp squares(rows) do
    for [above, below] <- Enum.chunk_every(rows, 2, 1, :discard),
        [same, same, same, same] <- Enum.zip_with([above, tl(above), below, tl(below)], & &1),
        reduce: 0,
        do: (count -> count + 1)
  end
end
