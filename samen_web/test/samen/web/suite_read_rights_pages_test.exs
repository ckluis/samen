defmodule Samen.Web.SuiteReadRightsPagesTest do
  @moduledoc """
  What a page shows a person whose role does not read what is on it (`Samen.Transformers.SuiteReadRights`): the agent runs say which
  role they need, and a contact or company page shows everything but the emails of a mailbox and says that they are not there. The
  chat pages and the mailbox page are in `tenant_role_chat_test.exs` and `tenant_role_crm_work_test.exs`.

  Driven with a real login and the real tenant gate. Every RED step pairs with a CONTROL.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.AI.AgentLive
  alias Samen.Web.CRM.{CompanyLive, ContactLive}
  alias Samen.WebTest.{AgentFixture, SpineAccounts}
  alias Samen.WebTest.RoleHarness, as: H

  setup do
    H.setup_accounts()
  end

  defp html(view, socket), do: render_html(view, socket.assigns)
  defp runs(login, ctx, extra \\ %{}), do: H.live_socket(login, AgentLive, "/ai/agents", ctx.org_id, extra)

  describe "agent runs" do
    test "RED: a viewer is told which role the page needs and no run is read; CONTROL: a member reads them", ctx do
      run = AgentFixture.run!(ctx.org_id, agent: "support_triage", state: :running)
      viewer = H.log_in(ctx.viewer)
      member = H.log_in(ctx.member)

      for extra <- [%{}, %{"id" => run.id}] do
        refused = runs(viewer, ctx, extra)
        assert refused.assigns.actor_state == :below_role
        assert refused.assigns.runs == []
        assert refused.assigns.detail == nil
        out = html(AgentLive, refused)
        assert out =~ ~s(id="actor-below-role")
        refute out =~ "support_triage"
        assert html(AgentLive, runs(member, ctx, extra)) =~ "support_triage"
      end
    end

    test "RED: a viewer's crafted cancel, and one of a member made a viewer, stops no run; CONTROL: a member's does", ctx do
      run = AgentFixture.run!(ctx.org_id, agent: "support_triage", state: :running)
      cancelled? = fn -> not is_nil(AgentFixture.reload!(run).cancel_requested_at) end
      H.event(AgentLive, "cancel", %{"id" => run.id}, runs(H.log_in(ctx.viewer), ctx))
      refute cancelled?.()

      open = runs(H.log_in(ctx.member), ctx)
      SpineAccounts.set_role!(ctx.member, ctx.org_id, :viewer)
      demoted = H.event(AgentLive, "cancel", %{"id" => run.id}, open)
      assert demoted.assigns.actor_state == :below_role
      refute cancelled?.()

      SpineAccounts.set_role!(ctx.member, ctx.org_id, :member)
      again = H.event(AgentLive, "retry_actor", %{}, demoted)
      assert again.assigns.actor_state == :ok
      H.event(AgentLive, "cancel", %{"id" => run.id}, again)
      assert cancelled?.()
    end

    test "a person without a membership, and a lookup that fails, are the states they were", ctx do
      login = H.log_in(ctx.member)
      open = runs(login, ctx)
      {failed, _log} = ExUnit.CaptureLog.with_log(fn -> H.event(AgentLive, "retry_load", %{}, H.break_identity(open)) end)
      assert html(AgentLive, failed) =~ ~s(id="actor-unavailable")
      SpineAccounts.suspend!(ctx.member, ctx.org_id)
      assert html(AgentLive, H.event(AgentLive, "retry_load", %{}, open)) =~ ~s(id="actor-denied")
    end
  end

  describe "the emails on a contact and a company" do
    setup ctx do
      create = fn resource, attrs -> resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, ctx.org_id), authorize?: false) |> Ash.create!() end
      company = create.(Samen.WebTest.Crm.Company, %{name: "Acme Freight"})
      person = create.(Samen.WebTest.Crm.Person, %{display_name: "Ada", company_id: company.id})

      create.(Samen.WebTest.Mailbox.MailMessage, %{
        subject: "Rate confirmation",
        body: "The revised rate is attached.",
        subject_key: "crm.person",
        subject_id: person.id,
        company_id: company.id,
        occurred_at: DateTime.truncate(DateTime.utc_now(), :second)
      })

      Map.merge(ctx, %{company: company, person: person})
    end

    test "RED: a viewer reads the page without the emails and is told so; CONTROL: a member reads them", ctx do
      pages = [
        {ContactLive, "/crm/contacts/:id", ctx.person.id},
        {CompanyLive, "/crm/companies/:id", ctx.company.id}
      ]

      viewer = H.log_in(ctx.viewer)
      member = H.log_in(ctx.member)

      for {view, path, id} <- pages do
        page = fn login -> view |> H.event("switch_tab", %{"tab" => "activity"}, H.live_socket(login, view, path, ctx.org_id, %{"id" => id})) end
        shown = page.(viewer)
        assert shown.assigns.actor_state == :ok
        assert shown.assigns.mail == []
        out = html(view, shown)
        assert out =~ ~s(id="mail-needs-member")
        refute out =~ "Rate confirmation"
        refute out =~ ~s(phx-click="retry_load")

        out = html(view, page.(member))
        refute out =~ ~s(id="mail-needs-member")
        assert out =~ "Rate confirmation"
      end
    end
  end
end
