defmodule Samen.AccountCreateReachTest do
  @moduledoc """
  What creates an account or sets a password from the server, and what records or re-shreds a subject key, is
  reachable from a server command only. No web page, API route, MCP tool or automation calls these names, in any
  shape, in any tracked source tree:

    * the modules `AccountCreate`, `AccountCommand` and `Samen.Kms.Reconcile`;
    * the functions `Reset.change_password`, `Register.create_records`, `Register.existing_credential_id`,
      `Register.address_taken?`, `accept_lost_keys` and `reshred`;
    * `after_restore` and `erasure_list`, and their modules `Samen.Kms.AfterRestore` and `Samen.Kms.ErasureList`.

  The scan reads the repository's source trees (never `deps`, `_build` or a generated app). It strips only what is not
  code: doc heredocs (`@moduledoc`, `@doc`, `@typedoc`, `@shortdoc`, with an optional `~S`/`~s`), comments (a `#` inside a
  string literal is not a comment: `"\#{...}"` and `"a # b"` stay) and backticked text. Everything else is read as code,
  including `~H` and every other heredoc. It then looks for the bare token, so every shape is caught at once: a direct
  call, an alias (one line, several lines, grouped), a `&Mod.fun/n` capture, `apply/3`, `defdelegate` and `import`.

  It is a tripwire, not a proof. Its blind spots: a name built at run time (`Module.concat/1`, an atom made from a
  string, `String.to_existing_atom/1`), a `#` inside a sigil with a delimiter other than a quote (`~r/#/` is read as a
  comment from there to the end of the line), and a call in a file outside the listed trees.

  Each shape has a positive control (planted in a temporary tree), each tree has one (a call planted there is found, and
  dropping the tree from the scanned list loses it), and a package that appears under the repository root without being
  in the list fails the first test.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  @trees ~w(samen_core/lib samen_core/priv/templates samen_web/lib demo/lib driftwood/lib pawchart/lib
            samen_anthropic/lib samen_postmark/lib samen_resend/lib samen_ses/lib samen_stripe/lib
            samen_kms_aws/lib)

  # name => the files that may use it (the module itself, and the server commands that wire it)
  @command_files ~w(
    samen_core/lib/samen/identity/account_command.ex
    samen_core/priv/templates/release_ex.eex
    samen_core/priv/templates/account_create_task_ex.eex
    samen_core/priv/templates/demo_account_task_ex.eex
    samen_core/priv/templates/account_password_task_ex.eex
    samen_core/priv/templates/member_add_task_ex.eex
    samen_core/priv/templates/account_connect_task_ex.eex
    samen_core/priv/templates/operator_create_task_ex.eex
  )
  @kms_command_files ~w(
    samen_core/lib/samen/kms/reconcile.ex
    samen_core/priv/templates/release_ex.eex
    samen_core/priv/templates/kms_report_task_ex.eex
    samen_core/priv/templates/kms_accept_lost_keys_task_ex.eex
    samen_core/priv/templates/kms_reshred_task_ex.eex
    samen_core/priv/templates/kms_bind_task_ex.eex
    samen_core/priv/templates/kms_after_restore_task_ex.eex
    samen_core/priv/templates/kms_erasure_list_task_ex.eex
    samen_core/lib/samen/kms/after_restore.ex
    samen_core/lib/samen/kms/erasure_list.ex
    samen_core/lib/samen/kms/rotation.ex
    samen_core/lib/samen/kms/rotation/command.ex
    samen_core/lib/mix/tasks/samen.kms.rotation.ex
    samen_core/lib/samen/kms/move.ex
    samen_core/lib/samen/kms/import.ex
    samen_core/lib/samen/kms/export.ex
    samen_core/lib/samen/kms/move/command.ex
    samen_core/lib/mix/tasks/samen.kms.import.ex
    samen_core/lib/mix/tasks/samen.kms.export.ex
    samen_core/lib/samen/kms/binding.ex
    samen_core/priv/templates/release_ex.eex
  )
  @kms_named_in ~w(samen_core/lib/samen/gen/templates.ex samen_core/priv/templates/deploy_runbook.eex)
  @allowed %{
    "AccountCreate" => ~w(samen_core/lib/samen/identity/account_create.ex samen_core/lib/samen/identity/account_command.ex),
    "AccountConnect" => ~w(samen_core/lib/samen/identity/account_connect.ex samen_core/lib/samen/identity/account_command.ex),
    "AccountCommand" => ["samen_core/lib/samen/identity/account_command.ex" | @command_files],
    "change_password" => ~w(samen_core/lib/samen/identity/reset.ex samen_core/lib/samen/identity/account_command.ex),
    # the two halves of the password change an accepted invitation ends in (`Samen.Identity.Invite`, a core module the
    # pages call with the token of the invitation; no page, route or tool calls the halves)
    "change_password_halves" => ~w(samen_core/lib/samen/identity/reset.ex samen_core/lib/samen/identity/invite.ex),
    "member_add" =>
      ~w(samen_core/lib/samen/identity/account_command.ex samen_core/priv/templates/member_add_task_ex.eex samen_core/priv/templates/release_ex.eex
         samen_core/priv/templates/deploy_runbook.eex),
    "account_connect" =>
      ~w(samen_core/lib/samen/identity/account_command.ex samen_core/priv/templates/account_connect_task_ex.eex samen_core/lib/samen/gen/templates.ex
         samen_core/priv/templates/release_ex.eex samen_core/priv/templates/deploy_runbook.eex),
    # a removal of a member, a change of one's own password and one of one's own address hold the lock a join and a proof take, and write no join
    "lock_claim" =>
      ~w(samen_core/lib/samen/identity/confirm.ex samen_core/lib/samen/identity/invite.ex samen_core/lib/samen/identity/account_create.ex
         samen_core/lib/samen/identity/account_connect.ex samen_core/lib/samen/identity/members.ex samen_core/lib/samen/identity/reauth.ex
         samen_core/lib/samen/identity/email_change.ex),
    "create_records" => ~w(samen_core/lib/samen/identity/register.ex samen_core/lib/samen/identity/account_create.ex),
    "create_credential" => ~w(samen_core/lib/samen/identity/register.ex samen_core/lib/samen/identity/account_connect.ex),
    "existing_credential_id" =>
      ~w(samen_core/lib/samen/identity/register.ex samen_core/lib/samen/identity/account_create.ex samen_core/lib/samen/identity/account_connect.ex),
    "address_taken?" =>
      ~w(samen_core/lib/samen/identity/register.ex samen_core/lib/samen/identity/account_create.ex samen_core/lib/samen/identity/account_connect.ex),
    "Reconcile" => @kms_command_files,
    # the generator names the task files it emits (`<app>.kms.accept_lost_keys.ex`), and the deploy runbook quotes the
    # commands as prose; neither calls them
    "accept_lost_keys" => @kms_named_in ++ @kms_command_files,
    "reshred" => @kms_named_in ++ @kms_command_files,
    # changing and retiring the master key
    # the runbook of a generated app names it in a command line, and the list of what 1.x does not promise (`Samen.Surface`) names the module as text
    "rotation" => ["samen_core/lib/samen/surface.ex","samen_core/priv/templates/deploy_runbook.eex" | @kms_command_files],
    # moving the keys to another store, and the one function that binds a database to another store
    "move" => ["samen_core/lib/samen/surface.ex", "samen_core/lib/mix/tasks/samen.doctor.ex", "samen_core/lib/samen/kms/database_backed.ex" | @kms_command_files],
    # the start check names the command in what it prints, and the scheduled copy reads the erasure list and stores it; neither
    # applies an erasure. The check of the suites names the worker of that copy in its list of workers, and calls nothing;
    # nor does the list of what 1.x does not promise, which names the module
    "after_restore" =>
      ~w(samen_core/lib/samen/surface.ex samen_core/lib/samen/lint/suite_gates.ex samen_core/lib/samen/kms/fingerprint.ex samen_core/lib/samen/kms/erasure_list/export_worker.ex samen_core/lib/samen/jobs.ex) ++
        @kms_named_in ++ @kms_command_files
  }

  @tokens %{
    "AccountCreate" => ~r/\bAccountCreate\b/,
    "AccountConnect" => ~r/\bAccountConnect\b/,
    "account_connect" => ~r/\baccount_connect\b/,
    "AccountCommand" => ~r/\bAccountCommand\b/,
    "change_password" => ~r/\bchange_password\b/,
    "change_password_halves" => ~r/\b(?:change_password_in_transaction|finish_change_password)\b/,
    "member_add" => ~r/\bmember_add\b/,
    "lock_claim" => ~r/\block_claim\b/,
    "create_records" => ~r/\bcreate_records\b/,
    "create_credential" => ~r/\bcreate_credential\b/,
    "existing_credential_id" => ~r/\bexisting_credential_id\b/,
    "address_taken?" => ~r/\baddress_taken\?/,
    "Reconcile" => ~r/\bReconcile\b/,
    "accept_lost_keys" => ~r/\baccept_lost_keys\b/,
    "reshred" => ~r/\breshred\b/,
    "rotation" => ~r/\bKms\.Rotation\b|\bRotation\.\w|:rotation\b|\bkms_rotation\b/,
    "move" => ~r/\bKms\.(?:Move|Import|Export)\b|\b(?:Import|Export)\.(?:run!|close!)|\brebind\(|\bkms_(?:import|export)\(/,
    "after_restore" => ~r/\b(?:after_restore|AfterRestore|erasure_list|ErasureList)\b/
  }

  @doc false
  # Doc heredocs, comments and backticked text removed; everything else stays code.
  def code_only(src) do
    src
    |> String.replace(~r/@(?:moduledoc|doc|typedoc|shortdoc)\s+~?[sS]?"""(?:.|\n)*?"""/, "")
    |> String.replace(~r/`[^`\n]*`/, "")
    |> strip_comments()
  end

  @doc false
  # Remove `# ...` comments, but never inside a string literal, a heredoc or an interpolation.
  def strip_comments(src), do: src |> scan([:code], []) |> Enum.reverse() |> IO.iodata_to_binary()

  defp scan("", _modes, acc), do: acc

  # heredoc: verbatim until the closing quotes
  defp scan(<<"\"\"\"", rest::binary>>, [:heredoc | modes], acc), do: scan(rest, modes, ["\"\"\"" | acc])
  defp scan(<<c::utf8, rest::binary>>, [:heredoc | _] = modes, acc), do: scan(rest, modes, [<<c::utf8>> | acc])

  # string: escapes, the closing quote, interpolation
  defp scan(<<"\\", c::utf8, rest::binary>>, [:str | _] = modes, acc), do: scan(rest, modes, [<<"\\", c::utf8>> | acc])
  defp scan(<<"\"", rest::binary>>, [:str | modes], acc), do: scan(rest, modes, ["\"" | acc])
  defp scan(<<"\#{", rest::binary>>, [:str | _] = modes, acc), do: scan(rest, [{:interp, 0} | modes], ["\#{" | acc])
  defp scan(<<c::utf8, rest::binary>>, [:str | _] = modes, acc), do: scan(rest, modes, [<<c::utf8>> | acc])

  # interpolation: code, with brace depth; a `#` here is kept
  defp scan(<<"{", rest::binary>>, [{:interp, n} | modes], acc), do: scan(rest, [{:interp, n + 1} | modes], ["{" | acc])
  defp scan(<<"}", rest::binary>>, [{:interp, 0} | modes], acc), do: scan(rest, modes, ["}" | acc])
  defp scan(<<"}", rest::binary>>, [{:interp, n} | modes], acc), do: scan(rest, [{:interp, n - 1} | modes], ["}" | acc])

  # code and interpolation: open a heredoc or a string
  defp scan(<<"\"\"\"", rest::binary>>, modes, acc), do: scan(rest, [:heredoc | modes], ["\"\"\"" | acc])
  defp scan(<<"\"", rest::binary>>, modes, acc), do: scan(rest, [:str | modes], ["\"" | acc])
  defp scan(<<"?#", rest::binary>>, modes, acc), do: scan(rest, modes, ["?#" | acc])

  defp scan(<<"#", rest::binary>>, [:code | _] = modes, acc) do
    # a comment runs to the end of the line (the newline stays)
    case String.split(rest, "\n", parts: 2) do
      [_comment] -> acc
      [_comment, tail] -> scan(tail, modes, ["\n" | acc])
    end
  end

  defp scan(<<c::utf8, rest::binary>>, modes, acc), do: scan(rest, modes, [<<c::utf8>> | acc])
  defp scan(<<c, rest::binary>>, modes, acc), do: scan(rest, modes, [<<c>> | acc])

  @doc false
  # [{relative file, name}] for every use of a name outside its allow-list
  def uses(root, trees, allowed \\ @allowed) do
    for tree <- trees,
        file <- Path.wildcard(Path.join([root, tree, "**", "*.{ex,exs,eex}"])),
        rel = Path.relative_to(file, root),
        code = code_only(File.read!(file)),
        {name, regex} <- @tokens,
        rel not in Map.fetch!(allowed, name),
        Regex.match?(regex, code),
        do: {rel, name}
  end

  test "no web, API, MCP or automation source uses the account-creating and password-setting names" do
    assert uses(@root, @trees) == []
  end

  test "the list of trees holds every package's lib directory and every allowed file exists" do
    on_disk = Path.wildcard(Path.join(@root, "samen_*/lib")) |> Enum.map(&Path.relative_to(&1, @root))
    for dir <- on_disk, do: assert(dir in @trees, "a package is not scanned: #{dir}")
    for dir <- ~w(demo/lib driftwood/lib pawchart/lib samen_core/priv/templates), do: assert(dir in @trees)
    for tree <- @trees, do: assert(File.dir?(Path.join(@root, tree)), "missing tree: #{tree}")
    for {_name, files} <- @allowed, file <- files, do: assert(File.exists?(Path.join(@root, file)), "moved: #{file}")
  end

  # ---- positive controls: every shape, every name, every tree ----------------------------------------------------

  @shapes %{
    "direct call" => "def x, do: Samen.Identity.AccountCreate.create(%{}, %{})",
    "single-line alias" => "alias Samen.Identity.AccountCommand",
    "multi-line alias" => "alias Samen.Identity.{\n  Reset,\n  AccountCreate\n}",
    "grouped alias" => "alias Samen.Identity.{AccountCreate, Reset}",
    "capture" => "f = &AccountCreate.create/3",
    "operator command call" => "Samen.Identity.AccountCommand.operator_create(a, m, io, opts)",
    "member command call" => "Samen.Identity.AccountCommand.member_add(a, m, io, opts)",
    "member_add capture" => "f = &Cmd.member_add/4",
    "connect call" => "Samen.Identity.AccountConnect.connect(email, org_id, pw, mods)",
    "connect alias" => "alias Samen.Identity.{AccountConnect, Reset}",
    "account_connect capture" => "f = &Cmd.account_connect/4",
    "create_credential call" => "Register.create_credential(m, b, h, s)",
    "the halves of the password change" => "Samen.Identity.Reset.change_password_in_transaction(m, id, pw)",
    "the notice half of the password change" => "Samen.Identity.Reset.finish_change_password(m, id, done)",
    "the claim lock" => "Samen.Identity.Confirm.lock_claim(m, id)",
    "operator membership call" => "Samen.Identity.AccountCreate.join(email, org, :owner, mods)",
    "create_records with an organisation" => "Samen.Identity.Register.create_records(m, a, b, h, s, nil, %{org: o, role: :owner})",
    "apply/3" => "apply(Samen.Identity.AccountCommand, :demo_account, [[], %{}, %{}])",
    "defdelegate" => "defdelegate create(a, b), to: Samen.Identity.AccountCreate",
    "import" => "import Samen.Identity.AccountCommand",
    "Reset.change_password call" => "Samen.Identity.Reset.change_password(m, id, pw)",
    "change_password capture" => "f = &Reset.change_password/3",
    "change_password apply" => "apply(Samen.Identity.Reset, :change_password, [m, id, pw])",
    "create_records call" => "Samen.Identity.Register.create_records(m, a, b, h, s, nil)",
    "create_records capture" => "f = &Register.create_records/6",
    "existing_credential_id call" => "Register.existing_credential_id(m, bidx)",
    "address_taken? call" => "Register.address_taken?(reason)",
    "Reconcile call" => "Samen.Kms.Reconcile.accept_lost_keys!(repo, 3)",
    "Reconcile alias" => "alias Samen.Kms.Reconcile",
    "Reconcile capture" => "f = &Reconcile.report/1",
    "Reconcile apply" => "apply(Samen.Kms.Reconcile, :reshred!, [repo, 1])",
    "reshred call" => "Samen.Kms.shred_all.reshred(repo)",
    "after_restore call" => "Samen.Kms.AfterRestore.reapply!(repo, :database, 1, set)",
    "rotation call" => "Samen.Kms.Rotation.retire!(repo, version)",
    "import call" => "Samen.Kms.Import.run!(repo, dir, consent)",
    "a change of the binding" => "Binding.rebind(repo, from, to)",
    "rotation command" => "command(:rotation, args, io, opts)",
    "accept_lost_keys capture" => "f = &Keys.accept_lost_keys!/2",
    "inside ~H" => "def render(assigns) do\n  ~H\"\"\"\n  <p>{Samen.Identity.AccountCreate.credential_id(a, b)}</p>\n  \"\"\"\nend",
    "after a # inside a string" => ~S|x = "a # b"; Samen.Identity.AccountCreate.create(a, b)|,
    "inside an interpolation" => ~S|x = "#{Samen.Identity.AccountCommand.demo_email()}"|,
    "after a string holding a quote and a #" => ~S|y = "say \"# hi\""; Samen.Identity.Reset.change_password(m, i, p)|
  }

  defp plant(dir, tree, name, body) do
    path = Path.join([dir, tree, name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
  end

  defp with_tmp(fun) do
    dir = Path.join(System.tmp_dir!(), "account_reach_#{System.unique_integer([:positive])}")

    try do
      fun.(dir)
    after
      File.rm_rf!(dir)
    end
  end

  test "control: every shape is found" do
    with_tmp(fn dir ->
      for {{label, body}, i} <- Enum.with_index(@shapes) do
        plant(dir, "samen_web/lib", "shape_#{i}.ex", body)
        found = uses(dir, ["samen_web/lib"]) |> Enum.filter(fn {rel, _} -> rel == "samen_web/lib/shape_#{i}.ex" end)
        assert found != [], "the scan missed: #{label}"
      end
    end)
  end

  test "control: a doc heredoc (with ~S too), a comment and backticked text are not calls; a trailing comment is cut" do
    with_tmp(fn dir ->
      plant(dir, "samen_web/lib", "docs.ex", """
      defmodule Docs do
        @moduledoc \"\"\"
        Calls AccountCreate.create(x) and Reset.change_password(a, b, c).
        \"\"\"
        # AccountCommand.demo_account and Register.create_records
        @doc "see `AccountCreate` and `Register.address_taken?`"
        @doc ~S\"\"\"
        AccountCreate.create(a, b) in a sigil doc
        \"\"\"
        def x, do: 1 # AccountCreate.create(a, b)
      end
      """)

      assert uses(dir, ["samen_web/lib"]) == []
    end)
  end

  test "control: a call planted in each tree is found, and dropping that tree from the scanned list loses it" do
    with_tmp(fn dir ->
      for tree <- @trees, do: plant(dir, tree, "planted.ex", "x = AccountCreate.create(a, b)")

      all = uses(dir, @trees)
      assert length(all) == length(@trees)

      for tree <- @trees do
        assert Enum.any?(all, fn {rel, _} -> String.starts_with?(rel, tree <> "/") end), "not found in #{tree}"
        dropped = uses(dir, List.delete(@trees, tree))
        assert length(dropped) == length(@trees) - 1, "dropping #{tree} lost nothing"
      end
    end)
  end

  test "control: a file outside its allow-list is found, the same file inside it is not" do
    with_tmp(fn dir ->
      plant(dir, "samen_core/lib", "elsewhere.ex", "Samen.Identity.Reset.change_password(a, b, c)")
      assert [{"samen_core/lib/elsewhere.ex", "change_password"}] = uses(dir, ["samen_core/lib"])

      allowed = Map.put(@allowed, "change_password", ["samen_core/lib/elsewhere.ex"])
      assert uses(dir, ["samen_core/lib"], allowed) == []
    end)
  end

  # ---- no literal password for the demo account in a template or a seed -----------------------------------------------

  @password_trees ~w(samen_core/priv/templates samen_core/lib/samen/gen demo/priv driftwood/priv pawchart/priv)

  # `demo@example.com` or the demo module named near an assignment of a quoted literal to a password
  @literal ~r/(demo@example\.com|demo[_ ]?account|DemoAccount)[^\n]{0,200}password\w*\s*(:|=|=>)\s*"[^"#\n]{3,}"|password\w*\s*(:|=|=>)\s*"[^"#\n]{3,}"[^\n]{0,200}demo@example\.com/i

  @doc false
  def literal_demo_passwords(root, trees) do
    for tree <- trees,
        file <- Path.wildcard(Path.join([root, tree, "**", "*.{ex,exs,eex}"])),
        File.read!(file) =~ @literal,
        do: Path.relative_to(file, root)
  end

  test "no template or seed gives the demo account a literal password" do
    assert literal_demo_passwords(@root, @password_trees) == []
  end

  test "control: a planted literal password for the demo account is found; a generated one is not" do
    with_tmp(fn dir ->
      plant(dir, "samen_core/priv/templates", "seeds.eex", ~s|create(%{email: "demo@example.com", password: "demo1234"})|)
      assert literal_demo_passwords(dir, @password_trees) == ["samen_core/priv/templates/seeds.eex"]

      plant(dir, "samen_core/priv/templates", "seeds.eex", ~s|create(%{email: "demo@example.com", password: generate_password()})|)
      assert literal_demo_passwords(dir, @password_trees) == []
    end)
  end
end
