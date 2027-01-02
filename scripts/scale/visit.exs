# Opens every page of the app once as the owner of the large organisation and once as the operator, runs every scan and job once, and
# says for each what it cost. The rows read come from the plan Postgres made: every query is run a second time under EXPLAIN ANALYZE.
defmodule Scale.Visit do
  import Phoenix.ConnTest
  @endpoint DriftwoodWeb.Endpoint
  @large 5_000

  alias Driftwood.Repo

  def attach do
    :ets.new(:scale, [:public, :named_table, :ordered_set])

    :telemetry.attach("scale", [:driftwood, :repo, :query], fn _event, m, meta, _ ->
      unless Process.get(:scale_quiet), do: :ets.insert(:scale, {System.unique_integer([:monotonic]), meta.query, meta.params, m[:query_time] || 0, (match?({:ok, %{num_rows: _}}, meta.result) && elem(meta.result, 1).num_rows) || 0})
    end, nil)
  end

  def measure(name, fun) do
    :ets.delete_all_objects(:scale)
    {us, result} = :timer.tc(fn -> try do fun.() rescue e -> {:raised, Exception.message(e) |> String.slice(0, 160)} catch k, r -> {:raised, inspect({k, r}) |> String.slice(0, 160)} end end)
    queries = :ets.tab2list(:scale)
    IO.puts(:stderr, "  #{name} #{div(us, 1000)} ms")

    kinds =
      queries
      |> Enum.group_by(&elem(&1, 1))
      |> Enum.map(fn {sql, runs} ->
        worst = Enum.max_by(runs, &elem(&1, 3))
        plan = explain(sql, elem(worst, 2))
        %{sql: sql, runs: length(runs), ms: runs |> Enum.map(&elem(&1, 3)) |> Enum.sum() |> System.convert_time_unit(:native, :microsecond) |> Kernel./(1000), rows: Enum.sum(Enum.map(runs, &elem(&1, 4))), read: plan.read * length(runs), seq: plan.seq}
      end)

    %{name: name, ms: div(us, 1000), result: result, queries: length(queries), rows: Enum.sum(Enum.map(kinds, & &1.rows)), read: Enum.sum(Enum.map(kinds, & &1.read)), seq: kinds |> Enum.flat_map(& &1.seq) |> Enum.uniq(), kinds: Enum.sort_by(kinds, &(-&1.read))}
  end

  defp explain(sql, params) do
    if sql =~ ~r/\A\s*(SELECT|WITH|UPDATE|INSERT|DELETE)/i do
      Process.put(:scale_quiet, true)

      {:error, out} =
        Repo.transaction(fn ->
          case Repo.query("EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) " <> sql, params, log: false, timeout: 120_000) do
            {:ok, %{rows: [[[%{"Plan" => plan}]]]}} -> Repo.rollback(walk(plan))
            _ -> Repo.rollback(%{read: 0, seq: []})
          end
        end)

      out
    else
      %{read: 0, seq: []}
    end
  after
    Process.delete(:scale_quiet)
  end

  # the rows every scan looked at, those it threw away included, and the tables read from end to end
  defp walk(node) do
    loops = node["Actual Loops"] || 1
    scan? = String.contains?(node["Node Type"], "Scan") and is_binary(node["Relation Name"])
    looked = if scan?, do: round(((node["Actual Rows"] || 0) + (node["Rows Removed by Filter"] || 0) + (node["Rows Removed by Index Recheck"] || 0)) * loops), else: 0
    seq = if node["Node Type"] =~ "Seq Scan" and looked >= @large, do: [node["Relation Name"]], else: []

    Enum.reduce(node["Plans"] || [], %{read: looked, seq: seq}, fn child, acc ->
      c = walk(child)
      %{read: acc.read + c.read, seq: acc.seq ++ c.seq}
    end)
  end

  def open(path, person) do
    conn = build_conn() |> init_test_session(%{"samen_current_user" => person}) |> get(path)

    if conn.status in 300..399, do: {:to, redirected_to(conn, conn.status)}, else: {conn.status, byte_size(conn.resp_body || "")}
  end

  def one(sql), do: Repo.query!(sql, [], log: false).rows |> List.first([nil]) |> hd()

  def pages do
    org = Scale.Seed.big()
    first = fn table -> p = table |> String.split("_") |> hd(); one("SELECT #{p}_id::text FROM #{table} WHERE #{p}_org_id = '#{org}' ORDER BY #{p}_inserted_at DESC, #{p}_id LIMIT 1") end
    ids = %{"/crm/companies" => "fcm_company", "/crm/contacts" => "fpr_person", "/support/tickets" => "fsk_ticket", "/marketing/campaigns" => "fmc_campaign", "/automation/edit" => "dwf_workflow", "/automation/runs" => "dru_run"}

    routes =
      for %{verb: :get, path: path, metadata: %{phoenix_live_view: _}} <- DriftwoodWeb.Router.__routes__(), path not in ~w(/login /signup /2fa), not String.ends_with?(path, "/resolve") do
        base = path |> String.split("/:") |> hd()

        cond do
          path =~ "/:org_id" -> path |> String.replace(":org_id", org) |> then(&unless(&1 =~ ":", do: &1))
          path == "/operator/accounts/:id" -> "/operator/accounts/" <> one("SELECT doo_id::text FROM doo_org WHERE doo_slug = '#{org}'")
          path == "/operator/desk/:id" -> "/operator/desk/" <> one("SELECT fsk_id::text FROM fsk_ticket WHERE fsk_org_id = '#{Scale.Seed.operator()}' LIMIT 1")
          path == "/csv/import/:resource" -> nil
          path =~ ":" -> if table = ids[base], do: "#{base}/#{first.(table)}"
          true -> path
        end
      end
      |> Enum.reject(&is_nil/1)

    more = ["/search?q=contact", "/crm/contacts?filter=ada", "/crm/contacts?sort=display_name&dir=desc", "/support?filter=ticket", "/support?filter=nothing-like-it", "/support?only_status=closed", "/crm/companies?filter=company", "/csv/export/Person", "/operator/accounts?filter=account"]
    {operator, tenant} = Enum.split_with(Enum.uniq(routes ++ more), &String.starts_with?(&1, "/operator"))
    {tenant, operator}
  end

  def jobs do
    scans = Samen.Jobs.Triggers.scans()
    cron = Samen.Jobs.default_crontab() |> Enum.map(&elem(&1, 1))
    more = [Samen.Jobs.OverdueReportWorker, Samen.Scopes.Support.SlaBreachWorker, Samen.Billing.UsageReportWorker, Samen.Backup.VerificationWorker, Driftwood.Jobs.AggregateWorker]

    for worker <- Enum.uniq(cron ++ more ++ Enum.map(scans, & &1.scheduler)), Code.ensure_loaded?(worker) do
      {worker |> inspect() |> String.replace(~r/^Samen\./, ""), fn -> worker.perform(%Oban.Job{id: 1, args: %{}, attempt: 1, max_attempts: 1, queue: "default", worker: inspect(worker), inserted_at: DateTime.utc_now(), scheduled_at: DateTime.utc_now()}) end}
    end
  end

  def run do
    attach()
    org = Scale.Seed.big()
    member = one("SELECT dom_user_id::text FROM dom_membership WHERE dom_org_id = '#{org}' LIMIT 1")
    person = "0f000000-0000-4000-8000-0000000000b1"
    Application.put_env(:driftwood, :operator_roster, %{person => :operator_admin})
    {tenant, operator} = pages()
    with_org = fn path -> path <> if(path =~ "?", do: "&", else: "?") <> "org=#{org}" end
    open("/healthz", member)
    only = System.get_env("SCALE_ONLY")
    keep = fn name -> is_nil(only) or name =~ Regex.compile!(only) end

    rows =
      for(p <- tenant, keep.(p), do: {"tenant", measure(p, fn -> open(with_org.(p), member) end)}) ++
        for(p <- operator, keep.(p), do: {"operator", measure(p, fn -> open(p, person) end)}) ++
        for({n, f} <- jobs(), keep.(n), do: {"job", measure(n, f)})

    print(rows)
  end

  defp print(rows) do
    clean = fn r -> r |> String.replace(Scale.Seed.big(), "ORG") |> String.replace(~r/[0-9a-f]{8}-[0-9a-f-]{27}/, "ID") end
    IO.puts("| who | what | ms | queries | rows returned | rows read | read end to end | answer |\n|---|---|--:|--:|--:|--:|---|---|")

    for {who, r} <- Enum.sort_by(rows, fn {_, r} -> -r.ms end) do
      answer = case r.result do {200, _} -> "ok"; :ok -> "ok"; other -> other |> inspect() |> String.slice(0, 90) |> String.replace("|", "/") end
      IO.puts("| #{who} | #{clean.(r.name)} | #{r.ms} | #{r.queries} | #{r.rows} | #{r.read} | #{Enum.join(r.seq, " ")} | #{clean.(answer)} |")
    end

    if path = System.get_env("SCALE_DETAIL") do
      File.write!(path, for {who, r} <- rows do
        ["\n== #{who} #{r.name} #{r.ms} ms, #{r.queries} queries, #{r.read} read\n" | for(k <- Enum.take(Enum.sort_by(r.kinds, &(-(&1.ms))), 8), do: "  #{Float.round(k.ms, 1)} ms x#{k.runs} rows #{k.rows} read #{k.read} #{Enum.join(k.seq, " ")} :: #{String.slice(k.sql, 0, 700)}\n")]
      end)
    end
  end
end
