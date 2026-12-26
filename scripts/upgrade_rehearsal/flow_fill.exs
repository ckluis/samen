Code.eval_file(System.fetch_env!("REHEARSAL") <> "/fill.exs")
Code.eval_file(System.fetch_env!("REHEARSAL") <> "/books.exs")
require Ash.Query
alias Loadbook.{Repo, Operator, Automation}
a = "a0000000-0000-4000-8000-000000000001"; b = "b0000000-0000-4000-8000-000000000002"
domains = Application.fetch_env!(:samen_core, :host_domains)
op = Application.fetch_env!(:loadbook, :operator_org_id)
ids = Rehearsal.Fill.run(domains, Repo, [{op, "op"}, {a, "a"}, {b, "b"}], Rehearsal.Books.not_its_book(Loadbook))
# the organisation of a person who has a password
org = Operator.Org |> Ash.Query.filter(name == "Carrier C") |> Ash.read_one!(authorize?: false)
# it sells to customers of its own, and pays the app's own company
Rehearsal.Fill.run([Loadbook.Billing], Repo, [{org.id, "c"}])
Rehearsal.Books.sell(Loadbook, op, org.id)
mb = Operator.Membership |> Ash.Query.filter(org_id == ^org.id) |> Ash.read_one!(authorize?: false)
{:ok, key} = Operator.ApiKey |> Ash.Changeset.for_create(:create, %{org_id: org.id, membership_id: mb.id, plane: :tenant, minter_role: :owner, scopes: %{"all" => ["read", "write"]}}, authorize?: false) |> Ash.Changeset.force_change_attribute(:token_digest, :crypto.hash(:sha256, "sk_rehearsal_c") |> Base.encode16(case: :lower)) |> Ash.create()
rec = fn n, s -> Samen.Factory.create!(Loadbook.Vertical.Record, %{org_id: org.id, name: n, segment: "alpha", secret: s}, authorize?: false) end
keep = rec.("load one", "clear secret c"); doomed = rec.("erased after", "erase me after the upgrade"); gone = rec.("erased before", "gone")
{:ok, _} = Samen.Erasure.shred(gone.id)
flat = [%{"kind" => "notify", "recipient" => "owner", "event_type" => "workflow.fired"}, %{"kind" => "notify", "recipient" => "owner", "event_type" => "workflow.second"}]
wf = fn attrs -> Automation.Workflow |> Ash.Changeset.for_create(:create, Map.merge(%{org_id: org.id, owner_id: mb.user_id, status: :active, actions: flat, conditions: []}, attrs), authorize?: false) |> Ash.create!() end
manual = wf.(%{name: "flat by hand", trigger_kind: :manual})
long = wf.(%{name: "eleven actions", trigger_kind: :manual, actions: List.duplicate(hd(flat), 11)})
sched = wf.(%{name: "every morning", trigger_kind: :schedule, schedule_cron: "0 6 * * *"})
now = DateTime.utc_now() |> DateTime.truncate(:second)
Repo.query!("update lwf_workflow set lwf_next_fire_at = $1 where lwf_id = $2", [DateTime.add(now, -3, :day) |> DateTime.to_naive(), Ecto.UUID.dump!(sched.id)])
rem = fn at -> Ash.Seed.seed!(Automation.Reminder, %{org_id: org.id, recipient_id: mb.user_id, subject_ref: "samen:vertical.record:" <> keep.id, remind_at: at}) end
late = rem.(DateTime.add(now, -5, :day)); soon = rem.(DateTime.add(now, 365, :day))
IO.puts("JSON " <> Jason.encode!(%{org: org.id, user: mb.user_id, keep: keep.id, doomed: doomed.id, gone: gone.id, manual: manual.id, long: long.id, sched: sched.id, late: late.id, soon: soon.id, ids: ids, key: key.id}))
