defmodule Samen.Delivery.SendersTest do
  @moduledoc "An email carries the sender its template names when that address is the provider's or verified for the organization."
  use ExUnit.Case, async: false

  alias Samen.Delivery.Senders
  alias SamenCore.Support.MarketingEmailFixture, as: Fixture

  @config %{from: "Mail <mail@host.example>"}

  setup do
    before = Fixture.clear()
    on_exit(fn -> Fixture.restore(before) end)
    Application.put_env(:samen_core, Senders, verified: %{"org-a" => ["News@Acme.example", "@letters.example"], "org-b" => ["b@b.example"]})
  end

  defp sender(address, name \\ nil, opts \\ []),
    do: Senders.sender(opts[:org] || "org-a", %{from_address: address, from_name: name}, opts[:config] || @config)

  test "an address that is verified for the organization, by itself or by its domain, is used" do
    assert sender("news@acme.example") == {:ok, "news@acme.example"}
    assert sender(" news@acme.example ", "Acme") == {:ok, ~s("Acme" <news@acme.example>)}
    assert sender("anybody@LETTERS.example") == {:ok, "anybody@LETTERS.example"}
  end

  test "the provider's own address needs no entry, and a template without an address keeps it" do
    assert sender("MAIL@host.example", "Acme") == {:ok, ~s("Acme" <MAIL@host.example>)}
    assert sender(nil, "Acme") == {:ok, ~s("Acme" <mail@host.example>)}
    assert sender("", "Acme", config: %{from: "mail@host.example"}) == {:ok, ~s("Acme" <mail@host.example>)}
    assert sender(nil) == {:ok, nil}
    assert sender(" ", " ") == {:ok, nil}
    # the local mailbox has no address of its own
    assert sender(nil, "Acme", config: %{}) == {:ok, nil}
  end

  test "any other address is refused, also one that is verified for another organization" do
    for address <- ["other@acme.example", "x@sub.letters.example", "b@b.example", "x@evil-letters.example"] do
      assert {address, {:error, :sender_not_verified}} == {address, sender(address)}
    end

    assert sender("b@b.example", nil, org: "org-b") == {:ok, "b@b.example"}
    assert sender("news@acme.example", nil, org: "org-c") == {:error, :sender_not_verified}
    assert sender("mail@host.example", nil, config: %{}) == {:error, :sender_not_verified}
  end

  test "what is no address, or a name with a line break, is refused; quotes in a name are escaped" do
    for address <- ["acme.example", "a@b@letters.example", "a b@letters.example", "a@letters.example\r\nBcc: x@letters.example", "<a@letters.example>"] do
      assert {address, {:error, :sender_invalid}} == {address, sender(address)}
    end

    for name <- ["Acme\r\nBcc: x@y.example", "Acme\nX", "Acme\u2028X", <<"Acme", 255>>] do
      assert {name, {:error, :sender_invalid}} == {name, sender("news@acme.example", name)}
    end

    assert sender("news@acme.example", ~s(A "B" \\ <c>)) == {:ok, ~S("A \"B\" \\ <c>" <news@acme.example>)}
    assert sender("news@acme.example", "Bäcker") == {:ok, ~s("Bäcker" <news@acme.example>)}
  end
end
