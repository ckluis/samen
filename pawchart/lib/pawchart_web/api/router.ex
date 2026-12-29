defmodule PawChartWeb.Api.Router do
  @moduledoc """
  The public JSON:API router over the clinic's CRM (doc §external-surface; OD-6 AshJsonApi only): companies, people,
  pipeline stages, opportunities and attachments, read-only, under `/api/v1`. And what the clinic says about the app itself
  (`Samen.Scopes.Support.Feedback`), which a program lists and sends.

  It is generated over the same Ash resources the LiveView UI uses, so the same policies run (organization scope, the
  key's declared scopes, the role). Fields are opt-in per resource: the allowlists are the `Samen.Scopes.Crm` mount's
  (`json_api: true` in `Samen.Scopes.Crm`).
  """
  use AshJsonApi.Router,
    domains: [Samen.Scopes.Crm, Samen.Scopes.Support],
    prefix: "/api/v1"
end
