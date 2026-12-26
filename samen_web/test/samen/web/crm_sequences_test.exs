defmodule Samen.Web.CRMSequencesTest do
  @moduledoc """
  T85 (spec §I2 CRM sequences actually send) — the tenant-plane CRM **Sequences** surface
  (`/crm/sequences`): the enroll flow + sequence/enrollment lists + the HONEST per-step
  send status over the EXISTING Outreach scope (`Samen.Scopes.Outreach`, T75).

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

  @steps [
    %{"delay_hours" => 0, "subject" => "Hello", "body" => "First touch"},
    %{"delay_hours" => 24, "subject" => "Follow up", "body" => "Second touch"}
  ]

  setup do
    %{org_id: Ash.UUID.generate()}
  end

  # -- seeding helpers (authorize?: false — system context) --------------------

  defp create_sequence(org_id, name, steps \\ @steps) do
    Samen.Scopes.Outreach.Sequence
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, name: name, status: :active, steps: steps},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp enroll!(org_id, sequence, person_id) do
    Samen.Scopes.Outreach.Enrollment
    |> Ash.Changeset.for_create(
      :enroll,
      %{org_id: org_id, sequence_id: sequence.id, person_id: person_id},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp queue_send!(org_id, enrollment, step_index) do
    Samen.Scopes.Outreach.StepSend
    |> Ash.Changeset.for_create(
      :queue,
      %{org_id: org_id, enrollment_id: enrollment.id, step_index: step_index},
      authorize?: false
    )
    |> Ash.create!()
  end

  # The state a worker left the row in.
  defp mark_send!(send, status, reason \\ nil), do: send |> Ecto.Changeset.change(status: status, reason: reason) |> Repo.update!()

  defp tenant_scope(org_id), do: Mount.scope(build_mount(:crm, plane: :tenant), org_id)

  defp render(org_id, mount_opts), do: render_live(SequencesLive, build_mount(:crm, mount_opts), [org_id])

  # ==========================================================================
  # Render + honest send-state banner
  # ==========================================================================

  test "renders the org's sequences and enrollments", %{org_id: org_id} do
    seq = create_sequence(org_id, "Onboarding drip")
    enrollment = enroll!(org_id, seq, Ash.UUID.generate())

    html = render(org_id, plane: :tenant)

    assert html =~ "Onboarding drip"
    assert html =~ "sequence-#{seq.id}"
    assert html =~ "enrollment-#{enrollment.id}"
    assert html =~ "2 step(s)"
  end

  test "with NO provider wired, the honest 'no sender configured' banner shows (never a fake sent)",
       %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")
    enroll!(org_id, seq, Ash.UUID.generate())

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
    enrollment = enroll!(org_id, seq, Ash.UUID.generate())
    org_id |> queue_send!(enrollment, 0) |> mark_send!(:blocked)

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
    enrollment = enroll!(org_id, seq, Ash.UUID.generate())
    org_id |> queue_send!(enrollment, 0) |> mark_send!(:delivered)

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

  # ==========================================================================
  # An email whose fate is not known waits for a person
  # ==========================================================================

  defp undecided!(org_id) do
    enrollment = enroll!(org_id, create_sequence(org_id, "Drip"), Ash.UUID.generate())
    org_id |> queue_send!(enrollment, 0) |> mark_send!(:failed, :interrupted)
    Samen.Sequences.ask(enrollment)
  end

  defp decide(org_id, enrollment, answer) do
    {:noreply, socket} = SequencesLive.handle_event("answer", %{"id" => enrollment.id, "answer" => answer}, enroll_socket(org_id))
    socket
  end

  test "an email of unknown fate is shown with its reason and both answers, and an operator gets no buttons", %{org_id: org_id} do
    enrollment = undecided!(org_id)
    row = org_id |> render(plane: :tenant) |> enrollment_row(enrollment.id)
    for text <- ["Needs a decision", "Not known whether it arrived", "The server stopped while it was being sent"], do: assert(row =~ text)
    for text <- ["Go on without it", "Send it again", "gets it twice"], do: assert(row =~ text)

    operator = org_id |> render(plane: :operator, target_org_id: org_id) |> enrollment_row(enrollment.id)
    assert operator =~ "Needs a decision"
    refute operator =~ "Go on without it"

    # control: one that a person paused asks nothing
    paused = enroll!(org_id, create_sequence(org_id, "Other"), Ash.UUID.generate()) |> Ash.Changeset.for_update(:pause, %{}, authorize?: false) |> Ash.update!()
    refute org_id |> render(plane: :tenant) |> enrollment_row(paused.id) =~ "Go on without it"
  end

  test "going on leaves the email and reaches the next step; sending again queues a new one", %{org_id: org_id} do
    skipped = undecided!(org_id)
    socket = decide(org_id, skipped, "go_on")
    assert {:ok, _} = socket.assigns.answer_notice
    assert %{status: :active, current_step: 1} = Repo.reload!(skipped)

    repeated = undecided!(org_id)
    assert {:ok, _} = decide(org_id, repeated, "send_again").assigns.answer_notice
    assert %{status: :active, current_step: 0} = Repo.reload!(repeated)
    sends = SequencesReads.step_sends_by_enrollment(build_mount(:crm, plane: :tenant), tenant_scope(org_id), [repeated.id])
    assert [:failed, :queued] = sends[repeated.id] |> Enum.map(& &1.status) |> Enum.sort()

    # a second press, and the enrollment of another organization, change nothing
    other = undecided!(Ash.UUID.generate())
    for one <- [repeated, other], do: assert({:error, _} = decide(org_id, one, "send_again").assigns.answer_notice)
    assert %{status: :paused, current_step: 0} = Repo.reload!(other)
  end

  # ==========================================================================
  # ORG-SCOPE — cross-org red-path + positive control (the boundary this pins)
  # ==========================================================================

  test "CROSS-ORG: another org's sequences/enrollments NEVER appear in this org's reads", %{
    org_id: org_a
  } do
    seq_a = create_sequence(org_a, "Org A drip")
    enr_a = enroll!(org_a, seq_a, Ash.UUID.generate())

    org_b = Ash.UUID.generate()
    seq_b = create_sequence(org_b, "Org B drip")
    enr_b = enroll!(org_b, seq_b, Ash.UUID.generate())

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
    enrollment = enroll!(org_id, seq, Ash.UUID.generate())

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

  test "enroll/4 enrolls a contact through the existing :enroll action", %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")
    mount = build_mount(:crm, plane: :tenant)
    person_id = Ash.UUID.generate()

    assert {:ok, enrollment} = SequencesReads.enroll(mount, tenant_scope(org_id), seq.id, person_id)
    assert enrollment.person_id == person_id
    assert enrollment.status in [:active, :completed]
  end

  test "enroll refuses a sequence that belongs to ANOTHER org (the enroll action's own guard)",
       %{org_id: org_a} do
    org_b = Ash.UUID.generate()
    seq_b = create_sequence(org_b, "Org B drip")
    mount = build_mount(:crm, plane: :tenant)

    # org A tries to enroll into org B's sequence — refused by the action's same-org check.
    assert {:error, _reason} =
             SequencesReads.enroll(mount, tenant_scope(org_a), seq_b.id, Ash.UUID.generate())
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

    assert length(after_click.assigns.enrollments) == 1
    html = render_html(SequencesLive, after_click.assigns)
    assert html =~ "sequences-enroll-notice"
    assert html =~ "Contact enrolled"
  end

  defp mark_sequence!(sequence, status), do: sequence |> Ash.Changeset.for_update(:update, %{status: status}, authorize?: false) |> Ash.update!()
  defp offered(html), do: ~r/<option value="([^"]+)"/ |> Regex.scan(html) |> Enum.map(&List.last/1)

  test "the form offers active sequences only, and a page still open is answered with the sentence of the refusal", %{org_id: org_id} do
    [active, draft, archived] = for name <- ["Runs", "Being written", "Over"], do: create_sequence(org_id, name)
    open = enroll_socket(org_id)
    assert Enum.sort(offered(render_html(SequencesLive, open.assigns))) == Enum.sort([active.id, draft.id, archived.id])
    mark_sequence!(draft, :draft)
    mark_sequence!(archived, :archived)

    html = render(org_id, plane: :tenant)
    assert offered(html) == [active.id]
    for name <- ["Being written", "Over"], do: assert(html =~ name, "the list below the form still shows it")

    contact = create_contact(org_id)

    for {sequence, sentence} <- [
          {draft, "This sequence is a draft, so it takes no contacts yet. Set it to active first."},
          {archived, "This sequence is archived, so it takes no new contacts. Set it to active first."}
        ] do
      {:noreply, told} = SequencesLive.handle_event("enroll", %{"sequence_id" => sequence.id, "person_id" => contact.id}, open)
      assert told.assigns.enroll_notice == {:error, sentence}
    end

    assert SequencesReads.enrollments(build_mount(:crm, plane: :tenant), tenant_scope(org_id)) == []

    mark_sequence!(active, :archived)
    html = render(org_id, plane: :tenant)
    assert html =~ ~s(id="sequences-none-active")
    refute html =~ ~s(id="enroll-sequence")
  end

  test "an enrollment of an archived sequence says that it waits for that; one that ended, was answered or asks a person says so", %{org_id: org_id} do
    sequence = create_sequence(org_id, "Drip")
    [open, by_person, replied, ended] = for _ <- 1..4, do: enroll!(org_id, sequence, Ash.UUID.generate())
    by_person |> Ash.Changeset.for_update(:pause, %{}, authorize?: false) |> Ash.update!()
    replied |> Ash.Changeset.for_update(:pause, %{paused_reason: :replied}, authorize?: false) |> Ash.update!()
    ended |> Ash.Changeset.for_update(:stop, %{}, authorize?: false) |> Ash.update!()
    said = fn -> html = render(org_id, plane: :tenant); for(one <- [open, by_person, replied, ended], do: label(html, one)) end

    assert said.() == [["Active"], ["Paused (manual)"], ["Paused (replied)"], ["Stopped"]]
    mark_sequence!(sequence, :archived)
    assert said.() == [["Paused (sequence archived)"], ["Paused (sequence archived)"], ["Paused (replied)"], ["Stopped"]]
  end

  defp label(html, enrollment) do
    row = enrollment_row(html, enrollment.id)
    for text <- ["Active", "Paused (manual)", "Paused (replied)", "Paused (sequence archived)", "Stopped"], row =~ text, do: text
  end

  test "sending again in an archived sequence is refused with a sentence; going on without the email is not", %{org_id: org_id} do
    enrollment = undecided!(org_id)
    Samen.Scopes.Outreach.Sequence |> Ash.get!(Repo.reload!(enrollment).sequence_id, authorize?: false) |> mark_sequence!(:archived)
    assert decide(org_id, enrollment, "send_again").assigns.answer_notice == {:error, "This sequence is archived, so it sends no emails. Set it to active first."}
    assert %{status: :paused, current_step: 0} = Repo.reload!(enrollment)
    assert {:ok, _} = decide(org_id, enrollment, "go_on").assigns.answer_notice
  end

  test "a BLANK contact id is an error — nothing is enrolled, nothing is minted", %{org_id: org_id} do
    seq = create_sequence(org_id, "Drip")

    for blank <- ["", "   "] do
      {:noreply, after_click} =
        SequencesLive.handle_event("enroll", %{"sequence_id" => seq.id, "person_id" => blank}, enroll_socket(org_id))

      assert {:error, msg} = after_click.assigns.enroll_notice
      assert msg =~ "Find the contact by name first"
      assert after_click.assigns.enrollments == []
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
    assert [%{person_id: person}] = socket.assigns.enrollments
    assert person == mara.id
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
      assert after_click.assigns.enrollments == []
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
