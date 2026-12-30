# The drill of the managed key store (ADR-057) on a PACKAGED RELEASE of a freshly generated app: what an operator does with it, in
# order, through the release binary alone, against databases of a throwaway Postgres cluster.
#
# Claim: `mix samen.gen.app --deploy --key-store database` makes an app that passes its own gate, starts in production with a master
# key and not without one, and whose keys, erasures and master key survive what happens to a deployment:
#
#   ci        the generated app's own ci.sh, on the managed store (`mix samen.verify.kms_store` included), for the whole app and for a
#             `--headless` one, which has no web, identity or file layer; no other step of CI runs the gate of a headless app
#   start     refused without a master key, with a malformed and with the published development one; then migrate, the first accounts, start
#   restore   a dump, an erasure, the dump loaded into another database: it holds the erased person's key, the start on it is refused,
#             `kms_after_restore` prints a line, that line erases again, the app starts and the person is unreadable
#   rotate    k2 behind k1, k2 in front, `rotate` beside the serving app, `verify`, both keepers, and what `retire` still waits for
#   move      an app on a key directory: `kms_import` beside a serving app refused, then in; the old release no longer starts; `kms_export` back
#
# Every line a command prints for the operator to run is run as printed. The two edits of the generated app are the database role of
# its runbook (Operator TODO 3) and a switch in `config/runtime.exs` that selects the key directory: it stands for the earlier release
# of upgrade step D42, which is the same app with another `:kms_adapter`.
#
# GEN_KEY_STORE_PART=ci|drill runs one half (each is a CI step); unset runs both.
#
# Run through the guard, which hands it a private Hex home and temporary directory:
#   REPO_ROOT=$PWD; source scripts/gen_probe_guard.sh; run_gen_probe priv/gen_app_key_store_probe.exs "key store drill"

t0 = System.monotonic_time(:millisecond)
Mix.Task.run("compile")

alias Samen.Gen.App, as: Gen

part = System.get_env("GEN_KEY_STORE_PART", "")
unless part in ["", "ci", "drill"], do: (IO.puts("FAIL: GEN_KEY_STORE_PART is #{inspect(part)}, not ci or drill."); System.halt(1))
part? = fn name -> part in ["", name] end

root = Gen.default_target()
{scratch_out, 0} = System.cmd("mktemp", ["-d", Path.join(root, "_gen_key_store#{if part != "", do: "_" <> part}_scratch.XXXXXX")])
scratch = String.trim(scratch_out)

# what this probe started, stopped on every way out
{:ok, started} = Agent.start_link(fn -> [] end)

cleanup = fn ->
  for stop <- Agent.get(started, & &1), do: stop.()
  File.rm_rf!(scratch)
end

halt = fn code, text ->
  IO.puts(text)
  cleanup.()
  System.halt(code)
end

System.trap_signal(:sigterm, :key_store_probe_sigterm, fn ->
  cleanup.()
  System.halt(143)
end)

# `secrets` are the master keys: no output of this probe or of the release shows one
{:ok, secrets} = Agent.start_link(fn -> [] end)
secret = fn text -> Agent.update(secrets, &[text | &1]); text end
redact = fn text -> Enum.reduce(Agent.get(secrets, & &1), text, &String.replace(&2, &1, "[MASTER KEY]")) end

# a failed expectation stops the probe with what the release said
expect = fn ok?, what, said -> unless ok?, do: halt.(1, "#{redact.(said)}\nFAIL: #{what}") end
say = fn text -> IO.puts("KEY STORE DRILL: " <> text) end
run = fn cmd, args, opts -> System.cmd(cmd, args, [stderr_to_stdout: true] ++ opts) end

# the two halves may run at once: each has an app name, and so a test database, of its own
part_tag = String.capitalize(part)

identity =
  Samen.Gen.ProbeAbbrev.app_identity(
    Samen.Gen.ProbeAbbrev.probe_base("Genkeys" <> part_tag),
    [web: true, api: true, target: "."],
    %{},
    System.unique_integer([:positive])
  )

