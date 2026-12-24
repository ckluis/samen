defmodule Demo.OperatorFieldsApiTest do
  @moduledoc """
  The operator's fields of `Demo.Crm.Contact` (`config/config.exs`) in the API: `club` and `passport` are declared `api: true`,
  `discount` is not. The first two are in the payload, the help, the MCP tools and the webhooks; the third is in none of them.
  `passport` is vaulted, and each of these surfaces has its three masking proofs.
  """
  use Demo.ApiCase, async: false
  use Samen.MaskingCase
  import Samen.VaultTokenAssert

  alias Demo.Crm.Contact
  alias Samen.AI.Mcp.Call

  @router DemoWeb.Api.Router
  @passport "NW-CANARY-88231"
  @served ["x_club", "x_passport"]

  setup do
    org = mk_org("OperatorFields")
    attrs = %{display_name: "Op", org_id: org.id, x_club: :gold, x_passport: @passport, x_discount: "12.5"}
    contact = Contact |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(authorize?: false)
    %{org: org, contact: contact}
  end

  defp key(org, plane), do: org.id |> mk_api_key(plane: plane, scopes: %{"crm" => ["read"]}) |> elem(0)
  defp actor(raw), do: api_get("/orgs", raw).private.samen_api_actor

  defp attributes(raw) do
    conn = api_get("/contacts", raw)
    assert %{"data" => [%{"attributes" => attributes}]} = json(conn)
    {attributes, conn.resp_body}
  end

  # the fields `/api/help/contact` describes, by name
  defp help(raw) do
    conn = :get |> Plug.Test.conn("/api/help/contact") |> put_req_header("authorization", "Bearer " <> raw)
    conn = DemoWeb.Router.call(conn, DemoWeb.Router.init([]))
    assert conn.status == 200
    %{"fields" => fields} = json(conn)
    Map.new(fields, &{&1["name"], &1})
  end

  defp webhook(contact), do: Samen.Webhook.Payload.build("contact.created", Contact, Ash.get!(Contact, contact.id, authorize?: false))

  test "the control: the record holds all three", %{contact: contact} do
    assert %{x_club: :gold, x_passport: %Samen.Masked{}, x_discount: %Decimal{}} = Ash.get!(Contact, contact.id, authorize?: false)
  end

  describe "a field declared `api: true` is served and every other one is not" do
    test "in the payload", %{org: org} do
      {attributes, _} = org |> key(:tenant) |> attributes()
      assert attributes["x_club"] == "gold"
      assert for("x_" <> _ = name <- Map.keys(attributes), do: name) == @served
    end

    test "in the help, with the declared label", %{org: org} do
      fields = org |> key(:tenant) |> help()
      assert for("x_" <> _ = name <- Map.keys(fields), do: name) == @served
      assert %{"label" => "Club card", "allowed_values" => ["gold", "silver"], "pii" => false, "required" => true} = fields["x_club"]
      assert %{"label" => "Passport number", "pii" => true, "delivery" => "clear", "required" => false} = fields["x_passport"]
    end

    test "in the contract", %{} do
      %{"resources" => resources} = [Demo.Crm] |> Samen.ApiContract.snapshot() |> Jason.encode!() |> Jason.decode!()
      %{"fields" => fields} = Enum.find(resources, &(&1["type"] == "contact"))
      assert for(%{"name" => "x_" <> _ = name, "required" => required} <- fields, do: {name, required}) == [{"x_club", true}, {"x_passport", false}]
    end

    test "in the OpenAPI document" do
      %{"components" => %{"schemas" => %{"contact" => contact}}} = Samen.Api.OpenApi.contract(@router)
      fields = contact["properties"]["attributes"]["properties"]
      assert for("x_" <> _ = name <- Map.keys(fields), do: name) == @served
      assert %{"x-samen-pii" => true, "x-samen-delivery" => "masked"} = fields["x_passport"]
    end

    test "in the MCP tools", %{org: org} do
      assert {:ok, %{"data" => [row]}} = org |> key(:tenant) |> actor() |> Call.run(@router, "contact_index", %{})
      assert for("x_" <> _ = name <- Map.keys(row), do: name) == @served
      assert row["x_club"] == "gold"
    end

    test "in a webhook", %{contact: contact} do
      assert for("x_" <> _ = name <- Map.keys(webhook(contact)["data"]), do: name) == @served
    end

    test "a list does not sort by a field that is not served; the control sorts by one that is", %{org: org} do
      raw = key(org, :tenant)
      assert api_get("/contacts?sort=x_club", raw).status == 200
      assert api_get("/contacts?sort=x_discount", raw).status == 400
      assert api_get("/contacts?sort=x_passport", raw).status == 400
    end
  end

  describe "masking of the vaulted field" do
    test "green: a tenant's key reads it in clear in the payload", %{org: org} do
      {attributes, body} = org |> key(:tenant) |> attributes()
      assert_plane_clear!(attributes["x_passport"], @passport)
      refute_vault_token(body)
    end

    test "red: an operator's key without a grant gets no such field, and a tool and a webhook carry the mask", %{org: org, contact: contact} do
      {attributes, body} = org |> key(:operator) |> attributes()
      assert attributes["x_club"] == "gold"
      refute Map.has_key?(attributes, "x_passport")
      refute body =~ @passport
      refute_vault_token(body)

      for plane <- [:tenant, :operator] do
        assert {:ok, %{"data" => [row]} = result} = org |> key(plane) |> actor() |> Call.run(@router, "contact_index", %{})
        assert row["x_passport"] == mask()
        assert_masked_dom!(Jason.encode!(result), [@passport])
      end

      assert webhook(contact)["data"]["x_passport"] == mask()
      assert_masked_dom!(Jason.encode!(webhook(contact)), [@passport])
    end

    test "sabotage twin: the plane decides, and a leaked value is detected", %{org: org} do
      {_, clear} = org |> key(:tenant) |> attributes()
      {_, masked} = org |> key(:operator) |> attributes()
      assert_leak_detected!(clear, @passport)
      refute masked =~ @passport
    end
  end
end
