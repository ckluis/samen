defmodule Samen.Web.QrCodeTest do
  @moduledoc """
  The QR code of the page that sets up two-step sign-in. Each picture below was read by a QR reader that is not ours (Core Image of
  macOS) and gave its text back; what is kept is its size and the start of its SHA-256. And a small reader here takes one apart.
  """
  use ExUnit.Case, async: true

  import Bitwise

  alias Samen.Web.QrCode

  # the length of the text, the side of the code, its SHA-256: one for each of the versions 1 to 20, the longest text of most of them
  @read [
    {14, 21, "e327578580c76865"},
    {26, 25, "52570dd64ef724b4"},
    {42, 29, "42f5a27b14694569"},
    {62, 33, "d59f0be017a3d39e"},
    {84, 37, "a1e1c79e593a904c"},
    {106, 41, "da7a1e638b22ddb3"},
    {122, 45, "c0dbefe6100d68fb"},
    {152, 49, "5bff6b46384b949a"},
    {180, 53, "2a64431b8d8c3ff2"},
    {213, 57, "650edf52f308ceb7"},
    {251, 61, "725d9d5d8143941e"},
    {287, 65, "4541fa2d7dbacad2"},
    {331, 69, "3bda54b0da204be1"},
    {362, 73, "74b39c8adcb66fc5"},
    {412, 77, "cd245b1995eb5672"},
    {450, 81, "44c462db7edde910"},
    {504, 85, "bc855b37d9476070"},
    {560, 89, "ba621daf481e860b"},
    {624, 93, "a782f965ef079ae7"},
    {666, 97, "deaa8df3aa1dbac7"}
  ]

  defp text(n), do: "otpauth://totp/Samen:ada?secret=JBSWY3DPEHPK3PXP&issuer=Samen&n=7. " |> String.duplicate(10) |> binary_part(0, n)

  for {length, side, digest} <- @read do
    test "a text of #{length} bytes is the picture a reader has read" do
      assert {:ok, rows} = QrCode.rows(text(unquote(length)))
      assert length(rows) == unquote(side)
      assert Enum.all?(rows, &(length(&1) == unquote(side)))
      flat = Enum.map_join(rows, "/", &Enum.join/1)
      assert :crypto.hash(:sha256, flat) |> Base.encode16(case: :lower) |> binary_part(0, 16) == unquote(digest)
    end
  end

  test "a text that fits no more is refused, not cut" do
    assert {:ok, _} = QrCode.rows(text(666))
    assert QrCode.rows(text(667)) == {:error, :too_long}
  end

  test "the next byte takes the next size" do
    for {bytes, side} <- [{14, 21}, {15, 25}, {26, 25}, {27, 29}, {180, 53}, {181, 57}, {213, 57}, {214, 61}] do
      assert {:ok, rows} = QrCode.rows(text(bytes))
      assert {bytes, length(rows)} == {bytes, side}
    end
  end

  # the reader: the mask from the format bits, then the codewords from the lower right corner, of the smallest size (21 by 21)
  test "what is drawn can be read back, and its error correction is right" do
    {:ok, rows} = QrCode.rows("grout & tiles")
    at = fn x, y -> rows |> Enum.at(y) |> Enum.at(x) end
    bits = for {x, y} <- [{0, 8}, {1, 8}, {2, 8}, {3, 8}, {4, 8}], do: at.(x, y)
    level_and_mask = bxor(Integer.undigits(bits, 2), 0b10101)
    assert level_and_mask >>> 3 == 0
    mask = level_and_mask &&& 7

    fixed? = fn x, y -> x == 6 or y == 6 or (x < 9 and y < 9) or (x < 9 and y > 12) or (x > 12 and y < 9) end

    read =
      for {right, turn} <- Enum.with_index([20, 18, 16, 14, 12, 10, 8, 5, 3, 1]), step <- 0..20, x <- [right, right - 1], y = if(rem(turn, 2) == 0, do: 20 - step, else: step), not fixed?.(x, y), into: <<>> do
        <<bxor(at.(x, y), if(masked?(mask, x, y), do: 1, else: 0))::1>>
      end

    assert <<4::4, 13::8, "grout & tiles", _::bitstring>> = read
    assert <<data::binary-size(16), ecc::binary-size(10)>> = read
    # the generator of ten codewords, from the standard's table
    divisor = [216, 194, 159, 111, 199, 94, 95, 113, 157, 193]
    assert QrCode.remainder(:binary.bin_to_list(data), divisor) == :binary.bin_to_list(ecc)
  end

  defp masked?(0, x, y), do: rem(x + y, 2) == 0
  defp masked?(1, _x, y), do: rem(y, 2) == 0
  defp masked?(2, x, _y), do: rem(x, 3) == 0
  defp masked?(3, x, y), do: rem(x + y, 3) == 0
  defp masked?(4, x, y), do: rem(div(x, 3) + div(y, 2), 2) == 0
  defp masked?(5, x, y), do: rem(x * y, 2) + rem(x * y, 3) == 0
  defp masked?(6, x, y), do: rem(rem(x * y, 2) + rem(x * y, 3), 2) == 0
  defp masked?(7, x, y), do: rem(rem(x + y, 2) + rem(x * y, 3), 2) == 0

  test "the path draws each dark module once, inside a quiet zone of four" do
    assert QrCode.path([[1, 0], [0, 1]]) == {"M4 4h1v1h-1zM5 5h1v1h-1z", 10}
  end
end
