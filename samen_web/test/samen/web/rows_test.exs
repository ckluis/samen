defmodule Samen.Web.RowsTest do
  @moduledoc """
  Whose rows a page works on, for the second lock of the database (ADR-066): the organization it resolved to, and every
  organization only on the console of the operator.
  """
  use ExUnit.Case, async: true

  alias Samen.RowSecurity
  alias Samen.Web.{Mount, Rows}

  # a suite that runs with the lock on (SAMEN_ROW_SECURITY=1) keeps the names of a test process apart
  @moduletag skip: System.get_env("SAMEN_ROW_SECURITY") == "1"

  @org "0b7c2f4e-6d1a-4c1e-9a53-2f1f0f6f7a10"

  test "a page of an organization names that organization, and one without any names none" do
    page = struct(Mount, scope_kind: :tenant)

    assert Rows.of_mount(page) == :ok
    assert RowSecurity.rows() == :none
    assert Rows.of_org(@org, page) == @org
    assert RowSecurity.rows() == {:org, @org}
    assert Rows.of_org(nil, page) == nil
    assert RowSecurity.rows() == :none
  end

  test "the console of the operator works across organizations, and keeps that when it looks at one" do
    for kind <- [:operator, :aggregate] do
      assert Rows.of_mount(struct(Mount, scope_kind: kind)) == :ok
      assert {:across, _why} = RowSecurity.rows()
      assert Rows.of_org(@org, struct(Mount, scope_kind: kind)) == @org
      assert {:across, _why} = RowSecurity.rows()
    end
  end
end
