defmodule Samen.Schema do
  @moduledoc """
  THE framework schema (ADR-055): one component, `samen`, one version line. Today it holds the kernel tables a
  generated app needs beyond the substrate its own migrations lay (see `Samen.Schema.V01`), and the tables of the suites an app
  lists (`Samen.Schema.V02`: Approvals and Primitives; `Samen.Schema.V03`: Identity; `Samen.Schema.V04`: Billing; `Samen.Schema.V05`:
  Support; `Samen.Schema.V06`: Work, Calendar, Docs, Tags, Locations, Analytics and Views; `Samen.Schema.V07`: Crm, SalesOps, Marketing,
  Outreach and Mailbox; `Samen.Schema.V08`: Automation, Chat and Cms), later kernel tables (`Samen.Schema.V09`), the indexes
  an app with much data needs (`Samen.Schema.V10`), the language of a person and an organization (`Samen.Schema.V12`), the fingerprints a contact is
  found by (`Samen.Schema.V13`), the time zone of a person, an organization and a schedule (`Samen.Schema.V14`), what a person and an operator do with an account (`Samen.Schema.V15`), and the index of the ticket list (`Samen.Schema.V16`). `Samen.Schema.V11` removes the columns of Automation that only release 0.9.0 reads. An app owns one delegate migration per version:

      def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :my_app, repo: MyApp.Repo)

  See `Samen.Schema.Component` for what `up/2` and `down/2` do, and `docs/adr/ADR-055-framework-owned-versioned-schema.md`
  for the decision, the adoption rule and the frozen-step rule.
  """
  use Samen.Schema.Component,
    id: "samen",
    steps: [Samen.Schema.V01, Samen.Schema.V02, Samen.Schema.V03, Samen.Schema.V04, Samen.Schema.V05, Samen.Schema.V06, Samen.Schema.V07, Samen.Schema.V08, Samen.Schema.V09, Samen.Schema.V10, Samen.Schema.V11, Samen.Schema.V12, Samen.Schema.V13, Samen.Schema.V14, Samen.Schema.V15, Samen.Schema.V16]
end
