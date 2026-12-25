defmodule Samen.BillingAccountLinkTest do
  @moduledoc """
  Which organisation an operator's customer stands for is written and read by `Samen.Billing.Platform` alone, so the place it is stored
  in can change in one place. This reads the sources of the framework and the three hosts.
  """
  use ExUnit.Case, async: true

  # MUTATION_OWNS: samen_core/lib/samen/billing/platform.ex
  alias Samen.Billing.Platform

  @root Path.expand("../..", __DIR__)

  # the files whose code (not a comment) holds the stored name
  defp naming(sources), do: for({file, text} <- sources, text =~ ~r/^[^#\n]*["']tenant_org_id["']/m, do: file)

  test "no other file names the stored link" do
    files = Path.wildcard(Path.join(@root, "{samen_*,demo,driftwood,pawchart}/lib/**/*.ex"))
    assert length(files) > 500
    assert naming(for(file <- files, do: {Path.relative_to(file, @root), File.read!(file)})) == ["samen_core/lib/samen/billing/platform.ex"]
    # POSITIVE CONTROL: a file that reads it by itself is found
    assert naming([{"a.ex", ~s|get_in(row.custom, ["tenant_org_id"])|}, {"b.ex", ~s|# custom["tenant_org_id"]|}]) == ["a.ex"]
  end

  test "what is written is what is read; a customer without the link stands for nobody" do
    assert Platform.tenant_of(Platform.standing_for("11111111-1111-4111-8111-111111111111")) == "11111111-1111-4111-8111-111111111111"
    for customer <- [nil, %{custom: nil}, %{custom: %{}}, %{custom: %{"other" => "x"}}], do: assert(Platform.tenant_of(customer) == nil)
  end

  test "the command that moves platform rows needs both namespaces, and knows its own options only" do
    for args <- [[], ["--operator", "MyApp.Operator"], ["--operator", "MyApp.Operator", "--billing", "MyApp.Billing", "--force"], ["--operator", "A", "--billing", "B", "C"]] do
      assert_raise Mix.Error, ~r/usage: mix samen.billing.platform_rows/, fn -> Mix.Tasks.Samen.Billing.PlatformRows.run(args) end
    end
  end
end
