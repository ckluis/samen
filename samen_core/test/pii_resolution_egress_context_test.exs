defmodule Samen.PiiResolutionEgressContextTest do
  @moduledoc """
  `Samen.Api.PiiResolution` reads the query context `samen_pii_egress`: a read that carries it resolves in egress mode,
  so a vault-routed field stays masked on EVERY plane, a tenant key over its own organization included. The context is
  Ash's, set by code that builds the query; a request cannot set it.
  """
  use ExUnit.Case, async: false

  alias Samen.Api.PiiResolution
  alias Samen.Masked
  alias SamenCore.Support.RevealDomain.RevealPerson

  @resource RevealPerson
  @field :emails

  defmodule Vault do
    @moduledoc false
    def reveal(%Samen.Masked{token: t}, _repo, _opts \\ []), do: {:ok, "plain-" <> to_string(t)}

    def prefetch_rows(tokens, _repo) do
      Map.new(tokens, fn t ->
        {t, %Samen.Vault.VaultRow{token: t, subject_id: "33333333-3333-3333-3333-333333333333", vault_name: "pii_email", field_name: "emails"}}
      end)
    end
  end

  defp rec, do: struct(@resource, %{id: "33333333-3333-3333-3333-333333333333", emails: Masked.new("vt_ctx", @field)})

  defp run(context) do
    query =
      @resource
      |> Ash.Query.new()
      |> Ash.Query.set_context(context)
      |> PiiResolution.prepare([vault: Vault, repo: :stub_repo], %{actor: %{plane: :tenant}})

    [hook] = query.after_action
    {:ok, [resolved]} = hook.(query, [rec()])
    Map.fetch!(resolved, @field)
  end

  test "RED: a read with samen_pii_egress keeps a tenant key's PII masked; CONTROL: without it the tenant read is clear" do
    assert %Masked{} = run(%{samen_pii_egress: true})
    assert run(%{}) == "plain-vt_ctx"
  end

  test "RED: only a literal true counts (a truthy value is not the egress context)" do
    assert run(%{samen_pii_egress: "yes"}) == "plain-vt_ctx"
    assert run(%{samen_pii_egress: false}) == "plain-vt_ctx"
  end
end
