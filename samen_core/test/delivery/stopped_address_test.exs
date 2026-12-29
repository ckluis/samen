defmodule Samen.Delivery.StoppedAddressTest do
  @moduledoc """
  An address that unsubscribed, complained or does not exist is written to by no record of the organization (`Samen.Delivery.StoppedAddress`).

  Every refusal has a control: the same email to another address, or for another organization, goes to the provider.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import SamenCore.Support.MarketingEmailFixture, only: [create!: 2, email!: 3, subscriber!: 2, template!: 1]

  alias Samen.Auth.{BlindIndex, BlindIndexErasure}
  alias Samen.Delivery.{Deliverability, ProviderEvent, StoppedAddress, Suppression}
  alias Samen.Delivery.StoppedAddress.Worker
  alias Samen.Marketing.{Email, Unsubscribe}
  alias Samen.Scopes.Marketing.SendWorker
  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.{CrmScopeFixture, OutreachFixture, SkeletonKms}
  alias SamenCore.Support.MarketingEmailFixture, as: Fixture
  alias SamenCore.Support.SuppressionFixture, as: Marketing
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    start_supervised!(%{id: Provider, start: {Provider, :start, []}})
    before = Fixture.clear()
    domains = Application.fetch_env!(:samen_core, :host_domains)

    on_exit(fn ->
      Fixture.restore(before)
      Application.put_env(:samen_core, :host_domains, domains)
      Application.delete_env(:samen_core, :kms_adapter)
    end)

    Fixture.configure!(Provider)
    Application.put_env(:samen_core, Unsubscribe, paths: %{Marketing => "/unsubscribe", OutreachFixture => "/unsubscribe/contact"})
    Application.put_env(:samen_core, :host_domains, domains ++ [Marketing, OutreachFixture])
    org = Ash.UUID.generate()
    %{org: org, template: template!(org).id}
  end

  defp claims(org, person, kind \\ :subscriber), do: %{org_id: org, kind: kind, person_id: person.id, send_id: Ash.UUID.generate()}

  defp contact!(org, addresses) do
    create!(CrmScopeFixture.Person, %{org_id: org, full_name: %{first: "Ada", last: "Contact"}, emails: for(address <- addresses, do: %{label: "work", address: address})})
  end

  defp person!(:subscriber, org, address), do: subscriber!(org, address)
  defp person!(:contact, org, address), do: contact!(org, [address])

  # What became of an email to this person: `:sent`, or the reason it was refused for.
  defp mail(org, person, template) do
    {send, args} = email!(org, person, template)
    before = length(Provider.sent())
    SendWorker.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 20})
    send = Repo.reload!(send)

    case length(Provider.sent()) - before do
      1 -> :sent
      0 -> {send.status, send.reason}
    end
  end

  defp to_contact(org, contact, address) do
    Email.hand_over_to(OutreachFixture, claims(org, contact, :contact), address, %{subject: "S", text_body: "T", html_body: nil})
  end

  defp rows(org), do: Repo.all(from(s in StoppedAddress, where: s.org_id == ^org, select: {s.person_id, s.fingerprint}))
  defp jobs(org), do: Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(Worker) and fragment("?->>'org_id' = ?", j.args, ^org)))
  defp outage(adapter \\ SkeletonKms), do: Application.put_env(:samen_core, :kms_adapter, adapter)
  defp details(person), do: Repo.all(from(e in Samen.AuditEvent, where: e.subject_id == ^person.id, order_by: e.id, select: e.detail))

  describe "an unsubscribe" do
    test "holds for the same address on another record, however it is written, and for no other address or organization", ctx do
      person = subscriber!(ctx.org, "Ada@example.test")
      assert mail(ctx.org, person, ctx.template) == :sent
      assert Unsubscribe.confirm(Marketing, claims(ctx.org, person)) == :ok

      twin = subscriber!(ctx.org, " ada@EXAMPLE.test ")
      assert mail(ctx.org, twin, ctx.template) == {:suppressed, :suppression_list}

      assert mail(ctx.org, subscriber!(ctx.org, "bea@example.test"), ctx.template) == :sent
      other = Ash.UUID.generate()
      assert mail(other, subscriber!(other, "ada@example.test"), template!(other).id) == :sent
    end

    test "of a contact stops each of its addresses, for contacts and subscribers alike", ctx do
      contact = contact!(ctx.org, ["one@example.test", "two@example.test"])
      assert Unsubscribe.confirm(OutreachFixture, claims(ctx.org, contact, :contact)) == :ok

      assert to_contact(ctx.org, contact!(ctx.org, ["two@example.test"]), "two@example.test") == {:error, :suppressed}
      assert mail(ctx.org, subscriber!(ctx.org, "one@example.test"), ctx.template) == {:suppressed, :suppression_list}
      assert {:ok, %{provider_message_id: _}} = to_contact(ctx.org, contact!(ctx.org, ["three@example.test"]), "three@example.test")
    end

    test "stores no address and no hash another purpose or another organization has", ctx do
      other = Ash.UUID.generate()
      people = for org <- [ctx.org, other], do: subscriber!(org, "ada@example.test")
      for {org, person} <- Enum.zip([ctx.org, other], people), do: Unsubscribe.confirm(Marketing, claims(org, person))

      assert [{_, one}] = rows(ctx.org)
      assert [{_, two}] = rows(other)
      {:ok, sign_in} = BlindIndex.compute("ada@example.test")
      plain = Base.encode16(:crypto.hash(:sha256, "ada@example.test"))
      assert length(Enum.uniq([one, two, sign_in, plain])) == 4
      assert Regex.match?(~r/\A[0-9A-F]{64}\z/, one)
      assert %{rows: [[stored]]} = Repo.query!("SELECT to_jsonb(s)::text FROM dlv_stopped_address s WHERE dlv_org_id = $1", [Ecto.UUID.dump!(ctx.org)])
      refute stored =~ "example"
    end

    test "is made under a key of its own: no two purposes share one, and none has the key of the sign-in index" do
      {:ok, one} = BlindIndex.derived_key("one")
      assert {:ok, ^one} = BlindIndex.derived_key("one")
      {:ok, two} = BlindIndex.derived_key("two")
      {:ok, system} = Samen.Kms.adapter().unwrap(BlindIndex.bidx_subject())
      assert length(Enum.uniq([one, two, system])) == 3
    end

    test "twice changes nothing", ctx do
      person = subscriber!(ctx.org, "ada@example.test")
      assert Unsubscribe.confirm(Marketing, claims(ctx.org, person)) == :ok
      stopped = rows(ctx.org)
      assert [_] = stopped
      assert Unsubscribe.confirm(Marketing, claims(ctx.org, person)) == :ok
      assert rows(ctx.org) == stopped
      assert jobs(ctx.org) == []
    end

    test "of a person whose data was erased has no address to stop", ctx do
      person = subscriber!(ctx.org, "ada@example.test")
      Repo.query!("UPDATE pii_vault SET state = 'shredded' WHERE subject_id = $1", [person.id])
      assert Unsubscribe.confirm(Marketing, claims(ctx.org, person)) == :ok
      assert {rows(ctx.org), jobs(ctx.org)} == {[], []}
    end
  end

  describe "an address that cannot be read" do
    # each name in full, so that a search for it finds it
    for {name, kind, domain} <- [
          {"leaves the subscriber unsubscribed, and says the address is missing until a job stopped it", :subscriber, Marketing},
          {"leaves the contact unsubscribed, and says the address is missing until a job stopped it", :contact, OutreachFixture}
        ] do
      test name, ctx do
        person = person!(unquote(kind), ctx.org, "ada@example.test")
        twin = subscriber!(ctx.org, "ada@example.test")
        outage()

        log = capture_log(fn -> assert Unsubscribe.confirm(unquote(domain), claims(ctx.org, person, unquote(kind))) == :ok end)
        assert log =~ "stopped_address" and not (log =~ "ada@")
        assert rows(ctx.org) == [{person.id, nil}]
        assert StoppedAddress.unfinished(Repo, ctx.org) == 1
        assert [unsubscribed] = details(person) |> Enum.filter(&(&1 =~ "unsubscribed"))
        assert String.ends_with?(unsubscribed, " address=unfinished")

        # an attempt that cannot read it either fails as a job, and the row stays
        assert [%{args: args, queue: "maintenance"}] = jobs(ctx.org)
        capture_log(fn -> assert Worker.perform(%Oban.Job{args: args}) == {:error, :unavailable} end)
        assert StoppedAddress.unfinished(Repo, ctx.org) == 1

        Application.delete_env(:samen_core, :kms_adapter)
        # without the domains in the registry: the job knows the scope the email came from
        domains = Application.fetch_env!(:samen_core, :host_domains)
        Application.put_env(:samen_core, :host_domains, [])
        assert Worker.perform(%Oban.Job{args: args}) == :ok
        Application.put_env(:samen_core, :host_domains, domains)
        assert [{_, <<_::binary>>}] = rows(ctx.org)
        assert StoppedAddress.unfinished(Repo, ctx.org) == 0
        assert "delivery.stopped_address recorded" in details(person)
        assert mail(ctx.org, twin, ctx.template) == {:suppressed, :suppression_list}
      end
    end

    test "is not written to while nobody can say whether it is stopped", ctx do
      defmodule DownRepo do
        def exists?(_query), do: raise(DBConnection.ConnectionError, "down")
      end

      log = capture_log(fn -> assert StoppedAddress.stopped?(DownRepo, ctx.org, "ada@example.test") == {:error, :unavailable} end)
      assert log =~ "stopped_address_read"

      person = subscriber!(ctx.org, "ada@example.test")
      outage()
      capture_log(fn -> assert Email.hand_over_to(Marketing, claims(ctx.org, person), "ada@example.test", %{subject: "S", text_body: "T", html_body: nil}) == :unreadable end)
      assert Provider.sent() == []
    end
  end

  describe "what the provider reports" do
    defp event(kind, bounce) do
      %ProviderEvent{provider: :fake, event_id: Ash.UUID.generate(), kind: kind, provider_message_id: "m", occurred_at: DateTime.utc_now(), payload: %{}, bounce: bounce}
    end

    defp report(event, org, person) do
      lookup = fn "m" -> {:ok, %{send_id: Ash.UUID.generate(), org_id: org, subscriber_id: person.id}} end
      Deliverability.handle_event(event, repo: Repo, receipt_lookup: lookup)
    end

    test "a complaint and a permanent bounce stop the address, another bounce only the record", ctx do
      for {kind, bounce, stops?} <- [{:complaint, nil, true}, {:bounce, :hard, true}, {:bounce, :soft, false}, {:bounce, nil, false}] do
        address = "#{kind}-#{bounce}@example.test"
        person = subscriber!(ctx.org, address)
        assert report(event(kind, bounce), ctx.org, person) == :ok
        assert Suppression.suppressed?(Repo, ctx.org, person.id)
        assert {kind, bounce, StoppedAddress.stopped?(Repo, ctx.org, address)} == {kind, bounce, {:ok, stops?}}
      end
    end

    test "the stored event says it: a permanent bounce stops the address, any other value does not", ctx do
      for {bounce, stops?} <- [{"hard", true}, {"soft", false}, {"other", false}, {nil, false}] do
        address = "stored-#{bounce}@example.test"
        person = subscriber!(ctx.org, address)
        payload = Map.reject(%{"provider_message_id" => "m", "bounce" => bounce}, fn {_key, value} -> value == nil end)
        stored = %Samen.Webhook.Event{provider: "fake", domain: "delivery", kind: "bounce", event_id: Ash.UUID.generate(), occurred_at: DateTime.utc_now(), payload: payload}
        lookup = fn "m" -> {:ok, %{send_id: Ash.UUID.generate(), org_id: ctx.org, subscriber_id: person.id}} end

        assert Samen.Delivery.WebhookDispatch.dispatch(stored, repo: Repo, receipt_lookup: lookup) == :ok
        assert {bounce, StoppedAddress.stopped?(Repo, ctx.org, address)} == {bounce, {:ok, stops?}}
      end
    end

    test "an event whose first attempt ended before the lists were written is finished by the next", ctx do
      person = subscriber!(ctx.org, "ada@example.test")
      event = event(:complaint, nil)
      assert report(event, ctx.org, person) == :ok
      Suppression.lift(Repo, ctx.org, person.id)
      assert report(event, ctx.org, person) == :ok
      assert Suppression.suppressed?(Repo, ctx.org, person.id)
      assert StoppedAddress.stopped?(Repo, ctx.org, "ada@example.test") == {:ok, true}
    end

    test "about a user of the app, who is on no such record, stops nothing", ctx do
      assert report(event(:complaint, nil), ctx.org, %{id: Ash.UUID.generate()}) == :ok
      assert {rows(ctx.org), jobs(ctx.org)} == {[], []}
    end
  end

  describe "an address is written to again" do
    setup ctx do
      person = subscriber!(ctx.org, "ada@example.test")
      twin = subscriber!(ctx.org, "ada@example.test")
      other = subscriber!(ctx.org, "bea@example.test")
      for person <- [person, other], do: Unsubscribe.confirm(Marketing, claims(ctx.org, person))
      %{person: person, twin: twin}
    end

    defp stopped(ctx), do: for(name <- ["ada", "bea"], {:ok, true} == StoppedAddress.stopped?(Repo, ctx.org, name <> "@example.test"), do: name)

    test "after its holder opted in, and an edit or a new record is no such thing", ctx do
      create!(Marketing.Subscriber, %{org_id: ctx.org, email: "ada@example.test", consent_at: DateTime.utc_now()})
      assert stopped(ctx) == ["ada", "bea"]
      assert mail(ctx.org, ctx.twin, ctx.template) == {:suppressed, :suppression_list}
      assert StoppedAddress.opted_in(Repo, Ash.UUID.generate(), "ada@example.test") == {:ok, 0}
      assert StoppedAddress.opted_in(Repo, ctx.org, "ADA@example.test") == {:ok, 1}
      assert stopped(ctx) == ["bea"]
      assert mail(ctx.org, ctx.twin, ctx.template) == :sent
    end

    test "not when the key cannot be read", ctx do
      outage()
      capture_log(fn -> assert StoppedAddress.opted_in(Repo, ctx.org, "ada@example.test") == {:error, :unavailable} end)
      Application.delete_env(:samen_core, :kms_adapter)
      assert stopped(ctx) == ["ada", "bea"]
    end

    test "after an operator lifted the suppression of the person it came from", ctx do
      Suppression.lift(Repo, ctx.org, ctx.twin.id)
      assert stopped(ctx) == ["ada", "bea"]
      Suppression.lift(Repo, Ash.UUID.generate(), ctx.person.id)
      assert stopped(ctx) == ["ada", "bea"]
      Suppression.lift(Repo, ctx.org, ctx.person.id)
      assert stopped(ctx) == ["bea"]
    end

    test "after that person was erased", ctx do
      {:ok, %{specs: specs}} = BlindIndexErasure.plan(resources: [Marketing.Subscriber])
      assert [%{"resource" => "Delivery.StoppedAddress", "rows_tombstoned" => 1}, _] = BlindIndexErasure.erase_subject(ctx.person.id, Repo, bidx_specs: specs)
      assert stopped(ctx) == ["bea"]
      assert [%{"rows_tombstoned" => 0}, _] = BlindIndexErasure.erase_subject(ctx.person.id, Repo, bidx_specs: specs)
    end
  end

  test "a database without the table erases, and a lost key is not replaced while an address is stopped", ctx do
    resources = [resources: [Marketing.Subscriber]]
    assert BlindIndex.indexed_values(resources) == :none
    person = subscriber!(ctx.org, "ada@example.test")
    # a row that only says the address is missing holds nothing made with the key
    Repo.insert!(%StoppedAddress{org_id: ctx.org, person_id: person.id})
    assert BlindIndex.indexed_values(resources) == :none
    Unsubscribe.confirm(Marketing, claims(ctx.org, person))
    assert BlindIndex.indexed_values(resources) == :values

    Repo.query!("DROP TABLE dlv_stopped_address")
    assert BlindIndex.indexed_values(resources) == :none
    {:ok, %{specs: specs}} = BlindIndexErasure.plan(resources)
    assert [%{"rows_tombstoned" => 0}, _] = BlindIndexErasure.erase_subject(person.id, Repo, bidx_specs: specs)
  end

  test "an app that writes to nobody keeps no list, and does without the table", ctx do
    person = %{id: Ash.UUID.generate()}
    Repo.insert!(%StoppedAddress{org_id: ctx.org, person_id: person.id})
    # CONTROL: with a scope that writes to people it is counted
    assert StoppedAddress.unfinished(Repo, ctx.org) == 1

    Application.put_env(:samen_core, :host_domains, [Samen.AI.Domain])
    Repo.query!("DROP TABLE dlv_stopped_address")
    assert StoppedAddress.unfinished(Repo, ctx.org) == 0
    assert StoppedAddress.backfill() == %{recorded: 0, without_address: 0, unfinished: 0}
    assert report(event(:complaint, nil), ctx.org, person) == :ok
    assert Suppression.suppressed?(Repo, ctx.org, person.id)
    assert Suppression.lift(Repo, ctx.org, person.id) == :ok
    refute Suppression.suppressed?(Repo, ctx.org, person.id)
  end

  describe "the backfill" do
    test "stops the addresses of those who unsubscribed or complained before, and tries the missing ones again", ctx do
      [left, complained, bounced, added, off] = for name <- ~w(left complained bounced added off), do: subscriber!(ctx.org, "#{name}@example.test")

      for {person, reason, active} <- [{left, :unsubscribed, true}, {complained, :complained, true}, {bounced, :bounced, true}, {added, :admin_added, true}, {off, :unsubscribed, false}],
          do: create!(Marketing.Suppression, %{org_id: ctx.org, subscriber_id: person.id, reason: reason, active: active, suppressed_at: DateTime.utc_now()})

      contact = contact!(ctx.org, ["contact@example.test", "second@example.test"])
      Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: contact.id, reason: "manual"})
      gone = contact!(ctx.org, ["gone@example.test"])
      Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: gone.id, reason: "bounce"})
      user = Ash.UUID.generate()
      Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: user, reason: "complaint"})
      missing = subscriber!(ctx.org, "missing@example.test")
      Repo.insert!(%StoppedAddress{org_id: ctx.org, person_id: missing.id})

      assert StoppedAddress.backfill() == %{recorded: 4, without_address: 1, unfinished: 0}

      names = ~w(left complained bounced added off contact second gone missing)
      stopped = for name <- names, {:ok, true} == StoppedAddress.stopped?(Repo, ctx.org, name <> "@example.test"), do: name
      assert stopped == ~w(left complained contact second missing)
      assert StoppedAddress.unfinished(Repo, ctx.org) == 0

      again = rows(ctx.org)
      assert %{unfinished: 0} = StoppedAddress.backfill()
      assert Enum.sort(rows(ctx.org)) == Enum.sort(again)
    end

    test "reads every page of a list, and each person once", ctx do
      now = DateTime.utc_now()
      people = for _ <- 1..501, do: %{org_id: ctx.org, subscriber_id: Ash.UUID.generate(), reason: "manual", inserted_at: now}
      {501, _} = Repo.insert_all(Suppression, people)
      assert StoppedAddress.backfill() == %{recorded: 0, without_address: 501, unfinished: 0}
    end

    test "counts a person whose address cannot be read, and leaves a job", ctx do
      person = subscriber!(ctx.org, "ada@example.test")
      Suppression.suppress(Repo, %{org_id: ctx.org, subscriber_id: person.id, reason: "complaint"})
      outage()
      capture_log(fn -> assert StoppedAddress.backfill() == %{recorded: 0, without_address: 0, unfinished: 1} end)
      assert [_job] = jobs(ctx.org)
      assert rows(ctx.org) == [{person.id, nil}]
    end
  end
end
