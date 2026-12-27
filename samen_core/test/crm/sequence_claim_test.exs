defmodule Samen.Crm.SequenceClaimTest do
  @moduledoc """
  An email of a sequence leaves at most once, and only to somebody who may be mailed (ADR-014 §8): the claim in
  `Samen.Sequences.SendWorker`, what each answer does to the enrollment, the link to unsubscribe, and what a person decides when the fate of
  an email is not known.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Samen.Delivery.Suppression
  alias Samen.Marketing.Unsubscribe
  alias Samen.Sequences
  alias Samen.Sequences.{Mount, SendWorker}
  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.CrmScopeFixture.Person
  alias SamenCore.Support.{MailboxFixture, OutreachFixture}
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence, StepSend}
  alias SamenCore.TestRepo, as: Repo

  @keys [:delivery_provider, :delivery_env, SendWorker, Samen.Sequences.ReplyCheck, Samen.Sequences.MailboxReplyCheck] ++
          [Samen.Delivery.Chokepoint, Samen.Delivery.AuthMailer, Samen.Marketing.Unsubscribe, Samen.Delivery.Senders]

  @steps [
    %{"delay_hours" => 0, "subject" => "One", "body" => "First"},
    %{"delay_hours" => 24, "subject" => "Two", "body" => "Second"}
  ]

  setup do
    Samen.TestSandbox.shared!(Repo)
    configure!()
    :ok
  end

  defp configure! do
    before = Map.new(@keys, &{&1, Application.fetch_env(:samen_core, &1)})

    on_exit(fn ->
      for {key, value} <- before do
        with :error <- value, do: Application.delete_env(:samen_core, key)
        with {:ok, value} <- value, do: Application.put_env(:samen_core, key, value)
      end
    end)

    for key <- @keys, do: Application.delete_env(:samen_core, key)
    put(:delivery_env, :prod)
    put(:delivery_provider, {Provider, %{}})
    put(Samen.Sequences.ReplyCheck, module: Samen.Sequences.MailboxReplyCheck)
    put(Samen.Sequences.MailboxReplyCheck, message_resource: MailboxFixture.MailMessage)
    put(Samen.Delivery.AuthMailer, base_url: "https://app.example.test")
    put(Samen.Marketing.Unsubscribe, paths: %{OutreachFixture => "/unsubscribe/contact"})
    start_supervised!(%{id: Provider, start: {Provider, :start, []}})
  end

  defp put(key, value), do: Application.put_env(:samen_core, key, value)

  defp scope(org, role), do: %Samen.Scope{actor: %{id: Ash.UUID.generate(), org_id: org, role: role, kind: :tenant, plane: :tenant}}

  defp create!(resource, action \\ :create, attrs), do: resource |> Ash.Changeset.for_create(action, attrs, authorize?: false) |> Ash.create!()

  defp contact!(org, address \\ "ada@example.test"),
    do: create!(Person, %{org_id: org, full_name: %{first: "Ada", last: "C"}, emails: if(address, do: [%{label: "work", address: address}], else: [])})

  defp sequence!(org, steps \\ @steps), do: create!(Sequence, %{org_id: org, name: "Intro", status: :active, steps: steps})

  # A contact in a sequence whose first email is queued, and the arguments of its job.
  defp queued!(org \\ Ash.UUID.generate(), contact \\ nil) do
    contact = contact || contact!(org)
    enrollment = create!(Enrollment, :enroll, %{org_id: org, sequence_id: sequence!(org).id, person_id: contact.id})
    scan()
    # The tests run the job themselves. Left in the queue, the next scan would run it.
    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Samen.Sequences.SendWorker"))
    [row] = rows(enrollment)
    %{org: org, contact: contact, enrollment: enrollment, id: enrollment.id, args: %{"mount" => "#{OutreachFixture}", "send_id" => row.id, "org_id" => org}}
  end

  defp scan, do: AshOban.Test.schedule_and_run_triggers(Enrollment)
  defp drain, do: Oban.drain_queue(queue: :automation_timers, with_recursion: true)
  defp run(ctx), do: SendWorker.perform(%Oban.Job{args: ctx.args})
  defp now(ctx), do: Repo.get!(Enrollment, ctx.id)
  defp rows(%{id: id}), do: Repo.all(from(s in StepSend, where: s.enrollment_id == ^id, order_by: [s.step_index, s.inserted_at, s.id]))
  defp states(ctx), do: Enum.map(rows(ctx), &{&1.step_index, &1.status, &1.reason})
  defp emails, do: length(Provider.sent())

  defp due!(ctx) do
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    {:ok, _} = Sequences.transition(now(ctx), %{next_send_at: past})
  end

  defp again!(ctx) do
    due!(ctx)
    scan()
    drain()
  end

  defp act(ctx, action, role \\ :member), do: now(ctx) |> Ash.Changeset.for_update(action, %{}, scope: scope(ctx.org, role)) |> Ash.update()

  defp taken_ago!(ctx, seconds) do
    at = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)
    Repo.update_all(from(s in StepSend, where: s.enrollment_id == ^ctx.id and s.status == ^:handed_to_provider), set: [taken_at: at])
  end

  defp in_seconds(ctx), do: DateTime.diff(now(ctx).next_send_at, DateTime.utc_now())

  describe "an email that goes" do
    test "to the contact's address, with a link to unsubscribe that names the contact, and the enrollment goes to the next step" do
      ctx = queued!()
      assert run(ctx) == :ok
      assert [{"ada@example.test", content}] = Provider.sent()
      assert content.subject == "One"
      assert [{"List-Unsubscribe", "<https://app.example.test/unsubscribe/contact/" <> rest}, {"List-Unsubscribe-Post", "List-Unsubscribe=One-Click"}] = content.headers
      token = String.trim_trailing(rest, ">")
      assert content.text_body =~ token and content.html_body =~ token

      assert Unsubscribe.verify(OutreachFixture, token) ==
               {:ok, %{org_id: ctx.org, kind: :contact, person_id: ctx.contact.id, send_id: ctx.args["send_id"]}}

      assert [%{status: :delivered, reason: nil, provider_message_id: "msg-1", sent_at: %DateTime{}}] = rows(ctx)
      assert %{status: :active, current_step: 1} = now(ctx)
      assert_in_delta in_seconds(ctx), 24 * 3600, 60
    end

    test "goes once, however often its job runs" do
      ctx = queued!()
      for _ <- 1..3, do: assert(run(ctx) == :ok)
      assert emails() == 1
      assert %{current_step: 1} = now(ctx)
    end

    test "is found by a job of the release before, which carries only the id of the row" do
      put(SendWorker, step_send_resource: StepSend)
      ctx = queued!()
      assert SendWorker.perform(%Oban.Job{args: Map.take(ctx.args, ["send_id"])}) == :ok
      assert emails() == 1
      assert SendWorker.perform(%Oban.Job{args: %{ctx.args | "mount" => "Elixir.Enum"}}) == {:cancel, :unknown_mount}
    end

    test "keeps the enrollment paused or stopped when a person did that while the provider had the email" do
      for {action, status} <- [pause: :paused, stop: :stopped] do
        ctx = queued!()
        Provider.answer(fn _address, _n -> with({:ok, _} <- act(ctx, action), do: :ok) end)
        assert run(ctx) == :ok
        assert [{0, :delivered, nil}] = states(ctx)
        assert %{status: ^status, current_step: 1, next_send_at: nil} = now(ctx)
      end
    end
  end

  describe "a worker that dies" do
    test "before it took the email: the email is sent, once" do
      ctx = queued!()
      # The job never ran. The scan finds the row and queues it under its own id.
      again!(ctx)
      assert emails() == 1
      assert [{0, :delivered, nil}] = states(ctx)
    end

    test "while the provider had the email: it is not sent again, and after ten minutes a person decides" do
      ctx = queued!()
      Provider.answer(fn _address, _n -> exit(:killed) end)
      assert catch_exit(run(ctx)) == :killed
      Provider.answer(fn _address, _n -> :ok end)
      assert [{0, :handed_to_provider, nil}] = states(ctx)

      # another job may still be at it
      assert {:snooze, seconds} = run(ctx)
      assert seconds in 595..601
      again!(ctx)
      assert [{0, :handed_to_provider, nil}] = states(ctx)
      assert %{status: :active} = now(ctx)

      # the job that waited comes back
      taken_ago!(ctx, 602)
      Oban.drain_queue(queue: :automation_timers, with_scheduled: true)
      assert [{0, :failed, :interrupted}] = states(ctx)
      assert %{status: :paused, paused_reason: nil, current_step: 0, next_send_at: nil} = now(ctx)
      again!(ctx)
      assert emails() == 1
    end
  end

  # Runs `fun` again when the clock went on to the next second in between, so a test can stand exactly on a limit.
  defp in_one_second(fun) do
    second = System.system_time(:second)
    result = fun.()
    if System.system_time(:second) == second, do: result, else: in_one_second(fun)
  end

  test "the ten minutes and the quarter of an hour are over a second after the limit, not on it" do
    ctx = queued!()
    Provider.answer(fn _address, _n -> exit(:killed) end)
    catch_exit(run(ctx))
    limit = Samen.Marketing.Campaigns.interrupted_after()

    snoozed =
      in_one_second(fn ->
        Repo.update_all(from(s in StepSend, where: s.enrollment_id == ^ctx.id), set: [status: :handed_to_provider, reason: nil])
        taken_ago!(ctx, limit)
        run(ctx)
      end)

    assert snoozed == {:snooze, 1}
    taken_ago!(ctx, limit + 1)
    assert run(ctx) == :ok
    assert [{0, :failed, :interrupted}] = states(ctx)

    # ten that failed at the provider, the last one as long ago as the pause lasts
    org = Ash.UUID.generate()
    failed = queued!(org)
    [row] = rows(failed)
    template = Map.take(row, [:org_id, :enrollment_id, :step_index, :inserted_at, :updated_at])
    ref = %{repo: Repo, rows: from(s in StepSend, where: s.org_id == ^org)}
    pause = SendWorker.pause_seconds()

    works = fn seconds ->
      in_one_second(fn ->
        Repo.delete_all(ref.rows)
        at = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)
        for n <- 0..9, do: Repo.insert!(struct(StepSend, Map.merge(template, %{id: Ash.UUID.generate(), status: :failed, reason: :provider_error, taken_at: DateTime.add(at, -n), idempotency_key: "k#{n}#{System.unique_integer()}"})))
        SendWorker.provider_works(ref)
      end)
    end

    assert works.(pause) == :ok
    assert works.(pause - 1) == {:stop, :provider_failing}
  end

  describe "a provider that answers after the email ended as interrupted" do
    # The provider takes its time: the email is given up, and `meanwhile` happens, before it answers.
    defp slow!(ctx, answer, meanwhile) do
      Provider.answer(fn _address, _n ->
        Provider.answer(fn _address, _n -> :ok end)
        taken_ago!(ctx, 602)
        :ok = run(ctx)
        [{0, :failed, :interrupted}] = states(ctx)
        meanwhile.()
        answer
      end)

      assert run(ctx) == :ok
    end

    test "with yes answers the question, if nobody has" do
      ctx = queued!()
      slow!(ctx, :ok, fn -> :ok end)
      assert [{0, :delivered, nil}] = states(ctx)
      assert %{status: :active, current_step: 1, paused_reason: nil} = now(ctx)
    end

    test "with yes moves no enrollment a second time, and stops the email that a person asked for again" do
      ctx = queued!()
      slow!(ctx, :ok, fn -> {:ok, _} = act(ctx, :go_on) end)
      assert [{0, :delivered, nil}] = states(ctx)
      assert %{status: :active, current_step: 1} = now(ctx)

      again = queued!()
      slow!(again, :ok, fn -> {:ok, _} = act(again, :send_again) end)
      before = emails()
      again!(again)
      assert emails() == before
      assert %{current_step: 1} = now(again)
    end

    test "with yes leaves the question about a later email open" do
      ctx = queued!()

      slow!(ctx, :ok, fn ->
        {:ok, _} = act(ctx, :go_on)
        Provider.answer(fn _address, _n -> {:error, :timeout} end)
        again!(ctx)
        assert [{0, :failed, :interrupted}, {1, :failed, :provider_error}] = states(ctx)
      end)

      assert [{0, :delivered, nil}, {1, :failed, :provider_error}] = states(ctx)
      assert %{status: :paused, current_step: 1} = now(ctx)
    end

    test "with yes does not move an enrollment that was stopped" do
      ctx = queued!()
      slow!(ctx, :ok, fn -> {:ok, _} = act(ctx, :stop) end)
      assert [{0, :delivered, nil}] = states(ctx)
      assert %{status: :stopped, current_step: 0} = now(ctx)
    end

    test "with an error leaves the question open" do
      ctx = queued!()
      slow!(ctx, {:error, {:throttled, 5}}, fn -> :ok end)
      assert [{0, :failed, :interrupted}] = states(ctx)
      assert %{status: :paused, current_step: 0} = now(ctx)
    end
  end

  describe "an answer that does not say whether the email arrived" do
    test "pauses the enrollment, and neither the scan nor a resume sends it again" do
      for answer <- [fn _, _ -> {:error, :timeout} end, fn _, _ -> raise "down" end] do
        ctx = queued!()
        before = emails()
        Provider.answer(answer)
        capture_log(fn -> assert run(ctx) == :ok end)
        Provider.answer(fn _address, _n -> :ok end)
        assert [{0, :failed, :provider_error}] = states(ctx)
        assert %{status: :paused, paused_reason: nil, current_step: 0} = now(ctx)

        assert {:ok, _} = act(ctx, :resume)
        again!(ctx)
        assert %{status: :paused, current_step: 0} = now(ctx)
        assert emails() == before + 1
      end
    end

    test "is found in the rows of the release before, which repeated such an email" do
      ctx = queued!()
      Repo.update_all(from(s in StepSend, where: s.enrollment_id == ^ctx.id), set: [status: :failed])
      again!(ctx)
      assert emails() == 0
      assert %{status: :paused, paused_reason: nil} = now(ctx)
    end
  end

  describe "a person decides" do
    defp undecided! do
      ctx = queued!()
      Provider.answer(fn _address, _n -> {:error, :timeout} end)
      assert run(ctx) == :ok
      Provider.answer(fn _address, _n -> :ok end)
      ctx
    end

    test "to go on: the email stays as it is, and the next step comes at its time" do
      ctx = undecided!()
      assert {:ok, %{status: :active, current_step: 1}} = act(ctx, :go_on)
      assert_in_delta in_seconds(ctx), 24 * 3600, 60
      again!(ctx)
      assert [{0, :failed, :provider_error}, {1, :delivered, nil}] = states(ctx)
      assert %{status: :completed} = now(ctx)
    end

    test "to send it again: one new email, and a second answer is refused" do
      ctx = undecided!()
      seen = now(ctx)
      assert {:ok, %{status: :active, current_step: 0}} = act(ctx, :send_again)

      for action <- [:send_again, :go_on] do
        assert {:error, %Ash.Error.Invalid{}} = seen |> Ash.Changeset.for_update(action, %{}, scope: scope(ctx.org, :member)) |> Ash.update()
      end

      scan()
      drain()
      assert [{0, :delivered, nil}, {0, :failed, :provider_error}] = Enum.sort(states(ctx))
      assert emails() == 2
      assert %{status: :active, current_step: 1} = now(ctx)
    end

    test "about the step the page showed: an answer to another one is refused" do
      ctx = queued!()
      before = now(ctx)
      Provider.answer(fn _address, _n -> {:error, :timeout} end)
      assert run(ctx) == :ok
      seen = now(ctx)
      answer = fn record -> record |> Ash.Changeset.for_update(:go_on, %{}, scope: scope(ctx.org, :member)) |> Ash.update() end

      # the page still showed the enrollment as active
      assert {:error, %Ash.Error.Invalid{}} = answer.(before)
      assert {:ok, %{current_step: 1}} = answer.(seen)

      # the page still showed the question about the first email, and now there is one about the second
      again!(ctx)
      assert %{status: :paused, current_step: 1} = now(ctx)
      assert {:error, %Ash.Error.Invalid{}} = answer.(seen)
      assert {:ok, _} = answer.(now(ctx))
    end

    test "only where there is something to decide, and not as a viewer or from another organization" do
      ctx = undecided!()
      other = queued!()
      assert {:ok, _} = act(other, :pause)

      for action <- [:go_on, :send_again] do
        assert {:error, %Ash.Error.Invalid{}} = act(other, action)
        assert {:error, %Ash.Error.Forbidden{}} = act(ctx, action, :viewer)
        assert {:error, _} = act(%{ctx | org: other.org}, action)
      end

      assert %{status: :paused, current_step: 0} = now(ctx)
      assert length(rows(ctx)) == 1
      # control
      assert {:ok, _} = act(ctx, :go_on)
    end
  end

  describe "read again when the email is taken" do
    test "a reply that came after the email was queued pauses the enrollment" do
      ctx = queued!()

      create!(MailboxFixture.MailMessage, %{
        org_id: ctx.org,
        direction: :inbound,
        external_id: "m-#{Ash.UUID.generate()}",
        subject_key: "crm.person",
        subject_id: ctx.contact.id,
        occurred_at: DateTime.truncate(DateTime.utc_now(), :second),
        subject: "Re",
        body: "Yes",
        counterparty_address: "ada@example.test"
      })

      # sent after the enrollment began, to the second
      Repo.update_all(from(e in Enrollment, where: e.id == ^ctx.id), set: [enrolled_at: DateTime.add(DateTime.utc_now(), -5)])
      assert run(ctx) == :ok
      assert emails() == 0
      assert [{0, :skipped, nil}] = states(ctx)
      assert %{status: :paused, paused_reason: :replied} = now(ctx)
    end

    test "a reply check that fails sends nothing and is asked again" do
      ctx = queued!()
      put(Samen.Sequences.MailboxReplyCheck, message_resource: Enum)
      capture_log(fn -> assert run(ctx) == :ok end)
      assert emails() == 0
      assert [{0, :queued, nil}] = states(ctx)
      put(Samen.Sequences.MailboxReplyCheck, message_resource: MailboxFixture.MailMessage)
      again!(ctx)
      assert emails() == 1
    end

    test "the suppression list ends the enrollment, also in an app that names no check of its own" do
      ctx = queued!()
      {:ok, _} = Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: ctx.contact.id, reason: "bounce"})
      assert run(ctx) == :ok
      assert emails() == 0
      assert [{0, :suppressed, :suppression_list}] = states(ctx)
      assert %{status: :stopped, paused_reason: :suppressed, next_send_at: nil} = now(ctx)
    end

    test "a contact that is gone, or has no address, is not mailed" do
      ctx = queued!()
      Repo.query!("DELETE FROM scp_person WHERE scp_id = $1", [Ecto.UUID.dump!(ctx.contact.id)])
      assert run(ctx) == :ok
      assert [{0, :suppressed, :contact_removed}] = states(ctx)

      org = Ash.UUID.generate()
      bare = queued!(org, contact!(org, nil))
      assert run(bare) == :ok
      assert [{0, :suppressed, :no_address}] = states(bare)
      for one <- [ctx, bare], do: assert(%{status: :stopped, paused_reason: nil} = now(one))
      assert emails() == 0
    end

    test "an address that cannot be read now is tried again" do
      ctx = queued!()
      Samen.Kms.FileBacked.simulate_outage(true)
      on_exit(fn -> Samen.Kms.FileBacked.simulate_outage(false) end)
      capture_log(fn -> run(ctx) end)
      assert emails() == 0
      Samen.Kms.FileBacked.simulate_outage(false)
      assert [{0, :queued, nil}] = states(ctx)
      again!(ctx)
      assert emails() == 1
    end
  end

  describe "nothing left the building" do
    test "a provider that asks to wait gets the email again after that time" do
      ctx = queued!()
      Provider.answer(fn _address, n -> if n == 1, do: {:error, {:throttled, 120}}, else: :ok end)
      assert run(ctx) == :ok
      assert [{0, :queued, nil}] = states(ctx)
      assert_in_delta in_seconds(ctx), 120, 3
      again!(ctx)
      assert [{0, :delivered, nil}] = states(ctx)
      assert emails() == 2
    end

    test "what somebody has to set up blocks the enrollment, says why, and is tried again under the same id" do
      for {reason, break, mend} <- [
            {:mail_not_configured, fn -> Application.delete_env(:samen_core, :delivery_provider) end, fn -> put(:delivery_provider, {Provider, %{}}) end},
            {:unsubscribe_not_set_up, fn -> put(Samen.Marketing.Unsubscribe, []) end, fn -> put(Samen.Marketing.Unsubscribe, paths: %{OutreachFixture => "/u"}) end},
            {:provider_without_headers, fn -> put(:delivery_provider, {Samen.Test.RecordingMailProvider, %{notify: self()}}) end, fn -> put(:delivery_provider, {Provider, %{}}) end}
          ] do
        ctx = queued!()
        before = emails()
        break.()
        assert run(ctx) == :ok
        assert [{0, :blocked, ^reason}] = states(ctx)
        assert %{status: :blocked, current_step: 0} = now(ctx)
        assert in_seconds(ctx) in 290..301
        assert emails() == before
        mend.()
        again!(ctx)
        assert [%{status: :delivered, reason: nil, id: id}] = rows(ctx)
        assert id == ctx.args["send_id"]
        assert %{status: :active, current_step: 1} = now(ctx)
      end
    end

    test "an Outreach scope without contact: has nobody to send to" do
      {:ok, mount} = Mount.fetch(OutreachFixture)
      assert {:ok, %{}} = SendWorker.ready(mount, Ash.UUID.generate())
      assert SendWorker.ready(%{mount | contact: nil}, Ash.UUID.generate()) == {:stop, :no_contact_resource}
    end
  end

  test "a second email for a step that has one, as an earlier release could leave it, is skipped" do
    for {status, sent} <- [handed_to_provider: 0, delivered: 0, failed: 1] do
      ctx = queued!()
      before = emails()
      [row] = rows(ctx)
      twin = Map.take(row, [:org_id, :enrollment_id, :step_index, :inserted_at, :updated_at])
      Repo.insert!(struct(StepSend, Map.merge(twin, %{id: Ash.UUID.generate(), status: status, taken_at: DateTime.truncate(DateTime.utc_now(), :second), idempotency_key: "twin#{row.id}"})))
      assert run(ctx) == :ok
      assert emails() - before == sent, "beside a #{status} one"
      assert Repo.get!(StepSend, row.id).status == if(sent == 1, do: :delivered, else: :skipped)
    end
  end

  test "an email whose step is gone from the sequence is skipped" do
    ctx = queued!()
    sequence = Repo.get!(Sequence, now(ctx).sequence_id)
    sequence |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:steps, []) |> Ash.update!()
    assert run(ctx) == :ok
    assert [{0, :skipped, nil}] = states(ctx)
    assert emails() == 0
  end

  test "after ten failures in a row at the provider the organization's next emails wait, and others go on" do
    org = Ash.UUID.generate()
    contact = contact!(org)
    waiting = queued!(org, contact)
    Provider.answer(fn _address, _n -> {:error, :timeout} end)
    for _ <- 1..9, do: assert(run(queued!(org, contact)) == :ok)
    Provider.answer(fn _address, _n -> :ok end)

    # nine are not ten
    tenth = queued!(org, contact)
    Provider.answer(fn _address, _n -> {:error, :timeout} end)
    assert run(tenth) == :ok
    assert [{0, :failed, :provider_error}] = states(tenth)
    Provider.answer(fn _address, _n -> :ok end)

    # an email the provider has now says nothing yet
    being_sent = queued!(org, contact)
    Repo.update_all(from(s in StepSend, where: s.enrollment_id == ^being_sent.id), set: [status: :handed_to_provider, taken_at: DateTime.utc_now() |> DateTime.add(5) |> DateTime.truncate(:second)])

    assert run(waiting) == :ok
    assert emails() == 10
    assert [{0, :queued, nil}] = states(waiting)
    assert_in_delta in_seconds(waiting), 900, 3
    assert run(queued!()) == :ok
    assert emails() == 11

    # a quarter of an hour later
    Repo.update_all(from(s in StepSend, where: s.org_id == ^org and s.status == ^:failed), set: [taken_at: DateTime.utc_now() |> DateTime.add(-901) |> DateTime.truncate(:second)])
    again!(waiting)
    assert [{0, :delivered, nil}] = states(waiting)
  end

  describe "unsubscribing" do
    test "puts the contact on the list and ends all their enrollments, once, and nobody else's" do
      ctx = queued!()
      second = queued!(ctx.org, ctx.contact)
      assert {:ok, _} = act(second, :pause)
      neighbour = queued!(ctx.org, contact!(ctx.org, "bea@example.test"))
      claims = %{org_id: ctx.org, kind: :contact, person_id: ctx.contact.id, send_id: ctx.args["send_id"]}

      assert Unsubscribe.confirm(OutreachFixture, claims) == :ok
      assert Unsubscribe.confirm(OutreachFixture, claims) == :ok
      for one <- [ctx, second], do: assert(%{status: :stopped, paused_reason: :suppressed, next_send_at: nil} = now(one))
      assert Suppression.suppressed?(Repo, ctx.org, ctx.contact.id)
      assert Repo.all(from(e in Samen.AuditEvent, where: e.subject_id == ^ctx.contact.id and like(e.detail, "outreach.%"), select: e.detail)) == ["outreach.unsubscribed send=#{claims.send_id}"]

      # neither the queued email nor a new enrollment reaches them
      assert run(ctx) == :ok
      third = queued!(ctx.org, ctx.contact)
      assert run(third) == :ok
      assert emails() == 0
      assert %{status: :stopped} = now(third)

      assert run(neighbour) == :ok
      assert emails() == 1
      refute Suppression.suppressed?(Repo, Ash.UUID.generate(), ctx.contact.id)
    end

    test "is final: only a paused enrollment goes on" do
      ctx = queued!()
      assert {:ok, _} = act(ctx, :stop)
      assert {:error, %Ash.Error.Invalid{}} = act(ctx, :resume)
      assert %{status: :stopped, next_send_at: nil} = now(ctx)

      paused = queued!(ctx.org)
      assert {:ok, _} = act(paused, :pause)
      assert {:ok, %{status: :active}} = act(paused, :resume)
      # an active one has nothing to go on from
      assert {:error, %Ash.Error.Invalid{}} = act(paused, :resume)
    end

    test "writes nothing when it cannot write all" do
      ctx = queued!()
      Repo.query!("ALTER TABLE soe_enrollment ADD CONSTRAINT no_stop CHECK (soe_status <> 'stopped') NOT VALID")
      claims = %{org_id: ctx.org, kind: :contact, person_id: ctx.contact.id, send_id: ctx.args["send_id"]}
      capture_log(fn -> assert Unsubscribe.confirm(OutreachFixture, claims) == {:error, :unavailable} end)
      refute Suppression.suppressed?(Repo, ctx.org, ctx.contact.id)
      assert %{status: :active} = now(ctx)
    end
  end
end
