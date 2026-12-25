Code.eval_file(System.fetch_env!("REHEARSAL") <> "/fill.exs")
alias Ledgerly.Repo
op = "0f000000-0000-4000-8000-0000000000aa"
a = "a0000000-0000-4000-8000-000000000001"; b = "b0000000-0000-4000-8000-000000000002"
# the audit table has partitions of the months the app was told about: v0.1.0's own manager makes the rest
{:ok, _} = Samen.AuditEvent.PartitionManager.ensure_partition(Repo, Date.utc_today())
domains = Application.fetch_env!(:samen_core, :ash_domains)
# what an organisation sells is in Billing, what the app's own company sells in Operator: each has rows in its own set only
billing = for r <- Ash.Domain.Info.resources(Ledgerly.Billing), do: r |> Module.split() |> List.last()
not_its_book = fn r, tag ->
  case Module.split(r) do
    ["Ledgerly", "Billing", _] -> tag == "op"
    ["Ledgerly", "Operator", name] -> name in billing and tag != "op"
    _ -> false
  end
end
ids = Rehearsal.Fill.run(domains, Repo, [{op, "op"}, {a, "a"}, {b, "b"}], not_its_book)
# the operator's own book: an account filed for each customer, its slug the customer's id
for {o, n} <- [{a, "Customer A"}, {b, "Customer B"}], do: Ash.Seed.seed!(Ledgerly.Operator.Org, %{name: n, slug: o, org_id: op, plan: "pro"})
rec = fn org, n, s -> Samen.Factory.create!(Ledgerly.Vertical.Record, %{org_id: org, name: n, segment: "alpha", secret: s}, authorize?: false) end
gone = rec.(a, "erased before", "gone before the upgrade")
doomed = rec.(a, "erased after", "erase me after the upgrade")
# an approved reveal, used, and one still waiting
subject = ids["a"]["Record"]
{:ok, rq} = Samen.Reveal.Grants.request(%{subject_id: subject, requestor_id: "support-1", reason: "ticket 12", resource: "Ledgerly.Vertical.Record", action: "reveal_ldr"})
{:ok, g} = Samen.Reveal.Grants.approve(rq, %{granted_by: "lead-1", window_minutes: 60 * 24})
{:ok, _} = Samen.Reveal.Grants.request(%{subject_id: doomed.id, requestor_id: "support-1", reason: "ticket 13"})
row = Ledgerly.Vertical.Record |> Ash.get!(subject, authorize?: false) |> Ash.load!(:secret, authorize?: false)
reveal = Samen.Reveal.reveal("support-1", row.secret, :reveal_ldr, Ledgerly.Vertical.Record, subject_id: subject)
shred = Samen.Erasure.shred(gone.id)
scope = %Samen.Scope{actor: %{id: ids["a"]["User"], org_id: a, role: :admin}}
{:ok, _} = Samen.CustomObjects.define_object(%{org_id: a, object_key: "vehicle", label: "Vehicle"})
{:ok, _} = Samen.CustomObjects.define_object_field(%{org_id: a, object_key: "vehicle", field_name: "colour", type: "string"})
custom = Samen.CustomObjects.create_record(scope, "vehicle", %{"colour" => "red"})
{:ok, _} = Samen.NonPii.register(%{table_name: "ldr_record", column_name: "ldr_name", subject_column: "ldr_id", cleared_by: "one", reviewed_by: "two", reason: "A name of a record, not of a person."})
for at <- [~U[2026-07-15 12:00:00.000000Z], DateTime.utc_now()], do: {:ok, _} = Samen.AuditEvent.insert(Repo, %{event_type: "rehearsal.before", subject_id: subject, actor_id: "ops", detail: "before", occurred_at: at})
Repo.query!("insert into samen_migration_meta (smm_change_key, smm_phase, smm_migration) values ('rehearsal','expand','x')")
IO.puts(inspect(%{reveal: reveal, shred: elem(shred, 0), custom: elem(custom, 0), grant: g.id}))
IO.puts("JSON " <> Jason.encode!(%{ids: ids, gone: gone.id, doomed: doomed.id, subject: subject, grant: g.id}))
