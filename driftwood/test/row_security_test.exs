defmodule Driftwood.RowSecurityTest do
  @moduledoc """
  The second lock (ADR-066) on every table of this app with an organization column, with the app's own limits left out:
  the organization that is named gets its rows, and no other gets one. The app has the switch off, so the policies are put on
  for this proof and taken off with it.
  """
  use Driftwood.DataCase, async: false

  alias Samen.RowSecurity.Proof

  test "for each covered table the database gives an organization its own rows and none of another" do
    assert Proof.failures(Driftwood.Repo, install: true) == []
  end

  test "the covered tables are those of the suites and of the app" do
    tables = Proof.tables(Driftwood.Repo)
    assert length(tables) >= 70
    assert Enum.any?(tables, &String.ends_with?(&1, "_membership"))
  end
end
