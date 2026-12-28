defmodule Samen.OutreachCatalogBehaviourTest do
  @moduledoc """
  Catalog text of the Outreach scope, pinned to behaviour: each test reads sentences from the mounted resources and, next to them,
  runs what they say. If the code stops doing it, the behaviour assertion fails; if the sentence is edited away from it, the wording does.
  """
  use ExUnit.Case, async: false

  import SamenCore.Support.EmailRunFixture

  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence, StepSend}
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    setup!()
    {:ok, org!()}
  end

  defp said(resource, name), do: Ash.Resource.Info.attribute(resource, name).description
  defp table_said(resource), do: Ash.Resource.Info.description(resource)
  defp create(resource, ctx, attrs, role \\ :admin), do: resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, ctx.org), scope: scope(ctx, role)) |> Ash.create()
  defp update(record, ctx, action, attrs, role), do: record |> Ash.Changeset.for_update(action, attrs, scope: scope(ctx, role)) |> Ash.update()

  # A run whose first email waits for its worker, which the test is.
  defp queued!(ctx, contact \\ nil) do
    contact = contact || contact!(ctx)
    workflow = workflow!(ctx)
    run = start!(workflow, contact)
    Repo.query!("DELETE FROM oban_jobs WHERE worker = 'Samen.Automation.EmailWorker'")
    Map.merge(ctx, %{contact: contact, workflow: workflow, run: run})
  end

  defp email(ctx), do: ctx.run |> rows() |> List.last()

  test "every table, field and relationship of the Outreach scope says what it holds" do
    for resource <- [Sequence, Enrollment, StepSend] do
      assert is_binary(table_said(resource))
      assert Samen.CatalogMeaning.undescribed(elem(Samen.CatalogMeaning.introspect([resource]), 0)) == []
    end
  end

  test "who may do what with a sequence", ctx do
    assert table_said(Sequence) =~ "Creating and changing one needs the admin role, enrolling a contact in it the member role; reads need the viewer role"
    assert {:error, %Ash.Error.Forbidden{}} = create(Sequence, ctx, %{name: "Intro"}, :member)
    assert {:ok, sequence} = create(Sequence, ctx, %{name: "Intro"})
    assert {:error, %Ash.Error.Forbidden{}} = update(sequence, ctx, :update, %{name: "Other"}, :member)
    assert {:error, %Ash.Error.Forbidden{}} = update(sequence, ctx, :enroll_person, %{person_id: contact!(ctx).id}, :viewer)
    assert {:error, %Ash.Error.Invalid{}} = update(sequence, ctx, :enroll_person, %{person_id: contact!(ctx).id}, :member)

    assert [_] = Ash.read!(Sequence, scope: scope(ctx, :viewer))
    assert [] = Ash.read!(Sequence, scope: scope(org!(), :viewer))
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Sequence, actor: %{org_id: ctx.org})
  end

  test "enrolling a contact starts a run of the workflow, while the sequence is active and names one", ctx do
    assert said(Sequence, :workflow_id) =~ "enrolling a contact starts a run of it. Empty when there is none, and then no contact can be enrolled"
    assert said(Sequence, :status) =~ "they may while it is active, and not while it is draft, the default, or archived"
    workflow = workflow!(ctx)
    {:ok, sequence} = create(Sequence, ctx, %{name: "Intro"})
    assert sequence.status == :draft
    enroll = fn -> Sequence |> Ash.get!(sequence.id, authorize?: false) |> update(ctx, :enroll_person, %{person_id: contact!(ctx).id}, :member) end
    set = fn status -> Sequence |> Ash.get!(sequence.id, authorize?: false) |> update(ctx, :update, %{status: status}, :admin) end

    {:ok, _} = set.(:active)
    assert {:error, _} = enroll.()
    sequence |> Ash.Changeset.for_update(:hand_over, %{workflow_id: workflow.id}, authorize?: false) |> Ash.update!()
    for status <- [:draft, :archived] do
      {:ok, _} = set.(status)
      assert {:error, _} = enroll.()
    end

    {:ok, _} = set.(:active)
    assert {:ok, _} = enroll.()
    SamenCore.Support.AutomationDrain.all()
    assert length(runs(workflow)) == 1
  end

  test "what came before workflows is a record of the past", ctx do
    assert said(Sequence, :steps) =~ "The emails of a sequence from before its workflow, for its enrollments"
    assert {:error, %Ash.Error.Invalid{}} = create(Sequence, ctx, %{name: "Intro", steps: [%{"subject" => "S", "body" => "B", "delay_hours" => 0}]})
    assert {:ok, %{steps: []}} = create(Sequence, ctx, %{name: "Intro"})
    assert table_said(Enrollment) =~ "A record of the past: an admin may only delete it, and reads need the viewer role"
    assert Enrollment |> Ash.Resource.Info.actions() |> Enum.map(& &1.type) |> Enum.sort() == [:destroy, :read]
  end

  test "an email says when it was put in line, taken and accepted, and for which contact and move", ctx do
    assert said(StepSend, :status) =~ "delivered once the mail provider accepted it"
    assert said(StepSend, :step_index) =~ "Position of the email's step in the workflow, counted from 0"
    assert said(StepSend, :custom) =~ "Not used and always empty"
    refute Ash.Resource.Info.attribute(StepSend, :custom).public?
    assert said(StepSend, :taken_at) =~ "empty before that"
    assert said(StepSend, :sent_at) =~ "When the mail provider accepted the email; empty unless it did"
    assert said(StepSend, :visit) =~ "Number of the move that led the workflow run to this email's step"
    assert said(StepSend, :person_id) =~ "Id of the contact the email of a workflow run goes to"
    ctx = queued!(ctx)
    assert %{status: :queued, step_index: 0, visit: 1, enrollment_id: nil, queued_at: %DateTime{}, taken_at: nil, sent_at: nil} = first = email(ctx)
    assert {first.run_id, first.person_id} == {ctx.run.id, ctx.contact.id}

    assert perform(ctx.run) == :ok
    assert %{status: :delivered, reason: nil, taken_at: %DateTime{}, sent_at: %DateTime{}, provider_message_id: "msg-" <> _, custom: custom} = email(ctx)
    assert custom == %{}
  end

  test "an email that does not go says why", ctx do
    assert said(StepSend, :reason) =~ "Why the email is blocked, suppressed or failed; empty otherwise"
    ctx = queued!(ctx)
    Application.delete_env(:samen_core, :delivery_provider)
    perform(ctx.run)
    assert %{status: :blocked, reason: :mail_not_configured, taken_at: nil, sent_at: nil} = email(ctx)

    Application.put_env(:samen_core, :delivery_provider, {Provider, %{}})
    assert said(StepSend, :status) =~ "failed when its fate is not known"
    Provider.answer(fn _address, _n -> {:error, :timeout} end)
    perform(ctx.run)
    assert %{status: :failed, reason: :provider_error, sent_at: nil} = email(ctx)
    assert %{current_step: "ask"} = run!(ctx.workflow)
    Provider.answer(fn _address, _n -> :ok end)

    assert said(StepSend, :status) =~ "suppressed when the contact may not be mailed, skipped when it was no longer due"
    gone = queued!(ctx)
    Ash.destroy!(gone.contact, authorize?: false)
    perform(gone.run)
    assert %{status: :suppressed, reason: :contact_removed} = email(gone)

    replied = queued!(ctx)
    reply!(ctx, replied.contact)
    perform(replied.run)
    assert %{status: :skipped, reason: nil, sent_at: nil} = email(replied)
  end

  test "nobody writes an email's row, and an admin may delete it", ctx do
    assert table_said(StepSend) =~ "The framework writes it; an admin may only delete it"
    assert StepSend |> Ash.Resource.Info.actions() |> Enum.map(&{&1.type, &1.name}) |> Enum.sort() == [create: :queue_of_run, destroy: :destroy, read: :read]
    ctx = queued!(ctx)
    attrs = %{org_id: ctx.org, run_id: Ash.UUID.generate(), visit: 1, person_id: ctx.contact.id, step_index: 0}
    assert {:error, %Ash.Error.Forbidden{}} = StepSend |> Ash.Changeset.for_create(:queue_of_run, attrs, scope: scope(ctx, :owner)) |> Ash.create()
    assert {:error, %Ash.Error.Forbidden{}} = ctx |> email() |> Ash.destroy(scope: scope(ctx, :member))
    assert :ok = ctx |> email() |> Ash.destroy(scope: scope(ctx, :admin))
    assert rows(ctx.run) == []
  end
end
