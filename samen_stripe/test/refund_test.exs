defmodule SamenStripe.RefundTest do
  @moduledoc """
  Money back for a paid invoice, and the change of a plan by somebody who does not know the subscription's item, against recorded answers
  (`config[:transport]`; no network).
  """
  use ExUnit.Case, async: true

  alias SamenStripe.Provider

  @api "https://api.stripe.com"

  # answers: `{method, path} => {status, body}`; everything asked is sent to the test
  defp config(answers) do
    me = self()

    transport = fn request ->
      send(me, {:asked, request})
      {status, body} = Map.get(answers, {request.method, String.replace_prefix(request.url, @api, "")}, {404, %{}})
      {:ok, %{status: status, body: body}}
    end

    %{secret_key: "sk_test_refund", transport: transport}
  end

  # The refunds Stripe lists for the payment of the invoice; most tests have none.
  defp listed(answers, refunds, more \\ %{}) do
    Map.put(answers, {:get, "/v1/refunds?payment_intent=pi_1&limit=100"}, {200, Map.merge(%{"data" => refunds, "has_more" => false}, more)})
  end

  defp asked(method) do
    receive do
      {:asked, %{method: ^method} = request} -> [request | asked(method)]
    after
      0 -> []
    end
  end

  @key "5f1c7a52-6f0c-4b8e-9b39-0f8e6f6d1a11"
  @refund %{amount_cents: 550, idempotency_key: @key}
  @paid {200, %{"id" => "in_1", "payment_intent" => "pi_1", "charge" => "ch_1"}}
  @given {200, %{"id" => "re_1", "amount" => 550, "status" => "pending"}}

  test "a part of an invoice goes back to the payment it was settled with, under the caller's key" do
    config = config(listed(%{{:get, "/v1/invoices/in_1"} => @paid, {:post, "/v1/refunds"} => @given}, []))
    assert {:ok, %{provider_refund_id: "re_1", amount_cents: 550, status: "pending"}} = Provider.refund_invoice("in_1", @refund, config)
    assert [%{form: form, idempotency_key: @key}] = asked(:post)
    assert form["payment_intent"] == "pi_1"
    assert form["metadata[samen_refund]"] == @key
    assert to_string(form["amount"]) == "550"
    refute Map.has_key?(form, "charge")
  end

  test "without an amount all of it goes back; an invoice that names only its charge is refunded there" do
    config = config(%{{:get, "/v1/invoices/in_1"} => {200, %{"id" => "in_1", "payment_intent" => nil, "charge" => %{"id" => "ch_1"}}}, {:get, "/v1/refunds?charge=ch_1&limit=100"} => {200, %{"data" => []}}, {:post, "/v1/refunds"} => @given})
    assert {:ok, _} = Provider.refund_invoice("in_1", %{@refund | amount_cents: nil}, config)
    assert [%{form: form}] = asked(:post)
    assert form["charge"] == "ch_1"
    refute Map.has_key?(form, "amount")
  end

  test "an account whose API version keeps the payments of an invoice in a list of their own" do
    list = "/v1/invoice_payments?invoice=in_1&status=paid"
    payment = %{"payment" => %{"type" => "payment_intent", "payment_intent" => "pi_2"}}
    answers = %{{:get, "/v1/invoices/in_1"} => {200, %{"id" => "in_1"}}, {:get, "/v1/refunds?payment_intent=pi_2&limit=100"} => {200, %{"data" => []}}, {:post, "/v1/refunds"} => @given}
    assert {:ok, _} = Provider.refund_invoice("in_1", @refund, config(Map.put(answers, {:get, list}, {200, %{"data" => [payment]}})))
    assert [%{form: %{"payment_intent" => "pi_2"}}] = asked(:post)

    # none, and several: nobody can say which one is meant
    for payments <- [[], [payment, payment], [%{"payment" => %{"type" => "out_of_band"}}]] do
      assert {:error, :not_refundable} = Provider.refund_invoice("in_1", @refund, config(Map.put(answers, {:get, list}, {200, %{"data" => payments}})))
    end

    assert asked(:post) == []
  end

  test "a refusal is an error and not a refund" do
    paid = listed(%{{:get, "/v1/invoices/in_1"} => @paid}, [])
    assert {:error, {:http_error, 402}} = Provider.refund_invoice("in_1", @refund, config(Map.put(paid, {:post, "/v1/refunds"}, {402, %{}})))
    assert {:error, :malformed} = Provider.refund_invoice("in_1", @refund, config(Map.put(paid, {:post, "/v1/refunds"}, {200, %{}})))
    assert [_, _] = asked(:post)
    assert {:error, :not_configured} = Provider.refund_invoice("in_1", @refund, %{})
    assert asked(:post) == []
  end

  test "a refund that exists under the key is the answer, and none is made; one of another key is not it" do
    answers = %{{:get, "/v1/invoices/in_1"} => @paid, {:post, "/v1/refunds"} => @given}
    kept = fn key -> %{"id" => "re_0", "amount" => 550, "status" => "succeeded", "metadata" => %{"samen_refund" => key}} end
    assert {:ok, %{provider_refund_id: "re_0", amount_cents: 550, status: "succeeded"}} = Provider.refund_invoice("in_1", @refund, config(listed(answers, [%{"id" => "re_9"}, kept.(@key)], %{"has_more" => true})))
    assert asked(:post) == []
    assert {:ok, %{provider_refund_id: "re_1"}} = Provider.refund_invoice("in_1", @refund, config(listed(answers, [kept.("another")])))
    assert [_] = asked(:post)
  end

  test "what goes wrong before the refund is asked for is said to be that; CONTROL: afterwards it is not" do
    paid = %{{:get, "/v1/invoices/in_1"} => @paid, {:post, "/v1/refunds"} => {500, %{}}}
    assert {:error, {:not_asked, :not_found}} = Provider.refund_invoice("in_9", @refund, config(paid))
    assert {:error, {:not_asked, :not_found}} = Provider.refund_invoice("in_1", @refund, config(paid))
    assert {:error, {:not_asked, :malformed}} = Provider.refund_invoice("in_1", @refund, config(Map.put(paid, {:get, "/v1/refunds?payment_intent=pi_1&limit=100"}, {200, %{}})))
    # more than one page of refunds, and none of the key on the first: nobody knows
    assert {:error, {:not_asked, :too_many}} = Provider.refund_invoice("in_1", @refund, config(listed(paid, [], %{"has_more" => true})))
    assert asked(:post) == []
    assert {:error, {:http_error, 500}} = Provider.refund_invoice("in_1", @refund, config(listed(paid, [])))
    assert [_] = asked(:post)
  end

  describe "a plan change without the item" do
    @subscription "/v1/subscriptions/sub_1"

    test "moves the one item the subscription has" do
      config = config(%{{:get, @subscription} => {200, %{"id" => "sub_1", "items" => %{"data" => [%{"id" => "si_1"}]}}}})
      _ = Provider.change_subscription("sub_1", %{price_ref: "price_2"}, config)
      assert [%{form: form}] = asked(:post)
      assert form["items[0][id]"] == "si_1"
      assert form["items[0][price]"] == "price_2"
    end

    test "changes nothing when there are several items, or none can be read; CONTROL: a named item is not looked up" do
      several = config(%{{:get, @subscription} => {200, %{"items" => %{"data" => [%{"id" => "si_1"}, %{"id" => "si_2"}]}}}})
      assert {:error, :several_items} = Provider.change_subscription("sub_1", %{price_ref: "price_2"}, several)
      assert {:error, :malformed} = Provider.change_subscription("sub_1", %{price_ref: "price_2"}, config(%{{:get, @subscription} => {200, %{}}}))
      assert asked(:post) == []

      _ = Provider.change_subscription("sub_1", %{price_ref: "price_2", item_id: "si_2"}, several)
      assert [%{form: %{"items[0][id]" => "si_2"}}] = asked(:post)
    end
  end
end
