defmodule Samen.Web.ReplayPlayerTest do
  @moduledoc """
  ADR-052 §2.3 (P3) — the replay PLAYER end to end: a REAL session recorded by the P2 recorder
  over the REAL `Samen.Web.CRM.ContactsLive` and the vault-routed `Samen.Scopes.Crm.Person`
  (`full_name`, `emails`, `phones` vaulted; seeded with distinctive plaintext sentinels), played
  back through `Samen.Web.Replay.PlayerLive` on each plane.

  Like `replay_recorder_test.exs`, samen_web carries no `lazy_html`, so a connected
  `Phoenix.LiveViewTest` session cannot run: each test drives the CONNECTED player socket
  through the real `on_mount` (`Samen.Web.TenantAuthz` on the tenant plane; the operator
  identity `Samen.Web.Operator.Authz` would have assigned on the operator plane), the real
  `mount/3`, and the real batch function `show/2`, then renders `render/1` and reads the
  `srcdoc` document the player built.

  Masking watch-list (CLAUDE.md, `Samen.MaskingCase`): GREEN tenant admin + operator-with-grant
  clear; RED operator-without-grant `••••`, never plaintext, never `vt_`; SABOTAGE twin.
  Red paths R8 (plane, grant, shred, viewer-not-recorder), R9 (no session → nothing; expiry
  stops the next batch), R10 (one token-only audit row per open), tenant authz (non-admin,
  cross-org), inert rendering (no phx- binding can run).
  """
  import Samen.VaultTokenAssert
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  alias Samen.FeatureFlags.Cache
  alias Samen.Replay
  alias Samen.Replay.Capture
  alias Samen.Reveal.Grants
  alias Samen.Web.Replay.{Access, IndexLive, PlayerLive, Renderer}
  alias Samen.Scopes.Identity.{Membership, User}
  alias Samen.WebTest.ReplayRecording

  @operator_org "0f000000-0000-4000-8000-0000000000ee"

  # A view whose template loops over an integer assign, as any `1..@count` template does: a
  # stored row (untrusted) chooses the integer.
  defmodule LoopView do
    @moduledoc false
    use Phoenix.Component

    def render(assigns) do
      ~H"""
      <p :for={i <- 1..@n} class="row">row-{i}</p>
      """
    end
  end

  # A view whose template does not finish by the render deadline.
  defmodule SlowView do
    @moduledoc false
    use Phoenix.Component

    def render(assigns) do
      ~H"""
      <p>{Process.sleep(@ms)}slow</p>
      """
    end
  end
  @first "Aurelia"
  @last "Sentinelson"

  setup do
    # (shared mode comes from Samen.WebTest.DataCase via Samen.TestSandbox.shared!/1)
    Cache.invalidate_all()

    on_exit(fn ->
      Cache.invalidate_all()
      Replay.erase_runtime_config()
      Capture.detach()
    end)

    seeded = Seeds.seed_all()
    ReplayRecording.start_capture!([seeded.org_id])
    id = ReplayRecording.record_contacts!(seeded.org_id, build_mount(:crm, []))

    %{
      seeded: seeded,
      org: seeded.org_id,
      person_id: seeded.crm.person.id,
      replay_id: id,
      operator: Ash.UUID.generate()
    }
  end

  # -- harness --------------------------------------------------------------------------

  # The recorded references to what every contact has. The operator's own fields (`x_…`) are recorded too, and are empty here.
  defp shown(socket) do
    refs = Enum.reject(socket.assigns.refs, &String.starts_with?(&1.attribute, "x_"))
    assert refs != []
    refs
  end

  defp sentinels, do: [@first, @last, Seeds.contact_email()]

  defp user!(org_id, role) do
    user =
      User
      |> Ash.Changeset.for_create(:create, %{
        org_id: org_id,
        handle: "viewer#{System.unique_integer([:positive])}",
        full_name: %Samen.Type.FullName{first: "Viewer", last: "Person"},
        emails: [%{address: "viewer@example.test"}]
      })
      |> Ash.create!(authorize?: false)

    Membership
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, user_id: user.id, role: role})
    |> Ash.create!(authorize?: false)

    user
  end

  defp connected_socket do
    %Phoenix.LiveView.Socket{
      transport_pid: self(),
      router: Samen.WebTest.SecurityRouter,
      endpoint: Samen.WebTest.SecurityEndpoint,
      private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}},
      assigns: %{__changed__: %{}, flash: %{}}
    }
  end

  # The tenant player on the settings mount, through the REAL TenantAuthz on_mount.
  defp tenant_player(module \\ PlayerLive, org, replay_id, user_id, extra \\ %{}) do
    mount = build_mount(:settings)

    session = %{
      "samen_mount" => Samen.Web.Mount.to_session(mount),
      "samen_current_user" => user_id
    }

    params = Map.merge(%{"id" => replay_id, "org" => org}, extra)
    {:cont, socket} = Samen.Web.TenantAuthz.on_mount(:require_tenant, params, session, connected_socket())
    {:ok, socket} = module.mount(params, session, socket)
    socket
  end

  # The operator player on the operator workspace mount, with the identity T146 assigns.
  defp operator_player(module \\ PlayerLive, org, replay_id, operator_id) do
    mount = build_operator_mount(@operator_org)
    session = %{"samen_mount" => Samen.Web.Mount.to_session(mount)}
    params = %{"org_id" => org, "id" => replay_id}
    socket = with_operator_identity(connected_socket(), operator_id)
    {:ok, socket} = module.mount(params, session, socket)
    socket
  end

  defp page(socket, module \\ PlayerLive), do: render_html(module, socket.assigns)

  defp audit_rows do
    %{rows: rows} =
      Repo.query!(
        "SELECT aud_subject_id, aud_actor_id, aud_correlation_id::text, aud_detail " <>
          "FROM aud_event WHERE aud_event_type = 'replay.viewed' ORDER BY aud_occurred_at"
      )

    rows
  end

  defp grant!(operator_id, subject_id, org) do
    {:ok, req} =
      Grants.request(%{
        subject_id: subject_id,
        requestor_id: operator_id,
        reason: "ticket 4242 replay review",
        org_id: org
      })

    {:ok, grant} = Grants.approve(req, %{granted_by: Ash.UUID.generate(), org_id: org})
    grant
  end

  # A replay session of ONE mount frame written with raw SQL — past the store and RowGuard, as
  # anyone with database write access could.
  defp hostile_replay!(org, payload) do
    %{rows: [[sid]]} =
      Repo.query!(
        "INSERT INTO replay_session (rps_view, rps_started_at, rps_frame_count, rps_org_id, rps_inserted_at, rps_updated_at) " <>
          "VALUES ('Samen.Web.AI.AgentLive', now(), 1, $1::uuid, now(), now()) RETURNING rps_id::text",
        [Ecto.UUID.dump!(org)]
      )

    Repo.query!(
      "INSERT INTO replay_frame (rpf_session_id, rpf_seq, rpf_kind, rpf_at_ms, rpf_payload, rpf_org_id, rpf_inserted_at, rpf_updated_at) " <>
        "VALUES ($1::uuid, 1, 'mount', 0, $2::text::jsonb, $3::uuid, now(), now())",
      [Ecto.UUID.dump!(sid), payload, Ecto.UUID.dump!(org)]
    )

    sid
  end

  # The number of repo queries `fun` issues, its wall time (ms) and its result.
  defp count_queries(fun) do
    test_pid = self()
    id = "player-n1-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        id,
        [:samen, :web_test, :repo, :query],
        fn _, _, _, _ -> send(test_pid, :q) end,
        nil
      )

    {us, result} = :timer.tc(fun)
    :telemetry.detach(id)
    {drain_queries(0), div(us, 1000), result}
  end

  defp drain_queries(n) do
    receive do
      :q -> drain_queries(n + 1)
    after
      0 -> n
    end
  end

  # The frame that shows the listed contacts (mount → params → render: index 2).
  @list_frame 2

  defp at_list(socket), do: PlayerLive.show(socket, @list_frame)

  # -- R8 ---------------------------------------------------------------------------------

  describe "R8 — the player resolves every reference on the VIEWER's plane" do
    test "GREEN tenant admin: the referenced fields render CLEAR (current values)", ctx do
      user = user!(ctx.org, :admin)
      socket = ctx.org |> tenant_player(ctx.replay_id, user.id) |> at_list()

      assert socket.assigns.state == :open
      srcdoc = socket.assigns.frame_html
      assert is_binary(srcdoc)

      for s <- sentinels(), do: assert(srcdoc =~ s, "tenant admin should see #{s} clear")

      [name] = for r <- socket.assigns.refs, r.attribute == "full_name", do: r.outcome
      assert name == :clear
      refute_vault_token(srcdoc)
      # The page labels the values as CURRENT.
      assert page(socket) =~ "values are CURRENT"
    end

    test "GREEN operator WITH a live reveal grant on the subject: clear through the vault chokepoint",
         ctx do
      open_impersonation!(ctx.operator, ctx.org)
      grant!(ctx.operator, ctx.person_id, ctx.org)

      socket = ctx.org |> operator_player(ctx.replay_id, ctx.operator) |> at_list()
      assert socket.assigns.state == :open
      srcdoc = socket.assigns.frame_html

      assert srcdoc =~ @first
      assert Enum.all?(shown(socket), &(&1.outcome == :clear))
      refute_vault_token(srcdoc)
    end

    test "RED operator WITHOUT a grant: •••• in the frame, never plaintext, never a vt_ token", ctx do
      open_impersonation!(ctx.operator, ctx.org)

      socket = ctx.org |> operator_player(ctx.replay_id, ctx.operator) |> at_list()
      assert socket.assigns.state == :open

      assert_masked_dom!(socket.assigns.frame_html, sentinels())
      assert Enum.all?(shown(socket), &(&1.outcome == :masked))
      # The whole player page (srcdoc attribute included) carries no plaintext and no token.
      outer = page(socket)
      for s <- sentinels(), do: refute(outer =~ s)
      refute_vault_token(outer)
    end

    test "SABOTAGE twin: the mask scan is refutable — the same recording flipped to the tenant plane leaks",
         ctx do
      open_impersonation!(ctx.operator, ctx.org)
      masked = ctx.org |> operator_player(ctx.replay_id, ctx.operator) |> at_list()
      user = user!(ctx.org, :admin)
      clear = ctx.org |> tenant_player(ctx.replay_id, user.id) |> at_list()

      # The ONLY difference is the viewer's plane: the recording is the same row.
      assert_masked_dom!(masked.assigns.frame_html, sentinels())
      assert_leak_detected!(clear.assigns.frame_html, @first)

      assert_raise ExUnit.AssertionError, fn ->
        assert_masked_dom!(clear.assigns.frame_html, sentinels())
      end
    end

    test "after Samen.Erasure.shred of the subject the frame shows the erased placeholder", ctx do
      user = user!(ctx.org, :admin)
      before = ctx.org |> tenant_player(ctx.replay_id, user.id) |> at_list()
      assert before.assigns.frame_html =~ @first

      {:ok, _} = Samen.Erasure.shred(ctx.person_id, repo: Repo, org_id: ctx.org)

      socket = ctx.org |> tenant_player(ctx.replay_id, user.id) |> at_list()
      srcdoc = socket.assigns.frame_html
      assert srcdoc =~ "[erased]"
      for s <- sentinels(), do: refute(srcdoc =~ s)
      assert Enum.all?(shown(socket), &(&1.outcome == :shredded))
    end

    # claim-evidence RP12: the email/phone cells used to fall through to "—" (the "no email"
    # glyph) for a placeholder. They now show the placeholder, like every other cell.
    test "email and phone cells: •••• without a grant, [erased] after shred — never the empty —",
         ctx do
      cells = fn html ->
        for class <- ~w(p-email p-phone) do
          [_, inner] = Regex.run(~r/class="#{class}"[^>]*>(.*?)</s, html)
          String.trim(inner)
        end
      end

      open_impersonation!(ctx.operator, ctx.org)
      masked = ctx.org |> operator_player(ctx.replay_id, ctx.operator) |> at_list()
      assert cells.(masked.assigns.frame_html) == ["••••", "••••"]

      user = user!(ctx.org, :admin)
      clear = ctx.org |> tenant_player(ctx.replay_id, user.id) |> at_list()
      assert cells.(clear.assigns.frame_html) == [Seeds.contact_email(), Seeds.contact_phone()]

      {:ok, _} = Samen.Erasure.shred(ctx.person_id, repo: Repo, org_id: ctx.org)
      erased = ctx.org |> tenant_player(ctx.replay_id, user.id) |> at_list()
      assert cells.(erased.assigns.frame_html) == ["[erased]", "[erased]"]
    end

    # ADR-052 §2.4.1 (P3 gate note 9): a frame batch over a full contacts page cost one vault
    # read per vault field per row (tenant), plus a suspension check, a grant read and a
    # custom-bag catalog read per field / row (operator) — 151 / 351 queries for 51 rows. The
    # grant/suspension decisions, the vault rows and the bag catalog are now read once per
    # batch; outcomes and deny-on-read are unchanged (the tests above and below).
    test "a frame batch over a full 50-row contacts page costs the same queries as a 1-row one",
         ctx do
      user = user!(ctx.org, :admin)
      open_impersonation!(ctx.operator, ctx.org)

      measure = fn replay_id ->
        tenant = tenant_player(ctx.org, replay_id, user.id)
        operator = operator_player(ctx.org, replay_id, ctx.operator)
        {t, t_ms, t_socket} = count_queries(fn -> at_list(tenant) end)
        {o, o_ms, o_socket} = count_queries(fn -> at_list(operator) end)
        %{tenant: {t, t_ms, t_socket}, operator: {o, o_ms, o_socket}}
      end

      one = measure.(ctx.replay_id)

      for i <- 1..50 do
        Samen.Scopes.Crm.Person
        |> Ash.Changeset.for_create(
          :create,
          %{
            org_id: ctx.org,
            display_name: "Row #{i}",
            full_name: %Samen.Type.FullName{first: "Row#{i}", last: "Person"},
            emails: [%{label: "work", address: "row#{i}@example.test"}],
            phones: [%{label: "mobile", number: "+1555010#{String.pad_leading("#{i}", 4, "0")}"}],
            custom: %{"lifecycle_stage" => "lead"}
          },
          authorize?: false
        )
        |> Ash.create!()
      end

      fifty_one = measure.(ReplayRecording.record_contacts!(ctx.org, build_mount(:crm, [])))

      {_, _, t_socket} = fifty_one.tenant
      {_, _, o_socket} = fifty_one.operator
      # A full page: 50 rows on screen (the 51st person is past the page).
      assert length(for r <- t_socket.assigns.refs, r.attribute == "full_name", do: r) == 50
      assert t_socket.assigns.frame_html =~ "Row"
      assert Enum.all?(shown(o_socket), &(&1.outcome == :masked))

      IO.puts(
        "\n[player N+1] 50-row frame: tenant #{elem(fifty_one.tenant, 0)} queries " <>
          "(#{elem(fifty_one.tenant, 1)} ms), operator #{elem(fifty_one.operator, 0)} queries " <>
          "(#{elem(fifty_one.operator, 1)} ms); 1-row frame: tenant #{elem(one.tenant, 0)}, " <>
          "operator #{elem(one.operator, 0)}"
      )

      assert elem(fifty_one.tenant, 0) == elem(one.tenant, 0)
      assert elem(fifty_one.operator, 0) == elem(one.operator, 0)
    end

    test "a reveal grant revoked mid-playback masks the very next frame batch", ctx do
      open_impersonation!(ctx.operator, ctx.org)
      grant = grant!(ctx.operator, ctx.person_id, ctx.org)

      socket = ctx.org |> operator_player(ctx.replay_id, ctx.operator) |> at_list()
      assert socket.assigns.frame_html =~ @first

      {:ok, _} = Grants.revoke(grant.id)
      socket = PlayerLive.show(socket, @list_frame + 1)

      assert socket.assigns.state == :open
      assert_masked_dom!(socket.assigns.frame_html, sentinels())
    end
  end

  # -- R9 ---------------------------------------------------------------------------------

  describe "R9 — watching is impersonating" do
    test "no active impersonation session: denied — nothing read, nothing rendered, nothing written",
         ctx do
      socket = operator_player(ctx.org, ctx.replay_id, ctx.operator)

      assert socket.assigns.state == :denied
      assert socket.assigns.deny_reason == :no_session
      assert socket.assigns.frames == []
      assert socket.assigns.frame_html == nil
      assert audit_rows() == []

      html = page(socket)
      assert html =~ ~s(id="replay-denied")
      assert html =~ ~s(id="open-session-form")
      refute html =~ ~s(id="replay-frame")
      refute html =~ "Contacts"

      # Positive control: the same operator WITH a session is let in.
      open_impersonation!(ctx.operator, ctx.org)
      assert operator_player(ctx.org, ctx.replay_id, ctx.operator).assigns.state == :open
    end

    test "a session that ends mid-playback stops the next batch: nothing more is rendered", ctx do
      session = open_impersonation!(ctx.operator, ctx.org)
      socket = operator_player(ctx.org, ctx.replay_id, ctx.operator)
      assert socket.assigns.state == :open
      assert is_binary(socket.assigns.frame_html)

      {:ok, _} = Samen.Impersonation.close(session.id)
      socket = PlayerLive.show(socket, 1)

      assert socket.assigns.state == :stopped
      assert socket.assigns.frame_html == nil
      assert socket.assigns.frames == []
      assert socket.assigns.refs == []
      refute page(socket) =~ ~s(id="replay-frame")
      # A stopped player ignores further batches.
      assert PlayerLive.show(socket, 2).assigns.frame_html == nil
    end

    test "the dead render reads and writes nothing (the open happens on the connected mount)", ctx do
      open_impersonation!(ctx.operator, ctx.org)
      mount = build_operator_mount(@operator_org)
      session = %{"samen_mount" => Samen.Web.Mount.to_session(mount)}
      socket = with_operator_identity(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}, ctx.operator)

      {:ok, socket} = PlayerLive.mount(%{"org_id" => ctx.org, "id" => ctx.replay_id}, session, socket)
      assert socket.assigns.state == :connecting
      assert socket.assigns.frames == []
      assert audit_rows() == []
    end
  end

  # -- R10 --------------------------------------------------------------------------------

  describe "R10 — every open writes exactly one token-only aud_event" do
    test "operator: one replay.viewed row per open (ids + a bounded detail), none per frame", ctx do
      session = open_impersonation!(ctx.operator, ctx.org)
      socket = operator_player(ctx.org, ctx.replay_id, ctx.operator)

      assert [[subject, actor, correlation, detail]] = audit_rows()
      assert subject == ctx.replay_id
      assert actor == ctx.operator
      assert correlation == session.id
      assert detail == "event=replay.viewed plane=operator"

      # Stepping frames is not an open.
      socket = PlayerLive.show(socket, 1)
      _ = PlayerLive.show(socket, 3)
      assert length(audit_rows()) == 1

      # A second open is a second row.
      _ = operator_player(ctx.org, ctx.replay_id, ctx.operator)
      assert length(audit_rows()) == 2

      # Token-only: no plaintext, no reason text in the row.
      text = inspect(audit_rows())
      for s <- sentinels(), do: refute(text =~ s)
      refute text =~ "ticket"
    end

    test "tenant admin: one row, the principal as actor, no impersonation correlation", ctx do
      user = user!(ctx.org, :admin)
      _ = tenant_player(ctx.org, ctx.replay_id, user.id)
      assert [[subject, actor, nil, "event=replay.viewed plane=tenant"]] = audit_rows()
      assert subject == ctx.replay_id
      assert actor == user.id
    end
  end

  # -- tenant authz ------------------------------------------------------------------------

  describe "tenant plane: only an admin-class member of the SAME org" do
    test "a non-admin member is denied: nothing read, nothing written", ctx do
      member = user!(ctx.org, :member)
      socket = tenant_player(ctx.org, ctx.replay_id, member.id)

      assert socket.assigns.state == :denied
      assert socket.assigns.deny_reason == :not_admin
      assert socket.assigns.frames == []
      assert audit_rows() == []
      refute page(socket) =~ ~s(id="replay-frame")

      # Positive control: an owner is admin-class.
      owner = user!(ctx.org, :owner)
      assert tenant_player(ctx.org, ctx.replay_id, owner.id).assigns.state == :open
    end

    test "a cross-org admin is denied: by the pinned org set (armed) and by membership (disarmed)",
         ctx do
      other = Ash.UUID.generate()
      admin_elsewhere = user!(other, :admin)

      # Disarmed: `?org=` names the victim org, but the principal holds no membership there.
      socket = tenant_player(ctx.org, ctx.replay_id, admin_elsewhere.id)
      assert socket.assigns.deny_reason == :not_admin

      # Armed: the principal's pinned authorized org set excludes the victim org.
      pinned = %{
        assigns: %{
          samen_mount: build_mount(:settings),
          samen_authorized_orgs: [other]
        }
      }

      assert Access.authorize(pinned, ctx.org, admin_elsewhere.id) == {:error, :cross_org}
      assert {:ok, _} = Access.authorize(pinned, other, admin_elsewhere.id)

      # In its OWN org that admin cannot load this org's replay (OrgScope on the session).
      socket = tenant_player(other, ctx.replay_id, admin_elsewhere.id)
      assert socket.assigns.state == :not_found
      assert audit_rows() == []
    end

    test "an unavailable load renders the kit error state, never 'No such replay'; a missing replay still says so", ctx do
      admin = user!(ctx.org, :admin)
      socket = tenant_player(ctx.org, ctx.replay_id, admin.id)
      assert socket.assigns.state == :open

      unavailable = page(%{assigns: Map.put(socket.assigns, :state, :unavailable)})
      assert unavailable =~ ~s(id="replay-unavailable")
      assert unavailable =~ "could not be loaded"
      refute unavailable =~ "No such replay"

      missing = page(%{assigns: Map.put(socket.assigns, :state, :not_found)})
      assert missing =~ "No such replay in this org."
      refute missing =~ ~s(id="replay-unavailable")
    end

    test "RED: a load that really fails (the frame read) opens as :unavailable, renders the error card, and leaks no id or reason", ctx do
      admin = user!(ctx.org, :admin)

      # Positive control through the same seam: unbroken, the replay opens.
      assert tenant_player(ctx.org, ctx.replay_id, admin.id).assigns.state == :open

      # Break the frame read for real (the session read still succeeds): DDL is transactional, so the sandbox restores it.
      Repo.query!("ALTER TABLE replay_frame RENAME TO replay_frame_gone")

      {socket, log} =
        try do
          ExUnit.CaptureLog.with_log(fn -> tenant_player(ctx.org, ctx.replay_id, admin.id) end)
        after
          Repo.query!("ALTER TABLE replay_frame_gone RENAME TO replay_frame")
        end

      assert log =~ "read=replay_player_load"
      assert socket.assigns.state == :unavailable
      html = page(socket)
      assert html =~ ~s(id="replay-unavailable")
      refute html =~ "No such replay"
      refute html =~ ctx.replay_id
      refute html =~ "replay_frame"
      refute html =~ "undefined_table"
    end

    test "fail closed: no org, no plane, no pinned org set" do
      admin_org = Ash.UUID.generate()
      admin = user!(admin_org, :admin)
      settings = build_mount(:settings)

      # Positive control: the same admin, mount and org with an org set is let in.
      assert {:ok, %{plane: :tenant, viewer_id: viewer}} =
               Access.authorize(%{assigns: %{samen_mount: settings, samen_authorized_orgs: :unconstrained}}, admin_org, admin.id)

      assert viewer == admin.id

      assert Access.authorize(%{assigns: %{samen_mount: settings, samen_authorized_orgs: :unconstrained}}, nil, admin.id) ==
               {:error, :no_org}

      # No pinned org set at all (never produced by TenantAuthz) → not this org.
      assert Access.authorize(%{assigns: %{samen_mount: settings}}, admin_org, admin.id) == {:error, :cross_org}
      # No mount, or an aggregate mount → no plane to watch on.
      assert Access.authorize(%{assigns: %{samen_authorized_orgs: :unconstrained}}, admin_org, admin.id) ==
               {:error, :no_plane}

      aggregate = %{settings | scope_kind: :aggregate}

      assert Access.authorize(%{assigns: %{samen_mount: aggregate, samen_authorized_orgs: :unconstrained}}, admin_org, admin.id) ==
               {:error, :no_plane}

      # No principal → not an admin.
      assert Access.authorize(%{assigns: %{samen_mount: settings, samen_authorized_orgs: :unconstrained}}, admin_org, nil) ==
               {:error, :not_admin}
    end

    test "an operator-plane (impersonated) settings mount is refused — operators watch from the console",
         ctx do
      user = user!(ctx.org, :admin)

      socket = %{
        assigns: %{
          samen_mount: build_mount(:settings, plane: :operator, target_org_id: ctx.org),
          samen_authorized_orgs: :unconstrained
        }
      }

      assert Access.authorize(socket, ctx.org, user.id) == {:error, :operator_plane}
      assert Access.authorize(socket, "not-an-org", user.id) == {:error, :no_org}
    end
  end

  # -- inert rendering -----------------------------------------------------------------------

  describe "rendering has no side effects" do
    test "the srcdoc has no phx- binding and no script; the iframe sandbox forbids scripts", ctx do
      user = user!(ctx.org, :admin)
      socket = ctx.org |> tenant_player(ctx.replay_id, user.id) |> at_list()
      srcdoc = socket.assigns.frame_html

      # Positive control: the recorded view's own render IS full of bindings.
      view_mount = socket.assigns.view_mount
      assert %Samen.Web.Mount{scope_kind: :crm} = view_mount
      %{value: raw_assigns} = Samen.Replay.Player.resolve(Samen.Replay.Player.assigns_at(socket.assigns.frames, @list_frame), %Samen.Scope{actor: %{org_id: ctx.org, plane: :tenant}})
      raw = render_html(Samen.Web.CRM.ContactsLive, Map.put(raw_assigns, :samen_mount, view_mount))
      assert raw =~ "phx-"

      refute srcdoc =~ "phx-"
      refute srcdoc =~ ~r/<script/i
      assert srcdoc =~ "default-src 'none'"

      html = page(socket)
      [iframe] = Regex.run(~r/<iframe[^>]*id="replay-frame"[^>]*>/, html)
      assert iframe =~ ~s(sandbox="")
      refute iframe =~ "allow-scripts"
      refute iframe =~ "allow-same-origin"
    end

    test "inert/1 strips bindings, handlers and scripts from rendered HTML" do
      html =
        ~S|<div phx-click="delete" phx-value-id="1" onclick="x()">ok on file</div>| <>
          ~S|<script>alert(1)</script><a href="javascript:void(0)" phx-hook="H">a</a>|

      out = Renderer.inert(html)
      refute out =~ "phx-"
      refute out =~ "onclick"
      refute out =~ "<script"
      refute out =~ "javascript:"
      # Text is untouched.
      assert out =~ "ok on file"
    end

    test "inert/1 strips meta refresh, base and link — they act with no script" do
      html =
        ~S|<p>kept text</p><meta http-equiv="refresh" content="0;url=https://evil.example/">| <>
          ~S|<META HTTP-EQUIV=refresh content=0;url=https://evil.example/><base href="https://evil.example/">| <>
          ~S|<link rel="prefetch" href="https://evil.example/"><a href="/crm">link</a>|

      out = Renderer.inert(html)
      refute out =~ ~r/<meta/i
      refute out =~ ~r/<base/i
      refute out =~ ~r/<link/i
      refute out =~ "evil.example"
      # Positive control: content and ordinary elements are untouched.
      assert out =~ "<p>kept text</p>"
      assert out =~ ~S|<a href="/crm">link</a>|
    end

    test "a render is bounded: a template made unbounded by stored data is :render_failed, the player lives" do
      # Positive control: the same template with a small value renders.
      assert {:ok, html} = Renderer.render(LoopView, %{n: 3})
      assert html =~ "row-3"

      # ~2M rows: hundreds of MB of iodata without the heap cap (a 10^12 row would never end).
      assert Renderer.render(LoopView, %{n: 2_000_000}) == {:error, :render_failed}
      assert Process.alive?(self())
    end

    test "a render that misses the deadline is :render_failed" do
      %{timeout_ms: timeout} = Renderer.budget()
      assert {:ok, _} = Renderer.render(SlowView, %{ms: 1})
      {us, result} = :timer.tc(fn -> Renderer.render(SlowView, %{ms: timeout + 4_000}) end)
      assert result == {:error, :render_failed}
      assert us < (timeout + 2_000) * 1_000
    end

    test "a hostile stored row (raw SQL, past RowGuard) mints no struct, no raw markup, no unbounded render",
         ctx do
      # The view must be loaded for its assign names to be existing atoms (as in a release).
      Code.ensure_loaded!(Samen.Web.AI.AgentLive)
      user = user!(ctx.org, :admin)

      run =
        ~s|{"state": {"$atom": {"value": "done"}}, "agent": 1, "id": 1, "current_turn": 1, | <>
          ~s|"max_turns": 1, "tool_calls_used": 1, "max_tool_calls": 1, "input_tokens_used": 1, "output_tokens_used": 1}|

      payload = fn lines ->
        ~s|{"view": "Samen.Web.AI.AgentLive", "assigns": {"org_id": {"$id": {"value": "#{ctx.org}"}}, | <>
          ~s|"actor_state": {"$atom": {"value": "ok"}}, "samen_acting_as": false, "outcome": null, "runs": [], "detail": {"run": #{run}, | <>
          ~s|"approval": false, "provenance": null, "goal": 1, "turns": [], "lines": #{lines}}}}|
      end

      raw =
        ~s|[{"$tuple": {"items": [{"$atom": {"value": "safe"}}, {"$kept": {"value": | <>
          ~s|"<meta http-equiv=refresh content=0;url=https://evil.example/>"}}]}}]|

      range = ~s|{"$record": {"resource": "Range", "pk": null, "fields": {"first": 1, "last": 1000000000000, "step": 1}}}|

      # Positive control: an honest row of the same shape renders.
      honest = ctx.org |> hostile_replay!(payload.("[7]")) |> then(&tenant_player(ctx.org, &1, user.id))
      assert honest.assigns.state == :open
      assert honest.assigns.frame_html =~ "agent-transcript-line"

      markup = ctx.org |> hostile_replay!(payload.(raw)) |> then(&tenant_player(ctx.org, &1, user.id))
      assert markup.assigns.state == :open
      refute (markup.assigns.frame_html || "") =~ "evil.example"

      {us, looped} = :timer.tc(fn -> ctx.org |> hostile_replay!(payload.(range)) |> then(&tenant_player(ctx.org, &1, user.id)) end)
      assert looped.assigns.state == :open
      assert looped.assigns.frame_html == nil
      assert us < (Renderer.budget().timeout_ms + 2_000) * 1_000
    end

    test "a frame whose template raises shows a placeholder for that frame and playback continues",
         ctx do
      user = user!(ctx.org, :admin)
      socket = tenant_player(ctx.org, ctx.replay_id, user.id)
      # The last frames hold the new-contact FORM, which the recorder dropped (a form is
      # never captured): today's template cannot render that frame.
      last = length(socket.assigns.frames) - 1
      socket = PlayerLive.show(socket, last)
      assert socket.assigns.state == :open
      assert socket.assigns.frame_html == nil
      assert socket.assigns.frame_error == :render_failed
      assert page(socket) =~ ~s(id="replay-frame-placeholder")

      assert is_binary(PlayerLive.show(socket, @list_frame).assigns.frame_html)
    end

    test "the player itself is never recorded", ctx do
      user = user!(ctx.org, :admin)
      mount = build_mount(:settings)
      session = %{"samen_mount" => Samen.Web.Mount.to_session(mount), "samen_current_user" => user.id}
      params = %{"id" => ctx.replay_id, "org" => ctx.org}
      {:cont, socket} = Samen.Web.TenantAuthz.on_mount(:require_tenant, params, session, connected_socket())

      # Positive control: the tenant on_mount DID attach the recorder to the player's socket.
      assert socket.private[:samen_replay][:state] == :pending
      assert Enum.any?(socket.private.lifecycle.after_render, &(&1.id == :samen_replay))

      {:ok, socket} = PlayerLive.mount(params, session, socket)
      assert socket.private[:samen_replay][:state] == :off
      refute Enum.any?(socket.private.lifecycle.after_render, &(&1.id == :samen_replay))
    end
  end

  # -- listing -------------------------------------------------------------------------------

  describe "listing replays" do
    test "authorized like an open; bounded metadata only; writes no audit row", ctx do
      # Operator without a session: denied, nothing listed.
      socket = operator_player(IndexLive, ctx.org, nil, ctx.operator)
      assert socket.assigns.state == :denied
      assert socket.assigns.sessions == []

      open_impersonation!(ctx.operator, ctx.org)
      socket = operator_player(IndexLive, ctx.org, nil, ctx.operator)
      assert [%{id: id, view_short: "ContactsLive", drift: :same}] = socket.assigns.sessions
      assert id == ctx.replay_id

      html = page(socket, IndexLive)
      assert html =~ "/operator/replays/#{ctx.org}/#{ctx.replay_id}"
      for s <- sentinels(), do: refute(html =~ s)
      assert audit_rows() == []

      member = user!(ctx.org, :member)
      assert tenant_player(IndexLive, ctx.org, nil, member.id).assigns.state == :denied
      admin = user!(ctx.org, :admin)
      assert [%{id: ^id}] = tenant_player(IndexLive, ctx.org, nil, admin.id).assigns.sessions
    end
  end

  describe "listing replays — a failed read (WP6)" do
    test "is the error state with a retry, never the false-clean 'No recorded sessions.'", ctx do
      admin = user!(ctx.org, :admin)
      inject_read_faults([:replay_sessions])

      {socket, _log} = ExUnit.CaptureLog.with_log(fn -> tenant_player(IndexLive, ctx.org, nil, admin.id) end)
      assert socket.assigns.state == :open
      assert socket.assigns.sessions == []
      assert socket.assigns.load_error

      html = page(socket, IndexLive)
      assert html =~ "error-state"
      assert html =~ "Nothing was lost"
      refute html =~ "No recorded sessions."
      refute html =~ "replay-row"
      for s <- sentinels(), do: refute(html =~ s)

      clear_read_faults()
      {:noreply, socket} = IndexLive.handle_event("retry_load", %{}, socket)
      html = page(socket, IndexLive)
      refute html =~ "error-state"
      assert html =~ "replay-row"
    end
  end

  # -- framework mount -----------------------------------------------------------------------

  describe "framework mount (≈0 authored LOC)" do
    test "the settings and operator macros declare the replay routes behind their gates" do
      assert {"/settings/replays", IndexLive} in Samen.Web.Router.__routes__(:settings, "/settings")
      assert {"/settings/replays/:id", PlayerLive} in Samen.Web.Router.__routes__(:settings, "/settings")

      routes = Phoenix.Router.routes(Samen.WebTest.FleetCockpitRouter)

      for path <- ["/operator/replays/:org_id", "/operator/replays/:org_id/:id"] do
        route = Enum.find(routes, &(&1.path == path))
        assert route, "expected #{path} from samen_operator_routes/2"
        {_view, _action, _opts, live_session} = route.metadata.phoenix_live_view
        hooks = Enum.map(live_session.extra[:on_mount] || [], fn %{id: id} -> id; other -> other end)
        assert {Samen.Web.Operator.Authz, :require_operator} in hooks
      end
    end
  end
end
