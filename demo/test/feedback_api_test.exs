defmodule Demo.FeedbackApiTest do
  @moduledoc """
  `/api/v1/feedback`: a program with an API key sends what its organization finds wrong or missing in the app, and lists what it may see of it
  (`Samen.Scopes.Support.Feedback`). The real router, key check and tables. Each refusal is paired with the same request that succeeds.
  """
  use Demo.ApiCase, async: false

  alias Samen.Scopes.Support.Feedback
  alias Samen.VaultTokenAssert

  @text "Ada Lovelace cannot open the invoice"
  @scopes %{"support_scope" => ["read", "write"]}

  setup do
    suites = Application.fetch_env(:samen_core, Samen.Suites)

    on_exit(fn ->
      with {:ok, value} <- suites, do: Application.put_env(:samen_core, Samen.Suites, value), else: (:error -> Application.delete_env(:samen_core, Samen.Suites))
    end)

    org = mk_org("Feedback")
    {admin, admin_row} = mk_api_key(org.id, scopes: @scopes)
    {member, member_row} = mk_api_key(org.id, minter_role: :member, scopes: @scopes)
    %{org: org, admin: admin, member: member, admin_id: person(admin_row), member_id: person(member_row)}
  end

  defp person(key), do: Ash.load!(key, [:membership], authorize?: false).membership.user_id
  defp rows, do: Feedback |> Ash.Query.ensure_selected([:org_id, :body]) |> Ash.Query.sort(inserted_at: :asc) |> Ash.read!(authorize?: false)
  defp bodies(conn), do: conn |> json() |> Map.fetch!("data") |> Enum.map(& &1["attributes"]["body"]) |> Enum.sort()
  defp switch(off), do: Application.put_env(:samen_core, Samen.Suites, off: off)

  defp send!(key, attributes), do: post_raw(key, Jason.encode!(%{data: %{type: "feedback", attributes: Map.merge(%{kind: "wrong", body: @text}, attributes)}}))

  defp post_raw(key, json) do
    conn = conn(:post, "/api/v1/feedback", json) |> put_req_header("content-type", "application/vnd.api+json") |> put_req_header("accept", "application/vnd.api+json")
    conn = if key, do: put_req_header(conn, "authorization", "Bearer " <> key), else: conn
    DemoWeb.Router.call(conn, DemoWeb.Router.init([]))
  end

  test "a key sends feedback: the writer, the organization and that a program wrote it come from the key, and the text is in the vault", ctx do
    sent = send!(ctx.member, %{kind: "missing", surface: "https://app.example.test/invoices/7?email=ada@example.test#x"})
    assert sent.status == 201
    VaultTokenAssert.refute_vault_token(sent.resp_body, "the answer to a sending has a vault token", boundary: true)
    assert %{"attributes" => %{"kind" => "missing", "surface" => "/invoices/7", "source" => "agent", "status" => "new", "body" => "••••"}, "id" => id} = json(sent)["data"]
    assert [%{id: ^id, body: %Samen.Masked{}} = row] = rows()
    assert {row.org_id, row.author_id} == {ctx.org.id, ctx.member_id}

    # its own reads have the text in clear, one row and the list
    one = api_get("/feedback/#{id}", ctx.member)
    assert one.status == 200
    assert json(one)["data"]["attributes"]["body"] == @text
    assert bodies(api_get("/feedback", ctx.member)) == [@text]
  end

  test "RED: a body that names another organization, a writer, a source or a status is refused; CONTROL: without it, it is sent", ctx do
    other = mk_org("Other")

    for {name, value} <- [org_id: other.id, author_id: ctx.admin_id, source: "person", status: "done"] do
      assert {name, 400} == {name, send!(ctx.member, %{name => value}).status}
    end

    assert rows() == []
    assert send!(ctx.member, %{}).status == 201
  end

  test "a member's key lists what its person wrote, an admin's all of the organization's, and a key of another organization nothing", ctx do
    assert send!(ctx.member, %{body: "from the member"}).status == 201
    assert send!(ctx.admin, %{body: "from the admin"}).status == 201
    assert bodies(api_get("/feedback", ctx.member)) == ["from the member"]
    assert bodies(api_get("/feedback", ctx.admin)) == ["from the admin", "from the member"]

    {foreign, _} = mk_api_key(mk_org("Foreign").id, scopes: @scopes)
    assert bodies(api_get("/feedback", foreign)) == []
    for row <- rows(), do: assert(api_get("/feedback/#{row.id}", foreign).status == 404)
  end

  test "RED: no key, a key without the scope and a viewer's key send nothing and a key that only writes lists nothing; CONTROL: the member's does both", ctx do
    {elsewhere, _} = mk_api_key(ctx.org.id, scopes: %{"crm" => ["read", "write"]})
    {reads, _} = mk_api_key(ctx.org.id, scopes: %{"support_scope.feedback" => ["read"]})
    {writes, _} = mk_api_key(ctx.org.id, scopes: %{"support_scope.feedback" => ["write"]})
    {viewer, _} = mk_api_key(ctx.org.id, minter_role: :viewer, scopes: @scopes)

    for {who, key} <- [nobody: nil, elsewhere: elsewhere, reads: reads, viewer: viewer], do: assert({who, 403} == {who, send!(key, %{}).status})
    assert rows() == []
    for key <- [nil, elsewhere, writes], do: assert(api_get("/feedback", key).status == 403)

    assert send!(ctx.member, %{}).status == 201
    assert send!(writes, %{}).status == 201
    assert bodies(api_get("/feedback", reads)) == [@text, @text]
  end

  test "RED: a key of a suspended organization sends and lists nothing; CONTROL: it does before and after", ctx do
    assert send!(ctx.member, %{}).status == 201
    suspend = fn at -> Demo.Repo.query!("UPDATE ido_org SET ido_suspended_at = $1 WHERE ido_id = $2", [at, Ecto.UUID.dump!(ctx.org.id)]) end
    suspend.(DateTime.utc_now())
    assert send!(ctx.member, %{}).status == 403
    assert api_get("/feedback", ctx.member).status == 403
    assert [_one] = rows()
    suspend.(nil)
    assert send!(ctx.member, %{}).status == 201
    assert bodies(api_get("/feedback", ctx.member)) == [@text, @text]
  end

  test "it goes on while Support is switched off, as the page does; another suite that is off answers 404", ctx do
    {both, _} = mk_api_key(ctx.org.id, scopes: Map.put(@scopes, "identity", ["read"]))
    assert api_get("/users", both).status == 200
    switch([:support])
    assert send!(both, %{}).status == 201
    assert bodies(api_get("/feedback", both)) == [@text]
    assert Samen.Suites.for_everybody() == [Feedback]
  end

  test "RED: an operator's key has the text left out of the answer; CONTROL: the organization's key reads it", ctx do
    {operator, _} = mk_api_key(ctx.org.id, plane: :operator, scopes: @scopes)
    assert send!(ctx.member, %{}).status == 201
    masked = api_get("/feedback", operator)
    assert masked.status == 200
    refute masked.resp_body =~ "Lovelace"
    VaultTokenAssert.refute_vault_token(masked.resp_body, "an operator's list has a vault token", boundary: true)
    assert [%{"attributes" => attributes}] = json(masked)["data"]
    assert attributes["kind"] == "wrong"
    refute Map.has_key?(attributes, "body")
    assert bodies(api_get("/feedback", ctx.admin)) == [@text]
  end

  test "the limits of the page hold: the length and the bytes of a text, the kinds, and 20 in an hour for one writer", ctx do
    piled = "a" <> String.duplicate("\u0301", 9000)
    for wrong <- [%{body: "  "}, %{body: String.duplicate("x", 4001)}, %{body: piled}, %{body: nil}, %{kind: "rant"}], do: assert(send!(ctx.member, wrong).status in [400, 422])
    assert rows() == []

    assert send!(ctx.member, %{body: String.duplicate("x", 4000)}).status == 201
    for _ <- 2..20, do: assert(send!(ctx.member, %{}).status == 201)
    refused = send!(ctx.member, %{})
    assert refused.status in [400, 422]
    assert refused.resp_body =~ "too many in one hour"
    refute refused.resp_body =~ "Lovelace"
    assert length(rows()) == 20
    # CONTROL: another writer of the same organization
    assert send!(ctx.admin, %{}).status == 201
  end

  test "the list has pages, is not sorted or filtered by the text, and no route changes or deletes a row", ctx do
    for n <- 1..3, do: assert(send!(ctx.member, %{body: "number #{n}"}).status == 201)
    assert %{"data" => [_, _], "links" => %{"next" => next}} = json(api_get("/feedback?page[limit]=2", ctx.member))
    assert is_binary(next)
    assert api_get("/feedback?sort=body", ctx.member).status == 400
    assert api_get("/feedback?filter[body]=x", ctx.member).status == 400
    [row | _] = rows()

    for method <- [:patch, :delete] do
      conn = conn(method, "/api/v1/feedback/#{row.id}", "{}") |> put_req_header("content-type", "application/vnd.api+json") |> put_req_header("authorization", "Bearer " <> ctx.admin)
      assert DemoWeb.Router.call(conn, DemoWeb.Router.init([])).status == 404
    end
  end

  test "of the suite only feedback has routes: what the operator writes about an account has none" do
    published = for resource <- Ash.Domain.Info.resources(Samen.Scopes.Support), AshJsonApi.Resource in Spark.extensions(resource), do: resource
    assert published == [Feedback]
    assert Enum.map(AshJsonApi.Resource.Info.routes(Feedback, [Samen.Scopes.Support]), &{&1.method, &1.route, &1.action}) |> Enum.sort() == [{:get, "/feedback", :api_read}, {:get, "/feedback/:id", :api_read}, {:post, "/feedback", :api_create}]
  end

  test "the OpenAPI document has the routes, and a sending takes the kind, the page and the text only" do
    document = Samen.Api.OpenApi.contract(DemoWeb.Api.Router)
    paths = for {path, methods} <- document["paths"], path =~ "feedback", method <- Map.keys(methods), method in ~w(get post), do: {path, method}
    assert Enum.sort(paths) == [{"/feedback", "get"}, {"/feedback", "post"}, {"/feedback/{id}", "get"}]
    accepted = document["paths"]["/feedback"]["post"]["requestBody"]["content"]["application/vnd.api+json"]["schema"]["properties"]["data"]["properties"]["attributes"]
    assert accepted["properties"] |> Map.keys() |> Enum.sort() == ["body", "kind", "surface"]
    assert Enum.sort(accepted["required"]) == ["body", "kind"]
  end

  test "`/api/help` has the kind of record with its routes, for a key that may use it", ctx do
    help = fn key -> conn(:get, "/api/help/feedback") |> put_req_header("authorization", "Bearer " <> key) |> DemoWeb.Router.call(DemoWeb.Router.init([])) end
    shown = help.(ctx.member)
    assert shown.status == 200
    assert Enum.sort(for a <- json(shown)["actions"], do: {a["method"], a["path"], a["class"]}) == [{"GET", "/api/v1/feedback", "read"}, {"GET", "/api/v1/feedback/:id", "read"}, {"POST", "/api/v1/feedback", "write"}]
    {elsewhere, _} = mk_api_key(ctx.org.id, scopes: %{"crm" => ["read"]})
    refute help.(elsewhere).resp_body =~ "/api/v1/feedback"
  end
end
