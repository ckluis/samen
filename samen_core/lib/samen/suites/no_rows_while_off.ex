defmodule Samen.Suites.NoRowsWhileOff do
  @moduledoc false
  # A scan of AshOban and the jobs it enqueued find no row while the suite of the resource is off (`Samen.Suites`): a job that waits in
  # the queue ends as one whose row is no longer due. It does not fail, so it is not tried again and `on_error` does not run. The rows stay
  # as they are, and the scan finds them when the suite is on again. `Samen.Transformers.SuiteRules` adds it to a resource with scans.
  use Ash.Resource.Preparation

  @impl true
  def prepare(query, _opts, _context) do
    if scan?(query) and not Samen.Suites.on?(query.resource), do: Ash.Query.do_filter(query, false), else: query
  end

  defp scan?(%{context: %{private: %{ash_oban?: true}}}), do: true
  defp scan?(_query), do: false
end
