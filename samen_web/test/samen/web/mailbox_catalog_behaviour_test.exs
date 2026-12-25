defmodule Samen.Web.MailboxCatalogBehaviourTest do
  @moduledoc "Catalog text of the mailbox scope, pinned to what `Samen.Mailbox.Sync` does on the mounted resources."
  use Samen.WebTest.DataCase, async: false

  alias Samen.Mailbox
  alias Samen.Mailbox.{Config, FakeProvider, Message}
  alias Samen.WebTest.Mailbox.{Connection, MailMessage}

  setup do
    FakeProvider.reset()
    FakeProvider.set_capabilities([:inbound_sync, :outbound_send])
    on_exit(fn -> FakeProvider.reset() end)
    seeded = Seeds.seed_all()
    org = seeded.org_id

    config = %Config{
      org_id: org,
      repo: Samen.WebTest.Repo,
      provider: FakeProvider,
      provider_config: %{configured: true},
      connection_resource: Connection,
      message_resource: MailMessage,
      person_resource: Samen.WebTest.Crm.Person,
      company_resource: Samen.WebTest.Crm.Company
    }

    {:ok, connection} = Mailbox.connect(%{user_id: Ash.UUID.generate(), address: "rep@ourco.test"}, config)
    %{org: org, config: config, connection: connection}
  end

  defp said(resource, name), do: Ash.Resource.Info.attribute(resource, name).description
  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}
  defp mail(id), do: %Message{direction: :inbound, external_id: id, thread_id: "thr-1", from_address: "nobody@nowhere.invalid", to_addresses: ["rep@ourco.test"], subject: "S", body: "B"}

  defp sync!(ctx, messages) do
    FakeProvider.reset()
    FakeProvider.set_capabilities([:inbound_sync, :outbound_send])
    FakeProvider.deliver_to_inbox(messages)
    {:ok, result} = Mailbox.sync(ctx.connection, ctx.config)
    result
  end

  test "every table and field of the mailbox scope says what it holds" do
    {tables, []} = Samen.CatalogMeaning.introspect([Connection, MailMessage])
    assert length(tables) == 2
    assert Samen.CatalogMeaning.undescribed(tables) == []
  end

  test "a connection is connected once the provider accepted it, and released it keeps its messages", ctx do
    assert said(Connection, :status) =~ "connected after the provider accepted it, disconnected after it was released, which keeps its messages"
    assert ctx.connection.status == :connected
    assert ctx.connection.last_synced_at == nil

    assert %{synced: 1} = sync!(ctx, [mail("m-1")])
    assert {:ok, %{status: :disconnected}} = Mailbox.disconnect(ctx.connection, ctx.config)
    assert [_] = Ash.read!(MailMessage, actor: actor(ctx.org, :member))

    # RED: a provider without its configuration connects nothing
    assert {:error, :not_configured} = Mailbox.connect(%{user_id: Ash.UUID.generate(), address: "b@ourco.test"}, %{ctx.config | provider_config: %{}})
    assert [_] = Ash.read!(Connection, actor: actor(ctx.org, :member))
  end

  test "an id that is recorded is not recorded again, and mail of nobody known has no record", ctx do
    assert said(MailMessage, :external_id) =~ "An id that is already recorded in the organization is not recorded again."
    assert said(MailMessage, :subject_key) =~ "Empty when neither was found."

    assert %{synced: 1} = sync!(ctx, [mail("m-1")])
    # RED: the same id; CONTROL: another one
    assert %{synced: 0, skipped: 1} = sync!(ctx, [mail("m-1")])
    assert %{synced: 1} = sync!(ctx, [mail("m-2")])

    rows = Ash.read!(MailMessage, actor: actor(ctx.org, :member))
    assert length(rows) == 2
    for row <- rows, do: assert({row.subject_key, row.subject_id, row.company_id} == {nil, nil, nil})
  end

  test "no person writes a mailbox row, and a member reads it", ctx do
    for resource <- [Connection, MailMessage] do
      assert Ash.Resource.Info.description(resource) =~ "Samen.Mailbox.Sync writes it and no person does. Reads need the member role"
    end

    sync!(ctx, [mail("m-1")])

    assert {:error, %Ash.Error.Forbidden{}} =
             MailMessage |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, external_id: "x"}, actor: actor(ctx.org, :owner)) |> Ash.create()

    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(MailMessage, actor: actor(ctx.org, :viewer))
    assert [_] = Ash.read!(MailMessage, actor: actor(ctx.org, :member))
  end
end
