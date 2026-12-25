defmodule Samen.Scope.ApiKeyReachTest do
  @moduledoc """
  `Samen.Scope.ApiKeyReach`: which API keys somebody has to look at after a suite the app had twice became one. The app here had Identity
  in `Driftwood.Operator` and publishes it, so `operator` opens the people of an organisation; Billing was in `PawChart.Billing` and
  `PawChart.Operator`, and publishes nothing.
  """
  # MUTATION_OWNS: samen_core/lib/samen/scope/api_key_reach.ex
  use ExUnit.Case, async: false

  alias Samen.Schema.{SuiteMove, V03}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scope.ApiKeyReach
  alias SamenCore.Support.MovedSuites
  alias SamenCore.TestRepo

  @org "11111111-1111-4111-8111-111111111111"

  setup_all do
    Scratch.start_all!("reach")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    dynamic = TestRepo.get_dynamic_repo()
    on_exit(fn -> TestRepo.put_dynamic_repo(dynamic) end)
    TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))
    MovedSuites.run!([MovedSuites.Identity, MovedSuites.Billing])
    for sql <- V03.create_sql(:identity), do: Scratch.Repo.query!(SuiteMove.render(sql, MovedSuites.Identity.__samen_suite__().prefixes))
    :ok
  end

  defp key!(scopes, more \\ %{}) do
    row = Map.merge(%{revoked_at: nil, expires_at: nil}, more)

    %{rows: [[id]]} =
      Scratch.Repo.query!(
        "INSERT INTO dok_api_key (dok_org_id, dok_plane, dok_scopes, dok_token_digest, dok_revoked_at, dok_expires_at, dok_inserted_at, dok_updated_at) VALUES ($1::text::uuid, 'tenant', $2, $3, $4, $5, now(), now()) RETURNING dok_id::text",
        [@org, scopes, "digest-#{System.unique_integer([:positive])}", row.revoked_at, row.expires_at]
      )

    id
  end

  defp listed, do: Map.new(ApiKeyReach.list(), &{&1.id, &1.scopes})

  test "a key with the name of the second former domain is listed with what it opens still, one that opens nothing too; CONTROL: `all` is not" do
    operator = key!(%{"operator" => ["read"], "all" => ["read"]})
    one = key!(%{"operator.user" => ["read", "write"]})
    billing = key!(%{"billing" => ["read"]})
    gone = key!(%{"operator.ticket" => ["read"]})
    everything = key!(%{"all" => ["read", "write"]})

    listed = listed()
    assert [%{name: "all", reaches: ["all"], former: nil}, %{name: "operator", actions: ["read"], former: PawChart.Operator} = scope] = listed[operator]
    assert scope.reaches == ["operator.membership", "operator.org", "operator.user"]
    assert [%{name: "operator.user", reaches: ["operator.user"]}] = listed[one]
    assert [%{name: "billing", reaches: [], former: nil}] = listed[billing]
    assert [%{name: "operator.ticket", reaches: []}] = listed[gone]
    refute Map.has_key?(listed, everything)
    assert map_size(listed) == 4
  end

  test "an app that had each suite once has no key to look at because of the name; CONTROL: one that opens nothing is listed" do
    MovedSuites.run!([MovedSuites.Identity])
    key!(%{"operator" => ["read"]})
    unknown = key!(%{"billing" => ["read"]})
    assert Map.keys(listed()) == [unknown]
  end

  test "a revoked key and an expired one are not listed; CONTROL: one that expires later is" do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    key!(%{"billing" => ["read"]}, %{revoked_at: now})
    key!(%{"billing" => ["read"]}, %{expires_at: DateTime.add(now, -60)})
    later = key!(%{"billing" => ["read"]}, %{expires_at: DateTime.add(now, 3600)})
    assert Map.keys(listed()) == [later]
  end

  test "the lines name the key by its id and organisation, never its digest, and the command changes no row" do
    id = key!(%{"operator.user" => ["read"], "billing" => ["write"]})
    rows = fn -> Scratch.Repo.query!("SELECT to_jsonb(k) FROM dok_api_key k").rows end
    before = rows.()
    parent = self()
    assert :ok = ApiKeyReach.command(Scratch.Repo, &send(parent, {:line, &1}))

    text = lines([]) |> Enum.join("\n")
    assert text =~ "key #{id} of organisation #{@org} (tenant):"
    assert text =~ "billing [write] opens nothing"
    assert text =~ "operator.user [read] opens operator.user (the resources that moved out of PawChart.Operator are not under this name)"
    refute text =~ "digest-"
    assert rows.() == before

    Scratch.Repo.query!("DELETE FROM dok_api_key")
    assert ApiKeyReach.format(ApiKeyReach.list()) == ["Every live API key names what this app publishes. Nothing to do."]
  end

  defp lines(seen) do
    receive do
      {:line, line} -> lines([line | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end
end
