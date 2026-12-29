defmodule Samen.Erasure.RequestsTest do
  @moduledoc """
  An organisation asks for an erasure: what is refused, that the request, its audit event and its job stand or fall
  together, and what each state says. The rule about people who are still members is proven here over a membership resource
  of the test, and over a mounted identity scope in `samen_web` (`privacy_page_test.exs`).
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Samen.AuditChain.Entry
  alias Samen.{Erasure, FaultRepo, Vault}
  alias Samen.Erasure.{Report, Requests, RequestWorker}
  alias Samen.Kms.FileBacked
  alias SamenCore.Support.Archivable
  alias SamenCore.TestRepo, as: Repo

  @domains [Archivable]

  defmodule Membership do
    @moduledoc "A role and a status for a person of the fixture."
    use Ash.Resource, domain: Samen.Erasure.RequestsTest.Members, data_layer: AshPostgres.DataLayer

    postgres do
      table "zzz_erasure_membership"
      repo SamenCore.TestRepo
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:role, :string)
      attribute(:status, :string)
    end

    relationships do
      belongs_to(:user, Archivable.Person, attribute_type: :uuid)
    end
  end

  defmodule Follower do
    @moduledoc "It belongs to a user and has no role and no status, so it is no membership."
    use Ash.Resource, domain: Samen.Erasure.RequestsTest.Members, data_layer: AshPostgres.DataLayer

    postgres do
      table "zzz_erasure_follower_never_created"
      repo SamenCore.TestRepo
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:status, :string)
    end

    relationships do
      belongs_to(:user, Archivable.Person, attribute_type: :uuid)
    end
  end

  defmodule WidgetMembership do
    @moduledoc "A membership of something that is not the person."
    use Ash.Resource, domain: Samen.Erasure.RequestsTest.Members, data_layer: AshPostgres.DataLayer

    postgres do
      table "zzz_erasure_widget_membership_never_created"
      repo SamenCore.TestRepo
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:role, :string)
      attribute(:status, :string)
    end

    relationships do
      belongs_to(:user, Archivable.Widget, attribute_type: :uuid)
    end
  end

  defmodule Members do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(Membership)
      resource(Follower)
      resource(WidgetMembership)
    end
  end

  defmodule StoreWithBackups do
    @moduledoc "The file store as a production build answers for it: its directory is in the backups."
    for {name, arity} <- Samen.Kms.behaviour_info(:callbacks) -- [backups_disabled?: 0], function_exported?(FileBacked, name, arity) do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: FileBacked.unquote(name)(unquote_splicing(args))
    end

    def backups_disabled?, do: false
  end
  @who "admin-1"

  setup do
    Samen.TestSandbox.shared!(Repo)
    FileBacked.simulate_outage(false)
    before = Map.new([:kms_adapter, :host_domains, :kms_key_backup_retention_days], &{&1, Application.fetch_env(:samen_core, &1)})
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    Application.put_env(:samen_core, :host_domains, @domains)
    Application.delete_env(:samen_core, :kms_key_backup_retention_days)

    on_exit(fn ->
      FileBacked.simulate_outage(false)
      for {key, was} <- before, do: with({:ok, value} <- was, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key)))
    end)

    org = Ecto.UUID.generate()
    %{org: org, id: person(org).id}
  end

  defp person(org) do
    Archivable.Person
    |> Ash.Changeset.for_create(:create, %{org_id: org, emails: %{"primary" => "alice@example.test"}, full_name: %{"first" => "Alice", "last" => "Anders"}})
    |> Ash.create!(authorize?: false)
  end

  defp opts(more \\ []), do: [repo: Repo] ++ more
  defp request(id, org), do: Requests.request(id, org, @who, opts())
  defp jobs(id), do: Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(RequestWorker) and fragment("?->>'subject_id' = ?", j.args, ^id)))
  defp events(id, type), do: Repo.all(from(e in Entry, where: e.subject_id == ^id and e.event_type == ^type))
  defp state(id, org, more \\ []), do: org |> Requests.states(opts([subject_id: id] ++ more)) |> Map.fetch!(:rows) |> hd()

  # run the job the way its queue would, as attempt `n`
  defp work(id, n \\ 1) do
    job = List.last(jobs(id))
    RequestWorker.perform(%{job | attempt: n})
  end

  defp finish_job(id), do: Repo.update_all(from(j in Oban.Job, where: fragment("?->>'subject_id' = ?", j.args, ^id)), set: [state: "completed"])

  describe "asking" do
    test "writes one audit event and one job, and the job erases", %{org: org, id: id} do
      assert :ok = Requests.check(id, org, opts())
      assert :ok = request(id, org)
      assert [%Entry{org_id: ^org, actor_id: @who, detail: "event=erasure_requested"}] = events(id, "erasure_requested")
      assert [%{queue: "erasure", state: "available"}] = jobs(id)
      assert %{state: :waiting, overdue: false, requested_by: @who} = state(id, org)
      refute Erasure.erased?(id, repo: Repo)

      assert :ok = work(id)
      assert Erasure.erased?(id, repo: Repo)
      assert [%Entry{org_id: ^org, actor_id: @who}] = events(id, "erasure")
      assert %{state: :done, outcome: "shredded"} = state(id, org)
    end

    test "is refused for a record of another organisation and an unknown one alike, and nothing is written", %{org: org, id: id} do
      stranger = Ecto.UUID.generate()
      assert {:error, :not_found} = request(id, stranger)
      assert {:error, :not_found} = request(Ecto.UUID.generate(), org)
      assert events(id, "erasure_requested") == [] and jobs(id) == []
      assert :ok = request(id, org)
    end

    test "is refused for a record that names no organisation", %{org: org, id: id} do
      Repo.query!("ALTER TABLE avf_person ALTER COLUMN avf_org_id DROP NOT NULL")
      Repo.query!("UPDATE avf_person SET avf_org_id = NULL WHERE avf_id = $1", [Ecto.UUID.dump!(id)])
      assert {:error, :owner_unknown} = request(id, org)
      assert events(id, "erasure_requested") == [] and jobs(id) == []
    end

    test "is refused for somebody who is still a member, active or suspended, and not once the membership is removed", %{org: org, id: id} do
      Repo.query!("CREATE TABLE zzz_erasure_membership (id uuid PRIMARY KEY, role text, status text, user_id uuid)")
      other = person(org).id
      join = &Repo.query!("INSERT INTO zzz_erasure_membership VALUES ($1, 'member', $2, $3)", [Ecto.UUID.bingenerate(), &2, Ecto.UUID.dump!(&1)])
      opts = opts(domains: [Archivable, Members])

      join.(id, "active")
      join.(id, "removed")
      assert {:error, :still_member} = Requests.check(id, org, opts)
      assert :ok = Requests.check(other, org, opts)

      Repo.query!("UPDATE zzz_erasure_membership SET status = 'suspended'")
      assert {:error, :still_member} = Requests.check(id, org, opts)
      Repo.query!("UPDATE zzz_erasure_membership SET status = 'removed'")
      assert :ok = Requests.check(id, org, opts)

      # one that has started is finished, whoever the person is by now
      Repo.query!("UPDATE zzz_erasure_membership SET status = 'active'")
      Repo.insert!(%Report{subject_id: other, outcome: "pending", tiers: %{}, recorded_at: DateTime.utc_now()})
      Repo.insert!(%Report{subject_id: id, outcome: "shredded", tiers: %{}, recorded_at: DateTime.utc_now()})
      assert {:error, :still_member} = Requests.eligible(id, org, opts)
      Repo.insert!(%Report{subject_id: id, outcome: "pending", tiers: %{}, recorded_at: DateTime.utc_now()})
      assert :ok = Requests.eligible(id, org, opts)
    end

    test "is refused for a record that holds secrets only", %{org: org, id: id} do
      Application.put_env(:samen_core, :secret_vaults, [:pii_name, :pii_email, :pii_phone])
      on_exit(fn -> Application.delete_env(:samen_core, :secret_vaults) end)
      assert {:error, :not_personal} = request(id, org)
      # one personal field is enough
      Application.put_env(:samen_core, :secret_vaults, [:pii_name, :pii_email])
      assert :ok = request(id, org)
    end

    test "is refused while one is waiting, and once it is done, but not when something new is held", %{org: org, id: id} do
      assert :ok = request(id, org)
      assert {:error, :already_requested} = request(id, org)
      assert length(jobs(id)) == 1

      other = person(org).id
      never = person(org).id
      Repo.delete_all(from(v in Samen.Vault.VaultRow, where: v.subject_id == ^never))

      assert :ok = work(id)
      # the queue has not put the job away yet
      assert {:error, :already_erased} = request(id, org)
      finish_job(id)
      assert {:error, :already_erased} = request(id, org)
      assert :ok = Requests.check(other, org, opts())
      # a vault that holds nothing is not an erasure
      assert :ok = Requests.check(never, org, opts())

      Repo.update_all(from(v in Samen.Vault.VaultRow, where: v.subject_id == ^id), set: [state: "active"])
      assert :ok = Requests.check(id, org, opts())
    end

    test "a request that cannot be recorded leaves neither an event nor a job", %{org: org, id: id} do
      FaultRepo.register_as_repo!()
      on_exit(&FaultRepo.heal/0)
      FaultRepo.fail([:probe])
      assert {:error, {:not_recorded, _}} = Requests.request(id, org, @who, repo: FaultRepo)
      FaultRepo.heal()
      assert events(id, "erasure_requested") == [] and jobs(id) == []
      assert :ok = Requests.request(id, org, @who, repo: FaultRepo)
      assert length(jobs(id)) == 1
    end
  end

  describe "the job" do
    test "waits out an outage and then erases, once", %{org: org, id: id} do
      assert :ok = request(id, org)
      FileBacked.simulate_outage(true)
      assert {:error, _reason} = work(id)
      assert state(id, org).state in [:waiting, :unfinished]
      FileBacked.simulate_outage(false)
      assert :ok = work(id, 2)
      assert :ok = work(id, 3)
      assert length(events(id, "erasure")) == 1
    end

    test "says why when its last attempt fails, and the erasure can be asked for again", %{org: org, id: id} do
      assert :ok = request(id, org)
      FileBacked.simulate_outage(true)
      assert {:error, _reason} = work(id, 19)
      assert {:cancel, :attempts_used_up} = work(id, 20)
      FileBacked.simulate_outage(false)
      finish_job(id)
      assert %{state: :refused, reason: "attempts_used_up"} = state(id, org)
      assert :ok = request(id, org)
      assert :ok = work(id)
      assert [%{state: :done}, %{state: :refused}] = Requests.states(org, opts()).rows
    end

    test "a person is gone from an organisation once it was asked for there and after it is done, not when it was refused", %{org: org, id: id} do
      gone? = fn -> Requests.gone?(id, org, Repo) end
      refute gone?.()
      assert :ok = Requests.refuse(id, org, @who, :not_found, opts())
      refute gone?.()
      assert :ok = request(id, org)
      assert gone?.()
      assert :ok = work(id)
      assert {gone?.(), Requests.requested?(id, org, Repo)} == {true, false}
      refute Requests.gone?(id, Ecto.UUID.generate(), Repo)
    end

    test "gives up at once on what no attempt can cure", %{org: org, id: id} do
      assert :ok = request(id, org)
      # the key store has no key for a record whose fields are held
      File.rm_rf!(key_file(id))
      assert {:cancel, :key_missing} = work(id)
      assert %{state: :refused, reason: "key_missing"} = state(id, org)
      refute Erasure.erased?(id, repo: Repo)
    end

    test "gives up at once when the app says in no valid way which files are kept, and erases once that is corrected", %{org: org, id: id} do
      was = Application.fetch_env(:samen_core, :file_erasure_specs)

      restore = fn ->
        case was do
          {:ok, specs} -> Application.put_env(:samen_core, :file_erasure_specs, specs)
          :error -> Application.delete_env(:samen_core, :file_erasure_specs)
        end
      end

      on_exit(restore)
      assert :ok = request(id, org)
      Application.put_env(:samen_core, :file_erasure_specs, [%{file_module: Archivable.Person, subject_field: :id, hold?: true}])
      assert {:cancel, :file_hold_invalid} = work(id)
      assert %{state: :refused, reason: "file_hold_invalid"} = state(id, org)
      assert {:ok, %{state: :active}} = Vault.attest(id)
      refute Erasure.erased?(id, repo: Repo)

      restore.()
      assert :ok = request(id, org)
      assert :ok = work(id)
    end

    test "asks the rules again, unless the erasure has started", %{org: org, id: id} do
      assert :ok = request(id, org)
      Repo.delete_all(from(p in "avf_person", where: p.avf_id == type(^id, :binary_id)))
      assert {:cancel, :not_found} = work(id)
      assert {:ok, _} = Vault.attest(id)

      other = person(org).id
      assert :ok = request(other, org)
      Repo.insert!(%Report{subject_id: other, outcome: "pending", tiers: %{"pending" => %{"subject_ref" => "00"}}, recorded_at: DateTime.utc_now()})
      assert %{state: :unfinished} = state(other, org)
      Repo.delete_all(from(p in "avf_person", where: p.avf_id == type(^other, :binary_id)))
      assert :ok = work(other)
      assert Erasure.erased?(other, repo: Repo)
    end
  end

  describe "the states" do
    test "are read from the events of this record in this organisation, and from its own job", %{org: org, id: id} do
      other = person(org).id
      stranger = Ecto.UUID.generate()
      assert :ok = request(id, org)
      assert :ok = Requests.refuse(other, org, @who, :not_found, opts())
      assert :ok = Requests.refuse(id, stranger, @who, :not_found, opts())
      Repo.insert!(%Report{subject_id: other, outcome: "pending", tiers: %{}, recorded_at: DateTime.utc_now()})

      assert Requests.requested?(id, org, Repo)
      refute Requests.requested?(other, org, Repo)
      refute Requests.requested?(id, stranger, Repo)
      assert %{state: :waiting} = state(id, org)

      # the job of another record does not stand in for this one's
      third = person(org).id
      assert :ok = request(third, org)
      finish_job(id)
      assert %{state: :stopped} = state(id, org)
      assert %{state: :waiting} = state(third, org)
    end

    test "a request nobody works on is overdue after 15 minutes, and stopped when its job is gone", %{org: org, id: id} do
      assert :ok = request(id, org)
      asked = state(id, org).requested_at
      assert %{state: :waiting, overdue: false} = state(id, org, now: DateTime.add(asked, 900))
      assert %{state: :waiting, overdue: true} = state(id, org, now: DateTime.add(asked, 901))

      Repo.update_all(from(j in Oban.Job, where: fragment("?->>'subject_id' = ?", j.args, ^id)), set: [state: "discarded"])
      assert %{state: :stopped, overdue: false} = state(id, org)
      assert :ok = request(id, org)
      assert [%{state: :waiting}, %{state: :stopped}] = Requests.states(org, opts()).rows
    end

    test "done is complete only when no backup can hold the key any more", %{org: org, id: id} do
      Application.put_env(:samen_core, :kms_adapter, StoreWithBackups)
      assert :ok = request(id, org)
      assert :ok = work(id)
      assert %{state: :done, backups: :retention_not_declared} = state(id, org)

      Application.put_env(:samen_core, :kms_key_backup_retention_days, 30)
      assert %{state: :done, backups: {:pending, until}} = state(id, org)
      assert %{backups: {:pending, ^until}} = state(id, org, now: DateTime.add(until, -1))
      assert %{backups: :complete} = state(id, org, now: until)
    end

    test "are the organisation's own, in pages, the newest first", %{org: org, id: id} do
      ids = [id | for(_ <- 1..3, do: person(org).id)]
      for id <- ids, do: assert(:ok = request(id, org))
      other = Ecto.UUID.generate()
      assert :ok = request(person(other).id, other)

      first = Requests.states(org, opts(limit: 2))
      second = Requests.states(org, opts(limit: 2, before: first.next))
      assert Enum.map(first.rows ++ second.rows, & &1.subject_id) == Enum.reverse(ids)
      assert first.next != nil and second.next == nil
      assert %{next: nil, rows: [_, _, _, _]} = Requests.states(org, opts())
      assert length(Requests.states(other, opts()).rows) == 1
    end
  end

  defp key_file(id) do
    dir = FileBacked.key_dir()
    dir |> Path.join("**") |> Path.wildcard(match_dot: true) |> Enum.find(&(File.regular?(&1) and key_of?(&1, id)))
  end

  defp key_of?(path, id), do: String.contains?(path, id) or path |> File.read!() |> String.contains?(id)
end