http_port_start = 4700 + rem(System.unique_integer([:positive]), 90)
port = Samen.Gen.ProbeAbbrev.free_port(http_port_start, 4700, 90, [0])

# the two halves may run at once: each has an app name, and so a test database, of its own
part_tag = String.capitalize(part)

generate = fn layers ->
  identity =
    Samen.Gen.ProbeAbbrev.app_identity(
      Samen.Gen.ProbeAbbrev.probe_base("Genkeys" <> part_tag),
      Keyword.take(layers, [:web, :api]) ++ [target: "."],
      %{},
      System.unique_integer([:positive])
    )

  spec =
    Gen.build_spec(
      [module: identity.module, prefix: identity.prefix, abbrev: identity.abbrev, target: scratch, key_store: "database", port: port] ++ layers
    )

  try do
    Gen.validate!(spec)
  rescue
    e -> halt.(1, "FAIL: the spec did not validate: #{Exception.message(e)}")
  end

  Gen.reserve_abbrevs!(spec)
  Gen.write_app!(spec)
  spec
end

if part?.("ci") do
  for {name, layers} <- [{"whole", [web: true, api: true, deploy: true]}, {"headless", [web: false, api: false]}] do
    began = System.monotonic_time(:millisecond)
    spec = generate.(layers)

    try do
      Gen.compile_and_dump!(spec)
    rescue
      e -> halt.(1, "FAIL (ci): the #{name} app did not compile: #{Exception.message(e)}")
    end

    {out, code} = run.("bash", ["ci.sh"], cd: spec.app_dir, env: [{"MIX_ENV", "test"}, {"SAMEN_KMS_MASTER_KEYS", nil}])
    expect.(code == 0 and out =~ "samen.verify.kms_store: OK" and out =~ "#{spec.otp_app} CI gate: ALL PASSED", "(ci) the #{name} app's ci.sh (exit #{code})", out)
    expect.(not (out =~ "the managed key store is not installed"), "(ci) the gate looked at an app without the store", out)

    # only the app without identity and files may say that it has nothing to erase there
    for class <- ["derived_linkable", "storage_key"] do
      expect.(out =~ "#{class}: NOT APPLICABLE" == (name == "headless"), "(ci) what the #{name} app's erasure check says of #{class}", out)
    end

    say.("ci — the #{name} app passes its own gate on the managed key store (#{Float.round((System.monotonic_time(:millisecond) - began) / 1000, 1)}s)")
  end
end

