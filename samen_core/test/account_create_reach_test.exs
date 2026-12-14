defmodule Samen.AccountCreateReachTest do
  @moduledoc """
  The server commands that make an account without mail (`Samen.Identity.AccountCreate`, `Samen.Identity.AccountCommand`)
  are reachable from a server command only: no controller, LiveView, API route, MCP tool or automation action calls
  them, in any tracked source tree. And no template or seed assigns a literal password to the demo account.

  Both scans are bounded to the repository's source trees (never `deps`, `_build` or a generated app), and each has a
  positive control: a call planted in a temporary fixture is found.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  @trees ~w(samen_core/lib samen_core/priv/templates samen_web/lib demo/lib driftwood/lib pawchart/lib
            samen_anthropic/lib samen_postmark/lib samen_resend/lib samen_ses/lib samen_stripe/lib)

  # the modules themselves, and the places a server command is wired: the generated mix tasks and release function
  @allowed ~w(
    samen_core/lib/samen/identity/account_create.ex
    samen_core/lib/samen/identity/account_command.ex
    samen_core/priv/templates/account_create_task_ex.eex
    samen_core/priv/templates/demo_account_task_ex.eex
    samen_core/priv/templates/release_ex.eex
  )

  # a call, or an alias/import/require/use of the module (a doc that names the module in backticks is not a call)
  @call ~r/\bAccount(Create|Command)\.\w+[(!?]|\b(alias|import|require|use)\s+[\w.{}, ]*Account(Create|Command)\b/

  @doc false
  def callers(root, trees, allowed) do
    for tree <- trees,
        file <- Path.wildcard(Path.join([root, tree, "**", "*.{ex,exs,eex}"])),
        rel = Path.relative_to(file, root),
        rel not in allowed,
        File.read!(file) =~ @call,
        do: rel
  end

  test "no web, API, MCP or automation source calls the account-creating commands" do
    assert callers(@root, @trees, @allowed) == []
  end

  test "the scan is not vacuous: the trees exist and the allowed files are where they are said to be" do
    for tree <- @trees, tree =~ ~r/samen_core|samen_web/, do: assert(File.dir?(Path.join(@root, tree)))
    for file <- @allowed, do: assert(File.exists?(Path.join(@root, file)), "moved: #{file}")
  end

  test "control: a call planted in a temporary fixture is found, in every kind of tree" do
    dir = Path.join(System.tmp_dir!(), "account_reach_#{System.unique_integer([:positive])}")

    try do
      for {tree, name, body} <- [
            {"samen_web/lib", "a_controller.ex", "def x, do: Samen.Identity.AccountCreate.create(%{}, %{})"},
            {"demo/lib", "api.ex", "Samen.Identity.AccountCommand.demo_account([], %{}, %{})"},
            {"samen_core/lib", "mcp_tool.ex", "alias Samen.Identity.AccountCreate"},
            {"samen_core/lib", "automation_action.ex", "AccountCreate.create(a, b)"}
          ] do
        path = Path.join([dir, tree, name])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, body)
      end

      found = callers(dir, @trees, [])
      assert Enum.sort(found) == ~w(demo/lib/api.ex samen_core/lib/automation_action.ex samen_core/lib/mcp_tool.ex samen_web/lib/a_controller.ex)
      assert callers(dir, @trees, ["demo/lib/api.ex"]) |> length() == 3
    after
      File.rm_rf!(dir)
    end
  end

  # ---- no literal password for the demo account in a template or a seed ---------------------------------------------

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
    dir = Path.join(System.tmp_dir!(), "demo_password_#{System.unique_integer([:positive])}")

    try do
      File.mkdir_p!(Path.join(dir, "samen_core/priv/templates"))
      File.write!(Path.join(dir, "samen_core/priv/templates/seeds.eex"), ~s|create(%{email: "demo@example.com", password: "demo1234"})|)
      assert literal_demo_passwords(dir, @password_trees) == ["samen_core/priv/templates/seeds.eex"]

      File.write!(Path.join(dir, "samen_core/priv/templates/seeds.eex"), ~s|create(%{email: "demo@example.com", password: generate_password()})|)
      assert literal_demo_passwords(dir, @password_trees) == []
    after
      File.rm_rf!(dir)
    end
  end
end
