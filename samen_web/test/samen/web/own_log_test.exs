defmodule Samen.Web.OwnLogTest do
  @moduledoc """
  `Samen.WebTest.OwnLog` captures only the calling process's log lines. It exists because `ExUnit.CaptureLog` captures
  the whole node, so a "this logged nothing" assertion in one async test failed on another test's log
  (`KitStatesTest` "host_nav_extra" vs the metrics controller test's `read=metrics_scrape`).
  """
  use ExUnit.Case, async: true

  require Logger

  alias Samen.WebTest.OwnLog

  test "a line logged by ANOTHER process while the capture runs is not in it; the caller's own line is" do
    parent = self()

    {:ok, other} =
      Task.start_link(fn ->
        receive do
          :go ->
            Logger.error("foreign-process-line read=metrics_scrape")
            send(parent, :foreign_logged)
        end
      end)

    {_result, log} =
      OwnLog.capture(fn ->
        send(other, :go)
        wait_for(:foreign_logged)
        Logger.error("own-line read=host_nav_extra")
      end)

    assert log =~ "own-line"
    refute log =~ "foreign-process-line"

    # ANTI-TAUTOLOGY: the node-wide capture the old assertion used DOES see the foreign line
    {:ok, other2} =
      Task.start_link(fn ->
        receive do
          :go ->
            Logger.error("foreign-process-line-2")
            send(parent, :foreign_logged_2)
        end
      end)

    global =
      ExUnit.CaptureLog.capture_log(fn ->
        send(other2, :go)
        wait_for(:foreign_logged_2)
      end)

    assert global =~ "foreign-process-line-2"
  end

  # Wait for the event itself (the foreign process has logged), not for a wall-clock window: under load the process can
  # be scheduled late, and a bound shorter than that turned "not yet" into a failure. ExUnit's test timeout still bounds it.
  defp wait_for(message) do
    receive do
      ^message -> :ok
    end
  end

  # A `:logger` handler that comes or goes while another test is inside `capture_log/1` can empty that test's capture.
  # Other modules start and end captures of their own meanwhile, so only the handlers of `OwnLog` are looked at.
  defp own_handler_ids, do: for(%{id: id, module: OwnLog.Handler} <- :logger.get_handler_config(), do: id)

  defp capturing?, do: Enum.any?(Process.get_keys(), &match?({OwnLog, _}, &1))

  test "returns the function's result, uses the one handler of the run, and leaves nothing behind" do
    assert own_handler_ids() == [:samen_own_log]

    {{result, ids, inside}, log} =
      OwnLog.capture(fn ->
        Logger.error("inside")
        {42, own_handler_ids(), capturing?()}
      end)

    assert result == 42
    assert ids == [:samen_own_log], "a capture adds no handler"
    # the capture was on while the function ran (anti-tautology) and is off afterwards
    assert inside
    assert log =~ "inside"
    refute capturing?()
    assert own_handler_ids() == [:samen_own_log]
  end

  test "leaves nothing behind when the function raises" do
    assert_raise RuntimeError, "boom", fn ->
      OwnLog.capture(fn ->
        send(self(), {:inside, capturing?()})
        raise "boom"
      end)
    end

    assert_received {:inside, true}
    refute capturing?()
    assert own_handler_ids() == [:samen_own_log]
  end

  test "a capture inside a capture gives the outer one its lines back" do
    {inner, outer} =
      OwnLog.capture(fn ->
        {_, inner} = OwnLog.capture(fn -> Logger.error("inner line") end)
        Logger.error("outer line")
        inner
      end)

    assert inner =~ "inner line"
    assert outer =~ "outer line"
    refute outer =~ "inner line"
  end
end
