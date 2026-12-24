defmodule Demo.ApiVaultSortFilterTest do
  @moduledoc """
  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or
  filter keys.

  Every case runs on the tenant plane and on the operator plane without a reveal grant. A request that names a
  vault-routed field as a sort key answers 400 `invalid_sort` (`source.parameter` = `sort`), a request that names one
  as a filter key never acts on it, and the pagination links of an accepted sort carry no vault token under either
  cursor format. The positive controls prove the refusals are about the field, not about a broken route: a clear
  field sorts in the right order and pages.
  """
  use Demo.ApiCase, async: false
  use Samen.MaskingCase

  @planes [:tenant, :operator]
  @vault_sorts ["dob", "-dob", "full_name", "emails", "display_name,dob"]

  setup do
    org = mk_org("VaultSortFilterOrg")

    for {name, day} <- [{"Delta", 4}, {"Alpha", 1}, {"Charlie", 3}, {"Echo", 5}, {"Bravo", 2}] do
      mk_contact(org.id, %{
        display_name: name,
        dob: Date.new!(1990, 1, day),
        full_name: %{first: "First#{day}", last: "Last#{day}"},
        emails: ["person#{day}@example.com"]
      })
    end

    keys = for plane <- @planes, into: %{}, do: {plane, elem(mk_api_key(org.id, plane: plane), 0)}
    {:ok, org: org, keys: keys}
  end

  defp errors(conn), do: json(conn)["errors"]

  for plane <- @planes, sort <- @vault_sorts do
    test "a vault-routed field is refused as a sort key with invalid_sort: sort=#{sort} on the #{plane} plane",
         %{keys: keys} do
      conn = api_get("/contacts?page[limit]=2&sort=#{unquote(sort)}", keys[unquote(plane)])

      assert conn.status == 400, "answered #{conn.status}: #{String.slice(conn.resp_body, 0, 300)}"
      body = json(conn)
      assert [error] = body["errors"]
      assert error["code"] == "invalid_sort"
      assert error["source"]["parameter"] == "sort"
      refute Map.has_key?(body, "links")
      Samen.VaultTokenAssert.refute_vault_token(conn.resp_body)
    end
  end

  test "a request that sorts by a vault-routed contact field answers 400 invalid_sort with the Samen shape", %{keys: keys} do
    conn = api_get("/contacts?page[limit]=2&sort=dob", keys[:tenant])
    assert conn.status == 400
    assert [%{"code" => "invalid_sort", "title" => "InvalidSort", "source" => %{"parameter" => "sort"}} = error] = errors(conn)
    {_code, _title, detail, _parameter} = Samen.Api.QueryErrors.shape(Ash.Error.Query.UnsortableField)
    assert error["detail"] == detail
  end

  for plane <- @planes do
    test "a vault-routed user field is refused as a sort key on the #{plane} plane", %{keys: keys} do
      conn = api_get("/users?sort=full_name", keys[unquote(plane)])
      assert conn.status == 400
      assert [%{"code" => "invalid_sort"}] = errors(conn)
    end

    test "a vault-routed field never acts as a filter key on users on the #{plane} plane", %{keys: keys} do
      baseline = api_get("/users", keys[unquote(plane)])
      assert baseline.status == 200

      conn = api_get("/users?filter[full_name][is_nil]=true", keys[unquote(plane)])
      assert_filter_refused(conn)
    end

    test "a vault-routed field reached through a relationship never acts as a filter key on the #{plane} plane",
         %{keys: keys} do
      baseline = api_get("/memberships", keys[unquote(plane)])
      assert baseline.status == 200

      conn = api_get("/memberships?filter[user][full_name][is_nil]=true", keys[unquote(plane)])
      assert_filter_refused(conn)
    end
  end

  # Filter parameters are an explicit choice (`derive_filter?(false)`), so a filter that names a vault-routed field is
  # refused before it reaches the list: a 400 that names neither the field nor the value, and no rows.
  defp assert_filter_refused(conn) do
    assert conn.status == 400
    assert [%{"code" => "invalid_filter", "source" => %{"parameter" => "filter"}}] = errors(conn)
    refute conn.resp_body =~ "full_name"
    refute Map.has_key?(json(conn), "data")
  end

  describe "the refusal of a filter key has the JSON:API shape" do
    test "a vault-routed field in a filter is refused as invalid_filter, naming neither field nor value" do
      query = Ash.Query.filter_input(Samen.Scopes.Identity.User, %{"full_name" => %{"is_nil" => false}})
      assert [error] = query.errors
      assert %Ash.Error.Query.InvalidFilterReference{} = error

      assert %AshJsonApi.Error{status_code: 400, code: "invalid_filter", source_parameter: "filter", meta: %{}} =
               shaped = AshJsonApi.ToJsonApiError.to_json_api_error(error)

      refute shaped.detail =~ "full_name"
    end

    test "a filter on a field stored in clear is not refused" do
      query = Ash.Query.filter_input(Samen.Scopes.Identity.User, %{"handle" => %{"is_nil" => false}})
      assert query.errors == []
    end
  end

  describe "positive controls" do
    for plane <- @planes do
      test "sort=display_name answers 200 in order on the #{plane} plane", %{keys: keys} do
        conn = api_get("/contacts?sort=display_name", keys[unquote(plane)])
        assert conn.status == 200
        names = Enum.map(json(conn)["data"], & &1["attributes"]["display_name"])
        assert names == ["Alpha", "Bravo", "Charlie", "Delta", "Echo"]
        conn = api_get("/contacts?sort=-display_name", keys[unquote(plane)])
        assert Enum.map(json(conn)["data"], & &1["attributes"]["display_name"]) == ["Echo", "Delta", "Charlie", "Bravo", "Alpha"]
      end
    end

    for codec <- [:signed, :json], plane <- @planes do
      test "the pagination links of sort=display_name carry no vault token (#{codec} cursors, #{plane} plane)",
           %{keys: keys} do
        if unquote(codec) == :json, do: unset_signing_secret()

        conn = api_get("/contacts?page[limit]=2&sort=display_name", keys[unquote(plane)])
        assert conn.status == 200
        body = json(conn)
        assert body["links"]["next"], "the page must link onward, or the check below is vacuous"
        refute_token_in_cursors!(body)

        cursor = body["links"]["next"] |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("page[after]")
        {:ok, raw} = Base.decode64(cursor)

        case unquote(codec) do
          # decoding, not the first byte: a signed cursor starts with a byte of the signature, which is "[" once in 256
          :json -> assert match?({:ok, list} when is_list(list), Jason.decode(raw))
          :signed -> refute match?({:ok, _}, Jason.decode(raw))
        end
      end
    end
  end

  describe "a value stored in clear that is shaped like a vault token is an ordinary value" do
    for codec <- [:signed, :json], plane <- @planes do
      test "sort=display_name pages normally (#{codec} cursors, #{plane} plane)", %{org: org, keys: keys} do
        if unquote(codec) == :json, do: unset_signing_secret()
        token_shaped = Samen.Vault.generate_token()
        mk_contact(org.id, %{display_name: token_shaped})

        conn = api_get("/contacts?page[limit]=3&sort=display_name", keys[unquote(plane)])

        assert conn.status == 200, "answered #{conn.status}: #{String.slice(conn.resp_body, 0, 200)}"
        assert json(conn)["links"]["next"]

        conn = api_get("/contacts?page[limit]=20&sort=-display_name", keys[unquote(plane)])
        assert conn.status == 200
        assert hd(json(conn)["data"])["attributes"]["display_name"] == token_shaped
      end
    end
  end

  defp unset_signing_secret do
    previous = Application.fetch_env(:ash, :keyset_signing_secret)
    Application.delete_env(:ash, :keyset_signing_secret)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ash, :keyset_signing_secret, value)
        :error -> Application.delete_env(:ash, :keyset_signing_secret)
      end
    end)
  end
