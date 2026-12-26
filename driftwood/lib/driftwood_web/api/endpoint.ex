defmodule DriftwoodWeb.Api.Endpoint do
  @moduledoc """
  F1 (Gate-5 carry) — the mounted public API entry point over the freight vertical. This
  is the plug pipeline the host router forwards `/api/v1` to:

      forward "/api/v1", DriftwoodWeb.Api.Endpoint

  Pipeline order:

    0. `Samen.Api.Help.ErrorHints` — adds `meta._hint` and `links.about` (pointing at `/api/help`) to each error
       of an error response; a response that is not an error is untouched.
    1. `DriftwoodWeb.Api.KeyAuthPlug` — resolve the `Authorization: Bearer <key>` into a
       plane-bearing actor (the two key classes), or set no actor (fail closed).
    2. `Samen.Api.SuiteGate`: a path of a suite that is off answers 404 like a path that does not exist.
    3. `DriftwoodWeb.Api.Router`      — the generated AshJsonApi router over the SAME Ash
       resources. It runs the resources' own policy stack (OrgScope + RBAC) and the
       `Samen.Api.PiiResolution` read preparation (the two-plane PII rule).

  The operator-plane masking (vaulted CDL absent without a grant) is enforced at the
  RECORD level by `Samen.Api.PiiResolution` (it sets forbidden fields to
  `%Ash.ForbiddenField{}`, which the serializer omits) — not by a response rewrite. The
  field is gone before the JSON is ever built ("absent by omission" is structural).
  """
  use Plug.Builder

  # First, so it wraps every response the pipeline sends (a key plug's 503 included): API errors point at `/api/help`.
  plug(Samen.Api.Help.ErrorHints, router: DriftwoodWeb.Api.Router)
  plug(DriftwoodWeb.Api.KeyAuthPlug)
  # A path of a suite that is off (`Samen.Suites`) answers 404, like a path that does not exist.
  plug(Samen.Api.SuiteGate, router: DriftwoodWeb.Api.Router)
  # Clamp page[limit] to max_page_size BEFORE AshJsonApi — works around the
  # upstream Ash to_page raw-limit split leaking the keyset look-ahead row
  # (see Samen.Web.Api.PageLimitClamp).
  plug(Samen.Web.Api.PageLimitClamp)
  # A `?filter[...]` the route does not take answers 400 `invalid_filter` instead of the whole list.
  plug(Samen.Api.UnsupportedFilter, router: DriftwoodWeb.Api.Router)
  plug(DriftwoodWeb.Api.Router)
end
