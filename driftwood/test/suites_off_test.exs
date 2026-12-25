defmodule Driftwood.SuitesOffTest do
  @moduledoc """
  Billing switched off for the whole app (`config :samen_core, Samen.Suites`, ADR-059 §4), on the real router and the real rows: the operator's
  console is the same page for page, an organisation is refused its own billing, and the rows stay.
  """
  use Driftwood.DataCase, async: false

  import Phoenix.ConnTest

  alias Driftwood.Repo
  alias Samen.Scopes.Billing

  @endpoint DriftwoodWeb.Endpoint
  @operator Application.compile_env!(:driftwood, :operator_org_id)
  @person "0f000000-0000-4000-8000-0000000000b1"

  setup do
    start_supervised!(DriftwoodWeb.Endpoint)
    roster = Application.get_env(:driftwood, :operator_roster)
    Application.put_env(:driftwood, :operator_roster, %{@person => :operator_admin})
    Driftwood.OperatorSeeds.seed()

    on_exit(fn ->
      Application.delete_env(:samen_core, Samen.Suites)
      if roster, do: Application.put_env(:driftwood, :operator_roster, roster), else: Application.delete_env(:driftwood, :operator_roster)
    end)
  end

  defp off!(ids), do: Application.put_env(:samen_core, Samen.Suites, off: ids)
  defp on!, do: Application.delete_env(:samen_core, Samen.Suites)

  # a page without what differs between two requests for it
  defp page(path) do
    conn = build_conn() |> init_test_session(%{"samen_current_user" => @person}) |> get(path)
    body = html_response(conn, 200)
    Enum.reduce([~r/(name="csrf-token" content|name="_csrf_token" value|data-phx-session|data-phx-static|id|data-phx-id)="[^"]*"/, ~r/phx-[A-Za-z0-9_-]{12,}/], body, &Regex.replace(&1, &2, ""))
  end

  defp console do
    for %{verb: :get, path: "/operator" <> _ = path, metadata: %{phoenix_live_view: _}} <- DriftwoodWeb.Router.__routes__(),
        not String.contains?(path, ":"), not String.contains?(path, "resolve"),
        do: path
  end

  defp actor(org), do: %{id: "u", org_id: org, role: :owner, kind: :tenant, plane: :tenant}

  test "every page of the operator's console is the same, revenue and accounts included" do
    account = Repo.query!("SELECT doo_id::text FROM doo_org WHERE doo_org_id = $1 AND doo_id <> $1 LIMIT 1", [Ecto.UUID.dump!(@operator)]).rows |> hd() |> hd()
    pages = console() ++ ["/operator/accounts/#{account}"]
    for needed <- ~w(/operator/billing /operator/revenue /operator/accounts /operator/desk), do: assert(needed in pages)

    before = Map.new(pages, &{&1, page(&1)})
    # CONTROL: the comparison sees money, and two requests for one page are equal
    assert before["/operator/billing"] =~ ~r/\$[1-9]/
    assert page("/operator/billing") == before["/operator/billing"]

    off!([:billing])
    for path <- pages, do: assert(page(path) == before[path], "#{path} is another page while Billing is off")
  end

  test "RED: an organisation is refused its own billing; CONTROL: it reads it when Billing is on, and the row was never touched" do
    org = Ash.UUID.generate()
    row = Billing.Plan |> Ash.Changeset.for_create(:create, %{org_id: org, name: "Gold"}, authorize?: false) |> Ash.create!(authorize?: false)
    read = fn who -> Ash.read(Billing.Plan, actor: actor(who)) end
    assert {:ok, [%{id: id}]} = read.(org)
    assert id == row.id

    off!([:billing])
    assert {:error, %Ash.Error.Forbidden{}} = read.(org)
    assert {:error, %Ash.Error.Forbidden{}} = row |> Ash.Changeset.for_update(:update, %{name: "Silver"}, actor: actor(org)) |> Ash.update()
    assert {:ok, [_ | _]} = read.(@operator)

    on!()
    assert {:ok, [%{name: "Gold"}]} = read.(org)
  end

  test "RED: a manual entry, which passes no policy, is refused to the organisation; the operator's own goes on" do
    entry = fn who -> Samen.Billing.ManualEntry.delete_invoice(Billing.Invoice, Ash.UUID.generate(), %{actor: actor(who)}) end
    org = Ash.UUID.generate()
    assert entry.(org) == {:error, :not_found}
    off!([:billing])
    assert entry.(org) == {:error, :forbidden}
    assert entry.(@operator) == {:error, :not_found}
  end

  test "a person's record is exported while Billing is off, and the bundle names the suite; CONTROL: on, it names none" do
    org = Ash.UUID.generate()
    customer = Billing.Customer |> Ash.Changeset.for_create(:create, %{org_id: org, billing_name: "Alice Anders"}, authorize?: false) |> Ash.create!(authorize?: false)

    export = fn ->
      {:ok, bundle} = Samen.Dsar.export_subject(customer.id, repo: Repo, plane: :tenant, org_id: org)
      assert inspect(bundle.personal_data) =~ "Alice"
      bundle.records
    end

    assert [%{suite_off: nil}] = export.()
    off!([:billing])
    assert [%{resource: "Samen.Scopes.Billing.Customer", suite_off: :billing}] = export.()
  end

  test "the start says that the operator's own rows are refused when the app names no operator organisation" do
    started = fn -> ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _} = Samen.Schema.Status.checked({:ok, self()}, Repo) end) end
    words = ":billing is off and `config :driftwood, :operator_org_id` is not set"
    on_exit(fn -> Application.put_env(:driftwood, :operator_org_id, @operator) end)

    off!([:billing])
    refute started.() =~ words
    Application.delete_env(:driftwood, :operator_org_id)
    assert started.() =~ words
    on!()
    refute started.() =~ words
  end
end