end

defmodule Demo.ApiQueryErrorShapesTest do
  @moduledoc """
  The JSON:API answers of a list's refusals are compiled in this host: AshJsonApi's own error protocol resolves the
  unsortable-field, unfilterable-field and refused-page errors to the shapes of `Samen.Api.QueryErrors`, and the contract
  verifier agrees.
  """
  use ExUnit.Case, async: true

  defp assert_shape(error_module) do
    impl = AshJsonApi.ToJsonApiError.impl_for(struct(error_module))
    assert impl == Module.concat(AshJsonApi.ToJsonApiError, error_module)
    {code, title, detail, parameter} = Samen.Api.QueryErrors.shape(error_module)

    assert %AshJsonApi.Error{status_code: 400, code: ^code, title: ^title, detail: ^detail, source_parameter: ^parameter, meta: %{}} =
             impl.to_json_api_error(struct(error_module))
  end

  test "the unsortable-field refusal has the Samen shape" do
    assert_shape(Ash.Error.Query.UnsortableField)
  end

  test "the unfilterable-field refusal has the Samen shape" do
    assert_shape(Ash.Error.Query.InvalidFilterReference)
  end

  test "the refused-page refusal has the Samen shape" do
    assert_shape(Samen.Api.PageRefused)
  end

  test "the host's answers are defined and the contract verifier finds no problem" do
    assert Samen.Api.QueryErrors.defined?()
    assert Mix.Tasks.Samen.Verify.ApiContract.error_shapes_problem() == nil
  end
end
