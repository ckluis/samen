defmodule Mix.Tasks.Samen.Verify.ReadScope do
  @shortdoc "Fail build on a read, write or raw repo call that passes by org scoping without a written reason."

  @moduledoc """
  `mix samen.verify.read_scope` — the read-scope lint (T132/S15, `Samen.Lint.ReadScope`) as a
  verifier any host or generated app runs on its OWN `lib/` tree.

  Tenant isolation is Ash policy (`Samen.Policy.OrgScope`); `authorize?: false` turns that
  policy off. A direct `Ash.read!`/`read`/`stream!`/… with `authorize?: false` and NO
  `org_id`/`id` narrowing returns EVERY org's rows. This task fails the build on one. A read
  passes when it is a by-id lookup, a scalar aggregate, carries a genuine `org_id`/`id`
  `filter`/`for_read`, or carries a `# authz-scope: <why-safe>` marker naming why a deliberately
  org-less read (a system sweep, a pre-auth credential lookup, a webhook ref lookup) is safe.
  The pin / marker is bound to exactly ONE read; the full rule is in `Samen.Lint.ReadScope`.

  ## Usage

      mix samen.verify.read_scope
      mix samen.verify.read_scope --source-dirs lib --source-dirs apps/x/lib
      mix samen.verify.read_scope --max-sanctioned 0
      mix samen.verify.read_scope --max-sanctioned 0 --max-sanctioned-writes 3 --max-sanctioned-raw 0

  `--max-sanctioned N` is a CEILING on the `# authz-scope:` reads: more than N fails, so a new
  marker is a conscious change to the number (the reference hosts pin their exact count; a
  generated app starts at 0).

  ## Writes and raw repo calls

  `--max-sanctioned-writes N` turns on the check of writes with `authorize?: false`, `--max-sanctioned-raw N` the check of
  raw repo calls (`Repo.all`, `Ecto.Adapters.SQL.query!`, …). Each such call needs `# authz-scope: <why>` above it, or
  `# authz-scope-file: <why>` once in a file made of them; N is the ceiling on the calls that carry a reason. With either flag
  a marker that covers no call fails too. Without a flag its calls are counted in the output and not judged.

  ## Exit code (fail-closed)

  Exits 0 only when every file was inspected and every governed read is pinned or sanctioned,
  1 otherwise (via `Samen.Verifier`, `:erlang.halt/1`). It FAILS — never passes — on a
  source dir that does not exist, a dir with no `.ex` file (nothing was inspected), a file
  that cannot be read or parsed, a subdirectory that cannot be listed, a dangling symlink, and a
  positional argument (only the flags above exist).
  """
  use Mix.Task

  alias Samen.Lint.ReadScope

  @task_name "samen.verify.read_scope"

  # {kind of call, the ceiling's key, label}
  @direct [{:write, :writes, "write(s) with authorize?: false"}, {:raw, :raw, "raw repo call(s)"}]

  @impl Mix.Task
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [
          source_dirs: [:string, :keep],
          max_sanctioned: :integer,
          max_sanctioned_writes: :integer,
          max_sanctioned_raw: :integer
        ]
      )

    # A positional argument is never a source dir: `mix samen.verify.read_scope apps/x/lib` used to scan `lib` and pass
    # while the caller believed apps/x/lib was checked.
    if rest != [] do
      Mix.raise(
        "#{@task_name}: unexpected argument(s) #{inspect(rest)} — name a source dir with --source-dirs <dir> " <>
          "(the default is lib)"
      )
    end

    dirs =
      case Keyword.get_values(opts, :source_dirs) do
        [] -> ["lib"]
        dirs -> dirs
      end

    direct = [writes: opts[:max_sanctioned_writes], raw: opts[:max_sanctioned_raw]]
    result = scan(dirs, Keyword.get(opts, :max_sanctioned), direct)

    if result.unscoped > 0, do: IO.puts("\n" <> ReadScope.remedy())

    if result.violations == [] do
      IO.puts(
        "#{@task_name}: scanned #{result.files} file(s): #{result.governed_reads} authorize?: false " <>
          "read(s), #{result.sanctioned_reads} sanctioned by # authz-scope:"
      )

      for {kind, flag, label} <- @direct do
        n = Enum.count(result.direct_calls, &(&1.kind == kind))
        verdict = if direct[flag], do: "each with a written reason", else: "not judged (--#{dash(flag)} N judges them)"
        IO.puts("#{@task_name}: #{n} #{label}, #{verdict}")
      end
    end

    Samen.Verifier.halt_if_violations(@task_name, result.violations)
  end

  @doc """
  Scan `dirs` and return `%{violations: [String.t()], unscoped:, files:, governed_reads:, sanctioned_reads:}`
  (`unscoped` counts the unpinned reads among the violations).
  Separated from `run/1` so tests can call it without `:erlang.halt/1`. `max_sanctioned` is
  the optional ceiling on sanctioned reads; `direct` holds the ceilings of the two other checks (`writes:`, `raw:`), each off
  when absent or nil.
  """
  @spec scan([Path.t()], non_neg_integer() | nil, keyword()) :: map()
  def scan(dirs, max_sanctioned \\ nil, direct \\ []) do
    {files, dir_violations} =
      Enum.reduce(dirs, {[], []}, fn dir, {files, viol} ->
        {found, walk_errors} = if File.dir?(dir), do: Samen.SourceScan.files_checked(dir, [".ex"]), else: {[], []}

        # a directory that cannot be listed (permissions) or an entry that cannot be stat'ed (a dangling symlink) is a
        # violation: the walk would otherwise leave its whole subtree out without a word
        unlistable =
          for {path, reason} <- walk_errors,
              do: "#{path}: could not be inspected (#{inspect(reason)}) — anything under it was not scanned"

        cond do
          not File.dir?(dir) ->
            {files, viol ++ ["#{dir}: source dir does not exist — nothing was inspected"]}

          found == [] and unlistable == [] ->
            {files, viol ++ ["#{dir}: no .ex file found — nothing was inspected"]}

          true ->
            {files ++ found, viol ++ unlistable}
        end
      end)

    scanned = ReadScope.scan_files(files)

    ceiling =
      case max_sanctioned do
        n when is_integer(n) and scanned.sanctioned_reads > n ->
          [
            "#{scanned.sanctioned_reads} reads carry a `# authz-scope:` marker, over the ceiling of #{n} " <>
              "(--max-sanctioned): a new sanction is a conscious change to that number"
          ]

        _ ->
          []
      end

    violations =
      dir_violations ++
        Enum.map(scanned.violations, &ReadScope.format_violation/1) ++
        Enum.map(scanned.errors, fn {file, why} -> "#{Path.relative_to_cwd(file)} — #{why}" end) ++
        ceiling ++ direct_violations(scanned, direct)

    %{scanned | violations: violations} |> Map.put(:unscoped, length(scanned.violations))
  end

  defp direct_violations(scanned, direct) do
    judged = for {kind, flag, label} <- @direct, is_integer(direct[flag]), do: {kind, flag, label, direct[flag]}

    calls =
      Enum.flat_map(judged, fn {kind, flag, label, max} ->
        {open, marked} = scanned.direct_calls |> Enum.filter(&(&1.kind == kind)) |> Enum.split_with(&(&1.status == :open))

        over =
          if length(marked) > max do
            [
              "#{length(marked)} #{label} carry a written reason, over the ceiling of #{max} (--#{dash(flag)}): a new one is a " <>
                "conscious change to that number"
            ]
          else
            []
          end

        Enum.map(open, &ReadScope.format_call/1) ++ over
      end)

    stale =
      if judged == [] do
        []
      else
        for m <- scanned.stale_markers do
          "#{Path.relative_to_cwd(m.file)}:#{m.read_line}: this authz-scope marker covers no call any more — remove it"
        end
      end

    calls ++ stale
  end

  defp dash(:writes), do: "max-sanctioned-writes"
  defp dash(:raw), do: "max-sanctioned-raw"
end
