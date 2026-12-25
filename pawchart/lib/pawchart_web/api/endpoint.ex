defmodule PawChartWeb.Api.Endpoint do
  @moduledoc """
  The public API pipeline the host router forwards `/api/v1` to:

    0. `Samen.Api.Help.ErrorHints`: each error of an error response points at `/api/help`; a success is untouched.
    1. `PawChartWeb.Api.KeyAuthPlug`: the bearer key becomes a plane-bearing actor, or no actor (fail closed).
    2. `Samen.Api.SuiteGate`: a path of a suite that is off answers 404 like a path that does not exist.
    3. `Samen.Web.Api.PageLimitClamp`: `page[limit]` never exceeds the read's `max_page_size`.
    4. `Samen.Api.UnsupportedFilter`: a `?filter[...]` the route does not take answers 400 `invalid_filter`.
    5. `PawChartWeb.Api.Router`: the generated JSON:API router over the CRM.
  """
  use Plug.Builder

  # First, so it wraps every response the pipeline sends (a key plug's 503 included).
  plug(Samen.Api.Help.ErrorHints, router: PawChartWeb.Api.Router)
  plug(PawChartWeb.Api.KeyAuthPlug)
  # A path of a suite that is off (`Samen.Suites`) answers 404, like a path that does not exist.
  plug(Samen.Api.SuiteGate, router: PawChartWeb.Api.Router)
  plug(Samen.Web.Api.PageLimitClamp)
  plug(Samen.Api.UnsupportedFilter, router: PawChartWeb.Api.Router)
  plug(PawChartWeb.Api.Router)
end
