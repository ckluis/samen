defmodule Samen.Marketing.UnsubscribeTest do
  @moduledoc """
  The link to unsubscribe is signed and names one person of one organization. Confirming it writes the state of the subscriber, the
  withdrawal in the consent ledger and the entry on the suppression list together, once.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import SamenCore.Support.MarketingEmailFixture, only: [create!: 2, subscriber!: 3]

  alias Samen.Marketing.{Consent, Email, Unsubscribe}
  alias Samen.Test.RecordingMailProvider
  alias SamenCore.Support.MarketingEmailFixture, as: Fixture
  alias SamenCore.Support.SuppressionFixture, as: Marketing
  alias SamenCore.Support.SuppressionFixture.{ConsentEvent, Subscriber, Suppression}
  alias SamenCore.TestRepo, as: Repo

  setup do
    Samen.TestSandbox.shared!(Repo)
    before = Fixture.clear()
    on_exit(fn -> Fixture.restore(before) end)
    Fixture.configure!(RecordingMailProvider)
    org = Ash.UUID.generate()
    person = subscriber!(org, "p@example.test", %{consent_at: DateTime.utc_now()})
    %{org: org, person: person, claims: %{org_id: org, kind: :subscriber, person_id: person.id, send_id: Ash.UUID.generate()}}
  end

  defp token(claims) do
    {:ok, link} = Unsubscribe.link(Marketing, claims)
    String.replace_prefix(link, Fixture.base() <> "/", "")
  end

  defp state(ctx) do
    {:ok, consent} = Consent.state_result(ConsentEvent, ctx.org, ctx.person.id)
    entries = Repo.all(from(l in Suppression, where: l.subscriber_id == ^ctx.person.id, select: {l.org_id, l.reason, l.active}))
    withdrawals = Repo.aggregate(from(e in ConsentEvent, where: e.subscriber_id == ^ctx.person.id and e.event == ^:withdrawn), :count)
    {Repo.get!(Subscriber, ctx.person.id).status, consent, withdrawals, entries}
  end

  describe "the link" do
    test "names the ids it was made for, and holds no address", ctx do
      token = token(ctx.claims)
      assert Unsubscribe.verify(Marketing, token) == {:ok, ctx.claims}
      refute Base.url_decode64!(token, padding: false) =~ "example"
    end

    test "that was changed anywhere, cut, or made for another Marketing domain is none", ctx do
      token = token(ctx.claims)
      bytes = Base.url_decode64!(token, padding: false)

      for position <- 0..(byte_size(bytes) - 1) do
        changed = bytes |> :binary.bin_to_list() |> List.update_at(position, &Bitwise.bxor(&1, 1)) |> :binary.list_to_bin() |> Base.url_encode64(padding: false)
        assert {position, {:error, :invalid_link}} == {position, Unsubscribe.verify(Marketing, changed)}
      end

      for wrong <- [String.slice(token, 0..-2//1), token <> "A", "", String.duplicate("*", 108), nil, %{}, 1] do
        assert Unsubscribe.verify(Marketing, wrong) == {:error, :invalid_link}
      end

      assert Unsubscribe.verify(Some.Other.Marketing, token) == {:error, :invalid_link}
      # CONTROL
      assert {:ok, _} = Unsubscribe.verify(Marketing, token)
    end

    test "needs an https address of the app and the path of this Marketing domain", ctx do
      assert Unsubscribe.base(Marketing) == {:ok, Fixture.base()}
      assert Unsubscribe.base(Some.Other.Marketing) == {:error, :unsubscribe_not_set_up}

      for {base_url, works?} <- [
            {"https://app.example.test", true},
            {"http://localhost:4000", true},
            {"http://app.example.test", false},
            {"app.example.test", false},
            {"https://", false},
            {"", false},
            {nil, false}
          ] do
        Application.put_env(:samen_core, Samen.Delivery.AuthMailer, base_url: base_url)
        assert {base_url, match?({:ok, _}, Unsubscribe.link(Marketing, ctx.claims))} == {base_url, works?}
      end
    end

    test "is not made and not judged while the key store does not answer", ctx do
      token = token(ctx.claims)
      on_exit(fn -> Application.delete_env(:samen_core, :kms_adapter) end)
      Application.put_env(:samen_core, :kms_adapter, SamenCore.Support.SkeletonKms)

      log =
        capture_log(fn ->
          assert Unsubscribe.link(Marketing, ctx.claims) == {:error, :unavailable}
          assert Unsubscribe.verify(Marketing, token) == {:error, :unavailable}
        end)

      assert log =~ "marketing_unsubscribe_key"
    end
  end

  describe "confirming" do
    test "writes the state, the withdrawal and the list entry, once", ctx do
      # somebody else of the organization is on the list already
      create!(Suppression, %{org_id: ctx.org, subscriber_id: subscriber!(ctx.org, "q@example.test", %{}).id, reason: :unsubscribed})
      assert {:active, :granted, 0, []} = state(ctx)
      done = {:unsubscribed, :withdrawn, 1, [{ctx.org, :unsubscribed, true}]}
      assert Unsubscribe.confirm(Marketing, ctx.claims) == :ok
      assert state(ctx) == done
      assert Unsubscribe.confirm(Marketing, ctx.claims) == :ok
      assert state(ctx) == done

      assert [event] = Repo.all(from(e in Samen.AuditEvent, where: e.subject_id == ^ctx.person.id and like(e.detail, "marketing.%")))
      assert event.detail == "marketing.unsubscribed subscriber send=#{ctx.claims.send_id}"
      assert event.correlation_id == ctx.org
    end

    test "reaches a person in the archive, and one who came back", ctx do
      Repo.update_all(from(s in Subscriber, where: s.id == ^ctx.person.id), set: [archived_at: DateTime.utc_now()])
      assert Unsubscribe.confirm(Marketing, ctx.claims) == :ok
      assert {:unsubscribed, :withdrawn, 1, [_]} = state(ctx)

      # an admin took the entry off the list and set the person active again; the same link stops the emails again
      Repo.update_all(from(l in Suppression, where: l.subscriber_id == ^ctx.person.id), set: [active: false])
      Repo.update_all(from(s in Subscriber, where: s.id == ^ctx.person.id), set: [status: :active])
      assert Unsubscribe.confirm(Marketing, ctx.claims) == :ok
      assert {:unsubscribed, :withdrawn, 2, entries} = state(ctx)
      assert Enum.count(entries, &(elem(&1, 2) == true)) == 1
    end

    test "keeps a bounce a bounce, and an entry that is there", ctx do
      Repo.update_all(from(s in Subscriber, where: s.id == ^ctx.person.id), set: [status: :bounced])
      create!(Suppression, %{org_id: ctx.org, subscriber_id: ctx.person.id, reason: :bounced})
      assert Unsubscribe.confirm(Marketing, ctx.claims) == :ok
      assert {:bounced, _, _, [{_, :bounced, true}]} = state(ctx)
    end

    test "a contact of the CRM goes on the list that is read before it is mailed, and is left alone elsewhere", ctx do
      contact = %{org_id: ctx.org, kind: :contact, person_id: Ash.UUID.generate(), send_id: Ash.UUID.generate()}
      assert Unsubscribe.verify(Marketing, token(contact)) == {:ok, contact}
      may = fn org -> Email.may_mail(Repo, org, :contact, contact.person_id) end
      assert may.(ctx.org) == :ok
      for _ <- 1..2, do: assert(Unsubscribe.confirm(Marketing, contact) == :ok)
      assert may.(ctx.org) == {:refuse, :suppression_list}
      assert may.(Ash.UUID.generate()) == :ok

      assert [detail] = Repo.all(from(e in Samen.AuditEvent, where: e.subject_id == ^contact.person_id, select: e.detail))
      assert detail == "marketing.unsubscribed contact send=#{contact.send_id}"
      # the subscriber of the test is somebody else
      assert {:active, :granted, 0, []} = state(ctx)
    end

    test "touches nobody of another organization, and is fine with a person who was deleted", ctx do
      assert Unsubscribe.confirm(Marketing, %{ctx.claims | org_id: Ash.UUID.generate()}) == :ok
      assert Unsubscribe.confirm(Marketing, %{ctx.claims | person_id: Ash.UUID.generate()}) == :ok
      assert {:active, :granted, 0, []} = state(ctx)
    end

    test "writes nothing when a part of it cannot be written", ctx do
      for table <- ["sxv_consent_event", "sxp_suppression"] do
        Repo.query!("SAVEPOINT outage")
        Repo.query!("ALTER TABLE #{table} ADD CONSTRAINT outage CHECK (false) NOT VALID")
        log = capture_log(fn -> assert {table, Unsubscribe.confirm(Marketing, ctx.claims)} == {table, {:error, :unavailable}} end)
        Repo.query!("ALTER TABLE #{table} DROP CONSTRAINT outage")
        assert log =~ "marketing_unsubscribe" and not (log =~ "p@example.test")
        assert {table, {:active, :granted, 0, []}} == {table, state(ctx)}
      end

      # CONTROL
      assert Unsubscribe.confirm(Marketing, ctx.claims) == :ok
    end
  end
end
