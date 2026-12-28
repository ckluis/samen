defmodule Samen.Automation.EmailsTest do
  @moduledoc """
  The `email` step of a workflow and the wait for a reply (ADR-061 §9): one email for each time a run gets to the step, what each answer does to
  the run, and what happens to an email when a worker dies, a workflow is stopped, or a job is lost. Real rows, the real queues and the real scan.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import SamenCore.Support.EmailRunFixture

  alias Samen.Automation.{Decide, EmailWorker, Emails, Runs}
  alias Samen.Automation.Steps.Validate
  alias Samen.Delivery.Suppression
  alias Samen.Jobs.Triggers
  alias Samen.Sequences.{Contact, Sending}
  alias SamenCore.Support.{AgentMembershipFixture, AutomationDrain, AutomationFixture, OutreachFixture}
  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.AutomationFixture.Run
  alias SamenCore.Support.OutreachFixture.StepSend
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    setup!()
    {:ok, org!()}
  end

  defp put(key, value), do: Application.put_env(:samen_core, key, value)

  # A run whose first email waits for its worker, which the test is.
  defp queued!(ctx, steps \\ two_emails(), contact \\ nil) do
    contact = contact || contact!(ctx)
    workflow = workflow!(ctx, steps)
    run = start!(workflow, contact)
    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Samen.Automation.EmailWorker"))
    Map.merge(ctx, %{contact: contact, workflow: workflow, run: run})
  end

  defp now(%{workflow: workflow}), do: run!(workflow)
  defp suppress!(ctx), do: {:ok, _} = Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: ctx.contact.id, reason: "manual"})
  defp taken_ago!(run, seconds), do: Repo.update_all(from(s in StepSend, where: s.run_id == ^run.id and s.status == ^:handed_to_provider), set: [taken_at: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)])

  describe "an email of a run" do
    test "goes to the contact with a link to unsubscribe, and the run waits for the next one", ctx do
      ctx = queued!(ctx)
      assert %{state: :waiting, current_step: "one", step_seq: 1} = ctx.run
      assert [%{status: :queued, visit: 1, step_index: 0, enrollment_id: nil, person_id: person_id}] = rows(ctx.run)
      assert person_id == ctx.contact.id

      assert perform(ctx.run) == :ok
      assert [{"ada@example.test", %{subject: "one", text_body: text, headers: [{"List-Unsubscribe", _}, {"List-Unsubscribe-Post", _}]}}] = Provider.sent()
      assert text =~ "Text of one" and text =~ "https://app.example.test/unsubscribe/contact/"
      assert [%{status: :delivered, provider_message_id: "msg-1", sent_at: %DateTime{}}] = rows(ctx.run)
      assert %{state: :waiting, current_step: "between"} = now(ctx)

      due!(now(ctx))
      minute()
      assert sent() == [{"ada@example.test", "one"}, {"ada@example.test", "two"}]
      assert %{state: :succeeded} = now(ctx)
      assert moves(ctx.run) == [{nil, "start", "one"}, {"one", "sent", "between"}, {"between", "timeout", "two"}, {"two", "sent", nil}]
    end

    test "goes once, however often its job runs", ctx do
      ctx = queued!(ctx)
      for _ <- 1..3, do: assert(perform(ctx.run) == :ok)
      assert length(sent()) == 1
      assert %{step_seq: 2} = now(ctx)
    end

    test "is refused for a contact who may not be mailed, and goes to another one", ctx do
      refused = queued!(ctx)
      suppress!(refused)
      assert perform(refused.run) == :ok
      assert states(refused.run) == [{1, :suppressed, :suppression_list}]
      assert %{state: :failed, current_step: nil} = now(refused)

      no_address = queued!(ctx, two_emails(), contact!(ctx, nil))
      assert perform(no_address.run) == :ok
      assert states(no_address.run) == [{1, :suppressed, :no_address}]
      assert sent() == []

      assert perform(queued!(ctx).run) == :ok
      assert length(sent()) == 1
    end

    test "does not reach a contact who unsubscribed while the run waited", ctx do
      ctx = queued!(ctx)
      assert perform(ctx.run) == :ok
      assert Contact.unsubscribe(Samen.Sequences.Mount.of(StepSend), %{org_id: ctx.org, kind: :contact, person_id: ctx.contact.id, send_id: hd(rows(ctx.run)).id}) == :ok
      due!(now(ctx))
      minute()
      assert length(sent()) == 1
      assert states(ctx.run) == [{1, :delivered, nil}, {3, :suppressed, :suppression_list}]
      assert {"two", "refused", nil} in moves(ctx.run)
    end

    test "needs a contact: a run without a record fails, and sends nothing", ctx do
      workflow = workflow!(ctx)
      {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: ctx.org, resource_key: resource_key()})
      AutomationDrain.all()
      assert %{state: state, error_kind: :no_subject_record} = run!(workflow)
      assert state in [:failed, :skipped]
      assert sent() == []
    end

    test "can follow another step and can come back: each visit is an email of its own", ctx do
      steps = [step("first", "wait", %{"mode" => "for", "minutes" => 5}, [{"done", "one"}]), email("one", "ask"), ask("end", "one")]
      ctx = queued!(ctx, steps)
      due!(ctx.run)
      minute()
      assert %{current_step: "ask", step_seq: 3} = run = now(ctx)
      member = Ash.UUID.generate()
      AgentMembershipFixture.register(member, ctx.org, :member)
      assert Decide.decide(Samen.Scope.new(%{id: member, org_id: ctx.org, role: :member}), run.id, 3, "again") == {:ok, :decided}
      AutomationDrain.all()
      assert states(run) == [{2, :delivered, nil}, {4, :delivered, nil}]
      assert length(sent()) == 2
    end
  end

  describe "a reply" do
    test "ends the wait at once when the mailbox reads it", ctx do
      ctx = queued!(ctx)
      perform(ctx.run)
      assert %{wait_event: nil, wait_record_id: waits_for} = now(ctx)
      assert waits_for == ctx.contact.id

      # the control: a reply of somebody else, and one in another organisation
      Emails.reply_came(ctx.org, contact!(ctx).id)
      Emails.reply_came(Ash.UUID.generate(), ctx.contact.id)
      AutomationDrain.all()
      assert %{state: :waiting} = now(ctx)

      Emails.reply_came(ctx.org, ctx.contact.id)
      AutomationDrain.all()
      assert %{state: :succeeded} = now(ctx)
      assert {"between", "done", nil} in moves(ctx.run)
      assert length(sent()) == 1
    end

    test "is found when the time is up, though nobody told the run", ctx do
      ctx = queued!(ctx)
      perform(ctx.run)
      reply!(ctx, ctx.contact)
      due!(now(ctx))
      minute()
      assert %{state: :succeeded} = now(ctx)
      assert List.last(moves(ctx.run)) == {"between", "done", nil}
      assert length(sent()) == 1
    end

    test "is found before an email goes", ctx do
      replied = queued!(ctx)
      reply!(ctx, replied.contact)
      assert perform(replied.run) == :ok
      assert states(replied.run) == [{1, :skipped, nil}]
      assert List.last(moves(replied.run)) == {"one", "replied", nil}

      # the control: a message from before the run began is no reply to it
      old = contact!(ctx)
      reply!(ctx, old, DateTime.add(DateTime.utc_now(), -3600))
      assert perform(queued!(ctx, two_emails(), old).run) == :ok
      assert length(sent()) == 1
    end

    test "that was followed once does not count again", ctx do
      thanks = email("thanks", "end")
      one = update_in(email("one", "end")["outcomes"], &Enum.map(&1, fn outcome -> if outcome["key"] == "replied", do: %{outcome | "to" => "pause"}, else: outcome end))
      ctx = queued!(ctx, [one, step("pause", "wait", %{"mode" => "for", "minutes" => 5}, [{"done", "thanks"}]), thanks, ask("end", "one")])
      reply!(ctx, ctx.contact)
      assert perform(ctx.run) == :ok
      due!(now(ctx))
      minute()
      assert sent() == [{"ada@example.test", "thanks"}]
    end

    test "that cannot be looked up lets nothing go", ctx do
      ctx = queued!(ctx)
      put(Samen.Sequences.ReplyCheck, module: NoSuchModule)
      assert capture_log(fn -> assert perform(ctx.run) == {:snooze, 300} end) =~ "automation_reply_check"
      assert states(ctx.run) == [{1, :queued, nil}]
      assert sent() == []
      put(Samen.Sequences.ReplyCheck, module: Samen.Sequences.MailboxReplyCheck)
      assert perform(ctx.run) == :ok
      assert length(sent()) == 1
    end
  end

  describe "an email of which it is not known whether it arrived" do
    test "is not sent again; a person decides, and may send a new one", ctx do
      ctx = queued!(ctx)
      Provider.answer(fn _address, _n -> {:error, :timeout} end)
      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :failed, :provider_error}]
      assert %{state: :waiting, current_step: "ask"} = run = now(ctx)
      minute()
      assert length(sent()) == 1

      Provider.answer(fn _address, _n -> :ok end)
      member = Ash.UUID.generate()
      AgentMembershipFixture.register(member, ctx.org, :member)
      assert Decide.decide(Samen.Scope.new(%{id: member, org_id: ctx.org, role: :member}), run.id, run.step_seq, "again") == {:ok, :decided}
      AutomationDrain.all()
      assert states(run) == [{1, :failed, :provider_error}, {3, :delivered, nil}]
      assert length(sent()) == 2
    end

    test "is one whose worker died after it took the row", ctx do
      ctx = queued!(ctx)
      Provider.answer(fn _address, _n -> exit(:killed) end)
      catch_exit(perform(ctx.run))
      Provider.answer(fn _address, _n -> :ok end)
      assert states(ctx.run) == [{1, :handed_to_provider, nil}]

      # the job is delivered again: it waits for the first worker, which may still be at it
      assert {:snooze, seconds} = perform(ctx.run)
      assert seconds in 590..601
      taken_ago!(ctx.run, 601)
      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :failed, :interrupted}]
      assert %{current_step: "ask"} = now(ctx)
      assert length(sent()) == 1
    end

    test "keeps an answer that comes too late, and the person's question stays", ctx do
      ctx = queued!(ctx)

      Provider.answer(fn _address, _n ->
        taken_ago!(ctx.run, 601)
        :ok = perform(ctx.run)
        :ok
      end)

      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :delivered, nil}]
      assert %{current_step: "ask"} = now(ctx)
    end
  end

  describe "an answer that comes after a person decided" do
    # The provider takes its time: the email is given up, and `meanwhile` happens, before it answers.
    defp slow!(ctx, meanwhile) do
      Provider.answer(fn _address, _n ->
        meanwhile.()
        :ok
      end)

      assert perform(ctx.run) == :ok
      Provider.answer(fn _address, _n -> :ok end)
    end

    test "is not taken for the answer about the next email", ctx do
      ctx = queued!(ctx)
      member = Ash.UUID.generate()
      AgentMembershipFixture.register(member, ctx.org, :member)

      slow!(ctx, fn ->
        taken_ago!(ctx.run, 601)
        :ok = perform(ctx.run)
        asked = now(ctx)
        {:ok, :decided} = Decide.decide(Samen.Scope.new(%{id: member, org_id: ctx.org, role: :member}), asked.id, asked.step_seq, "go_on")
        Oban.drain_queue(queue: :automation)
        due!(ctx.run)
        for %{resource: Run, scheduler: scheduler} <- Triggers.scans([AutomationFixture]), do: :ok = scheduler.perform(%Oban.Job{args: %{}})
        Oban.drain_queue(queue: :automation_timers)
        assert %{current_step: "two", state: :waiting} = now(ctx)
      end)

      # the first is known to have arrived, and the second has not left
      assert [{1, :delivered, nil}, {visit, :queued, nil}] = states(ctx.run)
      assert %{current_step: "two", step_seq: ^visit} = now(ctx)
      assert length(sent()) == 1
      assert perform(ctx.run) == :ok
      assert Enum.map(sent(), &elem(&1, 1)) == ["one", "two"]
    end

    test "is stored for a run that was cancelled, which stays cancelled", ctx do
      ctx = queued!(ctx)
      slow!(ctx, fn -> {:ok, %{state: :cancelled}} = Runs.cancel(scope(ctx, :admin), ctx.run.id) end)
      assert states(ctx.run) == [{1, :delivered, nil}]
      assert %{state: :cancelled} = now(ctx)
    end
  end

  # Runs `fun` again when the clock went on to the next second in between, so a test can stand exactly on a limit.
  defp in_one_second(fun) do
    second = System.system_time(:second)
    result = fun.()
    if System.system_time(:second) == second, do: result, else: in_one_second(fun)
  end

  test "the ten minutes and the quarter of an hour are over a second after the limit, not on it", ctx do
    ctx = queued!(ctx)
    Provider.answer(fn _address, _n -> exit(:killed) end)
    catch_exit(perform(ctx.run))
    limit = Samen.Marketing.Campaigns.interrupted_after()

    snoozed =
      in_one_second(fn ->
        [row] = rows(ctx.run)
        Repo.update_all(from(s in StepSend, where: s.id == ^row.id), set: [status: :handed_to_provider, reason: nil])
        taken_ago!(ctx.run, limit)
        perform(ctx.run)
      end)

    assert snoozed == {:snooze, 1}
    taken_ago!(ctx.run, limit + 1)
    assert perform(ctx.run) == :ok
    assert [{1, :failed, :interrupted}] = states(ctx.run)

    # ten that failed at the provider, the last one as long ago as the pause lasts
    [row] = rows(ctx.run)
    org = Ash.UUID.generate()
    ref = %{repo: Repo, rows: from(s in StepSend, where: s.org_id == ^org)}
    template = Map.take(row, [:run_id, :person_id, :step_index, :inserted_at, :updated_at])
    pause = Sending.pause_seconds()

    works = fn seconds ->
      in_one_second(fn ->
        Repo.delete_all(ref.rows)
        at = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)
        for n <- 0..9, do: Repo.insert!(struct(StepSend, Map.merge(template, %{id: Ash.UUID.generate(), org_id: org, visit: 100 + n, status: :failed, reason: :provider_error, taken_at: DateTime.add(at, -n)})))
        Sending.provider_works(ref)
      end)
    end

    assert works.(pause) == :ok
    assert works.(pause - 1) == {:stop, :provider_failing}
  end

  describe "a worker that dies" do
    # After each commit of the way: the claim is the test above.
    test "after the answer was stored leaves the move to the next attempt, and sends nothing again", ctx do
      ctx = queued!(ctx)
      Repo.query!("ALTER TABLE sar_run ADD CONSTRAINT no_move CHECK (sar_step_seq < 2) NOT VALID")
      capture_log(fn -> assert perform(ctx.run) == {:snooze, 300} end)
      assert states(ctx.run) == [{1, :delivered, nil}]
      assert %{current_step: "one"} = now(ctx)

      Repo.query!("ALTER TABLE sar_run DROP CONSTRAINT no_move")
      assert perform(ctx.run) == :ok
      assert %{current_step: "between"} = now(ctx)
      assert length(sent()) == 1
    end

    test "with its job lost is replaced when the run is looked at, once", ctx do
      ctx = queued!(ctx)
      due!(ctx.run)
      jobs = fn -> Repo.aggregate(from(j in Oban.Job, where: j.worker == "Samen.Automation.EmailWorker" and j.state in ["available", "scheduled"]), :count) end
      put(:delivery_provider, nil)
      minute()
      assert jobs.() == 1
      assert states(ctx.run) == [{1, :blocked, :mail_not_configured}]
      assert DateTime.diff(now(ctx).wake_at, DateTime.utc_now()) in 880..901

      due!(ctx.run)
      minute()
      assert jobs.() == 1

      put(:delivery_provider, {Provider, %{}})
      Repo.update_all(from(j in Oban.Job, where: j.worker == "Samen.Automation.EmailWorker"), set: [scheduled_at: DateTime.utc_now(), state: "available"])
      AutomationDrain.all()
      assert length(sent()) == 1
      assert states(ctx.run) == [{1, :delivered, nil}]
    end
  end

  describe "with other emails in the organization" do
    test "a lost job is replaced for the run that lost it", ctx do
      ctx = queued!(ctx)
      # another email at the same move of its run
      other = queued!(ctx, two_emails(), contact!(ctx, "bea@example.test"))
      assert Enum.map(rows(other.run), & &1.visit) == Enum.map(rows(ctx.run), & &1.visit)
      args = %{"org_id" => ctx.org, "run_id" => ctx.run.id, "seq" => 1}
      assert EmailWorker.again(ctx.run.definition, args) == :ok
      [%{id: id}] = rows(ctx.run)
      assert [%{args: %{"send_id" => ^id}}] = Repo.all(from(j in Oban.Job, where: j.worker == "Samen.Automation.EmailWorker"))
    end

    test "the reason of one that cannot go is on that one", ctx do
      ctx = queued!(ctx)
      other = queued!(ctx, two_emails(), contact!(ctx, "bea@example.test"))
      put(:delivery_provider, nil)
      assert perform(ctx.run) == {:snooze, 300}
      assert states(ctx.run) == [{1, :blocked, :mail_not_configured}]
      assert states(other.run) == [{1, :queued, nil}]
    end
  end

  describe "an email that cannot go now" do
    test "does not go when its run is gone", ctx do
      ctx = queued!(ctx)
      [row] = rows(ctx.run)
      Repo.query!("DELETE FROM sar_run WHERE sar_id = $1", [Ecto.UUID.dump!(ctx.run.id)])
      assert EmailWorker.perform(%Oban.Job{args: %{"mount" => "#{OutreachFixture}", "send_id" => row.id, "org_id" => ctx.org}}) == :ok
      assert Repo.get!(StepSend, row.id).status == :skipped
      assert sent() == []
    end

    test "says why, and goes when it can", ctx do
      ctx = queued!(ctx)
      put(Samen.Marketing.Unsubscribe, [])
      assert perform(ctx.run) == {:snooze, 300}
      assert states(ctx.run) == [{1, :blocked, :unsubscribe_not_set_up}]
      put(Samen.Marketing.Unsubscribe, paths: %{OutreachFixture => "/unsubscribe/contact"})
      Provider.answer(fn _address, _n -> {:error, :adapter_unconfigured} end)
      assert perform(ctx.run) == {:snooze, 300}
      assert states(ctx.run) == [{1, :blocked, :mail_not_configured}]
      Provider.answer(fn _address, _n -> {:error, {:throttled, 42}} end)
      assert {:snooze, _seconds} = perform(ctx.run)
      assert states(ctx.run) == [{1, :queued, nil}]
      Provider.answer(fn _address, _n -> :ok end)
      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :delivered, nil}]
    end

    test "waits while the provider fails for everybody", ctx do
      Provider.answer(fn _address, _n -> {:error, :down} end)
      for _ <- 1..10, do: assert(perform(queued!(ctx).run) == :ok)
      Provider.answer(fn _address, _n -> :ok end)
      # an email the provider has now says nothing yet
      being_sent = queued!(ctx)
      [row] = rows(being_sent.run)
      Repo.update_all(from(s in StepSend, where: s.id == ^row.id), set: [status: :handed_to_provider, taken_at: DateTime.utc_now() |> DateTime.add(5) |> DateTime.truncate(:second)])
      waits = queued!(ctx)
      assert perform(waits.run) == {:snooze, 900}
      assert states(waits.run) == [{1, :queued, nil}]
      # the control: another organisation is not held up
      assert perform(queued!(org!()).run) == :ok
    end

    test "does not go when the run was cancelled", ctx do
      ctx = queued!(ctx)
      put(:delivery_provider, nil)
      assert perform(ctx.run) == {:snooze, 300}
      put(:delivery_provider, {Provider, %{}})
      assert {:ok, %{state: :cancelled}} = Runs.cancel(scope(ctx, :admin), ctx.run.id)
      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :skipped, nil}]
      assert sent() == []
    end
  end

  describe "a workflow that is stopped" do
    test "holds the email, and sends it once when it is started again", ctx do
      ctx = queued!(ctx)
      pause = fn status -> ctx.workflow.__struct__ |> Ash.get!(ctx.workflow.id, authorize?: false) |> Ash.Changeset.for_update(:update, %{status: status}, authorize?: false) |> Ash.update!() end
      pause.(:paused)
      assert perform(ctx.run) == :ok
      assert %{state: :waiting, held_at: %DateTime{}} = now(ctx)
      # held: neither a job nor the scan sends it
      assert perform(ctx.run) == :ok
      due!(ctx.run)
      minute()
      assert sent() == [] and states(ctx.run) == [{1, :queued, nil}]

      pause.(:active)
      due!(ctx.run)
      minute()
      assert length(sent()) == 1
      assert %{held_at: nil, current_step: "between"} = now(ctx)
    end

    test "is one whose owner has left", ctx do
      ctx = queued!(ctx)
      AgentMembershipFixture.reset()
      assert perform(ctx.run) == :ok
      assert %{held_at: %DateTime{}} = now(ctx)
      assert sent() == []
    end
  end

  test "the jobs of a workflow that sends emails have a queue of their own, so its emails hold up no other workflow", ctx do
    ctx = queued!(ctx)
    assert %{"v" => 2, "steps" => [%{"key" => "one"} | _]} = ctx.run.definition
    perform(ctx.run)
    due!(now(ctx))
    Provider.answer(fn _address, _n -> {:error, :down} end)
    minute()
    assert %{current_step: "ask"} = now(ctx)

    queues = fn -> Repo.all(from(j in Oban.Job, where: j.worker in ["Samen.Automation.StepWorker", "Samen.Automation.AskWorker"], select: {j.worker, j.queue}, distinct: true)) end
    assert Enum.sort(queues.()) == [{"Samen.Automation.AskWorker", "automation_emails"}, {"Samen.Automation.StepWorker", "automation_emails"}]
    assert EmailWorker.__opts__()[:queue] == :automation_emails

    # the control: a workflow without an email
    plain = workflow!(ctx, [step("w", "wait", %{"mode" => "for", "minutes" => 5}, [{"done", "end"}])], %{name: "Plain"})
    {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: plain.id, org_id: ctx.org, resource_key: resource_key(), record_id: ctx.contact.id})
    AutomationDrain.once()
    assert {"Samen.Automation.StepWorker", "automation_steps"} in queues.()
  end

  describe "the rules on the steps" do
    defp problems(steps, resource \\ resource_key()) do
      case Validate.check(steps, resource) do
        :ok -> []
        {:error, problems} -> for problem <- problems, do: {problem.step, problem.reason}
      end
    end

    defp written(config), do: [%{email("one", "end") | "config" => config}, ask("end", "one")]

    test "an email has a subject and a text, and belongs to a workflow about contacts" do
      assert problems(two_emails()) == []
      assert problems(two_emails(), "SamenCore.Support.AutomationFixture.Target") == [{1, :not_a_contact}, {2, :not_a_contact}, {3, :not_a_contact}]
      assert problems(written(%{"subject" => " ", "text" => "T"})) == [{1, :invalid_subject}]
      assert problems(written(%{"subject" => "S\r\nBcc: x", "text" => "T"})) == [{1, :invalid_subject}]
      assert problems(written(%{"subject" => "S", "text" => ""})) == [{1, :invalid_text}]
      assert problems(written(%{"subject" => String.duplicate("s", 201), "text" => "T"})) == [{1, :subject_too_long}]
      assert problems(written(%{"subject" => "S", "text" => String.duplicate("t", 20_001)})) == [{1, :text_too_long}]
      assert problems(written(%{"subject" => "S"})) == [{1, :invalid_config}]
      assert problems([step("one", "email", %{"subject" => "S", "text" => "T"}, [{"sent", "end"}])]) == [{1, :wrong_outcomes}]
    end

    test "a circle of emails with no wait on it is refused; one with a person or a wait on it is not" do
      circle = [email("one", "two"), email("two", "one"), ask("end", "one")]
      assert {1, :loop_without_wait} in problems(circle)
      assert problems([email("one", "between"), reply_wait("between", "one"), ask("end", "one")]) == []
    end

    test "a wait for a reply needs an app that reads replies" do
      put(Samen.Sequences.ReplyCheck, [])
      assert problems(two_emails()) == [{2, :replies_not_read}]
    end
  end
end
