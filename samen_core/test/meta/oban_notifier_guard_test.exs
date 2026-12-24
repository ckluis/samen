defmodule Samen.TestObanNotifierGuardTest do
  @moduledoc """
  No test starts an Oban instance on `Oban.Notifiers.PG`.

  `Oban.Notifiers.PG.init/1` calls `:pg.start_link(Oban.Notifiers.PG)`: ONE scope process, registered under that name
  for the whole VM and LINKED to the notifier that started it (`deps/oban/lib/oban/notifiers/pg.ex`, `init/1`). Every
  later instance joins that scope (`start_link` answers `already_started`, `:pg.join` is a call to the name). When
  the instance that owns the link stops, the scope dies with it: an instance still running is left with no scope
  (its `notify/3` reaches nobody), and an instance that is starting in that instant makes its `:pg.join` call to a
  scope that has just exited, so its Oban start fails with `no process: the process is not alive or there's no
  process currently associated with the given name` — the one failure seen in `Samen.Jobs.BootRunTest` (its second
  `start_oban/1` follows a `stop_supervised!/1` of the instance that had started the scope) under machine load.

  `Oban.Notifiers.Isolated` keeps everything inside the instance (no global name, no link to another instance) and
  relays insert events in-process, which is all these tests need (the Postgres notifier's NOTIFY arrives only on
  COMMIT, which a sandbox never does).

  Scanned: every `.ex`/`.exs` under `<app>/test/` of every project and `spikes/*/test`. Production is not scanned: an
  application's own Oban config is the host's to choose (see the finding in the commit that added this guard).
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)
  @apps ~w(samen_core samen_web demo driftwood pawchart samen_stripe samen_postmark samen_ses samen_resend samen_anthropic samen_kms_aws)

  # the module named anywhere in code (a bare module, a `{mod, opts}` tuple, an alias): not in a comment line.
  @pg ~r/\bNotifiers\.PG\b/
  # this file spells it in its own positive control
  @self "samen_core/test/meta/oban_notifier_guard_test.exs"

  @doc false
  def pg_notifier?(source) when is_binary(source) do
    source
    |> String.split("\n")
    |> Enum.reject(&(&1 |> String.trim_leading() |> String.starts_with?("#")))
    |> Enum.join("\n")
    |> then(&Regex.match?(@pg, &1))
  end

  defp scan do
    results = for app <- @apps, do: Samen.SourceScan.files_checked(Path.join([@root, app, "test"]), ~w(.ex .exs))

    spike_results =
      for dir <- Samen.SourceScan.dirs(@root, "spikes/*/test"), do: Samen.SourceScan.files_checked(dir, ~w(.ex .exs))

    walked = results ++ spike_results

    files =
      walked |> Enum.flat_map(&elem(&1, 0)) |> Enum.map(&Path.relative_to(&1, @root)) |> Enum.uniq() |> Enum.sort()

    {files, Enum.flat_map(walked, &elem(&1, 1))}
  end

  test "no test starts an Oban instance on the VM-wide PG notifier" do
    {files, _} = scan()

    offenders =
      for rel <- files,
          rel != @self,
          pg_notifier?(Samen.SourceScan.read!(Path.join(@root, rel))),
          do: rel

    assert offenders == [],
           "`Oban.Notifiers.PG` in:\n  " <>
             Enum.join(offenders, "\n  ") <>
             "\nits `:pg` scope is one VM-wide name linked to the first instance's notifier: stopping that " <>
             "instance kills it under the others. Use `notifier: Oban.Notifiers.Isolated`."
  end

  test "positive control: the detector flags the module in every spelling and ignores comments" do
    assert pg_notifier?("notifier: Oban.Notifiers.PG,\n")
    assert pg_notifier?("notifier: {Oban.Notifiers.PG, namespace: :x}")
    assert pg_notifier?("alias Oban.Notifiers.PG\n")
    assert pg_notifier?("    Oban.Notifiers.PG\n")
    refute pg_notifier?("notifier: Oban.Notifiers.Isolated,\n")
    refute pg_notifier?("notifier: Oban.Notifiers.Postgres,\n")
    refute pg_notifier?("# notifier: Oban.Notifiers.PG in a comment\n")
  end

  test "the scan saw the whole tree and is not vacuous" do
    {files, errors} = scan()
    assert errors == []

    using_isolated =
      Enum.count(files, &String.contains?(Samen.SourceScan.read!(Path.join(@root, &1)), "Oban.Notifiers.Isolated"))

    assert using_isolated >= 3,
           "only #{using_isolated} test files name Oban.Notifiers.Isolated: the scan globs drifted"

    assert Enum.any?(files, &String.starts_with?(&1, "samen_web/test/"))
  end
end
