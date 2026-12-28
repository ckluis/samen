defmodule Samen.Web.CRMSequencesTest do
  @moduledoc """
  T85 (spec §I2 CRM sequences actually send) — the tenant-plane CRM **Sequences** surface
  (`/crm/sequences`): the enroll flow, the list of the sequences, and the enrollments of the past with the
  HONEST send status of each of their emails, over the EXISTING Outreach scope (`Samen.Scopes.Outreach`, T75).

  The two load-bearing asserts this file exists for:

    * **ORG-SCOPE** — a tenant sees ONLY its own sequences/enrollments. Proven refutably by
      a cross-org red-path (org B's enrollment is NEVER visible to org A) paired with a
      positive control (each org DOES see its own). Sabotage patch 167 flips it.
    * **HONESTY** — a keyless step (recorded `StepSend.status == :blocked`) renders "Blocked",
      NEVER a fabricated "Delivered"/"Sent". Only a genuine `:delivered` reads as delivered.
      Sabotage patch 168 flips it.

  NO PII renders on this surface: the three Outreach resources carry no vaulted (🔒) column;
  `Enrollment.person_id` is an opaque uuid rendered as a short non-secret chip. Proven: no
  `vt_*` token ever reaches the DOM.
  """
  import Samen.VaultTokenAssert
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.CRM.SequencesLive
  alias Samen.Web.CRM.SequencesReads
  alias Samen.Web.Mount
  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.WebTest.EmailRuns
  import Samen.WebTest.EmailRuns, only: [past_enrollment!: 3, past_enrollment!: 4, past_send!: 3, past_send!: 4]
  require Ash.Query

  setup do
    EmailRuns.wire!()
    %{org_id: Ash.UUID.generate()}
  end

  # -- seeding helpers (authorize?: false — system context) --------------------

  defp create_sequence(org_id, name), do: EmailRuns.opened!(org_id, %{name: name})
  defp workflow!(sequence), do: Ash.get!(Samen.WebTest.Automation.Workflow, sequence.workflow_id, authorize?: false)
  defp runs(sequence), do: Samen.WebTest.Automation.Run |> Ash.Query.filter(workflow_id == ^sequence.workflow_id) |> Ash.Query.ensure_selected([:subject_ref]) |> Ash.read!(authorize?: false)

  defp tenant_scope(org_id), do: Mount.scope(build_mount(:crm, plane: :tenant), org_id)

  defp render(org_id, mount_opts), do: render_live(SequencesLive, build_mount(:crm, mount_opts), [org_id])

  # ==========================================================================
  # Render + honest send-state banner
  # ==========================================================================

  test "renders the org's sequences and enrollments", %{org_id: org_id} do
    seq = create_sequence(org_id, "Onboarding drip")
    enrollment = past_enrollment!(org_id, seq, Ash.UUID.generate())

    html = render(org_id, plane: :tenant)

    assert html =~ "Onboarding drip"
    assert html =~ "sequence-#{seq.id}"
    assert html =~ "enrollment-#{enrollment.id}"
    assert html =~ "3 step(s), 2 email(s)"
  end

  test "with NO provider wired, the honest 'no sender configured' banner shows (never a fake sent)",
       %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")
    past_enrollment!(org_id, seq, Ash.UUID.generate())
    Application.delete_env(:samen_core, :delivery_provider)

    refute SequencesReads.sends_configured?(org_id)

    html = render(org_id, plane: :tenant)

    assert html =~ "sequences-sends-not-configured"
    assert html =~ "No sender configured"
    refute html =~ ~s(data-state="configured")
  end

  # ==========================================================================
  # HONESTY — a keyless/blocked step is NEVER a fabricated "Delivered"/"Sent"
  # ==========================================================================

  test "a BLOCKED step renders 'Blocked', never 'Delivered' or 'Sent'", %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")
    enrollment = past_enrollment!(org_id, seq, Ash.UUID.generate())
    past_send!(enrollment, 0, :blocked)

    html = render(org_id, plane: :tenant)

    # The honest status shows…
    assert html =~ "enrollment-#{enrollment.id}"
    assert html =~ "Blocked"
    assert html =~ "No sender configured"
    # …and the row NEVER claims a delivery for the keyless step.
    row = enrollment_row(html, enrollment.id)
    refute row =~ "Delivered"
    refute row =~ "Sent"
  end

  test "the honest status labels never fabricate a delivery for a non-delivered outcome" do
    # Unit-pin the honesty chokepoint directly: only :delivered reads as delivered.
    for status <- [:queued, :handed_to_provider, :blocked, :suppressed, :failed, :skipped] do
      label = SequencesLive.step_status_label(status)
      refute label =~ "Delivered"
      refute label =~ "Sent"
    end

    assert SequencesLive.step_status_label(:delivered) == "Delivered"
  end

  test "a genuinely DELIVERED step is the ONLY one that reads 'Delivered'", %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")
    enrollment = past_enrollment!(org_id, seq, Ash.UUID.generate())
    past_send!(enrollment, 0, :delivered)

    html = render(org_id, plane: :tenant)
    row = enrollment_row(html, enrollment.id)

    assert row =~ "Delivered"
  end

  test "every reason an email can have reads as a sentence" do
    for reason <- Samen.Sequences.reasons() do
      assert SequencesLive.step_reason(%{status: :failed, reason: reason}) != to_string(reason)
    end

    assert SequencesLive.step_reason(%{status: :delivered, reason: nil}) == nil
  end

  test "an earlier enrollment shows where it ended and why, and offers nothing to press", %{org_id: org_id} do
    sequence = create_sequence(org_id, "Drip")

    ends = [
      {%{status: :completed}, "Completed"},
      {%{status: :stopped}, "Stopped"},
      {%{status: :paused, paused_reason: :replied}, "Paused (replied)"},
      {%{status: :paused, paused_reason: :manual}, "Paused (manual)"}
    ]

    rows = for {attrs, words} <- ends, do: {past_enrollment!(org_id, sequence, Ash.UUID.generate(), attrs), words}
    [{asked, _} | _] = rows
    past_send!(asked, 0, :failed, :interrupted)
    html = render(org_id, plane: :tenant)

    for {enrollment, words} <- rows do
      row = enrollment_row(html, enrollment.id)
      assert row =~ words
      refute row =~ "phx-click"
    end

    row = enrollment_row(html, asked.id)
    for text <- ["Not known whether it arrived", "The server stopped while it was being sent"], do: assert(row =~ text)
    assert html =~ "Earlier enrollments"

    # an organization without any has no such list
    refute render(Ash.UUID.generate(), plane: :tenant) =~ "Earlier enrollments"
  end

  # ==========================================================================
  # ORG-SCOPE — cross-org red-path + positive control (the boundary this pins)
  # ==========================================================================

  test "CROSS-ORG: another org's sequences/enrollments NEVER appear in this org's reads", %{
    org_id: org_a
  } do
    seq_a = create_sequence(org_a, "Org A drip")
    enr_a = past_enrollment!(org_a, seq_a, Ash.UUID.generate())

    org_b = Ash.UUID.generate()
    seq_b = create_sequence(org_b, "Org B drip")
    enr_b = past_enrollment!(org_b, seq_b, Ash.UUID.generate())

    mount = build_mount(:crm, plane: :tenant)

    seq_ids_a = mount |> SequencesReads.sequences(Mount.scope(mount, org_a)) |> Enum.map(& &1.id)
    seq_ids_b = mount |> SequencesReads.sequences(Mount.scope(mount, org_b)) |> Enum.map(& &1.id)
    enr_ids_a = mount |> SequencesReads.enrollments(Mount.scope(mount, org_a)) |> Enum.map(& &1.id)
    enr_ids_b = mount |> SequencesReads.enrollments(Mount.scope(mount, org_b)) |> Enum.map(& &1.id)

    # Positive control — each org DOES see its own (a test that can't fail is a bug).
    assert seq_a.id in seq_ids_a
    assert seq_b.id in seq_ids_b
    assert enr_a.id in enr_ids_a
    assert enr_b.id in enr_ids_b

    # …and NEVER the other org's. A sequences page listing every tenant's enrollments is
    # exactly the regression this pins.
    refute seq_b.id in seq_ids_a
    refute seq_a.id in seq_ids_b
    refute enr_b.id in enr_ids_a
    refute enr_a.id in enr_ids_b

    # The rendered page carries the same boundary.
    html = render(org_a, plane: :tenant)
    assert html =~ "enrollment-#{enr_a.id}"
    refute html =~ "enrollment-#{enr_b.id}"
    refute html =~ "sequence-#{seq_b.id}"
  end

  # ==========================================================================
  # NO PII — the surface resolves nothing through the vault
  # ==========================================================================

  test "NO vault token ever reaches the DOM (person_id is an opaque, non-PII chip)", %{
    org_id: org_id
  } do
    seq = create_sequence(org_id, "Drip")
    enrollment = past_enrollment!(org_id, seq, Ash.UUID.generate())

    # tenant plane…
    tenant_html = render(org_id, plane: :tenant)
    assert tenant_html =~ "enrollment-#{enrollment.id}"
    assert tenant_html =~ "Contact "
    refute_vault_token(tenant_html)

    # …and operator plane (impersonation) — still no vault token, because there is no
    # vault field on this surface at all.
    operator_html = render(org_id, plane: :operator, target_org_id: org_id)
    assert operator_html =~ "enrollment-#{enrollment.id}"
    refute_vault_token(operator_html)
  end

  # ==========================================================================
  # ENROLL FLOW — via the EXISTING :enroll action, tenant plane only
  # ==========================================================================

  test "a contact is enrolled by a run of the workflow, and once only while it is open" do
    %{org_id: org_id, owner: owner} = Samen.WebTest.RoleHarness.setup_accounts()
    # a run goes on in the name of the workflow's owner, who has to be an active member
    sequence = EmailRuns.opened!(org_id, %{name: "Drip", owner_id: Samen.WebTest.SpineAccounts.user_id(owner, org_id)})
    contact = R.person!(org_id)

    assert :ok = SequencesReads.enroll_person(tenant_scope(org_id), sequence, contact.id)
    R.drain()
    assert [%{subject_ref: enrolled, state: :waiting}] = runs(sequence)
    assert enrolled == "samen:person:#{contact.id}"
    assert {:error, "this contact is enrolled already"} = SequencesReads.enroll_person(tenant_scope(org_id), sequence, contact.id)
    R.drain()
    assert length(runs(sequence)) == 1
    assert Repo.aggregate(Samen.Scopes.Outreach.Enrollment, :count) == 0
  end

  test "nobody enrolls a contact in a sequence of ANOTHER org, neither by the action nor by the page", %{org_id: org_a} do
    org_b = Ash.UUID.generate()
    sequence = create_sequence(org_b, "Org B drip")
    contact = create_contact(org_a)

    assert {:error, _reason} = SequencesReads.enroll_person(tenant_scope(org_a), sequence, contact.id)
    {:noreply, told} = SequencesLive.handle_event("enroll", %{"sequence_id" => sequence.id, "person_id" => contact.id}, enroll_socket(org_a))
    assert told.assigns.enroll_notice == {:error, "Not enrolled: this sequence takes no contacts."}
    R.drain()
    assert runs(sequence) == []

    # CONTROL: its own organization does
    assert :ok = SequencesReads.enroll_person(tenant_scope(org_b), sequence, create_contact(org_b).id)
  end

  test "OPERATOR plane hides the enroll affordance (an operator does not author into tenant data)",
       %{org_id: org_id} do
    create_sequence(org_id, "Drip")

    html = render(org_id, plane: :operator, target_org_id: org_id)

    refute html =~ ~s(id="sequences-enroll")
    refute html =~ "Enroll contact"
  end

  defp enroll_socket(org_id) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, build_mount(:crm, plane: :tenant))
    |> Phoenix.Component.assign(:samen_acting_as, false)
    |> SequencesLive.load(org_id)
  end

  defp create_contact(org_id) do
    Samen.Scopes.Crm.Person
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, display_name: "Enrollable Person"}, authorize?: false)
    |> Ash.create!()
  end

  test "the enroll handle_event enrolls a REAL contact and reports success", %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")
    contact = create_contact(org_id)

    {:noreply, after_click} =
      SequencesLive.handle_event(
        "enroll",
        %{"sequence_id" => seq.id, "person_id" => contact.id},
        enroll_socket(org_id)
      )

    R.drain()
    assert length(runs(seq)) == 1
    html = render_html(SequencesLive, after_click.assigns)
    assert html =~ "sequences-enroll-notice"
    assert html =~ "Contact enrolled"
  end

  defp mark_sequence!(sequence, status), do: sequence |> Ash.Changeset.for_update(:update, %{status: status}, authorize?: false) |> Ash.update!()
  defp offered(html), do: ~r/<option value="([^"]+)"/ |> Regex.scan(html) |> Enum.map(&List.last/1)

  test "the form offers active sequences with a workflow only, and a page still open is answered with the sentence of the refusal", %{org_id: org_id} do
    [active, archived, stopped] = for name <- ["Runs", "Over", "Halted"], do: create_sequence(org_id, name)
    none = EmailRuns.sequence!(org_id, "Without one")
    open = enroll_socket(org_id)
    assert Enum.sort(offered(render_html(SequencesLive, open.assigns))) == Enum.sort([active.id, archived.id, stopped.id])
    mark_sequence!(archived, :archived)
    stopped |> workflow!() |> Ash.Changeset.for_update(:update, %{status: :paused}, authorize?: false) |> Ash.update!()

    html = render(org_id, plane: :tenant)
    assert Enum.sort(offered(html)) == Enum.sort([active.id, stopped.id])
    for name <- ["Over", "Without one"], do: assert(html =~ name, "the list below the form still shows it")
    for words <- ["only admins start it", "its workflow is stopped", "no workflow; takes no contacts"], do: assert(html =~ words)

    contact = create_contact(org_id)

    for {sequence, sentence} <- [
          {archived, "Not enrolled: an admin has not opened this sequence."},
          {stopped, "Not enrolled: the workflow of this sequence is not active."},
          {none, "Not enrolled: this sequence takes no contacts."}
        ] do
      {:noreply, told} = SequencesLive.handle_event("enroll", %{"sequence_id" => sequence.id, "person_id" => contact.id}, open)
      assert told.assigns.enroll_notice == {:error, sentence}
    end

    R.drain()
    for sequence <- [archived, stopped], do: assert(runs(sequence) == [])

    for sequence <- [active, stopped], do: mark_sequence!(sequence, :archived)
    html = render(org_id, plane: :tenant)
    assert html =~ ~s(id="sequences-none-active")
    refute html =~ ~s(id="enroll-sequence")
  end

  test "a BLANK contact id is an error — nothing is enrolled, nothing is minted", %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")

    for blank <- ["", "   "] do
      {:noreply, after_click} =
        SequencesLive.handle_event("enroll", %{"sequence_id" => seq.id, "person_id" => blank}, enroll_socket(org_id))

      assert {:error, msg} = after_click.assigns.enroll_notice
      assert msg =~ "Find the contact by name first"
      R.drain()
      assert runs(seq) == []
    end
  end

  defp named!(org_id, first, last, attrs \\ %{}) do
    attrs = Map.merge(%{org_id: org_id, full_name: %{first: first, last: last}, emails: [%{label: "work", address: "#{String.downcase(first)}@example.test"}]}, attrs)
    Samen.Scopes.Crm.Person |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
  end

  defp click(socket, event, params), do: with({:noreply, socket} <- SequencesLive.handle_event(event, params, socket), do: socket)

  test "a contact is found by name or address, among those of this org, and enrolled", %{org_id: org_id} do
    sequence = create_sequence(org_id, "Drip")
    other = create_sequence(org_id, "Other")
    mara = named!(org_id, "Mara", "Quill")
    shown = create_contact(org_id)
    named!(Ash.UUID.generate(), "Mara", "Elsewhere")
    create_contact(Ash.UUID.generate())
    archived = named!(org_id, "Mara", "Archived")
    archived |> Ash.Changeset.for_destroy(:destroy, %{}, authorize?: false) |> Ash.destroy!()

    socket = enroll_socket(org_id) |> click("choose", %{"sequence_id" => other.id, "person_id" => ""})
    ids = fn text -> for contact <- click(socket, "find_contact", %{"text" => text}).assigns.found.contacts, do: contact.id end
    for text <- ["mara", " QUILL ", "mara quill", "mara@example"], do: assert(ids.(text) == [mara.id])
    assert ids.("enrollable") == [shown.id]

    socket = click(socket, "find_contact", %{"text" => "mara"})
    html = render_html(SequencesLive, socket.assigns)
    assert html =~ "Mara Quill, mara@example.test"
    assert html =~ "1 found."
    refute html =~ "Elsewhere"
    Samen.VaultTokenAssert.refute_vault_token(html)
    # the sequence that was chosen before the search is still chosen
    assert html =~ ~r/<option value="#{other.id}" selected/
    refute html =~ ~r/<option value="#{sequence.id}" selected/

    socket = click(socket, "enroll", %{"sequence_id" => other.id, "person_id" => mara.id})
    assert {:ok, _} = socket.assigns.enroll_notice
    R.drain()
    assert [%{subject_ref: enrolled}] = runs(other)
    assert enrolled == "samen:person:#{mara.id}"
  end

  test "a search says when nobody has the name, when more match than it shows, and when it failed", %{org_id: org_id} do
    create_sequence(org_id, "Drip")
    socket = enroll_socket(org_id)
    page = fn text -> render_html(SequencesLive, click(socket, "find_contact", %{"text" => text}).assigns) end
    assert page.("nobody") =~ "No contact has this name or address."
    for n <- 1..21, do: named!(org_id, "Same", "Name#{n}")
    assert page.("same") =~ "More than 20 contacts match."
    assert page.("name7") =~ "1 found."
    # a percent sign is a character, not a pattern
    assert page.("%") =~ "No contact has this name or address."

    inject_read_faults([:crm_find_contacts])
    assert page.("same") =~ "Could not search the contacts right now."
  end

  test "somebody who may not enroll gets no search, whatever is posted", %{org_id: org_id} do
    named!(org_id, "Mara", "Quill")
    socket = enroll_socket(org_id)
    assert [_] = click(socket, "find_contact", %{"text" => "mara"}).assigns.found.contacts
    assert click(Phoenix.Component.assign(socket, can_write: false), "find_contact", %{"text" => "mara"}).assigns.found.contacts == []
  end

  test "names are masked for an operator, who finds nobody by them", %{org_id: org_id} do
    named!(org_id, "Mara", "Quill")
    mount = build_mount(:crm, plane: :operator, target_org_id: org_id)
    scope = Samen.Web.Mount.scope(mount, org_id)
    assert {:ok, %{contacts: []}} = Samen.Web.CRM.Reads.find_contacts_result(mount, scope, "mara")
    assert {:ok, %{contacts: [_]}} = Samen.Web.CRM.Reads.find_contacts_result(build_mount(:crm, plane: :tenant), tenant_scope(org_id), "mara")
  end

  test "an id that is not a contact of THIS org is an error (random uuid, malformed, other org's contact)",
       %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")
    other_org_contact = create_contact(Ash.UUID.generate())

    for bad <- [Ash.UUID.generate(), "not-a-uuid", other_org_contact.id] do
      {:noreply, after_click} =
        SequencesLive.handle_event("enroll", %{"sequence_id" => seq.id, "person_id" => bad}, enroll_socket(org_id))

      assert {:error, msg} = after_click.assigns.enroll_notice
      assert msg =~ "not a contact in this workspace"
      R.drain()
      assert runs(seq) == []
    end
  end

  # ==========================================================================
  # SCOPE-ABSENCE — a host with no Outreach scope gets the honest empty state
  # ==========================================================================

  test "a mount whose host has NOT mounted the Outreach scope reads honest-empty", %{org_id: org_id} do
    without_suites!([Samen.Scopes.Outreach])
    bare = Mount.new(:crm, NoSuchHost.Crm, Samen.WebTest.Repo, plane: Samen.Web.Plane.tenant())

    refute SequencesReads.scope_mounted?(bare)
    assert SequencesReads.sequences(bare, Mount.scope(bare, org_id)) == []
    assert SequencesReads.enrollments(bare, Mount.scope(bare, org_id)) == []
    assert SequencesReads.step_sends_by_enrollment(bare, Mount.scope(bare, org_id), [Ash.UUID.generate()]) == %{}

    html = render_live(SequencesLive, bare, [org_id])
    assert html =~ "sequences-not-mounted"
    assert html =~ "not enabled for this workspace"
  end

  # -- helpers -----------------------------------------------------------------

  # Extract just the one enrollment's <tr> …</tr> so a delivery claim on a DIFFERENT row
  # can't make a per-row honesty assert vacuously pass.
  defp enrollment_row(html, enrollment_id) do
    case Regex.run(~r/<tr[^>]*id="enrollment-#{enrollment_id}".*?<\/tr>/s, html) do
      [row] -> row
      _ -> ""
    end
  end
end
