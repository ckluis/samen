defmodule SamenCore.Support.AutomationDrain do
  @moduledoc "Runs the jobs of the automation queues: the dispatch of events (`:automation`) and the steps of runs (`:automation_steps`, `:automation_emails`)."

  @doc "One pass over the jobs that are there now. A job that this pass puts in a queue is left for the next one."
  def once do
    Oban.drain_queue(queue: :automation_steps)
    Oban.drain_queue(queue: :automation_emails)
    Oban.drain_queue(queue: :automation)
  end

  @doc "Until the queues are empty. Answers what became of the jobs, as `Oban.drain_queue/1` does."
  def all do
    [first | rest] = for queue <- [:automation, :automation_steps, :automation_emails], do: Oban.drain_queue(queue: queue, with_recursion: true)
    ran = Enum.reduce(rest, first, &Map.merge(&2, &1, fn _outcome, a, b -> a + b end))
    if ran |> Map.values() |> Enum.sum() > 0, do: Map.merge(ran, all(), fn _outcome, a, b -> a + b end), else: ran
  end

  @doc """
  As `all/0`, and then the jobs of the steps that asked to look again within some seconds. Postgres gives the jobs of one pass in no
  fixed order, so the job of an event may run before the job of the step it came in: it snoozes, and only a later look counts.
  """
  def all_and_snoozed do
    all()
    Oban.drain_queue(queue: :automation_steps, with_scheduled: DateTime.add(DateTime.utc_now(), 10))
    all()
  end
end
