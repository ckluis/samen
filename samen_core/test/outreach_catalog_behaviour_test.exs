defmodule Samen.OutreachCatalogBehaviourTest do
  @moduledoc """
  Catalog text of the Outreach scope, pinned to behaviour: each test reads sentences from the mounted resources and, next to them,
  runs what they say. If the code stops doing it, the behaviour assertion fails; if the sentence is edited away from it, the wording does.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Samen.Sequences.SendWorker
  alias SamenCore.Support.{AnsweringMailProvider, MailboxFixture, OutreachFixture}
  alias SamenCore.Support.CrmScopeFixture.Person
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence, StepSend}
  alias SamenCore.TestRepo, as: Repo

  @keys [:delivery_provider, :delivery_env, SendWorker, Samen.Sequences.ReplyCheck, Samen.Sequences.MailboxReplyCheck] ++
          [Samen.Delivery.Chokepoint, Samen.Delivery.AuthMailer, Samen.Marketing.Unsubscribe, Samen.Delivery.Senders]

  setup do
    Samen.TestSandbox.shared!(Repo)
    before = Map.new(@keys, &{&1, Application.fetch_env(:samen_core, &1)})

    on_exit(fn ->
      for {key, value} <- before do
        with :error <- value, do: Application.delete_env(:samen_core, key)
        with {:ok, value} <- value, do: Application.put_env(:samen_core, key, value)
      end
    end)

    for key <- @keys, do: Application.delete_env(:samen_core, key)
    put(:delivery_env, :prod)
    put(:delivery_provider, {AnsweringMailProvider, %{}})
    put(Samen.Sequences.ReplyCheck, module: Samen.Sequences.MailboxReplyCheck)
    put(Samen.Sequences.MailboxReplyCheck, message_resource: MailboxFixture.MailMessage)
    put(Samen.Delivery.AuthMailer, base_url: "https://app.example.test")
    put(Samen.Marketing.Unsubscribe, paths: %{OutreachFixture => "/unsubscribe/contact"})
    start_supervised!(%{id: AnsweringMailProvider, start: {AnsweringMailProvider, :start, []}})
    %{org: Ash.UUID.generate()}
  end

  defp put(key, value), do: Application.put_env(:samen_core, key, value)
  defp said(resource, name), do: Ash.Resource.Info.attribute(resource, name).description
  defp table_said(resource), do: Ash.Resource.Info.description(resource)
  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, kind: :tenant, plane: :tenant}

  defp create(resource, org, attrs, role \\ :admin, action \\ :create),
    do: resource |> Ash.Changeset.for_create(action, Map.put(attrs, :org_id, org), actor: actor(org, role)) |> Ash.create()

  defp act(record, org, action, role \\ :member, attrs \\ %{}), do: record |> Ash.Changeset.for_update(action, attrs, actor: actor(org, role)) |> Ash.update()

  defp steps(hours), do: for(h <- hours, do: %{"delay_hours" => h, "subject" => "S", "body" => "B"})

  defp sequence!(org, hours \\ [0, 24], attrs \\ %{}) do
    {:ok, sequence} = create(Sequence, org, Map.merge(%{name: "Intro", steps: steps(hours)}, attrs))
    sequence
  end

  defp contact!(org) do
    Person
    |> Ash.Changeset.for_create(:create, %{org_id: org, full_name: %{first: "Ada", last: "C"}, emails: [%{label: "work", address: "ada@example.test"}]}, authorize?: false)
    |> Ash.create!()
  end

  defp enroll!(org, sequence \\ nil) do
    {:ok, enrollment} = create(Enrollment, org, %{sequence_id: (sequence || sequence!(org)).id, person_id: contact!(org).id}, :member, :enroll)
    enrollment
  end

  defp run! do
    AshOban.Test.schedule_and_run_triggers(Enrollment)
    Oban.drain_queue(queue: :automation_timers, with_recursion: true)
  end

  defp again!(enrollment) do
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    {:ok, _} = Samen.Sequences.transition(now(enrollment), %{next_send_at: past})
    run!()
  end

  defp now(%{id: id}), do: Repo.get!(Enrollment, id)
  defp emails(%{id: id}), do: Repo.all(from(s in StepSend, where: s.enrollment_id == ^id, order_by: [s.step_index, s.inserted_at]))
  defp hours_until(at), do: round(DateTime.diff(at, DateTime.utc_now()) / 3600)

  defp reply!(org, enrollment, sent_at) do
    MailboxFixture.MailMessage
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org, direction: :inbound, external_id: Ash.UUID.generate(), subject_key: "crm.person", subject_id: enrollment.person_id, occurred_at: DateTime.truncate(sent_at, :second)},
      authorize?: false
    )
    |> Ash.create!()
  end

  test "every table, field and relationship of the Outreach scope says what it holds" do
    for resource <- [Sequence, Enrollment, StepSend] do
      assert is_binary(table_said(resource))
      assert Samen.CatalogMeaning.undescribed(elem(Samen.CatalogMeaning.introspect([resource]), 0)) == []
    end
  end

  test "who may do what", %{org: org} do
    assert table_said(Sequence) =~ "Creating and changing one needs the admin role, enrolling a contact in it the member role; reads need the viewer role"
    assert table_said(Enrollment) =~ "Enrolling, pausing and stopping need the member role; reads need the viewer role"
    assert {:error, %Ash.Error.Forbidden{}} = create(Sequence, org, %{name: "Intro"}, :member)
    sequence = sequence!(org)
    attrs = %{sequence_id: sequence.id, person_id: contact!(org).id}
    assert {:error, %Ash.Error.Forbidden{}} = create(Enrollment, org, attrs, :viewer, :enroll)
    assert {:ok, enrollment} = create(Enrollment, org, attrs, :member, :enroll)

    for action <- [:pause, :stop] do
      assert {:error, %Ash.Error.Forbidden{}} = act(enrollment, org, action, :viewer)
      assert {:ok, _} = act(enrollment, org, action)
    end

    for resource <- [Sequence, Enrollment] do
      assert [_] = Ash.read!(resource, actor: actor(org, :viewer))
      assert [] = Ash.read!(resource, actor: actor(Ash.UUID.generate(), :viewer))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(resource, actor: %{org_id: org})
    end
  end

  test "a sequence: whatever its status, contacts are enrolled; its steps have a wait, a subject and a body, at most 50", %{org: org} do
    assert said(Sequence, :status) =~ "contacts can be enrolled whatever it says"
    for status <- [:draft, :active, :archived], do: assert(%{status: :active} = enroll!(org, sequence!(org, [0], %{status: status})))
    assert {:ok, %{status: :draft}} = create(Sequence, org, %{name: "New"})

    assert said(Sequence, :steps) =~ "at most 50. Each has a subject, a body, and delay_hours: how long to wait after the email before it, or after the enrollment for the first one"
    assert {:ok, %{steps: [%{"delay_hours" => 2, "subject" => "Hi", "body" => ""}]}} = create(Sequence, org, %{name: "A", steps: [%{delay_hours: 2, subject: "Hi"}]})
    assert {:ok, _} = create(Sequence, org, %{name: "A", steps: steps(List.duplicate(1, 50))})
    assert {:error, _} = create(Sequence, org, %{name: "A", steps: steps(List.duplicate(1, 51))})
    assert hours_until(enroll!(org, sequence!(org, [5, 24])).next_send_at) == 5
  end

  test "a workflow that sends the emails takes the place of enrollments", %{org: org} do
    assert said(Sequence, :workflow_id) =~ "enrolling a contact starts a run of the workflow and makes no enrollment"
    sequence = sequence!(org)
    attrs = %{sequence_id: sequence.id, person_id: contact!(org).id}
    assert {:ok, _} = create(Enrollment, org, attrs, :member, :enroll)
    sequence |> Ash.Changeset.for_update(:hand_over, %{workflow_id: Ash.UUID.generate()}, authorize?: false) |> Ash.update!()
    assert {:error, error} = create(Enrollment, org, attrs, :member, :enroll)
    assert Exception.message(error) =~ "a workflow sends the emails of this sequence now"
  end

  test "an enrollment goes from step to step until it is completed", %{org: org} do
    assert said(Enrollment, :current_step) =~ "counted from 0. It goes up when the mail provider took the email"
    assert said(Enrollment, :next_send_at) =~ "Empty when nothing is due"
    assert said(Enrollment, :completed_at) =~ "When the last step was done; empty before that"
    assert said(StepSend, :status) =~ "delivered once the mail provider accepted it"
    assert said(StepSend, :sent_at) =~ "When the mail provider accepted the email"
    enrollment = enroll!(org)
    assert %{current_step: 0, status: :active, completed_at: nil} = enrollment
    run!()
    assert %{current_step: 1, status: :active, completed_at: nil, next_send_at: next} = now(enrollment)
    assert hours_until(next) == 24
    again!(enrollment)
    assert %{current_step: 2, status: :completed, next_send_at: nil, completed_at: %DateTime{}} = now(enrollment)

    assert [%{step_index: 0} = first, %{step_index: 1}] = emails(enrollment)
    assert %{status: :delivered, reason: nil, queued_at: %DateTime{}, taken_at: %DateTime{}, sent_at: %DateTime{}, provider_message_id: "msg-" <> _, custom: custom} = first
    assert custom == %{}
    assert said(StepSend, :custom) =~ "the framework neither fills nor reads it"
    assert said(StepSend, :run_id) =~ "empty for an email of an enrollment"
    assert said(StepSend, :visit) =~ "empty for an email of an enrollment"
    assert said(StepSend, :person_id) =~ "empty for an email of an enrollment, which names the contact itself"
    assert %{run_id: nil, visit: nil, person_id: nil} = first
  end

  test "a reply pauses it, resuming forgets the replies known by then, and a person's pause says manual", %{org: org} do
    assert said(Enrollment, :paused_reason) =~ "replied when the contact answered, manual when a person paused it"
    assert said(Enrollment, :reply_cutoff_at) =~ "It starts as the time of the enrollment, and resuming sets it to now, so an answer that is already known does not pause it again"
    assert said(Enrollment, :enrolled_at) =~ "It never changes, and an answer sent before it does not count as a reply"
    enrollment = enroll!(org)
    assert enrollment.reply_cutoff_at == enrollment.enrolled_at

    reply!(org, enrollment, DateTime.add(DateTime.utc_now(), -3600))
    run!()
    assert %{status: :active, current_step: 1} = now(enrollment)

    reply!(org, enrollment, DateTime.add(DateTime.utc_now(), 5))
    again!(enrollment)
    assert %{status: :paused, paused_reason: :replied, next_send_at: nil, current_step: 1} = paused = now(enrollment)

    assert {:ok, resumed} = act(paused, org, :resume)
    assert DateTime.compare(resumed.reply_cutoff_at, enrollment.reply_cutoff_at) == :gt
    assert now(enrollment).enrolled_at == enrollment.enrolled_at
    run!()
    assert %{status: :completed} = now(enrollment)

    assert {:ok, %{status: :paused, paused_reason: :manual}} = act(enroll!(org), org, :pause)
  end

  test "an email that cannot be sent now is blocked and tried again by itself", %{org: org} do
    assert said(Enrollment, :status) =~ "blocked while no email can be sent, which is tried again by itself"
    assert said(StepSend, :reason) =~ "Why the email is blocked, suppressed or failed; empty otherwise"
    assert said(StepSend, :taken_at) =~ "empty before that"
    put(:delivery_provider, nil)
    enrollment = enroll!(org)
    run!()
    assert %{status: :blocked, current_step: 0, next_send_at: %DateTime{}} = now(enrollment)
    assert [%{status: :blocked, reason: :mail_not_configured, taken_at: nil, sent_at: nil}] = emails(enrollment)

    put(:delivery_provider, {AnsweringMailProvider, %{}})
    again!(enrollment)
    assert %{status: :active, current_step: 1} = now(enrollment)
  end

  test "an email of unknown fate asks a person, and one of a contact who may not be mailed ends the enrollment", %{org: org} do
    assert said(Enrollment, :paused_reason) =~ "A paused one without a reason asks a person whether to go on or send again"
    assert said(StepSend, :status) =~ "failed when its fate is not known"
    AnsweringMailProvider.answer(fn _address, _n -> {:error, :timeout} end)
    enrollment = enroll!(org)
    run!()
    assert %{status: :paused, paused_reason: nil, current_step: 0} = asked = now(enrollment)
    assert [%{status: :failed, reason: :provider_error, sent_at: nil}] = emails(enrollment)
    assert {:ok, %{status: :active, current_step: 1}} = act(asked, org, :go_on)

    assert said(Enrollment, :status) =~ "stopped for good, by a person or because the contact may not be mailed"
    assert said(StepSend, :status) =~ "suppressed when the contact may not be mailed, skipped when it was no longer due"
    gone = enroll!(org)
    Repo.get!(Person, gone.person_id) |> Ash.destroy!(authorize?: false)
    run!()
    assert %{status: :stopped, next_send_at: nil, completed_at: nil} = stopped = now(gone)
    assert [%{status: :suppressed, reason: :contact_removed}] = emails(gone)
    assert {:error, _} = act(stopped, org, :resume)
  end

  test "an email that is no longer due is skipped", %{org: org} do
    enrollment = enroll!(org)
    AshOban.Test.schedule_and_run_triggers(Enrollment)
    assert [%{status: :queued}] = emails(enrollment)
    assert {:ok, _} = act(now(enrollment), org, :stop)
    Oban.drain_queue(queue: :automation_timers, with_recursion: true)
    assert [%{status: :skipped, reason: nil, sent_at: nil}] = emails(enrollment)
  end

  test "nobody writes an email's row, an admin may delete it, and the organization of a sequence and an enrollment is checked", %{org: org} do
    assert table_said(StepSend) =~ "The framework writes it; an admin may only delete it"
    enrollment = enroll!(org)
    assert {:error, %Ash.Error.Forbidden{}} = create(StepSend, org, %{enrollment_id: enrollment.id, step_index: 0}, :owner, :queue)
    run!()
    [email] = emails(enrollment)
    assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(email, actor: actor(org, :member))
    assert :ok = Ash.destroy(email, actor: actor(org, :admin))

    assert Ash.Resource.Info.relationship(Enrollment, :sequence).description =~ "a write is refused unless it is in the same organization"
    assert {:error, _} = create(Enrollment, org, %{sequence_id: sequence!(Ash.UUID.generate()).id, person_id: contact!(org).id}, :member, :enroll)
    assert Ash.Resource.Info.relationship(StepSend, :enrollment).description =~ "a write is refused unless it is in the same organization"
    other = %{org_id: Ash.UUID.generate(), enrollment_id: enrollment.id, step_index: 0}
    assert {:error, _} = StepSend |> Ash.Changeset.for_create(:queue, other, authorize?: false) |> Ash.create()
  end
end
