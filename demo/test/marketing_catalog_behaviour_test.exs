defmodule Demo.MarketingCatalogBehaviourTest do
  @moduledoc """
  Catalog text of the marketing and sales-operations scopes, pinned to behaviour.

  Each test reads sentences from demo's live catalog (`Samen.AI.Catalog.schema/0`) and, next to them, runs the real action through
  the real policy stack on demo's mounted resources. If the code stops doing what a sentence says, the behaviour assertion fails; if
  the sentence is edited away from the behaviour, the wording assertion fails. Every RED step pairs with a CONTROL.
  """
  use Demo.DataCase, async: false

  require Ash.Query

  alias Samen.Scopes.Marketing.{Campaign, ConsentEvent, EmailEvent, Segment, Send, Subscriber, Suppression, Template}
  alias Samen.Scopes.Marketing.Sends
  alias Samen.Scopes.SalesOps.{Lead, Vendor}
  alias Samen.AI.Catalog

  defp table(resource) do
    name = AshPostgres.DataLayer.Info.table(resource)
    Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == name))
  end

  defp field(resource, name), do: Enum.find(table(resource)["fields"], &(&1["logical_name"] == name))
  defp described(resource, name), do: field(resource, name)["description"]
  defp related(resource, name), do: Enum.find(table(resource)["relationships"], &(&1["name"] == name))["description"]
  defp resource_text(resource), do: table(resource)["description"]

  defp org, do: Ash.UUID.generate()
  defp actor(org_id, role), do: %{id: Ash.UUID.generate(), org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}

  defp create(resource, attrs, actor, action \\ :create),
    do: resource |> Ash.Changeset.for_create(action, attrs, actor: actor) |> Ash.create(actor: actor)

  defp upd(record, attrs, actor, action \\ :update),
    do: record |> Ash.Changeset.for_update(action, attrs, actor: actor) |> Ash.update(actor: actor)

  defp mk!(resource, org_id, attrs) do
    assert {:ok, row} = create(resource, Map.put(attrs, :org_id, org_id), actor(org_id, :admin))
    row
  end

  defp ids(resource, actor), do: resource |> Ash.read!(actor: actor) |> Enum.map(& &1.id)

  test "every table, field and relationship of the marketing and sales-operations scopes says what it holds" do
    for resource <- [Campaign, ConsentEvent, EmailEvent, Segment, Send, Subscriber, Suppression, Template, Lead, Vendor] do
      assert is_binary(resource_text(resource)), "#{inspect(resource)} has no text"

      own = Enum.reject(table(resource)["fields"], &(&1["logical_name"] in ~w(id org_id custom inserted_at updated_at archived_at archived_by_id)))
      refs = for r <- Ash.Resource.Info.relationships(resource), do: to_string(r.source_attribute)
      assert own != []
      for f <- own, f["logical_name"] not in refs, do: assert(is_binary(f["description"]), "#{inspect(resource)}.#{f["logical_name"]} has no text")
      for r <- table(resource)["relationships"], r["name"] != "paper_trail_versions", do: assert(is_binary(r["description"]), "#{inspect(resource)}.#{r["name"]} has no text")
    end
  end

  test "Writes need the role each table names and stay in the organization" do
    a = org()
    b = org()
    subscriber = mk!(Subscriber, a, %{email: "zelda@example.test"})
    mail = mk_send!(a, subscriber)

    for {resource, lowest, refused, attrs} <- [
          {Campaign, :admin, :member, %{name: "Spring"}},
          {Segment, :admin, :member, %{name: "Everybody"}},
          {Template, :admin, :member, %{name: "Letter", subject_line: "News"}},
          {Suppression, :admin, :member, %{subscriber_id: subscriber.id, reason: :unsubscribed}},
          {Vendor, :member, :viewer, %{name: "Acme"}},
          {Lead, :member, :viewer, %{company_name: "Acme"}},
          {Subscriber, :member, :viewer, %{email: "ada@example.test"}}
        ] do
      assert resource_text(resource) =~ sentence(lowest)
      attrs = Map.put(attrs, :org_id, a)
      # RED: the role below, and another organization; CONTROL: the lowest role that may
      assert {:error, %Ash.Error.Forbidden{}} = create(resource, attrs, actor(a, refused))
      assert {:error, _} = create(resource, attrs, actor(b, :admin))
      assert {:ok, row} = create(resource, attrs, actor(a, lowest))
      assert row.id in ids(resource, actor(a, :viewer))
      refute row.id in ids(resource, actor(b, :admin))
    end

    # an event of an email is the mail adapter's row: no person writes one, an owner's call included; CONTROL: the adapter's does
    assert resource_text(EmailEvent) =~ "The app's mail adapter writes these rows and no person does"
    attrs = %{org_id: a, send_id: mail.id, subscriber_id: subscriber.id, event_type: :opened}
    for role <- [:viewer, :member, :owner], do: assert({:error, %Ash.Error.Forbidden{}} = create(EmailEvent, attrs, actor(a, role)))
    assert {:ok, event} = engine(EmailEvent, attrs)
    assert event.id in ids(EmailEvent, actor(a, :viewer))
    refute event.id in ids(EmailEvent, actor(b, :admin))
  end

  test "Send: a person sends through Samen.Scopes.Marketing.Sends, and no person writes the row" do
    assert resource_text(Send) =~ "Sending needs the member role and no person writes the row"
    a = org()
    subscriber = mk!(Subscriber, a, %{email: "zelda@example.test"})
    attrs = %{org_id: a, subscriber_id: subscriber.id}
    send_as = fn who -> Sends.create(Send, %Samen.Scope{actor: who}, attrs) end

    # RED: the action itself, a viewer, and an admin of another organization; CONTROL: a member
    assert {:error, %Ash.Error.Forbidden{}} = create(Send, attrs, actor(a, :owner), :create_checked)
    assert {:error, %Ash.Error.Forbidden{}} = send_as.(actor(a, :viewer))
    assert {:error, %Ash.Error.Forbidden{}} = send_as.(actor(org(), :admin))
    assert {:ok, %{status: :queued} = row} = send_as.(actor(a, :member))
    for {attrs, role} <- [{%{status: :delivered}, :owner}, {%{}, :admin}], do: assert({:error, _} = upd(row, attrs, actor(a, role)))
  end

  defp engine(resource, attrs, action \\ :create), do: resource |> Ash.Changeset.for_create(action, attrs, authorize?: false) |> Ash.create()

  defp sentence(:admin), do: "Writes need the admin role; reads are limited to the actor's own organization"
  defp sentence(:member), do: "Writes need the member role; reads are limited to the actor's own organization"

  defp mk_send!(org_id, subscriber) do
    assert {:ok, row} = Sends.create(Send, %Samen.Scope{actor: actor(org_id, :admin)}, %{org_id: org_id, subscriber_id: subscriber.id})
    row
  end

  test "Send and Suppression: an active entry refuses a send for that subscriber, and an entry that is not active stops nothing" do
    assert resource_text(Send) =~ "The row is refused when the subscriber is on the suppression list"
    assert resource_text(Suppression) =~ "While it is active, Samen refuses to make a send for that subscriber. It cannot be archived"
    assert described(Suppression, "active") =~ "true by default. An entry that is not active stops nothing"
    assert described(Send, "status") =~ "queued when the row is made"
    assert Ash.Resource.Info.attribute(Send, :idempotency_key).description =~ "Not used and always empty"
    refute Ash.Resource.Info.attribute(Send, :idempotency_key).public?

    a = org()
    subscriber = mk!(Subscriber, a, %{email: "zelda@example.test"})
    assert %{status: :queued, sent_at: nil, idempotency_key: nil} = mk_send!(a, subscriber)

    entry = mk!(Suppression, a, %{subscriber_id: subscriber.id, reason: :unsubscribed})
    assert entry.active
    assert {:error, _} = Sends.create(Send, %Samen.Scope{actor: actor(a, :admin)}, %{org_id: a, subscriber_id: subscriber.id})
    {:ok, _} = upd(entry, %{active: false}, actor(a, :admin))
    assert %{status: :queued} = mk_send!(a, subscriber)

    refute Samen.Info.archivable?(Suppression)
    # CONTROL: the subscriber's own table is archivable
    assert Samen.Info.archivable?(Subscriber)

    # the note refuses a value that is an address, and takes prose
    assert described(Suppression, "notes") =~ "a text that holds an email address or an international phone number, or is nothing but a US phone number or a US social security number, is refused"
    noted = fn note -> create(Suppression, %{org_id: a, subscriber_id: subscriber.id, reason: :admin_added, notes: note}, actor(a, :admin)) end
    assert {:error, _} = noted.("zelda@example.test")
    assert {:ok, _} = noted.("Asked by phone to stop")
  end

  test "Subscriber and ConsentEvent: each change of consent is one row, the latest decides, and nobody changes a row" do
    assert described(Subscriber, "status") =~ "a change to one of the others is recorded as consent withdrawn"
    assert described(Subscriber, "consent_at") =~ "Setting or clearing it adds a consent event, and those events decide"
    assert resource_text(ConsentEvent) =~ "The latest one decides. Rows are never changed or deleted, and stay after an erasure. No actor writes one"
    assert described(ConsentEvent, "purpose") =~ "marketing by default"
    assert described(ConsentEvent, "subject_hash") =~ "never the id or the address"

    a = org()
    who = actor(a, :member)
    subscriber = mk!(Subscriber, a, %{email: "zelda@example.test", source: "signup", consent_at: DateTime.utc_now()})
    rows = fn -> ConsentEvent |> Ash.Query.filter(subscriber_id == ^subscriber.id) |> Ash.Query.sort(:occurred_at) |> Ash.read!(actor: who) end

    assert [%{event: :granted, source: "signup", purpose: :marketing} = first] = rows.()
    {:ok, subscriber} = upd(subscriber, %{consent_at: nil}, who)
    {:ok, subscriber} = upd(subscriber, %{consent_at: DateTime.utc_now()}, who)
    {:ok, _} = upd(subscriber, %{status: :unsubscribed}, who)
    assert Enum.map(rows.(), & &1.event) == [:granted, :withdrawn, :granted, :withdrawn]
    refute inspect(first.subject_hash) =~ subscriber.id

    # no action changes or deletes a row; no actor writes one, and the engine does
    assert [:create, :read] = ConsentEvent |> Ash.Resource.Info.actions() |> Enum.map(& &1.type) |> Enum.uniq() |> Enum.sort()
    direct = %{org_id: a, subscriber_id: subscriber.id, event: :granted, occurred_at: DateTime.utc_now()}
    assert {:error, %Ash.Error.Forbidden{}} = create(ConsentEvent, direct, actor(a, :owner), :append)
    assert {:ok, _} = ConsentEvent |> Ash.Changeset.for_create(:append, direct, authorize?: false) |> Ash.create()
  end

  test "Campaign, Segment and Template start as their texts say" do
    a = org()
    campaign = mk!(Campaign, a, %{name: "Spring", scheduled_at: DateTime.add(DateTime.utc_now(), -60)})
    assert %{status: :draft, sent_at: nil} = campaign
    assert described(Campaign, "status") =~ "draft by default. The actions start, pause, continue and cancel change it"
    assert {:error, %Ash.Error.Invalid{}} = create(Campaign, %{org_id: a, name: "Autumn", status: :sent}, actor(a, :admin))
    assert described(Campaign, "scheduled_at") =~ "nothing is sent by itself at that time"
    assert Ash.Resource.Info.attribute(Segment, :subscriber_count).description =~ "Not used and not shown"

    mk!(Subscriber, a, %{email: "zelda@example.test"})
    segment = mk!(Segment, a, %{name: "Everybody", filter_criteria: %{"status" => "active"}})
    refute Ash.Resource.Info.attribute(Segment, :subscriber_count).public?
    assert {:error, %Ash.Error.Invalid{}} = create(Segment, %{org_id: a, name: "Mine", subscriber_count: 3}, actor(a, :admin))
    assert Ash.get!(Segment, segment.id, actor: actor(a, :viewer)).name == "Everybody"
    assert mk!(Template, a, %{name: "Letter", subject_line: "News"}).enabled
    assert described(Template, "enabled") =~ "true by default"
  end

  test "a row of another organization is refused as subscriber, campaign, template or send" do
    a = org()
    b = org()
    own = mk!(Subscriber, a, %{email: "zelda@example.test"})
    foreign = mk!(Subscriber, b, %{email: "ada@example.test"})
    mail = mk_send!(a, own)

    for {resource, action, rel, base, mine, other} <- [
          {Send, :create_checked, "subscriber", %{}, own.id, foreign.id},
          {Send, :create_checked, "campaign", %{subscriber_id: own.id}, mk!(Campaign, a, %{name: "x"}).id, mk!(Campaign, b, %{name: "x"}).id},
          {Send, :create_checked, "template", %{subscriber_id: own.id}, mk!(Template, a, %{name: "x", subject_line: "x"}).id, mk!(Template, b, %{name: "x", subject_line: "x"}).id},
          {EmailEvent, :create, "send", %{subscriber_id: own.id, event_type: :opened}, mail.id, mk_send!(b, foreign).id},
          {EmailEvent, :create, "subscriber", %{send_id: mail.id, event_type: :opened}, own.id, foreign.id},
          {Suppression, :create, "subscriber", %{reason: :unsubscribed}, own.id, foreign.id}
        ] do
      assert related(resource, rel) =~ "a write is refused unless it is in the same organization"
      key = String.to_existing_atom(rel <> "_id")
      attrs = Map.put(base, :org_id, a)
      # the engine writes a send and an event; the check of the organization holds for it too
      write = fn attrs -> if resource == Suppression, do: create(resource, attrs, actor(a, :admin), action), else: engine(resource, attrs, action) end
      assert {:error, %Ash.Error.Invalid{}} = write.(Map.put(attrs, key, other))
      assert {:ok, _} = write.(Map.put(attrs, key, mine))
    end
  end

  test "Lead: convert makes the contact and the opportunity, carries the value over, and refuses a converted lead" do
    assert resource_text(Lead) =~ "the convert action makes both from it, once"
    assert described(Lead, "status") =~ "new by default. The convert action sets converted, and refuses a lead that is converted"
    assert described(Lead, "value") =~ "0 US dollars by default. The opportunity takes it over unchanged"
    assert described(Lead, "converted_at") =~ "empty until then"
    assert related(Lead, "converted_person") =~ "The contact made from the lead, empty until it is converted"

    a = org()
    who = actor(a, :member)
    value = Samen.Type.Money.from_cents(12_345, :EUR)
    lead = mk!(Lead, a, %{company_name: "Acme", full_name: %{first: "Zelda", last: "Quill"}, value: value})
    assert %{status: :new, source: :other, converted_at: nil, converted_person_id: nil, converted_opportunity_id: nil} = lead
    assert Money.equal?(mk!(Lead, a, %{company_name: "Plain"}).value, Money.new(:USD, 0))

    assert {:error, %Ash.Error.Forbidden{}} = upd(lead, %{}, actor(a, :viewer), :convert)
    assert {:ok, converted} = upd(lead, %{}, who, :convert)
    assert %{status: :converted, converted_at: %DateTime{}} = converted
    converted = Ash.load!(converted, [:converted_person, converted_opportunity: Ash.Query.ensure_selected(opportunity(), [:value])], actor: who)
    assert %{id: person_id} = converted.converted_person
    assert person_id == converted.converted_person_id
    assert inspect(converted.converted_opportunity.value) == inspect(value)
    assert {:error, %Ash.Error.Invalid{}} = upd(converted, %{}, who, :convert)
  end

  defp opportunity, do: Ash.Resource.Info.relationship(Lead, :converted_opportunity).destination

  test "Vault fields: a plain read is masked, and the actor's plane decides what resolving gives" do
    org_id = org()
    name = %{first: "Zelda", last: "Quill"}
    mails = [%{label: "work", address: "zelda@example.test"}]
    phones = [%{label: "work", number: "+31 20 555 0101"}]
    subscriber = mk!(Subscriber, org_id, %{email: "zelda@example.test"})
    vendor = mk!(Vendor, org_id, %{name: "Acme", contact_name: name, contact_emails: mails, contact_phones: phones})
    lead = mk!(Lead, org_id, %{company_name: "Acme", full_name: name, emails: mails, phones: phones})

    for {row, field, plain} <- [
          {subscriber, :email, "zelda@example.test"},
          {vendor, :contact_name, "Quill"},
          {vendor, :contact_emails, "zelda@example.test"},
          {vendor, :contact_phones, "555 0101"},
          {lead, :full_name, "Quill"},
          {lead, :emails, "zelda@example.test"},
          {lead, :phones, "555 0101"}
        ] do
      resource = row.__struct__
      text = described(resource, to_string(field))
      assert text =~ "vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution"
      assert text =~ "AI egress masks it"

      base = %{id: Ash.UUID.generate(), org_id: org_id, role: :admin, kind: :tenant}
      load = fn actor -> resource |> Ash.Query.filter(id == ^row.id) |> Ash.Query.ensure_selected([field]) |> Ash.read_one!(actor: actor) end
      resolve = fn actor -> [load.(actor)] |> Samen.Api.PiiResolution.resolve(resource, actor, repo: Demo.Repo) |> hd() |> Map.fetch!(field) end

      raw = Map.fetch!(load.(Map.put(base, :plane, :tenant)), field)
      assert %Samen.Masked{} = raw
      refute inspect(raw) =~ plain

      # CONTROL: the tenant plane gets clear text; RED: an operator without a grant gets nothing, an impersonating one the mask
      assert inspect(resolve.(Map.put(base, :plane, :tenant))) =~ plain
      assert %Ash.ForbiddenField{} = resolve.(Map.put(base, :plane, :operator))
      assert %Samen.Masked{} = resolve.(Map.merge(base, %{plane: :operator, impersonation: %{session_id: "s"}}))
    end
  end
end
