defmodule Demo.PrimitivesCatalogBehaviourTest do
  @moduledoc """
  Catalog text of primitives, tags, locations, calendar and analytics, pinned to behaviour.

  Each test reads a security-, limit- or lifecycle-relevant sentence from demo's live catalog
  (`Samen.AI.Catalog.schema/0`) and, next to it, runs the real action through the real policy stack
  on demo's mounted resources. If the code stops doing what a sentence says, the behaviour assertion
  fails; if the sentence is edited away from the behaviour, the wording assertion fails. Every RED
  step pairs with a CONTROL, so a denial is never a vacuous pass.
  """
  use Demo.DataCase, async: false

  require Ash.Query

  alias Samen.Scopes.Analytics.ProductEvent
  alias Samen.Scopes.Calendar.Event
  alias Samen.Scopes.Locations.Location
  alias Samen.Scopes.Primitives.{FeatureFlag, File, Notification, NotificationPreference, SearchIndex, Webhook}
  alias Samen.Scopes.Tags.{Tag, Tagging}
  alias Samen.AI.Catalog

  # An approving reveal-grant checker: the operator-with-grant positive control.
  defmodule ApproveAll do
    @behaviour Samen.Reveal.Grant
    @impl true
    def granted?(_ctx), do: true
  end

  defp table(name), do: Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == name))

  defp described(table_name, field) do
    table(table_name)["fields"]
    |> Enum.find(&(&1["logical_name"] == field))
    |> Map.fetch!("description")
  end

  defp resource_text(table_name), do: table(table_name)["description"]

  defp org, do: Ash.UUID.generate()

  defp actor(org_id, role, extra \\ %{}) do
    Map.merge(%{id: Ash.UUID.generate(), org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}, extra)
  end

  defp create(resource, attrs, actor, action \\ :create) do
    resource |> Ash.Changeset.for_create(action, attrs, actor: actor) |> Ash.create(actor: actor)
  end

  defp create!(resource, attrs, org_id) do
    resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org_id)) |> Ash.create!(authorize?: false)
  end

  defp upd(record, action, attrs, actor),
    do: record |> Ash.Changeset.for_update(action, attrs, actor: actor) |> Ash.update(actor: actor)

  defp error_fields(%Ash.Error.Invalid{errors: errors}), do: Enum.flat_map(errors, &List.wrap(Map.get(&1, :field)))

  defp with_grant(checker, fun) do
    prev = Application.get_env(:samen_core, :reveal_grant)
    if checker, do: Application.put_env(:samen_core, :reveal_grant, checker), else: Application.delete_env(:samen_core, :reveal_grant)

    try do
      fun.()
    after
      if prev, do: Application.put_env(:samen_core, :reveal_grant, prev), else: Application.delete_env(:samen_core, :reveal_grant)
    end
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Notification and preferences
  # ---------------------------------------------------------------------------------------------------------------

  test "Notification engine: a recipient's settings decide which channels are written; email is off without a row" do
    assert described("npr_notification_preference", "in_app_enabled") =~ "on any channel other than email, true by default"
    assert described("npr_notification_preference", "email_enabled") =~ "false by default; with no preference row at all, email is off too"
    assert described("pnt_notification", "channel") =~ "Through the engine an in-app notification is recorded as delivered and the others as pending"
    assert described("pnt_notification", "channel") =~ "email is suppressed unless the recipient's preference enables it"
    assert described("pnt_notification", "sent_at") =~ "Time the engine recorded the notification"

    org_id = org()
    recipient = Ash.UUID.generate()
    notify = fn channel, type -> Samen.Notifications.Engine.notify(%{org_id: org_id, recipient_id: recipient, event_type: type, channel: channel, rendered_body: "Hello"}) end

    # no preference row: in-app lands as delivered with a sent time, email is suppressed
    assert {:ok, %{status: :delivered, sent_at: %DateTime{}}} = notify.(:in_app, "invoice.created")
    assert {:ok, :suppressed} = notify.(:email, "invoice.created")

    member = actor(org_id, :member, %{id: recipient})
    assert {:ok, _} = create(NotificationPreference, %{org_id: org_id, recipient_id: recipient, event_type: "invoice.created", in_app_enabled: false, email_enabled: true}, member)

    # RED: in-app off suppresses every non-email channel (sms here) and writes nothing
    before = length(Ash.read!(Notification, authorize?: false))
    assert {:ok, :suppressed} = notify.(:in_app, "invoice.created")
    assert {:ok, :suppressed} = notify.(:sms, "invoice.created")
    assert length(Ash.read!(Notification, authorize?: false)) == before

    # CONTROL: the same row enables email, which is written as pending; another event type is unaffected
    assert {:ok, %{status: :pending, channel: :email}} = notify.(:email, "invoice.created")
    assert {:ok, %{status: :delivered}} = notify.(:in_app, "invoice.paid")
  end

  test "Notification: a person sees their own and the shared ones, creates none and can only mark one read" do
    text = resource_text("pnt_notification")
    assert text =~ "People see their own; members also see the shared ones. No person creates one"
    assert described("pnt_notification", "status") =~ "A person can only set read"

    org_id = org()
    me = Ash.UUID.generate()
    member = actor(org_id, :member, %{id: me})
    mine = create!(Notification, %{recipient_id: me, event_type: "a.mine"}, org_id)
    create!(Notification, %{recipient_id: Ash.UUID.generate(), event_type: "a.other"}, org_id)
    create!(Notification, %{recipient_id: org_id, event_type: "a.shared"}, org_id)
    seen = fn a -> Notification |> Ash.read!(actor: a) |> Enum.map(& &1.event_type) |> Enum.sort() end

    # CONTROL: the recipient's own row and the shared one; RED: nobody else's, and a viewer sees no shared row
    assert seen.(member) == ["a.mine", "a.shared"]
    assert seen.(actor(org_id, :viewer, %{id: me})) == ["a.mine"]

    # RED: no person creates one, an admin included, not even for themselves
    assert {:error, %Ash.Error.Forbidden{}} = create(Notification, %{org_id: org_id, recipient_id: me, event_type: "a.forged"}, actor(org_id, :admin, %{id: me}))

    # RED: any state other than read is refused; CONTROL: read is accepted
    assert {:error, %Ash.Error.Invalid{} = err} = upd(mine, :update, %{status: :failed}, member)
    assert Exception.message(err) =~ "only mark a notification read"
    assert {:ok, %{status: :read}} = upd(mine, :update, %{status: :read}, member)
  end

  test "NotificationPreference: one row per recipient and event type; a member writes only their own" do
    assert resource_text("npr_notification_preference") =~ "unique per recipient, event type and organization by a database index"
    assert resource_text("npr_notification_preference") =~ "A member writes only their own"
    assert described("npr_notification_preference", "recipient_id") =~ "It cannot be changed after the row is created"

    org_id = org()
    recipient = Ash.UUID.generate()
    own = actor(org_id, :member, %{id: recipient})
    attrs = %{org_id: org_id, recipient_id: recipient, event_type: "invoice.created"}

    # RED: a viewer cannot write; CONTROL: a member can
    assert {:error, %Ash.Error.Forbidden{}} = create(NotificationPreference, attrs, actor(org_id, :viewer, %{id: recipient}))
    assert {:ok, row} = create(NotificationPreference, attrs, own)

    # RED: nobody writes another person's settings, an admin included; the row cannot be moved to another person
    assert {:error, %Ash.Error.Forbidden{}} = create(NotificationPreference, %{attrs | event_type: "invoice.open"}, actor(org_id, :admin))
    assert {:error, %Ash.Error.Invalid{}} = upd(row, :update, %{recipient_id: Ash.UUID.generate()}, own)
    assert {:ok, %{email_enabled: true}} = upd(row, :update, %{email_enabled: true}, own)

    # RED: the same (recipient, event type) in the same organization is refused; CONTROL: another event type is not
    assert {:error, dup} = create(NotificationPreference, attrs, own)
    assert Exception.message(dup) =~ "npr_notification_preference_recipient_event_org_idx"
    assert {:ok, _} = create(NotificationPreference, %{attrs | event_type: "invoice.paid"}, own)
  end

  test "Digest settings: the cadence, the 08:00 local send hour, the zone with its summer time, and a name that is no zone as the default" do
    assert described("npr_notification_preference", "digest_cadence") =~ "daily by default, and a recipient with no such row is treated as daily"
    assert described("npr_notification_preference", "digest_timezone") =~ "Etc/UTC, the default, means the time zone the person chose, then the default of the organization"
    assert described("npr_notification_preference", "digest_last_sent_at") =~ "once a day or a week has passed since it and the recipient's local hour has reached 08:00"

    due = &Samen.Notifications.Digest.due?/4
    eight = ~U[2026-06-10 08:00:00Z]

    # local hour gate: CONTROL at 08:00 UTC, RED an hour earlier
    assert due.(:daily, "Etc/UTC", nil, eight)
    refute due.(:daily, "Etc/UTC", nil, ~U[2026-06-10 07:00:00Z])

    # period gate: another day for daily, seven days for weekly, off never
    refute due.(:daily, "Etc/UTC", DateTime.add(eight, -7 * 3600, :second), eight)
    assert due.(:daily, "Etc/UTC", DateTime.add(eight, -23 * 3600, :second), eight)
    assert due.(:daily, "Etc/UTC", DateTime.add(eight, -86_400, :second), eight)
    refute due.(:weekly, "Etc/UTC", DateTime.add(eight, -6 * 86_400, :second), eight)
    assert due.(:weekly, "Etc/UTC", DateTime.add(eight, -7 * 86_400, :second), eight)
    refute due.(:off, "Etc/UTC", nil, eight)

    # zones: 8:00 in New York is 12:00 UTC in summer and 13:00 UTC in winter; a name that is no zone is the default
    assert due.(:daily, "America/New_York", nil, ~U[2026-07-10 12:00:00Z])
    refute due.(:daily, "America/New_York", nil, ~U[2026-07-10 11:00:00Z])
    refute due.(:daily, "America/New_York", nil, ~U[2026-01-10 12:00:00Z])
    assert due.(:daily, "Mars/Base", nil, eight)
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Vault-routed fields: the plane decides
  # ---------------------------------------------------------------------------------------------------------------

  test "Vault fields (notification body, webhook secret, location address, event attendees): the actor's plane decides" do
    for {tbl, field} <- [{"pnt_notification", "rendered_body"}, {"pwh_webhook", "signing_secret"}, {"dll_location", "address"}, {"dce_event", "attendees"}] do
      text = described(tbl, field)
      assert text =~ "vault-routed, so a plain read returns a masked vault reference"
      assert text =~ "code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows"
      assert text =~ "AI egress masks it"
    end

    org_id = org()
    reader = Ash.UUID.generate()

    rows = [
      {Notification, :rendered_body, "Dear Zelda, your invoice is ready.", create!(Notification, %{recipient_id: reader, event_type: "x.y", rendered_body: "Dear Zelda, your invoice is ready."}, org_id), true},
      {Webhook, :signing_secret, "whsec-zelda-1234", create!(Webhook, %{url: "https://example.com/hook", signing_secret: "whsec-zelda-1234"}, org_id), true},
      {Location, :address, "Zeldastraat", create!(Location, %{name: "HQ", address: %{line1: "Zeldastraat 1", city: "Utrecht", country: "NL"}}, org_id), false},
      {Event, :attendees, "zelda@example.test", create!(Event, %{title: "Sync", starts_at: ~U[2026-06-10 09:00:00Z], attendees: ["zelda@example.test"]}, org_id), false}
    ]

    base = %{id: reader, org_id: org_id, role: :admin, kind: :tenant}

    for {resource, field, plain, row, reveal_declared?} <- rows do
      read = fn actor ->
        resource
        |> Ash.Query.filter(id == ^row.id)
        |> Ash.Query.ensure_selected([field])
        |> Ash.read_one!(actor: actor)
        |> then(&Samen.Api.PiiResolution.resolve([&1], resource, actor, repo: Demo.Repo))
        |> hd()
        |> Map.fetch!(field)
      end

      with_grant(nil, fn ->
        # a plain read (no resolution step) returns the masked reference, never the value
        raw = resource |> Ash.Query.filter(id == ^row.id) |> Ash.Query.ensure_selected([field]) |> Ash.read_one!(actor: Map.put(base, :plane, :tenant)) |> Map.fetch!(field)
        assert %Samen.Masked{} = raw
        refute inspect(raw) =~ plain

        # tenant plane: clear
        clear = read.(Map.put(base, :plane, :tenant))
        refute match?(%Samen.Masked{}, clear)
        refute match?(%Ash.ForbiddenField{}, clear)
        assert inspect(clear) =~ plain

        # operator without a grant: omitted; impersonating operator: masked; plane-less: masked
        assert %Ash.ForbiddenField{} = read.(Map.put(base, :plane, :operator))
        assert %Samen.Masked{} = read.(Map.merge(base, %{plane: :operator, impersonation: %{session_id: "s"}}))
        assert %Samen.Masked{} = read.(base)
      end)

      # operator WITH a reveal grant (positive control for the omission above), where the resource declares a reveal action
      if reveal_declared? do
        with_grant(ApproveAll, fn ->
          granted = read.(Map.put(base, :plane, :operator))
          refute match?(%Ash.ForbiddenField{}, granted)
          refute match?(%Samen.Masked{}, granted)
          assert inspect(granted) =~ plain
        end)
      end
    end
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Files
  # ---------------------------------------------------------------------------------------------------------------

  test "File: upload sets the storage key, size and uploader; quarantine holds until a clean scan; a direct storage key is refused" do
    assert described("pfl_file", "storage_key") =~ "Samen.Files.upload mints it; a direct create or update that sets or changes it is refused"
    assert described("pfl_file", "status") =~ "Samen.Files.promote makes a file active on a clean scan verdict and infected when the scanner found something, and no person can set it"
    assert described("pfl_file", "size_bytes") =~ "refuses anything over the configured maximum, 25 MiB by default"
    assert described("pfl_file", "content_type") =~ "refuses a type that is not on its allowed list before anything is stored"
    assert Samen.Files.enforce("text/plain", 26_214_400, ["text/plain"], 26_214_400) == :ok
    assert {:error, {:too_large, 26_214_401, 26_214_400}} = Samen.Files.enforce("text/plain", 26_214_401, ["text/plain"], 26_214_400)

    org_id = org()
    uploader = Ash.UUID.generate()
    scope = %{org_id: org_id, actor_id: uploader}
    opts = [file_module: File, repo: Demo.Repo, max_bytes: 10, allowed_content_types: ["text/plain"]]
    payload = fn type, bin -> %{filename: "notes.txt", content_type: type, binary: bin} end

    # RED: a type off the list and a body over the maximum are refused before storage
    assert {:error, {:content_type_not_allowed, "image/png"}} = Samen.Files.upload(scope, payload.("image/png", "hello"), opts)
    assert {:error, {:too_large, 11, 10}} = Samen.Files.upload(scope, payload.("text/plain", "hello world"), opts)

    # CONTROL: a listed type within the maximum lands quarantined, with its size and uploader
    assert {:ok, file} = Samen.Files.upload(scope, payload.("text/plain", "hello"), opts)
    assert file.status == :quarantined
    assert file.size_bytes == 5
    assert file.uploaded_by_id == uploader
    refute Samen.Files.previewable?(file)
    assert {:error, :not_previewable} = Samen.Files.fetch_bytes(scope, file, opts)

    # RED: a scanner that holds leaves it quarantined; CONTROL: a clean verdict makes it active and readable
    assert {:ok, :held, held} = Samen.Files.promote(scope, file, Keyword.put(opts, :scanner, Samen.Files.Scanner.Reject))
    assert held.status == :quarantined
    assert {:ok, active} = Samen.Files.promote(scope, file, Keyword.put(opts, :scanner, Samen.Files.Scanner.Noop))
    assert active.status == :active
    assert {:ok, "hello"} = Samen.Files.fetch_bytes(scope, active, opts)

    # RED: a member's direct create with a storage key, and a direct repoint of a governed row, are refused by the guard
    member = actor(org_id, :member)
    assert {:error, %Ash.Error.Invalid{} = direct} = create(File, %{org_id: org_id, filename: "x.txt", storage_key: "forged/key"}, member)
    assert Exception.message(direct) =~ "ungoverned-file-row"
    row = Ash.get!(File, file.id, authorize?: false)
    assert {:error, %Ash.Error.Invalid{} = repoint} = upd(row, :update, %{storage_key: "forged/other"}, member)
    assert Exception.message(repoint) =~ "ungoverned-file-row"
    assert Ash.get!(File, file.id, authorize?: false).storage_key == file.storage_key

    # RED: no person sets the state, an admin included, by an update or by the promotion action
    assert {:error, %Ash.Error.Invalid{}} = upd(row, :update, %{status: :active}, actor(org_id, :admin))
    assert {:error, %Ash.Error.Forbidden{}} = upd(row, :promote, %{}, actor(org_id, :admin))

    # CONTROL: the same member may update other fields of the row, and a viewer may not write at all
    assert {:ok, %{filename: "renamed.txt"}} = upd(row, :update, %{filename: "renamed.txt"}, member)
    assert {:error, %Ash.Error.Forbidden{}} = upd(row, :update, %{filename: "viewer.txt"}, actor(org_id, :viewer))
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Search index
  # ---------------------------------------------------------------------------------------------------------------

  test "SearchIndex: admins register entries; search reads only enabled entries; a vault-routed field is refused" do
    assert resource_text("psh_search_index") =~ "Only enabled entries count. A write that names a vault-routed field, or a resource the app does not know, is refused"
    assert resource_text("psh_search_index") =~ "Writes need the admin role"
    assert described("psh_search_index", "enabled") =~ "search reads only enabled entries"
    assert described("psh_search_index", "field_name") =~ "A vault-routed field is refused when the entry is written; Samen.Search skips a name that is not an attribute of the resource"

    org_id = org()
    attrs = %{org_id: org_id, resource_name: inspect(File), field_name: "filename", vector_column: "pfl_search_vector"}

    # RED: a member cannot register; CONTROL: an admin can
    assert {:error, %Ash.Error.Forbidden{}} = create(SearchIndex, attrs, actor(org_id, :member))
    assert {:ok, entry} = create(SearchIndex, attrs, actor(org_id, :admin))

    searcher = Ash.UUID.generate()
    scope = Samen.Scope.new(%{id: searcher, org_id: org_id, role: :member})
    {:ok, _} = Samen.Files.upload(%{org_id: org_id}, %{filename: "quarterly summary notes.txt", content_type: "text/plain", binary: "x"}, file_module: File, repo: Demo.Repo, allowed_content_types: ["text/plain"])
    search = fn term, resource, index -> Samen.Search.query(scope, term, resources: [resource], search_index: index, repo: Demo.Repo) end

    # CONTROL: an enabled entry finds the file
    assert [%{resource_name: "Samen.Scopes.Primitives.File"}] = search.("quarterly", File, SearchIndex)

    # RED: disabling the entry stops it being used
    assert {:ok, _} = upd(entry, :update, %{enabled: false}, actor(org_id, :admin))
    assert [] = search.("quarterly", File, SearchIndex)

    # RED: a vault-routed field and an unknown resource are refused; CONTROL: a plain field of the same resource
    # is accepted and searched, and a name that is no attribute is accepted and skipped
    create!(Notification, %{recipient_id: searcher, event_type: "zebra crossing", rendered_body: "zebra secret body"}, org_id)
    admin = actor(org_id, :admin)
    entry_for = fn resource, field -> create(SearchIndex, %{org_id: org_id, resource_name: resource, field_name: field, vector_column: "x"}, admin) end
    assert {:error, %Ash.Error.Invalid{} = vaulted} = entry_for.(inspect(Notification), "rendered_body")
    assert :field_name in error_fields(vaulted)
    assert {:error, %Ash.Error.Invalid{} = unknown} = entry_for.("Demo.NoSuchScope.Thing", "name")
    assert :resource_name in error_fields(unknown)
    assert {:ok, _} = entry_for.(inspect(Notification), "no_such_field")
    assert [] = search.("zebra", Notification, SearchIndex)
    create!(SearchIndex, %{resource_name: inspect(Notification), field_name: "event_type", vector_column: "x"}, org_id)
    assert [%{resource_name: "Samen.Scopes.Primitives.Notification"}] = search.("zebra", Notification, SearchIndex)
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Webhook
  # ---------------------------------------------------------------------------------------------------------------

  test "Webhook: admins write; a literal private or loopback address or a foreign scheme is refused on create and update" do
    assert resource_text("pwh_webhook") =~ "Writes need the admin role in the actor's own organization, and the URL is checked on every create and update"
    assert described("pwh_webhook", "url") =~ "refused for a literal private, loopback or link-local address, or a scheme other than https (http is accepted in dev and test)"
    assert described("pwh_webhook", "url") =~ "checks the resolved address again on every attempt"

    org_id = org()
    admin = actor(org_id, :admin)
    mk = fn url, a -> create(Webhook, %{org_id: org_id, url: url, signing_secret: "s-#{System.unique_integer([:positive])}"}, a) end

    # RED: a member cannot register an endpoint; CONTROL: an admin can, with a public address
    assert {:error, %Ash.Error.Forbidden{}} = mk.("https://example.com/hook", actor(org_id, :member))
    assert {:ok, hook} = mk.("https://example.com/hook", admin)

    # RED: metadata, loopback, private, link-local, IPv4-mapped and foreign-scheme addresses are refused, field-scoped to url
    for bad <- ["http://169.254.169.254/latest/meta-data/", "https://127.0.0.1/hook", "http://[::1]/hook", "https://10.0.0.5/x", "https://192.168.1.9/x", "http://[::ffff:10.0.0.1]/x", "file:///etc/passwd", "ftp://example.com/x"] do
      assert {:error, %Ash.Error.Invalid{} = err} = mk.(bad, admin)
      assert :url in error_fields(err), "#{bad} was not refused on url"
    end

    # the same check runs on update
    assert {:error, %Ash.Error.Invalid{} = err} = upd(hook, :update, %{url: "https://127.0.0.1/hook"}, admin)
    assert :url in error_fields(err)
    assert {:ok, %{url: "https://example.org/other"}} = upd(hook, :update, %{url: "https://example.org/other"}, admin)

    # outside dev and test the guard also requires https; in test (this env) http to a public host is accepted
    assert Samen.Egress.Guard.check_literal("http://example.com/x", env: :prod) == {:error, :https_required}
    assert Samen.Egress.Guard.check_literal("http://example.com/x", env: :test) == :ok
    assert Samen.Egress.Guard.check_literal("http://example.com/x", env: :dev) == :ok
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Feature flags
  # ---------------------------------------------------------------------------------------------------------------

  test "FeatureFlag: admins write; the master switch beats rollout; rollout is stable and clamped; targeting keys are limited" do
    assert described("pff_feature_flag", "enabled") =~ "When false the flag is off for everyone, whatever the rollout, rules or variants say"
    assert described("pff_feature_flag", "rollout_pct") =~ "An organization always lands in the same bucket, so raising it only adds organizations. Evaluation clamps values outside 0 to 100"
    assert described("pff_feature_flag", "target_rules") =~ "Only org_id, plan, tier, stage, role and region may be keyed on; a create or update with another attribute is refused"
    assert resource_text("pff_feature_flag") =~ "Writes need the admin role"
    assert Enum.find(table("pff_feature_flag")["fields"], &(&1["logical_name"] == "rollout_pct"))["units"] == "percent"

    org_id = org()
    admin = actor(org_id, :admin)
    mk = fn attrs, a -> create(FeatureFlag, Map.merge(%{org_id: org_id, name: "f.#{System.unique_integer([:positive])}"}, attrs), a) end

    # RED: a member cannot write; CONTROL: an admin can
    assert {:error, %Ash.Error.Forbidden{}} = mk.(%{}, actor(org_id, :member))
    assert {:ok, flag} = mk.(%{enabled: true}, admin)
    assert flag.enabled and flag.rollout_pct == 100 and flag.stage == :beta

    # RED: a rule keyed on a PII-named attribute, or on one outside the allowlist, is refused; CONTROL: plan is accepted
    rule = fn attribute -> [%{"attribute" => attribute, "op" => "eq", "values" => ["x"], "then" => "on"}] end
    for bad <- ["email", "phone", "favourite_colour"] do
      assert {:error, %Ash.Error.Invalid{} = err} = mk.(%{target_rules: rule.(bad)}, admin)
      assert :target_rules in error_fields(err), "#{bad} was not refused"
    end

    assert {:ok, _} = mk.(%{target_rules: rule.("plan")}, admin)
    assert {:error, %Ash.Error.Invalid{}} = upd(flag, :update, %{target_rules: rule.("email")}, admin)

    # evaluation: the master switch beats rollout 100; CONTROL: the same config enabled is on
    config = fn over -> Map.merge(%{enabled: true, rollout_pct: 100, stage: :beta, target_rules: [], variants: %{}}, over) end
    ev = fn over, org_key -> Samen.FeatureFlags.evaluate_config("f.demo", config.(over), org_key) end
    assert %{on: false, reason: :kill_switch} = ev.(%{enabled: false}, org_id)
    assert %{on: true} = ev.(%{}, org_id)

    # out-of-range rollout values are clamped; the same organization lands in the same bucket every time
    assert %{on: true} = ev.(%{rollout_pct: 150}, org_id)
    assert %{on: false} = ev.(%{rollout_pct: -5}, org_id)
    orgs = for _ <- 1..60, do: org()
    on_at = fn pct -> Enum.filter(orgs, &ev.(%{rollout_pct: pct}, &1).on) end
    assert on_at.(30) == on_at.(30)
    assert MapSet.subset?(MapSet.new(on_at.(30)), MapSet.new(on_at.(60)))
    assert length(on_at.(30)) < length(on_at.(60))

    # the stage label is not read by evaluation
    assert ev.(%{stage: :deprecated}, org_id) == ev.(%{stage: :ga}, org_id)
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Tags
  # ---------------------------------------------------------------------------------------------------------------

  test "Tag and Tagging: members write; a live name is unique per organization; a tag attaches to an object once and only in its organization" do
    assert resource_text("dtt_tag") =~ "Creating, updating and destroying need the member role"
    assert described("dtt_tag", "name") =~ "Two live (not archived) tags of one organization cannot share the exact text, by a database index; two organizations may"
    assert resource_text("tdt_tagging") =~ "Creating and destroying need the member role"
    assert resource_text("tdt_tagging") =~ "A tag attaches to a given object once, by a database index"

    org_a = org()
    org_b = org()
    member = actor(org_a, :member)

    # RED: a viewer cannot create a tag; CONTROL: a member can, and the colour defaults to gray
    assert {:error, %Ash.Error.Forbidden{}} = create(Tag, %{org_id: org_a, name: "vip"}, actor(org_a, :viewer))
    assert {:ok, %{color: :gray} = tag} = create(Tag, %{org_id: org_a, name: "vip"}, member)

    # RED: free hex is not a palette colour; CONTROL: a palette colour is
    assert {:error, %Ash.Error.Invalid{}} = create(Tag, %{org_id: org_a, name: "hex", color: "#ff0000"}, member)
    assert {:ok, %{color: :teal}} = create(Tag, %{org_id: org_a, name: "teal one", color: :teal}, member)

    # RED: the same live name in the same organization is refused; CONTROL: another organization may reuse it
    assert {:error, dup} = create(Tag, %{org_id: org_a, name: "vip"}, member)
    assert Exception.message(dup) =~ "dtt_tag_org_name_live_index"
    assert {:ok, other_tag} = create(Tag, %{org_id: org_b, name: "vip"}, actor(org_b, :member))

    # tagging: a member attaches a tag to an object once
    assert described("tdt_tagging", "subject_id") =~ "A create is refused unless that row exists in the same organization and is not archived"
    place = fn org_id -> create!(Location, %{name: "Depot"}, org_id) end
    subjects = %{org_a => place.(org_a).id, org_b => place.(org_b).id}
    attach_to = fn subject, key -> create(Tagging, %{org_id: org_a, tag_id: tag.id, subject_key: key, subject_id: subject}, member) end

    # RED: a row of another organization, no row at all, an archived row and an unknown kind are each refused
    archived = place.(org_a)
    :ok = Ash.destroy!(archived, authorize?: false)
    for subject <- [subjects[org_b], Ash.UUID.generate(), archived.id] do
      assert {:error, %Ash.Error.Invalid{} = err} = attach_to.(subject, "locations_scope.location")
      assert :subject_id in error_fields(err)
    end

    assert {:error, %Ash.Error.Invalid{} = unknown} = attach_to.(subjects[org_a], "locations_scope.nothing")
    assert :subject_key in error_fields(unknown)

    attach = fn tag_id, a, org_id -> create(Tagging, %{org_id: org_id, tag_id: tag_id, subject_key: "locations_scope.location", subject_id: subjects[org_id]}, a) end
    assert {:error, %Ash.Error.Forbidden{}} = attach.(tag.id, actor(org_a, :viewer), org_a)
    assert {:ok, tagging} = attach.(tag.id, member, org_a)
    assert {:error, dup_attach} = attach.(tag.id, member, org_a)
    assert Exception.message(dup_attach) =~ "tdt_tagging_tag_subject_index"

    # RED: another organization's tag cannot be attached; CONTROL: that organization's own tag attaches in its own organization
    assert {:error, %Ash.Error.Invalid{} = foreign} = attach.(other_tag.id, member, org_a)
    assert Exception.message(foreign) =~ ~r/tag/i
    assert {:ok, _} = attach.(other_tag.id, actor(org_b, :member), org_b)

    # detaching destroys the row; a viewer cannot
    assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(tagging, actor: actor(org_a, :viewer))
    assert :ok = Ash.destroy(tagging, actor: member)
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Locations
  # ---------------------------------------------------------------------------------------------------------------

  test "Location: members write, another organization cannot see the row" do
    assert resource_text("dll_location") =~ "Creating, updating and destroying need the member role; reads are limited to the actor's own organization"
    assert resource_text("dll_location") =~ "No coordinates are stored"
    refute Enum.any?(table("dll_location")["fields"], &(&1["logical_name"] in ["latitude", "longitude", "geometry"]))

    org_a = org()
    org_b = org()
    attrs = %{org_id: org_a, name: "Springfield Warehouse"}

    assert {:error, %Ash.Error.Forbidden{}} = create(Location, attrs, actor(org_a, :viewer))
    assert {:ok, place} = create(Location, attrs, actor(org_a, :member))

    assert [%{id: id}] = Ash.read!(Location, actor: actor(org_a, :viewer))
    assert id == place.id
    assert [] = Ash.read!(Location, actor: actor(org_b, :admin))
    assert {:error, %Ash.Error.Forbidden{}} = upd(place, :update, %{name: "Moved"}, actor(org_b, :admin))
    assert {:ok, %{name: "Moved"}} = upd(place, :update, %{name: "Moved"}, actor(org_a, :member))
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Calendar
  # ---------------------------------------------------------------------------------------------------------------

  test "Event recurrence: a malformed rule is refused on create and update; expansion is bounded and keeps the UTC time of day" do
    rule_text = described("dce_event", "recurrence")
    assert rule_text =~ "A create or update with a malformed rule is refused; one expansion lists at most 366 occurrences"
    assert rule_text =~ "freq (daily, weekly, monthly or yearly), interval (1 by default), and optional count and until"
    assert described("dce_event", "starts_at") =~ "A recurring event repeats at this same UTC time of day"
    assert described("dce_event", "timezone") =~ "A repeating event stays at the same local time in it"

    org_id = org()
    member = actor(org_id, :member)
    starts = ~U[2026-01-31 09:30:00.000000Z]
    mk = fn attrs, a -> create(Event, Map.merge(%{org_id: org_id, title: "Standup", starts_at: starts}, attrs), a) end

    # RED: unknown frequency, zero interval, negative count, and an unparseable until are each refused on recurrence
    for bad <- [%{"freq" => "hourly"}, %{"freq" => "daily", "interval" => 0}, %{"freq" => "daily", "count" => -1}, %{"freq" => "daily", "until" => "not a date"}, %{"interval" => 2}] do
      assert {:error, %Ash.Error.Invalid{} = err} = mk.(%{recurrence: bad}, member)
      assert :recurrence in error_fields(err), "#{inspect(bad)} was accepted"
    end

    # CONTROL: a well-formed rule, and no rule at all, are accepted; the kind defaults to event
    assert {:ok, %{kind: :event} = event} = mk.(%{recurrence: %{"freq" => "monthly", "interval" => 1, "count" => 3}}, member)
    assert {:ok, %{recurrence: nil}} = mk.(%{}, member)
    assert {:error, %Ash.Error.Invalid{} = upd_err} = upd(event, :update, %{recurrence: %{"freq" => "hourly"}}, member)
    assert :recurrence in error_fields(upd_err)

    # RED: an end before the start is refused; CONTROL: a later end is accepted
    assert described("dce_event", "ends_at") =~ "A write that puts it before the start is refused"
    assert {:error, %Ash.Error.Invalid{} = end_err} = mk.(%{ends_at: DateTime.add(starts, -60)}, member)
    assert :ends_at in error_fields(end_err)
    assert {:ok, _} = mk.(%{ends_at: DateTime.add(starts, 3600)}, member)

    # RED: a viewer cannot write; CONTROL: a member did above
    assert {:error, %Ash.Error.Forbidden{}} = mk.(%{}, actor(org_id, :viewer))

    # expansion: capped at 366, honours count and until, month steps clamp to the month's length, time of day is held
    alias Samen.Scopes.Calendar.Recurrence
    far = DateTime.add(starts, 5_000, :day)
    assert length(Recurrence.expand(starts, %{freq: :daily}, starts, far)) == 366
    assert length(Recurrence.expand(starts, %{freq: :daily, count: 5}, starts, far)) == 5
    assert length(Recurrence.expand(starts, %{freq: :daily, until: DateTime.add(starts, 2, :day)}, starts, far)) == 3
    assert [~U[2026-01-31 09:30:00.000000Z], ~U[2026-02-28 09:30:00.000000Z], ~U[2026-03-31 09:30:00.000000Z]] = Recurrence.expand(starts, %{freq: :monthly, count: 3}, starts, far)
    assert Recurrence.freqs() == [:daily, :weekly, :monthly, :yearly]
  end

  # ---------------------------------------------------------------------------------------------------------------
  # Analytics
  # ---------------------------------------------------------------------------------------------------------------

  test "ProductEvent: track writes registered events with a derived kind and a pseudonymous actor; unregistered or personal-data-shaped input writes nothing" do
    assert resource_text("pae_product_event") =~ "no person can create one directly"
    assert described("pae_product_event", "event_name") =~ "refuses any name outside its catalog before writing"
    assert described("pae_product_event", "props") =~ "only keys registered for the event are accepted"
    assert described("pae_product_event", "entity_ref") =~ "refuses the whole event when the value looks like personal data or a vault token"
    assert described("pae_product_event", "actor_ref") =~ "never the user id"
    assert described("pae_product_event", "event_kind") =~ "set by Samen.Analytics.track from the event name"

    prev = Application.get_env(:samen_core, :kms_adapter)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    on_exit(fn -> if prev, do: Application.put_env(:samen_core, :kms_adapter, prev), else: Application.delete_env(:samen_core, :kms_adapter) end)

    org_id = org()
    count = fn -> ProductEvent |> Ash.Query.filter(org_id == ^org_id) |> Ash.read!(authorize?: false) |> length() end

    # RED: an unregistered name, an unregistered prop key, a personal-data-shaped value and a personal-data-shaped
    # entity_ref each write nothing
    assert {:error, :unregistered_event} = Samen.Analytics.track(%{org_id: org_id, event_name: "made.up"})
    assert {:error, {:unregistered_prop_key, "note"}} = Samen.Analytics.track(%{org_id: org_id, event_name: "record.created", props: %{"note" => "hi"}})
    assert {:error, :pii_rejected} = Samen.Analytics.track(%{org_id: org_id, event_name: "search.used", props: %{"surface" => "alice@example.com"}})
    assert {:error, :pii_rejected} = Samen.Analytics.track(%{org_id: org_id, event_name: "record.created", entity_ref: "alice@example.com"})
    assert count.() == 0

    # CONTROL: a registered event with a registered key writes one row, the kind comes from the name,
    # the time defaults to capture, and no subject means no actor_ref
    assert {:ok, pae} = Samen.Analytics.track(%{org_id: org_id, event_name: "record.created", entity_ref: "rec-42", props: %{"resource" => "contact"}})
    assert pae.event_kind == :record and pae.actor_ref == nil and pae.props == %{"resource" => "contact"}
    assert DateTime.diff(DateTime.utc_now(), pae.occurred_at, :second) in 0..5
    assert count.() == 1

    # the actor is a keyed pseudonym of the subject, not the subject id
    subject = Ash.UUID.generate()
    {:ok, _} = Samen.Kms.adapter().generate_subject_key(subject)
    assert {:ok, %{actor_ref: ref, event_kind: :session}} = Samen.Analytics.track(%{org_id: org_id, event_name: "session.signed_in", subject_id: subject})
    assert is_binary(ref) and ref != subject
    assert {:ok, ref} == Samen.WideEvent.for_subject(subject)

    # RED: no person creates one, an admin included; CONTROL: the two captured rows are read inside the organization only
    attrs = %{org_id: org_id, event_name: :"record.created", occurred_at: DateTime.utc_now() |> DateTime.truncate(:second)}
    assert {:error, %Ash.Error.Forbidden{}} = create(ProductEvent, attrs, actor(org_id, :admin), :append)
    assert length(Ash.read!(ProductEvent, actor: actor(org_id, :viewer))) == 2
    assert [] = Ash.read!(ProductEvent, actor: actor(org(), :admin))
  end
end
