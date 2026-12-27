defmodule Samen.PiiTextShapeTest do
  @moduledoc """
  What the free-text guard finds in a sentence (`Samen.PiiValueShape.classify_text/1`, used by `Samen.PiiReasonScan` and
  `Samen.Pii.FreeTextScan`), and the ordinary texts that must pass it.
  """
  use ExUnit.Case, async: true

  alias Samen.{PiiReasonScan, PiiValueShape}

  doctest Samen.PiiValueShape, only: [classify_text: 1]

  @phones [
    "+31 20 555 0101",
    "call her on +31 20 555 0101 after nine",
    "tel:+31205550101",
    "reach us at 0031 20 555 0101",
    "+44 (0)20 7946 0958, ask for the desk",
    "(+49) 30/1234567",
    "+31-20-555-0101.",
    "+45 12 34 56 78",
    "+372 555 1234",
    "+31 205 550 101",
    "+1-800-555-1234",
    "his number: +15551234567",
    "+358\u00A040\u00A0123\u00A04567"
  ]

  @emails [
    "jan@example.com",
    "mail jan.de.vries+work@mail.example.co.uk about it",
    "(jan@example.com)",
    "Jan <jan@example.com>",
    "send it to jan@example.com.",
    "schrijf naar jörg@müller.example"
  ]

  # each of these is an ordinary text somebody writes about their work
  @ordinary [
    "customer #1234 reported a billing error",
    "order 0012345678 shipped",
    "order 0031205550101 shipped",
    "invoice 2026-000123456789",
    "PO 123-456-7890 is late",
    "due 2026-12-24T10:00:00+01:00",
    "2026-12-24 10:00:00.123456+0100",
    "the total is +100.000.000 this year",
    "+10 000 000 more than last year",
    "+1 000 000 000 more than last year",
    "between +52.3702157 and +4.8951679",
    "+52.3702157 4.8951679",
    "+12% on 1234567890 views",
    "upgrade to 1.20.4 on OTP 29.1.1",
    "C++17 and 12345678901",
    "ref 550e8400-e29b-41d4-a716-446655440000",
    "IBAN NL91 ABNA 0417 1643 00",
    "192.168.100.200 is down",
    "ask @jan or @sales.team",
    "package@1.2.3 is out",
    "logo@2x.png is missing",
    "5 @ 3.50 each",
    "+123456789012345678901 is a hash",
    "meet at 14:00 in room 20 555",
    ""
  ]

  test "a phone number with a country code and an e-mail address are found inside a sentence" do
    for text <- @phones, do: assert({text, PiiValueShape.classify_text(text)} == {text, {true, :phone}})
    for text <- @emails, do: assert({text, PiiValueShape.classify_text(text)} == {text, {true, :email}})
  end

  test "ordinary texts pass" do
    for text <- @ordinary, do: assert({text, PiiValueShape.classify_text(text)} == {text, {false, nil}})
  end

  test "a number without a country code and a social security number are recognised as the whole value, not inside a sentence" do
    assert {true, :phone} = PiiValueShape.classify_text(" (800) 555-1234 ")
    assert {true, :ssn} = PiiValueShape.classify_text("123-45-6789")
    assert {false, nil} = PiiValueShape.classify_text("part 123-45-6789 is back")
  end

  test "what is no text has no shape" do
    assert {false, nil} = PiiValueShape.classify_text(<<255, 254>>)
    assert {false, nil} = PiiValueShape.classify_text(nil)
  end

  test "an id has the shape of a value or of two words; what is no text has none" do
    assert PiiValueShape.classify_id_value("Ada Lovelace") == {true, :name}
    assert PiiValueShape.classify_id_value("ada@example.test") == {true, :email}
    assert PiiValueShape.classify_id_value("tok_1234") == {false, nil}
    assert PiiValueShape.name_shaped?("Ada Lovelace")

    for value <- [nil, 12, :ada] do
      assert PiiValueShape.classify_value(value) == {false, nil}
      assert PiiValueShape.classify_id_value(value) == {false, nil}
      refute PiiValueShape.name_shaped?(value)
    end
  end

  test "the reason a person writes is checked as a sentence; a composed audit detail as a whole value" do
    assert {:error, {:pii_shaped_reason, :phone}} = PiiReasonScan.check("call +31 20 555 0101")
    assert :ok = PiiReasonScan.check("call the customer back")
    assert {:error, {:pii_shaped_reason, :email}} = PiiReasonScan.check_composed(" jan@example.com ", "audit detail")
    assert :ok = PiiReasonScan.check_composed("event=open at=+31 20 555 0101", "audit detail")
    assert :ok = PiiReasonScan.check_composed(nil, "audit detail")
  end
end
