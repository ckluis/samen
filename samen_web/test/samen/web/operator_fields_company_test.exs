defmodule Samen.Web.OperatorFieldsCompanyTest do
  @moduledoc """
  The operator's fields on the company page of the CRM: the "More fields" section, the edit form and the new-company form, as signed-in
  people of the organisation use them, and the three masking proofs of the vaulted fields on the page.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert
  import Samen.WebTest.RoleHarness, only: [setup_accounts: 0, log_in: 1, live_socket: 4, live_socket: 5, event: 4]

  alias Samen.Web.CRM.{CompaniesLive, CompanyLive}
  alias Samen.WebTest.Crm.Company

  @secret "NW-TAX-CANARY-7731"
  @street "7 Canary Quay"

  setup do
    people = setup_accounts()
    attrs = %{name: "Acme", org_id: people.org_id, x_tax_id: @secret, x_head_office: %{line1: @street, city: "Rotterdam"}, x_credit_limit: "EUR 5000", x_segment: :small}
    company = Company |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(authorize?: false)
    Map.put(people, :company, company)
  end

  defp open(ctx, role), do: ctx |> Map.fetch!(role) |> log_in() |> live_socket(CompanyLive, "/crm/companies/:id", ctx.org_id, %{"id" => ctx.company.id})
  defp html(socket, view \\ CompanyLive), do: render_html(view, socket.assigns)
  defp stored(ctx), do: Ash.get!(Company, ctx.company.id, authorize?: false)
  defp save(socket, params), do: event(CompanyLive, "save_edit", %{"form" => params}, event(CompanyLive, "edit_company", %{}, socket))

  # the page as an operator who opened the organisation sees it
  defp operator_html(ctx) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(samen_mount: build_mount(:crm, plane: :operator, target_org_id: ctx.org_id), samen_acting_as: true, return_to: nil)
    |> CompanyLive.load(ctx.org_id, ctx.company.id)
    |> html()
  end

  describe "the page" do
    test "green: the organisation reads every field, the vaulted ones in clear", ctx do
      html = ctx |> open(:viewer) |> html()
      assert html =~ "More fields"
      assert html =~ "EUR 5000"
      assert_plane_clear!(html |> cell("x_tax_id"), @secret)
      assert cell(html, "x_head_office") == "#{@street}, Rotterdam"
      refute_vault_token(html)
    end

    test "red: the operator sees the mask for the vaulted ones, never the value or a token", ctx do
      html = operator_html(ctx)
      assert cell(html, "x_credit_limit") == "EUR 5000"
      assert cell(html, "x_tax_id") == mask()
      assert cell(html, "x_head_office") == mask()
      assert_masked_dom!(html, [@secret, @street])
      refute_vault_token(html)
    end

    test "sabotage twin: the plane decides, and a leaked value is detected", ctx do
      clear = ctx |> open(:member) |> html()
      assert_leak_detected!(clear, @secret)
      assert_leak_detected!(clear, @street)
      refute operator_html(ctx) =~ @secret
    end

    defp cell(html, name), do: Regex.run(~r/<dd class="field-#{name}"[^>]*>(.*?)<\/dd>/s, html) |> List.last() |> String.trim()
  end

  describe "the edit form" do
    test "a member fills in the fields opened to them; the operator's field has no input", ctx do
      socket = event(CompanyLive, "edit_company", %{}, open(ctx, :member))
      form = Regex.run(~r/<form[^>]*id="edit-company-form".*?<\/form>/s, html(socket)) |> hd()
      assert form =~ ~s(name="form[x_tax_id]")
      assert form =~ ~s(value="#{@street}")
      refute form =~ "x_credit_limit"

      socket = save(open(ctx, :member), %{"name" => "Acme", "x_segment" => "key_account", "x_tax_id" => "NW-NEW-1", "x_head_office" => %{"line1" => "1 New Road", "country" => ""}})
      refute socket.assigns.show_edit
      assert stored(ctx).x_segment == :key_account
      html = html(socket)
      assert cell(html, "x_tax_id") == "NW-NEW-1"
      assert cell(html, "x_head_office") == "1 New Road"

      # an empty input empties the field
      html = open(ctx, :member) |> save(%{"name" => "Acme", "x_tax_id" => " "}) |> html()
      assert cell(html, "x_tax_id") == "—"
      assert stored(ctx).x_tax_id == nil
    end

    test "validating shows what was typed and saves nothing", ctx do
      socket = event(CompanyLive, "edit_company", %{}, open(ctx, :member))
      socket = event(CompanyLive, "validate_edit", %{"form" => %{"name" => "Acme", "x_tax_id" => "NW-TYPED-1", "x_segment" => "nonsense"}}, socket)
      html = html(socket)
      assert html =~ ~s(value="NW-TYPED-1")
      assert html =~ ~s(id="edit-company-form_x_segment-errors")
      assert stored(ctx).x_segment == :small
    end

    test "a viewer cannot write one; a member can", ctx do
      save(open(ctx, :viewer), %{"name" => "Acme", "x_segment" => "key_account"})
      assert stored(ctx).x_segment == :small
      save(open(ctx, :member), %{"name" => "Acme", "x_segment" => "key_account"})
      assert stored(ctx).x_segment == :key_account
    end

    test "the operator's field, put into the request by hand, is refused with the whole save, for the owner too", ctx do
      socket = save(open(ctx, :owner), %{"name" => "Renamed", "x_credit_limit" => "EUR 900000"})
      assert Phoenix.Flash.get(socket.assigns.flash, :error) =~ "You don't have permission"
      assert Money.equal?(stored(ctx).x_credit_limit, Money.new(:EUR, "5000"))
      assert stored(ctx).name == "Acme"
      save(open(ctx, :owner), %{"name" => "Renamed"})
      assert stored(ctx).name == "Renamed"
    end

    test "the form asks for the required fields as a person's write does", ctx do
      socket = open(ctx, :member)
      new = ctx.member |> log_in() |> live_socket(CompaniesLive, "/crm/companies", ctx.org_id)
      for form <- [socket.assigns.edit_form, new.assigns.new_form], do: assert(form.source.source.context.samen_person_write)
    end
  end

  test "the new-company form has the inputs, and saves them", ctx do
    socket = ctx.member |> log_in() |> live_socket(CompaniesLive, "/crm/companies", ctx.org_id)
    socket = event(CompaniesLive, "new_company", %{}, socket)
    form = Regex.run(~r/<form[^>]*id="new-company-form".*?<\/form>/s, html(socket, CompaniesLive)) |> hd()
    assert form =~ ~s(name="form[x_segment]")
    refute form =~ "x_credit_limit"

    event(CompaniesLive, "save_new", %{"form" => %{"name" => "Fresh", "x_segment" => "small", "x_tax_id" => ""}}, socket)
    assert [%{x_segment: :small, x_tax_id: nil}] = Company |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.name == "Fresh"))
  end
end
