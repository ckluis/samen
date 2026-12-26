defmodule Samen.SuiteValueChecksTest do
  @moduledoc """
  What a record of the suite may say about others (`Samen.Policy.SubjectInOrg`, `Samen.Policy.OwnerInOrg`), the date that goes with a
  status (`Samen.Changes.StampStatus`), and the rows only the framework writes. Every RED step pairs with a CONTROL.
  """
  use ExUnit.Case, async: false

  alias SamenCore.Support.Archivable.Widget
  alias SamenCore.Support.{CalendarFixture, DocsFixture, WorkFixture}
  alias Samen.Policy.{OwnerInOrg, Rights, SubjectInOrg}

  # Three things a record of the suite cannot be about: a table without an organization, a resource without a table, and no resource.
  defmodule About.Country do
    use Ash.Resource, domain: nil, data_layer: AshPostgres.DataLayer

    postgres do
      table("about_country")
      repo(SamenCore.TestRepo)
    end

    attributes do
      uuid_primary_key(:id)
    end
  end

  defmodule About.Draft do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Ets

    attributes do
      uuid_primary_key(:id)
      attribute(:org_id, :uuid)
    end
  end

  defmodule About.Helper do
  end

  @anchored [{DocsFixture.Doc, %{title: "Runbook"}}, {DocsFixture.Note, %{body: "Renewal"}}, {WorkFixture.Task, %{title: "Call"}}]
  @owned [{WorkFixture.Project, %{name: "Move"}}, {CalendarFixture.Event, %{title: "Standup", starts_at: ~U[2027-01-04 09:00:00Z], ends_at: ~U[2027-01-04 09:15:00Z]}} | @anchored]

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SamenCore.TestRepo)
    before = Application.get_env(:samen_core, Samen.Identity.ActiveMember)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, Samen.Identity.ActiveMember, before), else: Application.delete_env(:samen_core, Samen.Identity.ActiveMember)
    end)

    org = Ash.UUID.generate()
    {:ok, org: org, me: actor(org)}
  end

  defp actor(org), do: %{id: Ash.UUID.generate(), org_id: org, role: :member, kind: :tenant, plane: :tenant}
  defp create(resource, attrs, actor), do: resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, actor.org_id), actor: actor) |> Ash.create()
  defp update(record, attrs, actor), do: record |> Ash.Changeset.for_update(:update, attrs, actor: actor) |> Ash.update()
  defp note!(actor), do: with({:ok, note} <- create(DocsFixture.Note, %{body: "subject"}, actor), do: note)
  defp about(note), do: %{subject_key: "docs_fixture.note", subject_id: note.id}

  # the seam of the app that says who is a member
  def member(id, org), do: if({id, org} == Process.get(:member), do: {:ok, :member}, else: {:error, Process.get(:seam, :not_authorized)})

  defp members(user, org) do
    Application.put_env(:samen_core, Samen.Identity.ActiveMember, membership: {__MODULE__, :member})
    Process.put(:member, {user, org})
  end

  describe "the object a record is about" do
    test "RED: another organization's, an unknown kind, an archived one; CONTROL: one of the own organization, or none", %{org: org, me: me} do
      mine = note!(me)
      theirs = note!(actor(Ash.UUID.generate()))
      gone = note!(me)
      :ok = Ash.destroy!(gone, actor: me)

      for {resource, attrs} <- @anchored do
        assert {:ok, _} = create(resource, Map.merge(attrs, about(mine)), me)
        assert {:ok, _} = create(resource, attrs, me)

        for refused <- [about(theirs), about(gone), %{subject_key: "docs_fixture.nothing", subject_id: mine.id}, %{subject_key: "docs_fixture.note", subject_id: org}] do
          assert {:error, %Ash.Error.Invalid{}} = create(resource, Map.merge(attrs, refused), me)
        end
      end
    end

    test "RED: a kind without an id, or an id without a kind", %{me: me} do
      mine = note!(me)

      for {resource, attrs} <- @anchored, {half, missing} <- [{:subject_key, "subject_id"}, {:subject_id, "subject_key"}] do
        assert {:error, error} = create(resource, Map.merge(attrs, Map.take(about(mine), [half])), me)
        assert Exception.message(error) =~ "#{missing}: is set together with #{half}"
      end
    end

    test "an update that points elsewhere is checked; one that leaves the object alone is not", %{me: me} do
      mine = note!(me)
      theirs = note!(actor(Ash.UUID.generate()))
      {:ok, task} = create(WorkFixture.Task, Map.merge(%{title: "Call"}, about(mine)), me)
      assert {:error, _} = update(task, about(theirs), me)

      :ok = Ash.destroy!(mine, actor: me)
      assert {:ok, %{title: "Called"}} = update(task, %{title: "Called"}, me)
      assert {:ok, %{subject_id: nil}} = update(task, %{subject_key: nil, subject_id: nil}, me)
    end
  end

  describe "what counts as an object" do
    test "RED: a table without an organization, a resource without a table, a module that is no resource, half a name; CONTROL: a note", %{org: org, me: me} do
      about = &SubjectInOrg.subject_in_org(__MODULE__.Tags.Tagging, &1, Ash.UUID.generate(), org)
      for key <- ["about.country", "about.draft", "about.helper", "about.", ".country", "about", "about.country.name", nil], do: assert(about.(key) == {:error, :unknown_subject_key}, inspect(key))

      note = note!(me)
      assert SubjectInOrg.subject_in_org(WorkFixture.Task, "docs_fixture.note", note.id, org) == :ok
      assert SubjectInOrg.subject_in_org(WorkFixture.Task, "docs_fixture.note", Ash.UUID.generate(), org) == {:error, :not_found}
      for key <- ["docs_fixture.", ".note"], do: assert(SubjectInOrg.subject_in_org(WorkFixture.Task, key, note.id, org) == {:error, :unknown_subject_key})
    end

    test "a record that is always about something is checked at every write; one that may stand alone only when the object changes", %{me: me} do
      mine = note!(me)
      {:ok, task} = create(WorkFixture.Task, Map.merge(%{title: "Call"}, about(mine)), me)
      :ok = Ash.destroy!(mine, actor: me)
      written = fn attrs, opts -> task |> Ash.Changeset.new() |> Ash.Changeset.force_change_attributes(attrs) |> SubjectInOrg.change(opts, %{}) |> hooks() end

      assert [%{field: :subject_id, message: "no such subject in this organisation"}] = written.(%{title: "Called"}, []).errors
      assert [] = written.(%{title: "Called"}, optional: true).errors
      # half a pair is refused by the fields themselves, which are required
      assert [] = written.(%{subject_id: nil}, []).errors
      assert [%{field: :subject_id, message: "is set together with subject_key"}] = written.(%{subject_id: nil}, optional: true).errors
    end
  end

  defp hooks(changeset), do: Enum.reduce(changeset.before_action, changeset, & &1.(&2))

  describe "the owner" do
    test "RED: somebody who is no member here; CONTROL: a member, the person who writes, or nobody", %{org: org, me: me} do
      colleague = Ash.UUID.generate()
      members(colleague, org)

      for {resource, attrs} <- @owned do
        assert {:ok, _} = create(resource, Map.put(attrs, :owner_id, colleague), me)
        assert {:ok, _} = create(resource, Map.put(attrs, :owner_id, me.id), me)
        assert {:ok, %{owner_id: nil}} = create(resource, attrs, me)
        assert {:error, error} = create(resource, Map.put(attrs, :owner_id, Ash.UUID.generate()), me)
        assert Exception.message(error) =~ "is not an active member of this organisation"
      end
    end

    test "RED: a member of another organization, also when the framework writes the row", %{org: org, me: me} do
      colleague = Ash.UUID.generate()
      members(colleague, Ash.UUID.generate())
      attrs = %{org_id: org, title: "Call"}
      assert {:error, _} = create(WorkFixture.Task, %{title: "Call", owner_id: colleague}, me)

      write = fn owner -> WorkFixture.Task |> Ash.Changeset.for_create(:create, Map.put(attrs, :owner_id, owner), authorize?: false) |> Ash.create() end
      assert {:error, _} = write.(colleague)
      members(colleague, org)
      assert {:ok, _} = write.(colleague)
    end

    test "the writer's own id counts in the writer's own organization only", %{me: me} do
      members(Ash.UUID.generate(), me.org_id)
      elsewhere = Ash.UUID.generate()
      write = fn org -> WorkFixture.Task |> Ash.Changeset.for_create(:create, %{org_id: org, title: "Call", owner_id: me.id}, actor: me, authorize?: false) |> Ash.create() end
      assert {:error, _} = write.(elsewhere)
      assert {:ok, _} = write.(me.org_id)
    end

    test "RED: where nobody can say who is a member, only the person who writes is accepted", %{org: org, me: me} do
      Application.delete_env(:samen_core, Samen.Identity.ActiveMember)
      assert {:error, error} = create(WorkFixture.Task, %{title: "Call", owner_id: Ash.UUID.generate()}, me)
      assert Exception.message(error) =~ "could not be checked"
      assert {:ok, _} = create(WorkFixture.Task, %{title: "Call", owner_id: me.id}, me)

      members(Ash.UUID.generate(), org)
      Process.put(:seam, :timeout)
      assert {:error, error} = create(WorkFixture.Task, %{title: "Call", owner_id: Ash.UUID.generate()}, me)
      assert Exception.message(error) =~ "could not be checked"
    end

    test "RED: a writer without an organization owns nothing in a record without one; CONTROL: with one", %{me: me} do
      owned = fn actor -> WorkFixture.Task |> Ash.Changeset.new() |> Ash.Changeset.force_change_attributes(%{owner_id: actor.id, org_id: actor.org_id}) |> OwnerInOrg.change([], %{actor: actor}) |> hooks() end
      assert [%{field: :owner_id, message: "could not be checked" <> _}] = owned.(%{me | org_id: nil}).errors
      assert [] = owned.(me).errors
    end

    test "a record whose owner has left can still be edited", %{org: org, me: me} do
      colleague = Ash.UUID.generate()
      members(colleague, org)
      {:ok, task} = create(WorkFixture.Task, %{title: "Call", owner_id: colleague}, me)
      members(Ash.UUID.generate(), org)
      assert {:ok, %{title: "Called", owner_id: ^colleague}} = update(task, %{title: "Called"}, me)
    end
  end

  test "a record loaded without its organisation and its fields is checked against the stored ones", %{org: org, me: me} do
    colleague = Ash.UUID.generate()
    members(colleague, org)
    mine = note!(me)
    {:ok, %{id: id}} = create(WorkFixture.Task, Map.merge(%{title: "Call", status: :completed}, about(mine)), me)
    bare = fn -> WorkFixture.Task |> Ash.Query.select([:id]) |> Ash.read!(actor: me) |> Enum.find(&(&1.id == id)) end
    assert %Ash.NotLoaded{} = bare.().org_id

    assert {:error, _} = update(bare.(), %{owner_id: Ash.UUID.generate()}, me)
    assert {:ok, %{owner_id: ^colleague}} = update(bare.(), %{owner_id: colleague}, me)
    assert {:error, _} = update(bare.(), %{subject_id: note!(actor(Ash.UUID.generate())).id}, me)
    assert {:ok, _} = update(bare.(), %{subject_id: note!(me).id}, me)
    assert {:ok, %{completed_at: nil}} = update(bare.(), %{status: :pending}, me)
  end

  describe "the date that goes with a status" do
    test "Task: completed_at is filled on completion, kept when given, and emptied when the task is open again", %{me: me} do
      {:ok, task} = create(WorkFixture.Task, %{title: "Call"}, me)
      assert task.completed_at == nil
      assert {:ok, %{completed_at: nil}} = update(task, %{status: :in_progress}, me)

      {:ok, done} = update(task, %{status: :completed}, me)
      assert abs(DateTime.diff(DateTime.utc_now(), done.completed_at)) < 60
      assert {:ok, %{completed_at: nil}} = update(done, %{status: :pending}, me)

      past = ~U[2026-01-01 00:00:00Z]
      {:ok, logged} = create(WorkFixture.Task, %{title: "Called", kind: :call, status: :completed, completed_at: past}, me)
      assert logged.completed_at == past
      assert {:ok, %{completed_at: ^past}} = update(logged, %{status: :completed, title: "Called twice"}, me)
      assert {:ok, %{completed_at: %DateTime{}}} = create(WorkFixture.Task, %{title: "Now", status: :completed}, me)
    end
  end

  describe "rows only the framework writes" do
    test "RED: no actor destroys a row of the framework for good, an owner included; CONTROL: the engine does, and archiving stays", %{me: me} do
      for resource <- Rights.mounted([:samen_core]), Samen.Info.archivable?(resource) do
        assert {:destroy_permanently, :destroy, :nobody} in Rights.table(resource), inspect(resource)
      end

      note = note!(me)
      destroy = fn opts -> note |> Ash.Changeset.for_destroy(:destroy_permanently, %{}, opts) |> Ash.destroy() end
      assert {:error, %Ash.Error.Forbidden{}} = destroy.(actor: %{me | role: :owner})
      assert :ok = Ash.destroy(note, actor: me)
      assert :ok = destroy.(authorize?: false)
    end

    test "archived_at of an app's own archivable resource is no input either; CONTROL: archiving sets it", %{me: me} do
      host = Widget
      refute Samen.Info.framework?(host)
      for action <- Ash.Resource.Info.actions(host), action.type in [:create, :update, :destroy], do: refute(:archived_at in action.accept, "#{action.name} takes archived_at")

      scope = %Samen.Scope{actor: me}
      row = host |> Ash.Changeset.for_create(:create, %{org_id: me.org_id, name: "One", code: "one"}, scope: scope) |> Ash.create!()
      assert {:error, %Ash.Error.Invalid{}} = row |> Ash.Changeset.for_update(:update, %{archived_at: DateTime.utc_now()}, scope: scope) |> Ash.update()
      assert :ok = Ash.destroy(row, scope: scope)
      assert [%{archived_at: %DateTime{}}] = host |> Ash.Query.for_read(:archived) |> Ash.read!(scope: scope)
    end
  end
end
