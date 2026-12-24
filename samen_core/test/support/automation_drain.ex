defmodule SamenCore.Support.AutomationDrain do
  @moduledoc "Runs the jobs of the automation queues: the dispatch of events (`:automation`) and the steps of runs (`:automation_steps`)."

  @doc "One pass over the jobs that are there now. A job that this pass puts in a queue is left for the next one."
  def once do
    Oban.drain_queue(queue: :automation_steps)
    Oban.drain_queue(queue: :automation)
  end

  @doc "Until both queues are empty. Answers what became of the jobs, as `Oban.drain_queue/1` does."
  def all do
    [dispatched, stepped] = for queue <- [:automation, :automation_steps], do: Oban.drain_queue(queue: queue, with_recursion: true)
    ran = Map.merge(dispatched, stepped, fn _outcome, a, b -> a + b end)
    if ran |> Map.values() |> Enum.sum() > 0, do: Map.merge(ran, all(), fn _outcome, a, b -> a + b end), else: ran
  end
end
