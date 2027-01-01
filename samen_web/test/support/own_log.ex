defmodule Samen.WebTest.OwnLog do
  @moduledoc """
  Capture the log lines emitted BY THE CALLING PROCESS ONLY.

  `ExUnit.CaptureLog.capture_log/1` captures every log line the node emits while it runs, so in an `async: true`
  suite a line from another test's process (a different test module running at the same time) leaks into the capture:
  an assertion that "this call logged nothing" then fails intermittently on someone else's log. Logger stamps each
  event in the emitting process, and the handler here keeps only the events of a process that is capturing.

  The handler is installed ONCE for the run (`install/0`, called by `test_helper.exs`), never per capture: adding or removing
  a `:logger` handler while another test is inside `capture_log/1` can lose that test's lines (its capture came back empty).

      {result, log} = Samen.WebTest.OwnLog.capture(fn -> render_component(...) end)

  Only valid for code that logs from the calling process itself (a function call, `render_component/2`); a log
  emitted from a process the code spawns is not seen. Use `capture_log` for that.
  """

  @key {__MODULE__, :collector}

  @doc "Install the handler for the whole run, before any test starts."
  @spec install() :: :ok
  def install, do: :ok = :logger.add_handler(:samen_own_log, __MODULE__.Handler, %{level: :all, config: %{key: @key}})

  @doc "Run `fun`; return `{result, log}` where `log` holds only the lines logged by the calling process."
  @spec capture((-> result)) :: {result, String.t()} when result: term()
  def capture(fun) when is_function(fun, 0) do
    ref = make_ref()
    me = self()
    collector = spawn_link(fn -> collect(me, ref, []) end)
    previous = Process.put(@key, collector)

    try do
      fun.()
    else
      result -> {result, flush(collector, ref)}
    after
      if previous, do: Process.put(@key, previous), else: Process.delete(@key)
    end
  end

  defp flush(collector, ref) do
    send(collector, {:flush, ref})

    receive do
      {^ref, lines} -> lines |> Enum.reverse() |> Enum.join("\n")
    after
      5_000 -> raise "OwnLog collector did not answer"
    end
  end

  defp collect(owner, ref, acc) do
    receive do
      {:line, line} -> collect(owner, ref, [line | acc])
      {:flush, ^ref} -> send(owner, {ref, acc})
    end
  end

  defmodule Handler do
    @moduledoc false

    # `:logger` handler callback: runs in the EMITTING process, so its dictionary says whether it is capturing.
    def log(event, %{config: %{key: key}}) do
      if collector = Process.get(key), do: send(collector, {:line, format(event)})
      :ok
    end

    defp format(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
    defp format(%{msg: {:report, report}}), do: inspect(report)

    defp format(%{msg: {format, args}}) do
      format |> :io_lib.format(args) |> IO.chardata_to_string()
    end
  end
end
