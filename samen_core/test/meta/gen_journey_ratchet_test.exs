defmodule Samen.Meta.GenJourneyRatchetTest do
  @moduledoc """
  The growth guard of the journey frontier (`samen_core/priv/gen_journey_frontier.exs`): a strand's frontier can only
  move FORWARD. Against the merge base with `origin/main`, no strand may be declared at an earlier step than it was,
  and a strand the merge base declared may not disappear (a finished strand is declared `:complete`). Deleting the
  whole file is allowed once every strand is complete (the probe then requires every step to pass). Modelled on
  `SamenCore.CatalogMeaningRatchetTest`: the same merge-base discovery, and the same behaviour without one (skipped
  locally, a FAILURE under `CI`: a shallow checkout must not switch the guard off).

  The step order is the one `Journey.Steps.order/0` defines; this test keeps no list of its own.
  """
  use ExUnit.Case, async: false

  alias Samen.Lint.KernelSwallow

  @script "samen_core/priv/gen_app_journey.exs"
  @frontier "samen_core/priv/gen_journey_frontier.exs"
  @script_abs Path.expand("../../priv/gen_app_journey.exs", __DIR__)

  setup_all do
    :global.trans({:gen_journey_lib, self()}, fn ->
      unless Code.ensure_loaded?(Module.concat(Journey, :Verdict)) do
        System.put_env("JOURNEY_LIB_ONLY", "1")

        try do
          Code.require_file(@script_abs)
        after
          System.delete_env("JOURNEY_LIB_ONLY")
        end
      end
    end)

    :ok
  end

  defp j(mod, fun, args), do: apply(Module.concat(Journey, mod), fun, args)

  defp root, do: KernelSwallow.repo_root()

  defp git(args), do: System.cmd("git", args, cd: root(), stderr_to_stdout: true)

  defp read_frontier(:head) do
    path = Path.join(root(), @frontier)
    if File.exists?(path), do: {:ok, path |> Code.eval_file() |> elem(0)}, else: :missing
  end

  defp read_frontier({:base, base}) do
    case git(["show", "#{base}:#{@frontier}"]) do
      {src, 0} -> {:ok, src |> Code.eval_string() |> elem(0)}
      _ -> :missing
    end
  end

  defp merge_base do
    case git(["merge-base", "HEAD", "origin/main"]) do
      {base, 0} -> {:ok, String.trim(base)}
      _ -> :no_merge_base
    end
  end

  defp violations(base, head, script_at_base?),
    do: j(:Verdict, :ratchet_files, [base, head, script_at_base?, j(:Steps, :order, [])])

  test "no strand's frontier moves backwards against the merge base, and none the base declared disappears" do
    case merge_base() do
      {:ok, base} ->
        script_at_base? = match?({_, 0}, git(["cat-file", "-e", "#{base}:#{@script}"]))
        found = violations(read_frontier({:base, base}), read_frontier(:head), script_at_base?)
        assert found == [], "the journey frontier is refused against the merge base:\n  " <> Enum.join(found, "\n  ")

      :no_merge_base ->
        # Skipping would turn the guard off exactly where it matters (a shallow CI checkout): fail there.
        if System.get_env("CI") in [nil, ""] do
          :skip
        else
          flunk("no merge base with origin/main in CI: the journey frontier ratchet cannot run (fetch-depth: 0)")
        end
    end
  end

  describe "the ratchet rules (no merge base needed)" do
    @order [tenant: [:t0, :t1, :t2, :t3], crawl: [:c1, :c2]]

    defp ratchet(base, head), do: j(:Verdict, :ratchet, [base, head, @order])

    test "a frontier that moves backwards is refused" do
      assert [text] = ratchet(%{tenant: {:t3, "r"}}, %{tenant: {:t1, "r"}})
      assert text =~ "BACKWARDS"
      assert ratchet(%{tenant: :complete}, %{tenant: {:t3, "r"}}) != []
      assert ratchet(%{crawl: {:c1, "r"}}, %{crawl: {:blocked_by, :t2}}) != []
    end

    test "a frontier that stays or moves forward is accepted" do
      assert ratchet(%{tenant: {:t1, "r"}}, %{tenant: {:t1, "other reason"}}) == []
      assert ratchet(%{tenant: {:t1, "r"}}, %{tenant: {:t3, "r"}}) == []
      assert ratchet(%{tenant: {:t3, "r"}}, %{tenant: :complete}) == []
      assert ratchet(%{crawl: {:blocked_by, :t2}}, %{crawl: {:c1, "r"}}) == []
      assert ratchet(%{crawl: {:blocked_by, :t2}}, %{crawl: {:blocked_by, :t3}}) == []
    end

    test "a strand the base declared that disappears is refused; a new strand is free" do
      assert [text] = ratchet(%{tenant: {:t1, "r"}, crawl: :complete}, %{tenant: {:t1, "r"}})
      assert text =~ "is gone"
      assert ratchet(%{tenant: {:t1, "r"}}, %{tenant: {:t1, "r"}, crawl: {:c1, "r"}}) == []
    end

    test "a base frontier step that is no longer a step cannot be proven forward and is refused" do
      assert ratchet(%{tenant: {:t_gone, "r"}}, %{tenant: {:t3, "r"}}) != []
      assert ratchet(%{tenant: {:t1, "r"}}, %{tenant: {:t_gone, "r"}}) != []
    end

    test "the file: deleted is allowed, absent at base is the adoption, and a file that reappears is refused" do
      head = {:ok, %{tenant: {:t1, "r"}}}
      base = {:ok, %{tenant: {:t1, "r"}}}

      assert violations(base, :missing, true) == []
      assert violations(:missing, head, false) == []
      assert [text] = violations(:missing, head, true)
      assert text =~ "back after it was deleted"
      assert violations(base, head, true) == []
      assert violations({:ok, %{tenant: {:t3, "r"}}}, head, true) != []
    end

    test "the committed frontier's own order is the one the journey runs" do
      assert j(:Steps, :order, []) |> Keyword.keys() == [:tenant, :operator, :crawl, :record, :people]
    end
  end
end
