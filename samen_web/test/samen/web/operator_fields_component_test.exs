defmodule Samen.Web.OperatorFieldsComponentTest do
  @moduledoc """
  `Samen.Web.OperatorFields`: what each type of field shows on a page, what its input holds, and what a posted value becomes.
  """
  use ExUnit.Case, async: true
  use Samen.MaskingCase

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.Pii.Plaintext
  alias Samen.Web.OperatorFields
  alias Samen.Scopes.Crm.Company
  alias Samen.WebTest.Records.Loose

  @address %{"line1" => "7 Quay Street", "city" => "Rotterdam", "country" => "NL", "line2" => nil}

  defp text(type, value), do: OperatorFields.text(%{type: type}, value)
  defp page(record), do: render_component(&OperatorFields.more_fields/1, resource: Company, record: record)
  defp inputs(resource, values \\ %{}), do: render_component(&OperatorFields.inputs/1, resource: resource, form: Phoenix.Component.to_form(values, as: "form"))

  # the input, select or textarea with that name
  defp input(html, name), do: Regex.run(~r/<(?:input|select)[^>]*name="form\[#{Regex.escape(name)}\][^>]*>/, html) |> List.wrap() |> List.first()

  test "each type is shown in its own form, stored in clear or read back from the vault as text" do
    assert text(:money, Money.new(:EUR, "5000.50")) == "EUR 5000.50"
    assert text(:money, ~s({"amount":"5000.50","currency":"EUR","format_options":[]})) == "EUR 5000.50"
    assert text(:number, Decimal.new("1E3")) == "1000"
    assert text(:date, ~D[2027-01-02]) == "2027-01-02"
    assert text(:date, "2027-01-02") == "2027-01-02"
    assert text(:boolean, true) == "Yes"
    assert text(:boolean, "true") == "Yes"
    assert text(:boolean, false) == "No"
    assert text(:choice, :key_account) == "Key account"
    assert text(:priority, "urgent") == "Urgent"
    assert text(:duration, 5400) == "PT5400S"
    assert text(:duration, "5400") == "PT5400S"
    assert text(:address, @address) == "7 Quay Street, Rotterdam, NL"
    assert text(:address, Jason.encode!(@address)) == "7 Quay Street, Rotterdam, NL"
    assert text(:address, "not an address") == ""
    assert text(:text, "in May") == "in May"
    assert text(:text, "EUR") == "EUR"
    for type <- Samen.OperatorFields.types(), do: assert(text(type, nil) == "")
  end

  test "a value that is not for the viewer stays what it is, whatever the type" do
    masked = %Samen.Masked{token: "vt_0123456789abcdef", label: :x_tax_id}

    for type <- Samen.OperatorFields.types() do
      assert text(type, masked) == masked
      assert text(type, %Ash.ForbiddenField{}) == mask()
    end
  end

  test "the section shows every field with its label, and the empty ones as empty" do
    html = page(%{x_credit_limit: Money.new(:EUR, "5000"), x_segment: :key_account, x_tax_id: "NL-1", x_insured: false})
    assert html =~ ~r/Credit limit<\/dt>\s*<dd class="field-x_credit_limit"[^>]*>EUR 5000</
    assert html =~ ~r/Segment<\/dt>\s*<dd class="field-x_segment"[^>]*>Key account</
    assert html =~ ~r/class="field-x_insured"[^>]*>No</
    assert html =~ ~r/Head office<\/dt>\s*<dd[^>]*>—</
    # a resource without operator fields has no section
    assert render_component(&OperatorFields.more_fields/1, resource: Samen.Scopes.Crm.Pipeline, record: %{}) |> String.trim() == ""
  end

  test "the section masks a value of the operator plane" do
    html = page(%{x_tax_id: %Samen.Masked{token: "vt_0123456789abcdef", label: :x_tax_id}})
    assert html =~ ~r/class="field-x_tax_id"[^>]*>••••</
    assert_masked_dom!(html, ["NL-1"])
    assert_leak_detected!(page(%{x_tax_id: "NL-1"}), "NL-1")
  end

  test "a form has an input per field the organisation's people write, and none for the operator's" do
    html = inputs(Company)
    assert input(html, "x_tax_id") =~ ~s(type="text")
    assert input(html, "x_segment") =~ "<select"
    assert html =~ ~s(<option value="key_account">Key account</option>)
    assert input(html, "x_insured") =~ "<select"
    assert input(html, "x_head_office") =~ ~s(name="form[x_head_office][line1]")
    refute html =~ "x_credit_limit"
    assert inputs(Samen.Scopes.Crm.Pipeline) |> String.trim() == ""
    assert inputs(Loose) =~ "Sales region (required)"
  end

  test "an input holds what its type reads back; a pending value is shown, a masked one has no name to post" do
    html =
      inputs(Company, %{
        "x_tax_id" => Plaintext.wrap("NL-1"),
        "x_segment" => :small,
        "x_insured" => true,
        "x_response_time" => 90,
        "x_head_office" => Jason.encode!(@address)
      })

    assert input(html, "x_tax_id") =~ ~s(value="NL-1")
    assert html =~ ~s(<option selected value="small">)
    assert html =~ ~s(<option selected value="true">)
    assert input(html, "x_response_time") =~ ~s(value="PT90S")
    assert html =~ ~s(value="7 Quay Street")
    assert inputs(Company, %{"x_head_office" => Plaintext.wrap(@address)}) =~ ~s(value="Rotterdam")

    masked = %Samen.Masked{token: "vt_0123456789abcdef", label: :x}
    html = inputs(Company, %{"x_tax_id" => masked, "x_head_office" => masked})
    refute input(html, "x_tax_id")
    refute input(html, "x_head_office")
    assert_masked_dom!(html, ["NL-1", "Quay"])
  end

  test "a field with an error says so under its input, an address too" do
    form = %{Phoenix.Component.to_form(%{}, as: "form") | errors: [x_segment: {"is invalid", []}, x_head_office: {"is required", []}]}
    html = render_component(&OperatorFields.inputs/1, resource: Company, form: form)
    assert html =~ ~r/id="form_x_segment-errors">\s*<p[^>]*>is invalid</
    assert html =~ ~r/<p class="field-error"[^>]*>is required</

    form = %{form | errors: [x_head_office: {"is invalid", []}]}
    html = render_component(&OperatorFields.inputs/1, resource: Company, form: form)
    assert html =~ ~r/<p class="field-error"[^>]*>is not a valid address</
    refute html =~ "form_x_segment-errors"
    refute inputs(Company) =~ "field-error"
  end

  test "posted values: only the fields people write, empty ones as nil, an address without its empty parts" do
    posted = %{
      "name" => "Acme",
      "x_credit_limit" => "EUR 1",
      "x_tax_id" => " ",
      "x_segment" => "small",
      "x_head_office" => %{"line1" => "7 Quay Street", "city" => " ", "country" => ""}
    }

    assert OperatorFields.attrs(Company, posted) == %{x_tax_id: nil, x_segment: "small", x_head_office: %{"line1" => "7 Quay Street"}}
    assert OperatorFields.attrs(Company, %{"x_head_office" => %{"line1" => "", "country" => " "}}) == %{x_head_office: nil}
    assert OperatorFields.attrs(Company, %{}) == %{}

    # a form's own params keep every other key; the resource refuses the operator's field, not this function
    assert %{"name" => "Acme", "x_credit_limit" => "EUR 1", "x_tax_id" => nil, "x_segment" => "small"} = OperatorFields.params(Company, posted)
  end
end
