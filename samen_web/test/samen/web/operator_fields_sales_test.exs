defmodule Samen.Web.OperatorFieldsSalesTest do
  @moduledoc """
  The operator's fields on the pages of a contact, a campaign and a segment: the "More fields" section and the forms, as signed-in people
  of the organisation use them, and the three masking proofs of the vaulted fields on the pages.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert
  import Samen.WebTest.RoleHarness, only: [setup_accounts: 0, log_in: 1, live_socket: 4, live_socket: 5, event: 4]

  alias Samen.Scopes.Crm.Person
  alias Samen.Scopes.Marketing.{Campaign, Segment}
  alias Samen.Web.CRM.{ContactLive, ContactsLive}
  alias Samen.Web.Marketing.{CampaignLive, CampaignsLive, SegmentsLive}

  @call_name "Canary Caller 7731"
  @author "Canary Writer 7731"

  setup do
    people = setup_accounts()
    person = %{org_id: people.org_id, full_name: %{first: "Ada", last: "Bee"}, x_call_name: @call_name, x_channel: :by_phone, x_allowance: "EUR 500"}
    campaign = %{org_id: people.org_id, name: "Spring", x_budget: "EUR 5000", x_cost_center: "K-17", x_author: @author}
    Map.merge(people, %{person: create(Person, person), campaign: create(Campaign, campaign)})
  end

  defp create(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(authorize?: false)
  defp open(ctx, role, :contact), do: ctx |> Map.fetch!(role) |> log_in() |> live_socket(ContactLive, "/crm/contacts/:id", ctx.org_id, %{"id" => ctx.person.id})

  defp open(ctx, role, :campaign),
    do: ctx |> Map.fetch!(role) |> log_in() |> live_socket(CampaignLive, "/marketing/campaigns/:id", ctx.org_id, %{"id" => ctx.campaign.id})

  defp html(socket, view), do: render_html(view, socket.assigns)
  defp cell(html, name), do: Regex.run(~r/<dd class="field-#{name}"[^>]*>(.*?)<\/dd>/s, html) |> List.last() |> String.trim()
  defp form(html, id), do: Regex.run(~r/<form[^>]*id="#{id}".*?<\/form>/s, html) |> hd()
  defp named(resource, name), do: resource |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.name == name))

  # the page as an operator who opened the organisation sees it
  defp operator_html(ctx, scope, view, id) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(samen_mount: build_mount(scope, plane: :operator, target_org_id: ctx.org_id), samen_acting_as: true, org_id: ctx.org_id, return_to: nil)
    |> view.load(ctx.org_id, id)
    |> html(view)
  end

  describe "the page of a contact" do
    test "green: the organisation reads every field of a contact, the vaulted one in clear", ctx do
      html = ctx |> open(:viewer, :contact) |> html(ContactLive)
      assert html =~ "More fields"
      assert cell(html, "x_channel") == "By phone"
      assert cell(html, "x_allowance") == "EUR 500"
      assert_plane_clear!(cell(html, "x_call_name"), @call_name)
      refute_vault_token(html)
    end

    test "red: the operator sees the mask for the contact's vaulted field, never the value or a token", ctx do
      html = operator_html(ctx, :crm, ContactLive, ctx.person.id)
      assert cell(html, "x_channel") == "By phone"
      assert cell(html, "x_call_name") == mask()
      assert_masked_dom!(html, [@call_name])
      refute_vault_token(html)
    end

    test "sabotage twin: the plane decides about the contact's field, and a leaked value is detected", ctx do
      assert_leak_detected!(ctx |> open(:member, :contact) |> html(ContactLive), @call_name)
      refute operator_html(ctx, :crm, ContactLive, ctx.person.id) =~ @call_name
    end

    test "the edit form has the inputs a person may fill in, saves them, and refuses the operator's own", ctx do
      socket = event(ContactLive, "edit_contact", %{}, open(ctx, :member, :contact))
      form = form(html(socket, ContactLive), "edit-contact-form")
      assert form =~ ~s(name="form[x_call_name]")
      assert form =~ ~s(name="form[x_channel]")
      refute form =~ "x_allowance"
      assert socket.assigns.edit_form.source.source.context.samen_person_write

      event(ContactLive, "save_edit", %{"form" => %{"x_channel" => "by_mail", "x_allowance" => "EUR 900000"}}, socket)
      assert %{x_channel: :by_phone} = Ash.get!(Person, ctx.person.id, authorize?: false)

      saved = event(ContactLive, "save_edit", %{"form" => %{"x_channel" => "by_mail"}}, socket)
      assert %{x_channel: :by_mail} = Ash.get!(Person, ctx.person.id, authorize?: false)
      # a vaulted input the browser sends back empty or not at all leaves the value
      assert cell(html(saved, ContactLive), "x_call_name") == @call_name
    end

    test "the new-contact form has the inputs, and saves them", ctx do
      socket = ctx.member |> log_in() |> live_socket(ContactsLive, "/crm/contacts", ctx.org_id)
      socket = event(ContactsLive, "new_contact", %{}, socket)
      form = form(html(socket, ContactsLive), "new-contact-form")
      assert form =~ ~s(name="form[x_call_name]")
      refute form =~ "x_allowance"
      assert socket.assigns.new_form.source.source.context.samen_person_write

      event(ContactsLive, "save_new", %{"form" => %{"full_name" => %{"first" => "Cy", "last" => "Dee"}, "job_title" => "Buyer", "x_channel" => "by_mail", "x_call_name" => " "}}, socket)
      assert [%{x_channel: :by_mail, x_call_name: nil}] = Person |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.job_title == "Buyer"))
    end
  end

  describe "the page of a campaign" do
    test "green: the organisation reads every field of a campaign, the vaulted one in clear", ctx do
      html = ctx |> open(:admin, :campaign) |> html(CampaignLive)
      assert html =~ "More fields"
      assert cell(html, "x_budget") == "EUR 5000"
      assert cell(html, "x_cost_center") == "K-17"
      assert_plane_clear!(cell(html, "x_author"), @author)
      refute_vault_token(html)
    end

    test "red: the operator sees the mask for the campaign's vaulted field, never the value or a token", ctx do
      html = operator_html(ctx, :marketing, CampaignLive, ctx.campaign.id)
      assert cell(html, "x_budget") == "EUR 5000"
      assert cell(html, "x_author") == mask()
      assert_masked_dom!(html, [@author])
      refute_vault_token(html)
    end

    test "sabotage twin: the plane decides about the campaign's field, and a leaked value is detected", ctx do
      assert_leak_detected!(ctx |> open(:admin, :campaign) |> html(CampaignLive), @author)
      refute operator_html(ctx, :marketing, CampaignLive, ctx.campaign.id) =~ @author
    end

    test "the new-campaign form has the inputs an admin may fill in, and saves them", ctx do
      socket = ctx.admin |> log_in() |> live_socket(CampaignsLive, "/marketing/campaigns", ctx.org_id)
      socket = event(CampaignsLive, "new_campaign", %{}, socket)
      form = form(html(socket, CampaignsLive), "new-campaign-form")
      assert form =~ ~s(name="form[x_cost_center]")
      refute form =~ "x_budget"
      assert socket.assigns.new_form.source.source.context.samen_person_write

      event(CampaignsLive, "save_new", %{"form" => %{"name" => "Forged", "x_budget" => "EUR 900000"}}, socket)
      assert named(Campaign, "Forged") == []

      event(CampaignsLive, "save_new", %{"form" => %{"name" => "Autumn", "x_cost_center" => "K-18", "x_author" => " "}}, socket)
      assert [%{x_cost_center: "K-18", x_author: nil}] = named(Campaign, "Autumn")
    end
  end

  test "the new-segment form has the inputs an admin may fill in, and saves them", ctx do
    socket = ctx.admin |> log_in() |> live_socket(SegmentsLive, "/marketing/segments", ctx.org_id)
    socket = event(SegmentsLive, "new_segment", %{}, socket)
    form = form(html(socket, SegmentsLive), "new-segment-form")
    assert form =~ ~s(name="form[x_team]")
    refute form =~ "x_ceiling"
    assert socket.assigns.new_form.source.source.context.samen_person_write

    event(SegmentsLive, "save_new", %{"form" => %{"name" => "Forged", "x_ceiling" => "EUR 900000"}}, socket)
    assert named(Segment, "Forged") == []

    event(SegmentsLive, "save_new", %{"form" => %{"name" => "Buyers", "x_team" => "North"}}, socket)
    assert [%{x_team: "North"}] = named(Segment, "Buyers")
  end
end
