defmodule DemoWeb.Api.Endpoint do
  @moduledoc """
  The mounted public API entry point (T3.11). This is the plug pipeline a host's
  Phoenix/Plug router forwards `/api/v1` to:

      forward "/api/v1", DemoWeb.Api.Endpoint

  Pipeline order:

    0. `Samen.Api.Help.ErrorHints` — adds `meta._hint` and `links.about` (pointing at `/api/help`) to each error
       of an error response; a response that is not an error is untouched.
    1. `DemoWeb.Api.KeyAuthPlug` — resolve the `Authorization: Bearer <key>` into a
       `%Samen.Scope{}` actor (the two key classes), or set no actor (fail closed).
    2. `Samen.Api.SuiteGate`: a path of a suite that is off answers 404 like a path that does not exist.
    3. `DemoWeb.Api.Router`      — the generated AshJsonApi router over the SAME Ash
       resources. It runs the resources' own policy stack (org-scope + RBAC) and the
       `Samen.Api.PiiResolution` read preparation (the two-plane PII rule).

  The operator-plane masking (vaulted field absent without a grant) is enforced at
  the RECORD level by `Samen.Api.PiiResolution` (it sets forbidden fields to
  `%Ash.ForbiddenField{}`, which the serializer omits) — not by a response rewrite.
  So there is no post-serialization body munging: the field is gone before the JSON
  is ever built. This keeps "absent by omission" a structural property.
  """
  use Plug.Builder

  # First, so it wraps every response the pipeline sends (a key plug's 503 included): API errors point at `/api/help`.
  plug(Samen.Api.Help.ErrorHints, router: DemoWeb.Api.Router)
  plug(DemoWeb.Api.KeyAuthPlug)
  # A path of a suite that is off (`Samen.Suites`) answers 404, like a path that does not exist.
  plug(Samen.Api.SuiteGate, router: DemoWeb.Api.Router)
  # Clamp page[limit] to max_page_size BEFORE AshJsonApi — works around the
  # upstream Ash to_page raw-limit split leaking the keyset look-ahead row.
  # Local mirror of Samen.Web.Api.PageLimitClamp (demo is samen_core-only).
  plug(DemoWeb.Api.PageLimitClamp)
  # A `?filter[...]` the route does not take answers 400 `invalid_filter` instead of the whole list.
  plug(Samen.Api.UnsupportedFilter, router: DemoWeb.Api.Router)
  plug(DemoWeb.Api.Router)
end
