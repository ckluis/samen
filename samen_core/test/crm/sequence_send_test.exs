defmodule Samen.Crm.SequenceSendTest do
  @moduledoc """
  What stands between an email of a workflow and the contact it is for (`Samen.Scopes.Outreach`): a reply in the mailbox, the suppression list,
  the contact's address and the mail provider. Then what the tables of the scope show, and to whom. The run that the emails
  belong to is the matter of `Samen.Automation.EmailsTest`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import SamenCore.Support.EmailRunFixture

  require Ash.Query

  alias Samen.Delivery.{Deliverability, ProviderEvent, Suppression}
  alias Samen.Marketing.Unsubscribe
  alias Samen.Sequences.{MailboxReplyCheck, Mount, ReceiptLookup, Sending}
  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.{MailboxFixture, OutreachFixture}
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence, StepSend}
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    setup!()
    {:ok, org!()}
  end

  defp put(key, value), do: Application.put_env(:samen_core, key, value)

  # A run whose first email waits for its worker, which the test is.
  defp queued!(ctx, contact \\ nil, steps \\ two_emails()) do
    contact = contact || contact!(ctx)
    workflow = workflow!(ctx, steps)
    run = start!(workflow, contact)
    Repo.query!("DELETE FROM oban_jobs WHERE worker = 'Samen.Automation.EmailWorker'")
    Map.merge(ctx, %{contact: contact, workflow: workflow, run: run})
  end

  # What the release before left: a sequence of its own and a contact in it.
  defp enrollment!(ctx, status \\ "completed") do
    [sequence, id] = [create!(Sequence, %{org_id: ctx.org, name: "Old", status: :active}), Ash.UUID.generate()]

    Repo.query!(
      "INSERT INTO soe_enrollment (soe_id, soe_org_id, soe_sequence_id, soe_person_id, soe_status, soe_enrolled_at, soe_inserted_at, soe_updated_at) VALUES ($1, $2, $3, $4, $5, now(), now(), now())",
      Enum.map([id, ctx.org, sequence.id, contact!(ctx).id], &Ecto.UUID.dump!/1) ++ [status]
    )

    Ash.get!(Enrollment, id, authorize?: false)
  end

  defp message!(ctx, person_id, attrs) do
    base = %{org_id: ctx.org, direction: :inbound, external_id: "msg-#{Ash.UUID.generate()}", subject_key: "crm.person", subject_id: person_id, occurred_at: DateTime.utc_now()}
    text = %{subject: "Re: intro", body: "Yes", counterparty_address: "ada@example.test"}
    create!(MailboxFixture.MailMessage, base |> Map.merge(text) |> Map.merge(attrs) |> Map.update!(:occurred_at, &DateTime.truncate(&1, :second)))
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds)

  test "an email that was blocked because Outreach was off leaves once when its run is looked at again", ctx do
    ctx = queued!(ctx)
    Repo.update_all(StepSend, set: [status: :blocked, reason: :suite_off])
    assert states(ctx.run) == [{1, :blocked, :suite_off}]

    for _ <- 1..2, do: assert(perform(ctx.run) == :ok)
    assert states(ctx.run) == [{1, :delivered, nil}]
    assert length(sent()) == 1
  end

  describe "a mail provider that is not set up" do
    test "blocks the email with the reason in any build but a test one, and it is never called delivered", ctx do
      ctx = queued!(ctx)
      Application.delete_env(:samen_core, :delivery_provider)
      assert perform(ctx.run) == {:snooze, 300}
      assert states(ctx.run) == [{1, :blocked, :mail_not_configured}]
      assert %{current_step: "one", state: :waiting} = run!(ctx.workflow)

      # CONTROL: a test build has a place of its own for emails
      put(:delivery_env, :test)
      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :delivered, nil}]
    end

    test "nor is one that cannot carry the header to unsubscribe, and an Outreach scope without contact: has nobody to send to", ctx do
      {:ok, mount} = Mount.fetch(OutreachFixture)
      assert {:ok, %{}} = Sending.ready(mount, ctx.org)
      assert Sending.ready(%{mount | contact: nil}, ctx.org) == {:stop, :no_contact_resource}
      put(:delivery_provider, {Samen.Test.RecordingMailProvider, %{notify: self()}})
      assert Sending.ready(mount, ctx.org) == {:stop, :provider_without_headers}
    end
  end

  test "the text body is the step's text as written; the HTML body is that text escaped, in paragraphs with line breaks", ctx do
    text = "Hi <b>there</b> & welcome\nsecond line\n\n<script>alert(1)</script>"
    step = email("one", "end", "S <1>") |> put_in(["config", "text"], text)
    ctx = queued!(ctx, nil, [step, ask("end", "one")])
    assert perform(ctx.run) == :ok

    assert [{"ada@example.test", content}] = Provider.sent()
    assert content.subject == "S <1>"
    # the link to unsubscribe comes after the text
    assert ["", after_text] = String.split(content.text_body, text)
    assert after_text =~ ~r{\A\n\n--\nUnsubscribe: https://app\.example\.test/unsubscribe/contact/\S+\n\z}
    assert String.starts_with?(content.html_body, "<p>Hi &lt;b&gt;there&lt;/b&gt; &amp; welcome<br>second line</p><p>&lt;script&gt;alert(1)&lt;/script&gt;</p><p style=")
  end

  describe "the contact" do
    test "is not mailed when the suppression list names them, also in an app that names no check of its own", ctx do
      assert Application.get_env(:samen_core, Samen.Delivery.Chokepoint) == nil
      ctx = queued!(ctx)
      {:ok, _} = Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: ctx.contact.id, reason: "bounce"})
      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :suppressed, :suppression_list}]
      assert sent() == []
      # CONTROL
      assert perform(queued!(ctx).run) == :ok
      assert length(sent()) == 1
    end

    test "who is gone is not mailed", ctx do
      ctx = queued!(ctx)
      Repo.query!("DELETE FROM scp_person WHERE scp_id = $1", [Ecto.UUID.dump!(ctx.contact.id)])
      assert perform(ctx.run) == :ok
      assert states(ctx.run) == [{1, :suppressed, :contact_removed}]
      assert sent() == []
    end

    test "whose address cannot be read now is mailed when it can", ctx do
      ctx = queued!(ctx)
      Samen.Kms.FileBacked.simulate_outage(true)
      on_exit(fn -> Samen.Kms.FileBacked.simulate_outage(false) end)
      capture_log(fn -> assert {:snooze, _seconds} = perform(ctx.run) end)
      Samen.Kms.FileBacked.simulate_outage(false)
      assert {states(ctx.run), sent()} == {[{1, :queued, nil}], []}
      assert perform(ctx.run) == :ok
      assert length(sent()) == 1
    end

    test "who unsubscribes is put on the list, once, and nobody else is", ctx do
      ctx = queued!(ctx)
      claims = %{org_id: ctx.org, kind: :contact, person_id: ctx.contact.id, send_id: hd(rows(ctx.run)).id}
      for _ <- 1..2, do: assert(Unsubscribe.confirm(OutreachFixture, claims) == :ok)
      details = Repo.query!("SELECT aud_detail FROM aud_event WHERE aud_subject_id = $1 AND aud_detail LIKE 'outreach.%'", [ctx.contact.id]).rows
      assert details == [["outreach.unsubscribed send=#{claims.send_id}"]]
      assert Suppression.suppressed?(Repo, ctx.org, ctx.contact.id)
      refute Suppression.suppressed?(Repo, Ash.UUID.generate(), ctx.contact.id)

      assert perform(ctx.run) == :ok
      assert sent() == []

      # the address is stopped with them, on whichever record it is
      again = queued!(ctx)
      assert perform(again.run) == :ok
      assert {[{1, :suppressed, _}], []} = {states(again.run), sent()}
      # CONTROL: a neighbour with an address of their own
      assert perform(queued!(ctx, contact!(ctx, "bea@example.test")).run) == :ok
      assert [{"bea@example.test", _}] = Provider.sent()
    end

    test "is not told that they unsubscribed when it could not be written whole", ctx do
      ctx = queued!(ctx)
      claims = %{org_id: ctx.org, kind: :contact, person_id: ctx.contact.id, send_id: hd(rows(ctx.run)).id}
      Repo.query!("ALTER TABLE aud_event ADD CONSTRAINT no_unsubscribe CHECK (aud_detail NOT LIKE 'outreach.%') NOT VALID")
      capture_log(fn -> assert Unsubscribe.confirm(OutreachFixture, claims) == {:error, :unavailable} end)
      refute Suppression.suppressed?(Repo, ctx.org, ctx.contact.id)
      # CONTROL
      Repo.query!("ALTER TABLE aud_event DROP CONSTRAINT no_unsubscribe")
      assert Unsubscribe.confirm(OutreachFixture, claims) == :ok
      assert Suppression.suppressed?(Repo, ctx.org, ctx.contact.id)
    end
  end

  # What a mailbox says about a contact, asked as a run asks: since the run began (the floor), or since it went on because of a reply (the cutoff).
  describe "a reply in the mailbox" do
    defp replied?(ctx, person_id, cutoff, floor \\ nil), do: MailboxReplyCheck.replied_since?(ctx.org, person_id, cutoff, floor || cutoff)

    test "counts for the contact it is anchored to; one of another contact does not", ctx do
      [person, other] = [contact!(ctx).id, contact!(ctx).id]
      message!(ctx, person, %{})
      assert replied?(ctx, person, ago(60))
      refute replied?(ctx, other, ago(60))
    end

    test "CROSS-ORG: a reply recorded for the SAME person_id under a DIFFERENT org does not count in this one", ctx do
      person = contact!(ctx).id
      elsewhere = org!()
      message!(elsewhere, person, %{})
      refute replied?(ctx, person, ago(60))
      assert replied?(elsewhere, person, ago(60))
    end

    test "an OUTBOUND message on the SAME anchor does not count", ctx do
      person = contact!(ctx).id
      message!(ctx, person, %{direction: :outbound})
      refute replied?(ctx, person, ago(60))
      message!(ctx, person, %{})
      assert replied?(ctx, person, ago(60))
    end

    test "an INBOUND message under a DIFFERENT subject_key does not count", ctx do
      person = contact!(ctx).id
      message!(ctx, person, %{subject_key: "crm.opportunity"})
      refute replied?(ctx, person, ago(60))
      message!(ctx, person, %{})
      assert replied?(ctx, person, ago(60))
    end

    test "delayed sync: a reply that is synced after the cutoff counts, though it was sent before it", ctx do
      person = contact!(ctx).id
      cutoff = ago(1)
      reply = message!(ctx, person, %{occurred_at: ago(3600)})
      assert DateTime.compare(reply.occurred_at, cutoff) == :lt
      assert replied?(ctx, person, cutoff, ago(7200))
    end

    test "a provider clock ahead of ours does not make a reply count again after the cutoff", ctx do
      person = contact!(ctx).id
      reply = message!(ctx, person, %{occurred_at: ago(-3600)})
      refute replied?(ctx, person, DateTime.add(reply.ingested_at, 1), ago(7200))
      assert replied?(ctx, person, ago(60), ago(7200))
    end

    test "same second: at the instant it was ingested it counts, and a microsecond later it does not", ctx do
      person = contact!(ctx).id
      reply = message!(ctx, person, %{})
      assert replied?(ctx, person, reply.ingested_at, ago(60))
      refute replied?(ctx, person, DateTime.add(reply.ingested_at, 1, :microsecond), ago(60))
    end

    test "a first sync that brings mail sent before the run began does not count; mail of the run's own second does", ctx do
      person = contact!(ctx).id
      began = DateTime.utc_now()
      message!(ctx, person, %{occurred_at: ago(30 * 86_400)})
      refute replied?(ctx, person, ago(60), began)
      message!(ctx, person, %{occurred_at: began})
      assert replied?(ctx, person, ago(60), began)
    end

    test "while Mailbox is off, a reply that was stored still stops the next email to its sender", ctx do
      ctx = queued!(ctx)
      reply!(ctx, ctx.contact)
      SamenCore.Support.SuiteSwitch.off!([:mailbox])
      assert perform(ctx.run) == :ok
      assert sent() == []
      assert states(ctx.run) == [{1, :skipped, nil}]
    end
  end

  describe "a bounce" do
    defp bounce!(message_id) do
      event = %ProviderEvent{
        provider: :postmark,
        event_id: "evt-bounce-#{System.unique_integer([:positive])}",
        kind: :bounce,
        provider_message_id: message_id,
        occurred_at: DateTime.utc_now(),
        payload: %{"MessageID" => message_id, "Type" => "HardBounce"}
      }
      :ok = Deliverability.handle_event(event, repo: Repo, receipt_lookup: ReceiptLookup.build(StepSend, Enrollment))
    end

    test "of an email of a run puts its contact on the list, and the next email of the run is refused", ctx do
      ctx = queued!(ctx)
      assert perform(ctx.run) == :ok
      [%{provider_message_id: message_id}] = rows(ctx.run)
      bounce!(message_id)
      assert Suppression.suppressed?(Repo, ctx.org, ctx.contact.id)
      refute Suppression.suppressed?(Repo, org!().org, ctx.contact.id)

      due!(run!(ctx.workflow))
      minute()
      assert states(ctx.run) == [{1, :delivered, nil}, {3, :suppressed, :suppression_list}]
      assert length(sent()) == 1
    end

    test "of an email of an enrollment puts the enrollment's contact on the list; one that nothing here sent puts nobody", ctx do
      enrollment = enrollment!(ctx)
      Repo.query!(
        "INSERT INTO sso_step_send (sso_id, sso_org_id, sso_enrollment_id, sso_step_index, sso_status, sso_provider_message_id, sso_inserted_at, sso_updated_at) VALUES ($1, $2, $3, 0, 'delivered', 'old-1', now(), now())",
        Enum.map([Ash.UUID.generate(), ctx.org, enrollment.id], &Ecto.UUID.dump!/1)
      )

      lookup = ReceiptLookup.build(StepSend, Enrollment)
      assert lookup.("old-2") == :not_found
      assert {:ok, %{org_id: org, subscriber_id: person}} = lookup.("old-1")
      assert {org, person} == {ctx.org, enrollment.person_id}
      bounce!("old-1")
      assert Suppression.suppressed?(Repo, ctx.org, enrollment.person_id)
    end
  end

  describe "the tables" do
    test "CROSS-ORG: Sequence/Enrollment/StepSend rows are invisible to a different org's tenant read", ctx do
      run = queued!(ctx).run
      enrollment = enrollment!(ctx)
      elsewhere = org!()

      for {resource, id} <- [{Sequence, enrollment.sequence_id}, {Enrollment, enrollment.id}, {StepSend, hd(rows(run)).id}] do
        query = Ash.Query.filter(resource, id == ^id)
        assert Ash.read!(query, scope: scope(elsewhere, :admin)) == []
        assert [_] = Ash.read!(query, scope: scope(ctx, :viewer))
      end
    end

    test "enrollments are history: no action makes or changes one, and only an admin removes it", ctx do
      assert Enrollment |> Ash.Resource.Info.actions() |> Enum.map(&{&1.type, &1.name}) |> Enum.sort() == [destroy: :destroy, read: :read]
      enrollment = enrollment!(ctx)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(enrollment, scope: scope(ctx, :member))
      assert Ash.destroy(enrollment, scope: scope(ctx, :admin)) == :ok
    end

    test "a tenant actor of ANY role cannot queue an email; the engine can", ctx do
      attrs = %{org_id: ctx.org, run_id: Ash.UUID.generate(), visit: 1, person_id: contact!(ctx).id, step_index: 0}
      for role <- [:viewer, :member, :admin, :owner], do: assert({:error, %Ash.Error.Forbidden{}} = StepSend |> Ash.Changeset.for_create(:queue_of_run, attrs, scope: scope(ctx, role)) |> Ash.create())
      assert %{status: :queued} = create!(StepSend, :queue_of_run, attrs)
    end
  end
end