if part?.("drill") do
  spec = generate.(web: true, api: true, deploy: true)
  {dir, app, mod} = {spec.app_dir, spec.otp_app, spec.module}

  # ---- the release --------------------------------------------------------------------------------------------------------

  user = System.get_env("USER") || "postgres"
  File.write!(Path.join(dir, "config/prod.exs"), "\nconfig :#{app}, :aud_event_app_role, #{inspect(user)}\n", [:append])

  File.write!(
    Path.join(dir, "config/runtime.exs"),
    "\nif System.get_env(\"DRILL_KEY_DIRECTORY\") == \"1\", do: config(:samen_core, :kms_adapter, Samen.Kms.FileBacked)\n",
    [:append]
  )

  for step <- [["deps.get", "--only", "prod"], ["release", "--overwrite"]] do
    {out, code} = run.("mix", step, cd: dir, env: [{"MIX_ENV", "prod"}])
    expect.(code == 0, "`MIX_ENV=prod mix #{Enum.join(step, " ")}` (exit #{code})", out)
  end

  bin = Path.join([dir, "_build/prod/rel", to_string(app), "bin", to_string(app)])
  say.("release built (#{Float.round((System.monotonic_time(:millisecond) - t0) / 1000, 1)}s)")

  # ---- a throwaway cluster with TLS, which a production repo requires --------------------------------------------------------

  search =
    (case System.find_executable("pg_config") do
       nil -> []
       found -> with {out, 0} <- run.(found, ["--bindir"], []), do: [String.trim(out)], else: (_ -> [])
     end) ++ String.split(System.get_env("PATH") || "", ":", trim: true) ++ Enum.sort(Path.wildcard("/usr/lib/postgresql/*/bin"), :desc)

  exe = fn name ->
    Enum.find_value(search, fn d -> path = Path.join(d, name); if(File.regular?(path), do: path) end) ||
      halt.(1, "FAIL: `#{name}` was not found (looked in `pg_config --bindir`, PATH and /usr/lib/postgresql/*/bin).")
  end

  pg = Path.join(scratch, "pg")
  data = Path.join(pg, "data")
  File.mkdir_p!(pg)
  at = &Path.join(pg, &1)
  File.write!(at.("ext.cnf"), "subjectAltName=DNS:localhost\nbasicConstraints=CA:FALSE\n")

  for args <- [
        ~w(req -x509 -newkey rsa:2048 -nodes -keyout #{at.("ca.key")} -out #{at.("ca.pem")} -days 2 -subj /CN=probe-ca -addext basicConstraints=critical,CA:TRUE),
        ~w(req -newkey rsa:2048 -nodes -keyout #{at.("key.pem")} -out #{at.("csr.pem")} -subj /CN=localhost),
        ~w(x509 -req -in #{at.("csr.pem")} -CA #{at.("ca.pem")} -CAkey #{at.("ca.key")} -CAcreateserial -out #{at.("cert.pem")} -days 2 -extfile #{at.("ext.cnf")})
      ] do
    {out, code} = run.("openssl", args, [])
    expect.(code == 0, "openssl #{hd(args)}", out)
  end

  File.chmod!(at.("key.pem"), 0o600)
  {out, code} = run.(exe.("initdb"), ["-D", data, "-U", user, "--auth=trust", "-E", "UTF8", "--no-locale"], [])
  expect.(code == 0, "initdb", out)
  {:ok, sock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
  {:ok, pg_port} = :inet.port(sock)
  :gen_tcp.close(sock)

  File.write!(
    Path.join(data, "postgresql.conf"),
    "\nlisten_addresses = 'localhost'\nport = #{pg_port}\nunix_socket_directories = ''\nssl = on\nssl_cert_file = '#{at.("cert.pem")}'\n" <>
      "ssl_key_file = '#{at.("key.pem")}'\nfsync = off\nmax_connections = 60\n",
    [:append]
  )

  pg_ctl = exe.("pg_ctl")
  Agent.update(started, &[fn -> run.(pg_ctl, ["stop", "-m", "immediate", "-w", "-D", data], []) end | &1])
  {out, code} = run.(pg_ctl, ["start", "-w", "-D", data, "-l", at.("pg.log")], env: [{"LC_ALL", "C"}])
  expect.(code == 0, "the throwaway cluster did not start", out)

  pg_args = ["-h", "localhost", "-p", to_string(pg_port), "-U", user]
  pg_run = fn name, args -> {out, code} = run.(exe.(name), pg_args ++ args, []); expect.(code == 0, "#{name} #{Enum.join(args, " ")}", out); out end
  sql = fn db, text -> String.trim(pg_run.("psql", ["-d", db, "-v", "ON_ERROR_STOP=1", "-Atc", text])) end
  url = fn db -> "ecto://#{user}@localhost:#{pg_port}/#{db}" end

  # the rows of every table the app owns: a refused command leaves the number as it was
  rows = fn db ->
    sql.(db, "select coalesce(sum((xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text::int), 0) from information_schema.tables where table_schema not in ('pg_catalog', 'information_schema') and table_type = 'BASE TABLE'")
  end

  # ---- the release binary ---------------------------------------------------------------------------------------------------

  secret_key_base = Base.encode64(:crypto.strong_rand_bytes(48))

  env = fn db, extra ->
    base = [
      {"DATABASE_URL", url.(db)},
      {"DATABASE_SSL_CACERTFILE", at.("ca.pem")},
      {"DATABASE_SSL_VERIFY", nil},
      {"DATABASE_DIRECT_URL", nil},
      {"SECRET_KEY_BASE", secret_key_base},
      {"PHX_HOST", "drill.example.test"},
      {"PORT", to_string(port)},
      {"MAIL_PROVIDER", "none"},
      {"POSTMARK_SERVER_TOKEN", nil},
      {"MAIL_FROM", nil},
      {"SAMEN_KMS_KEY_DIR", nil},
      {"SAMEN_KMS_MASTER_KEYS", nil},
      {"SAMEN_ERASURES_DATABASE_URL", nil},
      {"DRILL_KEY_DIRECTORY", nil},
      {"MIX_ENV", nil}
    ]

    Enum.reduce(extra, base, fn {k, v}, acc -> List.keystore(acc, k, 0, {k, v}) end)
  end

  eval = fn db, expr, extra -> run.(bin, ["eval", expr], env: env.(db, extra), cd: scratch) end
  command = fn name, args -> "#{mod}.Release.#{name}(#{inspect(args)})" end

  # a keeper types the copy on standard input
  eval_with_input = fn db, expr, input, extra ->
    script = ~s(printf '%s\\n' "$DRILL_INPUT" | "$DRILL_BIN" eval "$DRILL_EXPR")
    run.("sh", ["-c", script], env: env.(db, [{"DRILL_INPUT", input}, {"DRILL_BIN", bin}, {"DRILL_EXPR", expr} | extra]), cd: scratch)
  end

  # the line a command prints for the operator, as the expression to run
  printed = fn out, name, what ->
    case Regex.run(~r/bin\/#{app} eval '(#{Regex.escape("#{mod}.Release.#{name}(")}.*"--count".*\))'/, out, capture: :all_but_first) do
      [expr] -> expr
      nil -> halt.(1, "#{redact.(out)}\nFAIL: #{what}: no `bin/#{app} eval '#{mod}.Release.#{name}(... \"--count\" ...)'` line was printed.")
    end
  end

  # The app as it serves: its whole supervision tree and its endpoint. `{:serving, stop}` once /readyz answers 200, or
  # `{:refused, output}` when it ends by itself.
  serve = fn db, extra ->
    expr = "{:ok, _} = Application.ensure_all_started(:#{app}); Process.sleep(:infinity)"
    vars = for {k, v} <- env.(db, extra), do: {to_charlist(k), if(v, do: to_charlist(v), else: false)}
    server = Port.open({:spawn_executable, bin}, [:binary, :exit_status, :stderr_to_stdout, args: ["eval", expr], env: vars, cd: scratch])
    {:os_pid, pid} = Port.info(server, :os_pid)
    kill = fn -> run.("kill", ["-9", to_string(pid)], []) end
    Agent.update(started, &[kill | &1])

    ready? = fn ->
      with {:ok, conn} <- :gen_tcp.connect(~c"localhost", port, [:binary, active: false], 1000),
           :ok <- :gen_tcp.send(conn, "GET /readyz HTTP/1.1\r\nhost: drill.example.test\r\nx-forwarded-proto: https\r\nconnection: close\r\n\r\n"),
           {:ok, answer} <- :gen_tcp.recv(conn, 0, 5000) do
        answer =~ ~r/\AHTTP\/1\.1 200/
      else
        _ -> false
      end
    end

    # /readyz can answer before the line the endpoint writes has come through the pipe: read on until it is there
    listened = fn listened, said, left ->
      if said =~ "Web.Endpoint with" or left == 0 do
        said
      else
        receive do
          {^server, {:data, more}} -> listened.(listened, said <> more, left)
        after
          250 -> listened.(listened, said, left - 1)
        end
      end
    end

    wait = fn wait, said, left ->
      receive do
        {^server, {:data, more}} -> wait.(wait, said <> more, left)
        {^server, {:exit_status, status}} -> {:refused, status, said}
      after
        250 ->
          cond do
            ready?.() -> {:serving, listened.(listened, said, 40), fn -> kill.(); receive do {^server, {:exit_status, _}} -> :ok after 10_000 -> :ok end end}
            left == 0 -> kill.(); {:silent, 0, said}
            true -> wait.(wait, said, left - 1)
          end
      end
    end

    wait.(wait, "", 240)
  end

  serves = fn db, extra, what ->
    case serve.(db, extra) do
      {:serving, said, stop} -> expect.(said =~ "Web.Endpoint with", "#{what}: the endpoint wrote no line when it listened", said); stop
      {state, status, said} -> halt.(1, "#{redact.(said)}\nFAIL: #{what}: the app did not serve (#{state}, exit #{status}).")
    end
  end

  starts = fn db, extra, what -> serves.(db, extra, what).() end

  refused = fn db, extra, words, what ->
    case serve.(db, extra) do
      {:refused, status, said} when status != 0 ->
        for word <- words, do: expect.(said =~ word, "#{what}: the refusal does not say #{inspect(word)}", said)
        # refused before anything listens: the line an endpoint writes when it does is not there
        expect.(not (said =~ "Web.Endpoint with"), "#{what}: the app listened before it was refused", said)

      {:serving, _said, stop} ->
        stop.()
        halt.(1, "FAIL: #{what}: the app started.")

      {state, status, said} ->
        halt.(1, "#{redact.(said)}\nFAIL: #{what}: not a refusal (#{state}, exit #{status}).")
    end
  end

  # a protected value of `subject`, stored through the vault as the app does; answers its token
  store = fn db, subject, value, extra ->
    {out, code} =
      eval.(db, """
      Samen.Identity.AccountBoot.start!(:#{app}, #{mod}.Repo)
      {:ok, token} = Samen.Vault.store_field(#{inspect(subject)}, :pii_email, :emails, #{inspect(value)}, #{mod}.Repo)
      IO.puts("DRILL-TOKEN " <> token)
      """, extra)

    case Regex.run(~r/^DRILL-TOKEN (\S+)$/m, out, capture: :all_but_first) do
      [token] when code == 0 -> token
      _ -> halt.(1, "#{redact.(out)}\nFAIL: a protected value could not be stored (exit #{code}).")
    end
  end

  # what the app reads now: `[{token, subject, expected}]`, expected a value or :erased
  reads = fn db, expected, extra, what ->
    {out, code} =
      eval.(db, """
      Samen.Identity.AccountBoot.start!(:#{app}, #{mod}.Repo)

      for {token, subject, want} <- #{inspect(expected)} do
        got = Samen.Vault.reveal(Samen.Masked.new(token, :pii_email), #{mod}.Repo, subject_id: subject)
        ok? = if want == :erased, do: got == {:error, :shredded}, else: got == {:ok, want}
        IO.puts("DRILL-READ " <> subject <> " " <> if(ok?, do: "as expected", else: inspect(got)))
      end
      """, extra)

    seen = Regex.scan(~r/^DRILL-READ \S+ as expected$/m, out)
    expect.(code == 0 and length(seen) == length(expected), "#{what}: what the app reads (exit #{code})", out)
  end

  erase = fn db, subject, extra ->
    {out, code} =
      eval.(db, """
      Samen.Identity.AccountBoot.start!(:#{app}, #{mod}.Repo)
      {:ok, %{report: _}} = Samen.Erasure.shred(#{inspect(subject)}, repo: #{mod}.Repo)
      IO.puts("DRILL-ERASED")
      """, extra)

    expect.(code == 0 and out =~ "DRILL-ERASED", "the erasure of #{subject} (exit #{code})", out)
  end

  migrate = fn db, extra ->
    pg_run.("createdb", [db])
    {out, code} = eval.(db, "#{mod}.Release.migrate", extra)
    expect.(code == 0, "Release.migrate on #{db} (exit #{code})", out)
  end

  key = fn name ->
    entry = Samen.Kms.Keyring.generate_entry(name)
    secret.(entry |> String.split(":") |> List.last())
    entry
  end

  {k1, k2} = {key.("k1"), key.("k2")}
  with_keys = fn entries -> [{"SAMEN_KMS_MASTER_KEYS", Enum.join(entries, ",")}] end
  one = with_keys.([k1])

  # ---- start ----------------------------------------------------------------------------------------------------------------

  migrate.("drill", one)

  {task_out, 0} = run.("mix", ["samen.kms.generate_master_key", "--name", "k7"], cd: dir, env: [{"MIX_ENV", "prod"}])
  [printed_entry] = Regex.run(~r/k7:[A-Za-z0-9_-]{43}/, task_out)
  secret.(printed_entry |> String.split(":") |> List.last())

  for {value, words} <- [
        {nil, "it is not set"},
        {"k1:short", "SAMEN_KMS_MASTER_KEYS"},
        {"k1:" <> Base.url_encode64(:crypto.hash(:sha256, "no key"), padding: false) <> ",broken", "entry 2"},
        {:development, "published development key"}
      ] do
    value =
      if value == :development,
        # what an unset variable reads as in development (`Samen.Kms.Keyring`)
        do: "k1:" <> Base.url_encode64(:crypto.hash(:sha256, "samen: the published development master key; it protects nothing"), padding: false),
        else: value

    before = rows.("drill")
    extra = [{"SAMEN_KMS_MASTER_KEYS", value}]
    {out, code} = eval.("drill", command.("operator_create", ["refused@example.test"]), extra)
    expect.(code != 0 and out =~ "SAMEN_KMS_MASTER_KEYS" and out =~ words, "a command with an unusable master key (#{words}) was not refused by name (exit #{code})", out)
    {check, check_code} = eval.("drill", "Samen.Kms.assert_prod_adapter_ready!()", extra)
    expect.(check_code != 0 and check =~ words, "the readiness check with an unusable master key (#{words})", check)
    expect.(rows.("drill") == before, "a refused command wrote a row", out)
    if value, do: expect.(not String.contains?(out <> check, value |> String.split(":") |> List.last()), "a refusal shows the variable", "")
  end

  {_, ready} = eval.("drill", "Samen.Kms.assert_prod_adapter_ready!()", [{"SAMEN_KMS_MASTER_KEYS", printed_entry}])
  expect.(ready == 0, "the entry `mix samen.kms.generate_master_key` prints is not accepted", task_out)

  for {name, args} <- [{"operator_create", ["operator@example.test"]}, {"account_create", ["grace@example.test", "--org", "Acme"]}] do
    {out, code} = eval.("drill", command.(name, args), one)
    expect.(code == 0 and out =~ ~r/^password: /m, "#{name} (exit #{code})", String.replace(out, ~r/^password: .*$/m, "password: [REDACTED]"))
  end

  expect.(sql.("drill", "select count(*) from kms_store_binding") == "1", "the first account did not bind the database", "")
  starts.("drill", one, "the first start")
  refused.("drill", with_keys.([k2]), ["master key", "k1"], "a start with a master key the database was never used with")
  say.("start — refused by name without a master key, with a malformed one and with the development one, no row written; with one the app migrates, makes its accounts and serves; another master key is refused")

  # ---- erase, dump, restore, apply again ----------------------------------------------------------------------------------------

  anna = store.("drill", "drill-anna", "anna@example.test", one)
  bob = store.("drill", "drill-bob", "bob@example.test", one)
  dump = Path.join(scratch, "backup.sql")
  pg_run.("pg_dump", ["-d", "drill", "-f", dump])
  erase.("drill", "drill-anna", one)
  reads.("drill", [{anna, "drill-anna", :erased}, {bob, "drill-bob", "bob@example.test"}], one, "after the erasure")

  pg_run.("createdb", ["restored"])
  pg_run.("psql", ["-q", "-d", "restored", "-v", "ON_ERROR_STOP=1", "-f", dump])

  # the reason for all of this: the backup holds the key
  expect.(sql.("restored", "select kms_wrapped_key is not null from kms_subject_key where kms_subject_id = 'drill-anna'") == "t", "the backup does not hold the wrapped key, so this drill proves nothing", "")
  expect.(sql.("drill", "select kms_wrapped_key is null from kms_subject_key where kms_subject_id = 'drill-anna'") == "t", "the erasure left a wrapped key in the live database", "")

  refused.("restored", one, ["is not the one on record", "kms.after_restore"], "a start on the restored database")
  {out, code} = eval.("restored", command.("account_create", ["late@example.test"]), one)
  expect.(code != 0 and out =~ "kms.after_restore", "an account command on the restored database (exit #{code})", out)
  starts.("drill", one, "a start on the database that was not restored")

  source = [{"SAMEN_ERASURES_DATABASE_URL", url.("drill")} | one]
  {out, code} = eval.("restored", command.("kms_after_restore", ["--from-database"]), source)
  expect.(code == 1 and out =~ "drill-anna" and not (out =~ "drill-bob"), "kms_after_restore did not name the one erasure the restored database lacks (exit #{code})", out)
  line = printed.(out, "kms_after_restore", "after the restore")
  refused.("restored", one, ["is not the one on record"], "a start after the command that changes nothing")
  {out, code} = eval.("restored", line, source)
  expect.(code == 0 and out =~ "applied the erasure of 1 subject(s) again" and out =~ "on record as the one in use", "the printed line (exit #{code})", out)

  reads.("restored", [{anna, "drill-anna", :erased}, {bob, "drill-bob", "bob@example.test"}], one, "after the erasure was applied again")
  starts.("restored", one, "a start after kms_after_restore")
  say.("restore — the backup holds the erased person's wrapped key; the start on it is refused; the line kms_after_restore prints erases again; the app then serves and the person is unreadable")

  # ---- a new master key ---------------------------------------------------------------------------------------------------------

  behind = with_keys.([k1, k2])
  front = with_keys.([k2, k1])
  rotation = fn args -> command.("kms_rotation", args) end

  starts.("restored", behind, "the first deploy, with k2 behind k1")
  stop = serves.("restored", front, "the second deploy, with k2 in front")
  {out, code} = eval.("restored", rotation.(["rotate", "--to", "k2"]), front)
  expect.(code == 0 and out =~ ~r/wrapped [1-9]\d* key\(s\) under k2/, "rotate beside the serving app (exit #{code})", out)
  {out, code} = eval.("restored", rotation.(["verify"]), front)
  expect.(code == 0 and out =~ ~r/opened [1-9]\d* key\(s\)/, "verify (exit #{code})", out)
  stop.()
  expect.(sql.("restored", "select count(*) from kms_subject_key where kms_wrapped_key is not null and kms_version <> 'k2'") == "0", "a key is still under k1", "")

  # each keeper shows the copy they kept; the copy of the other version is not one
  {out, code} = eval_with_input.("restored", rotation.(["confirm", "k2", "--keeper", "1", "--stored"]), k1, front)
  expect.(code == 1 and out =~ "nothing was changed", "a wrong copy was accepted (exit #{code})", out)

  for {version, copy} <- [{"k1", k1}, {"k2", k2}], keeper <- ["1", "2"] do
    {out, code} = eval_with_input.("restored", rotation.(["confirm", version, "--keeper", keeper, "--stored"]), copy, front)
    expect.(code == 0 and out =~ "keeper #{keeper} holds a copy of #{version}", "keeper #{keeper} shows the copy of #{version} (exit #{code})", out)
    expect.(not String.contains?(out, copy |> String.split(":") |> List.last()), "the command shows the copy", "")
  end

  # the generated app declares no backup retention, so the old master key cannot be retired: the backup of before is opened by it alone
  {out, code} = eval.("restored", rotation.(["retire", "k1"]), front)
  expect.(code == 1 and out =~ "it is not declared how long backups of the database are kept", "retire k1 (exit #{code})", out)
  {out, code} = eval.("restored", rotation.(["status"]), front)
  expect.(code == 0 and out =~ "current master key: k2" and out =~ "k1: replaced on", "status (exit #{code})", out)

  reads.("restored", [{anna, "drill-anna", :erased}, {bob, "drill-bob", "bob@example.test"}], with_keys.([k2]), "with k2 alone")
  refused.("restored", one, ["k2"], "a start with the replaced master key alone")
  say.("rotate — two deploys, every key under k2 beside the serving app, both keepers showed both copies and a wrong copy was refused; k1 is not retired while a backup may need it; the app reads with k2 alone")

  # ---- from a key directory into the database, and back --------------------------------------------------------------------------

  folder = Path.join(scratch, "keys")
  File.mkdir_p!(folder)
  File.chmod!(folder, 0o700)
  directory = [{"DRILL_KEY_DIRECTORY", "1"}, {"SAMEN_KMS_KEY_DIR", folder}]
  managed = [{"SAMEN_KMS_KEY_DIR", folder} | one]

  pg_run.("createdb", ["moving"])
  {out, code} = eval.("moving", ~s|Samen.Kms.KeyDir.create_master_key!("#{folder}")|, directory)
  expect.(code == 0, "the key directory (exit #{code})", out)
  {out, code} = eval.("moving", "#{mod}.Release.migrate", directory)
  expect.(code == 0, "Release.migrate on moving (exit #{code})", out)

  carl = store.("moving", "drill-carl", "carl@example.test", directory)
  dora = store.("moving", "drill-dora", "dora@example.test", directory)
  erase.("moving", "drill-dora", directory)

  stop = serves.("moving", directory, "the app on its key directory")
  {out, code} = eval.("moving", command.("kms_import", []), managed)
  line = if code == 1 and out =~ ~s("--count"), do: printed.(out, "kms_import", "the import"), else: command.("kms_import", ["--count", "0", "--set", "000000000000"])
  before = rows.("moving")
  {out, code} = eval.("moving", line, managed)
  expect.(code == 1 and out =~ "an instance of the app is running" and rows.("moving") == before, "the import beside a serving app was not refused with nothing written (exit #{code})", out)
  stop.()

  refused.("moving", managed, ["key store"], "a start on the managed store before the import")
  {out, code} = eval.("moving", command.("kms_import", []), managed)
  expect.(code == 1, "kms_import without a count changed something (exit #{code})", out)
  {out, code} = eval.("moving", printed.(out, "kms_import", "the import"), managed)
  expect.(code == 0 and out =~ "every key was read back and is the same", "the import (exit #{code})", out)

  starts.("moving", managed, "the app on the managed store after the import")
  refused.("moving", directory, ["belongs to another"], "a start of the earlier release after the import")
  reads.("moving", [{carl, "drill-carl", "carl@example.test"}, {dora, "drill-dora", :erased}], managed, "after the import")

  # while both stores hold keys: a new person, and an erasure the directory must learn of
  erin = store.("moving", "drill-erin", "erin@example.test", managed)
  erase.("moving", "drill-carl", managed)
  {out, code} = eval.("moving", command.("kms_export", []), managed)
  expect.(code == 1, "kms_export without a count changed something (exit #{code})", out)
  {out, code} = eval.("moving", printed.(out, "kms_export", "the way back"), managed)
  expect.(code == 0, "the way back (exit #{code})", out)

  starts.("moving", directory, "the app on its key directory again")
  refused.("moving", managed, ["key store"], "a start on the managed store after the way back")
  after_return = [{carl, "drill-carl", :erased}, {dora, "drill-dora", :erased}, {erin, "drill-erin", "erin@example.test"}]
  reads.("moving", after_return, directory, "after the way back")
  expect.(sql.("moving", "select count(*) from kms_subject_key where kms_wrapped_key is not null") == "0", "a wrapped key is left in the table after the way back", "")
  expect.(not File.exists?(Path.join([folder, "subjects", "drill-carl.dek"])), "the key directory still has the key of a person erased since the import", "")
  say.("move — the import is refused beside a serving app and then keeps every value; the earlier release no longer starts; the way back takes the person made and the person erased since with it")
end

cleanup.()
IO.puts("KEY STORE DRILL: done in #{Float.round((System.monotonic_time(:millisecond) - t0) / 1000, 1)}s")
