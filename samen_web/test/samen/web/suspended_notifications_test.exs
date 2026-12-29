defmodule Samen.Web.SuspendedNotificationsTest do
  @moduledoc """
  The digests and the notification mails of an organization the operator suspended (`Samen.Identity.Suspended`): they wait, and leave when the suspension is
  lifted. The organizations and the notices are real rows. Beside every wait stands an organization that is not suspended.
  """
  use Samen.WebTest.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Samen.Delivery.FakeProvider
  alias Samen.Notifications.{Digest, EmailDispatchWorker, Engine}
  alias Samen.Scopes.Identity
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @moduletag :capture_log

  setup do
    H.wire_notices()
    ctx = H.setup_accounts()
    before = Application.fetch_env(:samen_core, :delivery_provider)
    Application.put_env(:samen_core, :delivery_provider, {FakeProvider, %{configured: true}})
    FakeProvider.reset()

    on_exit(fn ->
      if match?({:ok, _}, before), do: Application.put_env(:samen_core, :delivery_provider, elem(before, 1)), else: Application.delete_env(:samen_core, :delivery_provider)
    end)

    other = SpineAccounts.register!()
    Map.merge(ctx, %{person: SpineAccounts.user_id(ctx.member, ctx.org_id), other_org: other.org.id, other: other.user.id})
  end

  defp suspended_at(org_id, at), do: {1, _} = Repo.update_all(from(o in Identity.Org, where: o.id == ^org_id), set: [suspended_at: at])
  defp sent_to(person), do: Enum.count(FakeProvider.calls(), &match?({:deliver, %{message: %{to_subscriber_id: ^person}}}, &1))

  defp digest(now) do
    loader = fn _org_id, id -> {:ok, %{struct: Ash.get!(Identity.User, id, load: [:emails, :handle], authorize?: false), resource: Identity.User}} end
    Digest.run(now, recipient_loader: loader, render_opts: [repo: Repo, name_field: :handle], env: :test)
  end

  defp outcome(done, person), do: Enum.find(done, &(elem(&1, 2) == person))

  test "a digest waits while the organization is suspended, and the first one after it has everything", ctx do
    for {org_id, person} <- [{ctx.org_id, ctx.person}, {ctx.other_org, ctx.other}], do: {:ok, _} = Engine.notify(%{org_id: org_id, recipient_id: person, event_type: "t", rendered_body: "x"})
    suspended_at(ctx.org_id, DateTime.utc_now())

    first = digest(~U[2027-01-04 12:00:00Z])
    assert {:skipped, _, _, :suspended} = outcome(first, ctx.person)
    assert {:sent, _, _, _} = outcome(first, ctx.other)
    assert {sent_to(ctx.person), sent_to(ctx.other)} == {0, 1}

    # an hour later, and not a day: the one that waited did not count as sent
    suspended_at(ctx.org_id, nil)
    second = digest(~U[2027-01-04 13:00:00Z])
    assert {:sent, _, _, unread} = outcome(second, ctx.person)
    assert unread >= 1
    assert {:skipped, _, _, :not_due} = outcome(second, ctx.other)
    assert {sent_to(ctx.person), sent_to(ctx.other)} == {1, 1}
  end

  test "a notification mail waits in its job while the organization is suspended", ctx do
    job = fn org_id, person -> %Oban.Job{args: %{"send_id" => Ash.UUID.generate(), "org_id" => org_id, "subscriber_id" => person, "template_id" => "t"}, attempt: 1, max_attempts: 20} end
    suspended_at(ctx.org_id, DateTime.utc_now())
    assert {:snooze, seconds} = EmailDispatchWorker.perform(job.(ctx.org_id, ctx.person))
    assert seconds in 60..3600
    assert :ok = EmailDispatchWorker.perform(job.(ctx.other_org, ctx.other))
    assert {sent_to(ctx.person), sent_to(ctx.other)} == {0, 1}

    suspended_at(ctx.org_id, nil)
    assert :ok = EmailDispatchWorker.perform(job.(ctx.org_id, ctx.person))
    assert sent_to(ctx.person) == 1
  end

  test "when it cannot be read whether the organization is suspended, nothing is sent and the job is tried again", ctx do
    {:ok, _} = Engine.notify(%{org_id: ctx.org_id, recipient_id: ctx.person, event_type: "t", rendered_body: "x"})
    column = Ash.Resource.Info.attribute(Identity.Org, :suspended_at).source
    table = AshPostgres.DataLayer.Info.table(Identity.Org)
    args = %{"send_id" => Ash.UUID.generate(), "org_id" => ctx.org_id, "subscriber_id" => ctx.person, "template_id" => "t"}
    Repo.query!("ALTER TABLE #{table} RENAME COLUMN #{column} TO away")
    assert {:error, :suspension_unread} = EmailDispatchWorker.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 20})
    assert {:error, _, _, :suspension_unread} = outcome(digest(~U[2027-01-04 12:00:00Z]), ctx.person)
    assert sent_to(ctx.person) == 0
    Repo.query!("ALTER TABLE #{table} RENAME COLUMN away TO #{column}")
    assert :ok = EmailDispatchWorker.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 20})
    assert sent_to(ctx.person) == 1
  end
end
