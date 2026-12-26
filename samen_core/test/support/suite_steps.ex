defmodule SamenCore.Support.SuiteSteps do
  @moduledoc """
  The `samen` schema as it is before its first kernel step after the suites (`Samen.Schema.V09`): what version an app needs is here still a
  question of the suites it lists. The tests of those steps ask this component; `Samen.Schema` needs its newest step in every app.
  """
  use Samen.Schema.Component,
    id: "samen",
    steps: [Samen.Schema.V01, Samen.Schema.V02, Samen.Schema.V03, Samen.Schema.V04, Samen.Schema.V05, Samen.Schema.V06, Samen.Schema.V07, Samen.Schema.V08]
end
