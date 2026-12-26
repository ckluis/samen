defmodule Samen.Crm.SequenceDoorTest do
  @moduledoc """
  How a member enrolls a contact in a workflow that sends emails (ADR-061 §9): the door is a sequence that names the workflow, an admin opens and
  closes it, and the run it starts is an ordinary run of the workflow.
  """
  use ExUnit.Case, async: false

  import SamenCore.Support.EmailRunFixture

  alias Samen.Sequences.Door
  alias SamenCore.Support.AutomationDrain
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence}
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    setup!()
    ctx = org!()
    workflow = workflow!(ctx)
    {:ok, Map.merge(ctx, %{workflow: workflow, contact: contact!(ctx)})}
  end

  defp door(ctx), do: Repo.get_by!(Sequence, workflow_id: ctx.workflow.id)
  defp opened!(ctx), do: tap(ctx, &(:ok = Door.open(scope(&1, :admin), &1.workflow)))

  defp enroll(ctx, role \\ :member, contact \\ nil),
    do: door(ctx) |> Ash.Changeset.for_update(:enroll_person, %{person_id: (contact || ctx.contact).id}, scope: scope(ctx, role)) |> Ash.update()

  defp said({:error, %{errors: [%{message: message} | _]}}), do: message

  test "a member enrolls a contact: one run, in their name, and no enrollment", ctx do
    opened!(ctx)
    assert {:ok, _} = enroll(ctx)
    AutomationDrain.all()
    assert %{state: :waiting, current_step: "between", started_by: person} = run!(ctx.workflow)
    assert is_binary(person)
    assert length(sent()) == 1
    assert Repo.aggregate(Enrollment, :count) == 0

    assert said(enroll(ctx)) == "this contact is enrolled already"
    AutomationDrain.all()
    assert length(runs(ctx.workflow)) == 1

    # the control: another contact
    assert {:ok, _} = enroll(ctx, :member, contact!(ctx))
    AutomationDrain.all()
    assert length(runs(ctx.workflow)) == 2
  end

  test "a viewer, a person of another organization and somebody who names one of its contacts start nothing", ctx do
    opened!(ctx)
    assert {:error, %Ash.Error.Forbidden{}} = enroll(ctx, :viewer)
    assert {:error, _} = door(ctx) |> Ash.Changeset.for_update(:enroll_person, %{person_id: ctx.contact.id}, scope: scope(org!(), :admin)) |> Ash.update()
    assert said(enroll(ctx, :member, contact!(org!()))) == "this is not a contact of the organization"
    AutomationDrain.all()
    assert runs(ctx.workflow) == []
  end

  test "only an admin opens and closes the door, and a workflow that is stopped is behind a closed one", ctx do
    assert Door.state(ctx.workflow) == {:ok, :closed}
    assert Door.open(scope(ctx, :member), ctx.workflow) == {:error, :forbidden}
    assert Door.state(ctx.workflow) == {:ok, :closed}

    opened!(ctx)
    assert Door.state(ctx.workflow) == {:ok, :open}
    assert Door.close(scope(ctx, :member), ctx.workflow) == {:error, :forbidden}
    assert Door.close(scope(ctx, :admin), ctx.workflow) == :ok
    assert said(enroll(ctx)) == "an admin has not opened this sequence"

    opened!(ctx)
    assert Repo.aggregate(Sequence, :count) == 1
    ctx.workflow |> Ash.Changeset.for_update(:update, %{status: :paused}, authorize?: false) |> Ash.update!()
    assert said(enroll(ctx)) == "the workflow of this sequence is not active"
    assert runs(ctx.workflow) == []
  end

  test "a page that was open when an admin closed the door enrolls nobody", ctx do
    opened!(ctx)
    # the row as the page read it
    held = door(ctx)
    from_the_page = fn person -> held |> Ash.Changeset.for_update(:enroll_person, %{person_id: person.id}, scope: scope(ctx, :member)) |> Ash.update() end
    assert held.status == :active
    assert Door.close(scope(ctx, :admin), ctx.workflow) == :ok
    assert said(from_the_page.(ctx.contact)) == "an admin has not opened this sequence"
    assert runs(ctx.workflow) == []

    # the control: the same row, once the door is open again
    opened!(ctx)
    assert {:ok, _} = from_the_page.(ctx.contact)
    AutomationDrain.all()
    assert length(runs(ctx.workflow)) == 1
  end

  test "while Automation is off nobody is enrolled, and no run is made that would send later", ctx do
    opened!(ctx)
    SamenCore.Support.SuiteSwitch.off!([:automation])
    assert said(enroll(ctx)) == "the workflow of this sequence is not active"
    SamenCore.Support.SuiteSwitch.on!()
    AutomationDrain.all()
    assert {runs(ctx.workflow), sent()} == {[], []}
    # CONTROL
    assert {:ok, _} = enroll(ctx)
    AutomationDrain.all()
    assert length(sent()) == 1
  end

  test "there is none for a workflow that starts by itself or sends no email", ctx do
    plain = workflow!(ctx, [step("w", "wait", %{"mode" => "for", "minutes" => 5}, [{"done", "end"}])])
    assert Door.state(plain) == {:ok, :none}
    assert Door.open(scope(ctx, :admin), plain) == {:error, :not_possible}
    by_itself = workflow!(ctx, two_emails(), %{trigger_kind: :schedule, schedule_cron: "0 9 * * *"})
    assert Door.state(by_itself) == {:ok, :none}
  end

  test "nobody enrolls in the sequence itself any more, and nobody writes the workflow of a sequence", ctx do
    opened!(ctx)
    old = create!(Sequence, %{org_id: ctx.org, name: "Old", status: :active, steps: [%{"delay_hours" => 1, "subject" => "S", "body" => "B"}]})
    enroll = fn sequence -> Enrollment |> Ash.Changeset.for_create(:enroll, %{org_id: ctx.org, sequence_id: sequence.id, person_id: ctx.contact.id}, scope: scope(ctx, :member)) |> Ash.create() end
    assert {:error, %Ash.Error.Invalid{}} = enroll.(door(ctx))
    assert {:ok, %{status: :active}} = enroll.(old)

    assert {:error, %Ash.Error.Invalid{}} = old |> Ash.Changeset.for_update(:update, %{workflow_id: ctx.workflow.id}, scope: scope(ctx, :owner)) |> Ash.update()
    assert {:error, %Ash.Error.Forbidden{}} = old |> Ash.Changeset.for_update(:hand_over, %{workflow_id: ctx.workflow.id}, scope: scope(ctx, :owner)) |> Ash.update()
    assert said(old |> Ash.Changeset.for_update(:enroll_person, %{person_id: ctx.contact.id}, scope: scope(ctx, :member)) |> Ash.update()) == "no workflow sends the emails of this sequence"
  end
end
