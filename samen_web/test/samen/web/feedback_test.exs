defmodule Samen.Web.FeedbackTest do
  @moduledoc """
  What an organization says about the app: `<settings>/feedback`, where people write it, and `/operator/feedback`, where the operator reads it. Real logins,
  the real forms and the real resource. Each refusal is paired with the same request that succeeds.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Phoenix.ConnTest
  import Samen.WebTest.Brackets, only: [assert_messages!: 1, assert_translated!: 2, pseudo_only!: 0]

  alias Samen.Scopes.Support.Feedback, as: Row
  alias Samen.Web.{Feedback, Mount, Plane}
  alias Samen.Web.Operator.Impersonation
  alias Samen.Web.Settings.FeedbackLive
  alias Samen.WebTest.FormBrowser, as: Browser
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @path "/protected-settings/feedback"
  @text "Ada Lovelace cannot open the invoice"
  @operator "op-feedback"

  defmodule Granted do
    @moduledoc false
    @behaviour Samen.Reveal.Grant
    @impl true
    def granted?(_ctx), do: true
  end

  setup do
    before = Application.get_env(:samen_core, :host_domains)
    suites = Application.fetch_env(:samen_core, Samen.Suites)

    on_exit(fn ->
      Application.put_env(:samen_core, :host_domains, before)
      with {:ok, value} <- suites, do: Application.put_env(:samen_core, Samen.Suites, value), else: (:error -> Application.delete_env(:samen_core, Samen.Suites))
    end)

    Application.put_env(:samen_core, :host_domains, before ++ [Samen.Scopes.Support])
    for sql <- Samen.Schema.V15.create_sql(:feedback_to_operator), do: Repo.query!(Samen.Schema.SuiteMove.render(sql, Samen.Suite.Names.prefixes(Samen.Scopes.Support)))
    ctx = H.setup_accounts()
    # the person's user row in this organization, not the one of the organization they registered with
    ids = for role <- [:owner, :admin, :member, :viewer], into: %{}, do: {role, SpineAccounts.user_id(ctx[role], ctx.org_id)}
    Map.merge(ctx, %{ids: ids, console: Mount.new(:operator, Op, Repo, labels: %{identity_namespace: Op})})
  end

  defp page(account, ctx, query \\ ""), do: account |> H.log_in() |> Browser.open("#{@path}?org=#{ctx.org_id}#{query}")
  defp send!(account, ctx, form), do: account |> page(ctx) |> Browser.submit("feedback-form", %{"feedback" => form})
  defp status(conn), do: conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("status")
  defp rows, do: Row |> Ash.Query.ensure_selected([:org_id, :body]) |> Ash.Query.sort(inserted_at: :asc) |> Ash.read!(authorize?: false)
  defp scope(id, org_id, role, more \\ %{}), do: %Samen.Scope{actor: Map.merge(%{id: id, org_id: org_id, role: role, kind: :tenant, plane: :tenant}, more)}
  defp create(scope, attrs), do: Row |> Ash.Changeset.for_create(:create, Map.merge(%{org_id: scope.actor.org_id, kind: :wrong, body: @text}, attrs), scope: scope) |> Ash.create()

  test "a member writes it by the form; the writer, the kind and the path are kept, and the text is in the vault", ctx do
    conn = send!(ctx.member, ctx, %{"kind" => "wrong", "surface" => "https://app.example.test/invoices/7?email=ada@example.test#x", "body" => @text, "source" => "agent", "status" => "done"})
    assert status(conn) == "sent"
    html = Browser.follow(conn)
    assert html =~ @text
    assert html =~ "Thank you"
    assert [%{surface: "/invoices/7", kind: :wrong, source: :person, status: :new, body: %Samen.Masked{}} = row] = rows()
    assert row.author_id == ctx.ids.member
    assert row.org_id == ctx.org_id
  end

  test "a page can say what it is about, and the form has it", ctx do
    assert ctx.member |> page(ctx, "&about=/deals") |> html_response(200) =~ ~s(name="feedback[surface]" maxlength="200" value="/deals")
  end

  test "a member reads their own, an admin all of the organization's, and another organization none", ctx do
    {:ok, _} = create(scope(ctx.ids.member, ctx.org_id, :member), %{body: "from the member"})
    {:ok, _} = create(scope(ctx.ids.admin, ctx.org_id, :admin), %{body: "from the admin"})
    member = ctx.member |> page(ctx) |> html_response(200)
    assert member =~ "from the member"
    refute member =~ "from the admin"
    admin = ctx.admin |> page(ctx) |> html_response(200)
    assert admin =~ "from the member"
    assert admin =~ "from the admin"
    assert [] = Ash.read!(Row, scope: scope(ctx.ids.admin, Ecto.UUID.generate(), :owner))
    # an actor who is no person has written nothing
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Row, scope: scope("broker:#{ctx.org_id}", ctx.org_id, :member))
  end

  test "a viewer has no form and is refused, and nobody signed in goes to the login page; CONTROL: the member writes", ctx do
    refute ctx.viewer |> page(ctx) |> html_response(200) =~ "feedback-form"
    assert {:error, %Ash.Error.Forbidden{}} = create(scope(ctx.ids.viewer, ctx.org_id, :viewer), %{})
    assert Browser.open(%{conn: build_conn()}, "#{@path}?org=#{ctx.org_id}") |> redirected_to() =~ "/login"
    assert rows() == []
    assert {:ok, _} = create(scope(ctx.ids.member, ctx.org_id, :member), %{})
  end

  test "a key's feedback is an agent's; one for another organization, or by nobody, is refused", ctx do
    key = scope(ctx.ids.member, ctx.org_id, :member, %{api_key: %{id: "k", scopes: %{"write" => ["*"]}}})
    assert {:error, _} = create(key, %{org_id: Ecto.UUID.generate()})
    assert {:error, _} = create(scope("broker:#{ctx.org_id}", ctx.org_id, :member), %{})
    assert {:ok, %{source: :agent}} = create(scope(ctx.ids.member, ctx.org_id, :member, %{api_key: %{id: "k", scopes: %{"read" => "*", "write" => "*"}}}), %{surface: "search_contacts"})
    assert [%{surface: "search_contacts"}] = rows()
  end

  test "an empty text, one that is too long and an unknown kind are not sent; the longest one is", ctx do
    assert status(send!(ctx.member, ctx, %{"kind" => "wrong", "body" => "   "})) == "invalid"
    assert status(send!(ctx.member, ctx, %{"kind" => "wrong", "body" => String.duplicate("x", 4001)})) == "invalid"
    assert status(send!(ctx.member, ctx, %{"kind" => "rant", "body" => "x"})) == "invalid"
    assert rows() == []
    assert status(send!(ctx.member, ctx, %{"kind" => "idea", "body" => String.duplicate("x", 4000)})) == "sent"
  end

  test "a text of 4000 characters is not larger than 16,000 bytes, however a character is put together", ctx do
    member = scope(ctx.ids.member, ctx.org_id, :member)
    assert {:ok, _} = create(member, %{body: String.duplicate("\u{1F600}", 4000)})
    piled = "a" <> String.duplicate("\u0301", 9000)
    assert String.length(piled) == 1
    assert {:error, %Ash.Error.Invalid{}} = create(member, %{body: piled})
    assert {:ok, %{surface: nil}} = create(member, %{surface: "/" <> piled})
  end

  test "an address of a person in the path is left out, because the operator reads the path", ctx do
    member = scope(ctx.ids.member, ctx.org_id, :member)
    kept = fn surface -> with({:ok, row} <- create(member, %{surface: surface}), do: row.surface) end
    assert kept.("/people/ada@example.test/edit") == "/people/…/edit"
    assert kept.("https://app.example.test/people/ada%40example.test") == "/people/…"
    assert kept.("ada@example.test") == "…"
    assert kept.("mailto:ada@example.test") == "…"
    assert kept.("/people/7/edit") == "/people/7/edit"
  end

  test "of the path the route is kept: a part that is a token, a long number or an id of a row is left out, and so is what follows the path", ctx do
    member = scope(ctx.ids.member, ctx.org_id, :member)
    kept = fn surface -> with({:ok, row} <- create(member, %{surface: surface}), do: row.surface) end
    token = "SFMyNTY.g2gDbQAAACQ3ZjM-Zk1_9x"

    for secret <- [token, Ecto.UUID.generate(), "a3f9c27be01d4488", "aZ3kQ9xT", "0612345678", "qWeRtYuIoPaSdFgHjKlZxCvB", "caf%C3%A9"],
        do: assert({secret, kept.("/email/#{secret}/confirm")} == {secret, "/email/…/confirm"})

    assert kept.("/reset/#{token}?token=#{token}#x") == "/reset/…"
    # CONTROL: the names of pages and tools
    for route <- ["/settings/feedback", "/crm/sales-pipeline_2026/new", "/automation/runs/42", "searchContactsByEmail", "deals.create_v2"], do: assert(kept.(route) == route)
  end

  test "two that one person writes at once are counted one after the other", ctx do
    me = self()
    :telemetry.attach(me, [:samen, :web_test, :repo, :query], fn _, _, %{query: query}, _ -> send(me, {:query, query}) end, nil)
    on_exit(fn -> :telemetry.detach(me) end)
    assert {:ok, _} = create(scope(ctx.ids.member, ctx.org_id, :member), %{})
    :telemetry.detach(me)
    asked = Stream.repeatedly(fn -> receive(do: ({:query, q} -> q), after: (0 -> nil)) end) |> Enum.take_while(& &1)
    lock = Enum.find_index(asked, &(&1 =~ "pg_advisory_xact_lock"))
    count = Enum.find_index(asked, &(&1 =~ ~r/count\(.*_feedback/s))
    assert is_integer(lock) and is_integer(count) and lock < count
  end

  test "one person writes 20 in an hour; another person goes on", ctx do
    for _ <- 1..20, do: assert({:ok, _} = create(scope(ctx.ids.member, ctx.org_id, :member), %{}))
    assert status(send!(ctx.member, ctx, %{"kind" => "wrong", "body" => "one more"})) == "too_many"
    assert length(rows()) == 20
    assert status(send!(ctx.admin, ctx, %{"kind" => "wrong", "body" => "one more"})) == "sent"
  end

  test "it goes on while the suite is off, where every other table of the suite is refused", ctx do
    Application.put_env(:samen_core, Samen.Suites, off: [:support])
    member = scope(ctx.ids.member, ctx.org_id, :member)
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Samen.Scopes.Support.Ticket, scope: member)
    assert status(send!(ctx.member, ctx, %{"kind" => "missing", "body" => @text})) == "sent"
    assert ctx.member |> page(ctx) |> html_response(200) =~ @text
    assert {:ok, [_]} = Feedback.all(ctx.console, @operator, "new")
  end

  test "an app without the suite says it keeps none, and shows no form", ctx do
    Application.put_env(:samen_core, :host_domains, Application.get_env(:samen_core, :host_domains) -- [Samen.Scopes.Support])
    html = ctx.member |> page(ctx) |> html_response(200)
    assert html =~ "feedback-off"
    refute html =~ "feedback-form"
    assert {:error, "no_feedback"} = Feedback.write(ctx.console, ctx.org_id, %{ref: :none}, %{})
  end

  # -- the operator --------------------------------------------------------------------------------------------------

  defp operator_html(ctx, params \\ %{}, role \\ :operator_admin) do
    socket = %Phoenix.LiveView.Socket{endpoint: Samen.WebTest.SecurityEndpoint}
    socket = Phoenix.Component.assign(socket, samen_mount: ctx.console, samen_operator_role: role, operator_id: @operator, notice: nil)
    socket = Samen.Web.Operator.FeedbackLive.load(socket, params["show"] || "new")
    socket.assigns |> Samen.Web.Operator.FeedbackLive.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end

  test "the operator reads every organization's, masked, with what it is about; a grant opens the text", ctx do
    {:ok, row} = create(scope(ctx.ids.member, ctx.org_id, :member), %{surface: "/deals"})
    {:ok, _} = create(scope(Ecto.UUID.generate(), Ecto.UUID.generate(), :member), %{surface: "/elsewhere"})
    html = operator_html(ctx)
    assert html =~ "/deals"
    assert html =~ "/elsewhere"
    assert_masked_dom!(html, @text)

    [stored | _] = rows()
    assert_plane_clear!(resolve_on_plane(stored, Row, :tenant, repo: Repo).body, @text)
    assert_plane_masked!(resolve_on_plane(stored, Row, :operator, repo: Repo).body, @text)
    opened = resolve_on_plane(stored, Row, :operator, repo: Repo, grant: Granted).body
    assert_plane_clear!(opened, @text)
    assert_raise ExUnit.AssertionError, fn -> assert_plane_masked!(opened, @text) end
    assert stored.id == row.id
  end

  def accounts(org_id, _operator_id), do: {:accounts, MapSet.new([org_id])}

  test "an operator with a scope reads and marks what the organizations in it wrote; CONTROL: without one, all", ctx do
    {:ok, inside} = create(scope(ctx.ids.member, ctx.org_id, :member), %{})
    {:ok, outside} = create(scope(Ecto.UUID.generate(), Ecto.UUID.generate(), :member), %{})
    console = Mount.new(:operator, Op, Repo, labels: %{identity_namespace: Op, otp_app: :samen_web_feedback_scope})
    shown = fn operator_id -> with {:ok, rows} <- Feedback.all(console, operator_id, nil), do: rows |> Enum.map(& &1.feedback.id) |> Enum.sort() end
    assert shown.(@operator) == Enum.sort([inside.id, outside.id])
    assert shown.(nil) == []

    Application.put_env(:samen_web_feedback_scope, :fleet_resolution, {__MODULE__, :accounts, [ctx.org_id]})
    on_exit(fn -> Application.delete_env(:samen_web_feedback_scope, :fleet_resolution) end)
    assert shown.(@operator) == [inside.id]
    assert {:error, "unknown"} = Feedback.set_status(console, :operator_admin, @operator, outside.id, "seen")
    assert {:ok, "status_set"} = Feedback.set_status(console, :operator_admin, @operator, inside.id, "seen")
  end

  test "an operator who looks into the organization sees its page masked and without a form", ctx do
    {:ok, _} = create(scope(ctx.ids.member, ctx.org_id, :member), %{surface: "/deals"})
    socket = H.open_socket(H.log_in(ctx.owner), FeedbackLive, @path, ctx.org_id, %{})
    assert render_page(socket) =~ @text
    open_impersonation!("op-1", ctx.org_id)
    ref = {:operator, "op-1"}
    mount = %{socket.assigns.samen_mount | plane: Plane.operator("op-1", ctx.org_id, "sess-1")}
    socket = H.navigate(FeedbackLive, Phoenix.Component.assign(socket, samen_mount: mount, samen_principal_ref: ref, samen_authorized_orgs: ref), %{})
    html = render_page(socket)
    assert html =~ "/deals"
    refute html =~ "feedback-form"
    assert_masked_dom!(html, @text)
  end

  defp render_page(socket), do: socket.assigns |> FeedbackLive.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

  test "a status is set by an operator who may write, with an audit row, and the list follows it", ctx do
    {:ok, row} = create(scope(ctx.ids.member, ctx.org_id, :member), %{})
    set = &Feedback.set_status(ctx.console, &1, &2, &3, &4)
    assert {:error, "forbidden"} = set.(:operator_readonly, @operator, row.id, "seen")
    assert {:error, "no_operator"} = set.(:operator_admin, nil, row.id, "seen")
    assert {:error, "unknown"} = set.(:operator_admin, @operator, Ecto.UUID.generate(), "seen")
    assert {:error, "unknown"} = set.(:operator_admin, @operator, row.id, "lost")
    owner = scope(ctx.ids.owner, ctx.org_id, :owner)
    assert {:error, %Ash.Error.Forbidden{}} = row |> Ash.Changeset.new() |> Ash.Changeset.set_context(%{samen_operator_id: "x"}) |> Ash.Changeset.for_update(:set_status, %{status: :done}, scope: owner) |> Ash.update()
    assert [%{status: :new}] = rows()

    assert {:ok, "status_set"} = set.(:operator_support, @operator, row.id, "seen")
    assert [%{status: :seen}] = rows()
    assert [%{actor_id: @operator, detail: detail}] = Repo |> Samen.AuditEvent.for_subject(ctx.org_id) |> Enum.filter(&(&1.detail =~ "feedback_status"))
    assert detail =~ "status=seen"
    refute operator_html(ctx) =~ "feedback-#{row.id}"
    assert operator_html(ctx, %{"show" => "seen"}) =~ "feedback-#{row.id}"
    refute operator_html(ctx, %{"show" => "all"}, :operator_readonly) =~ "<form"
  end

  test "to read a text the operator asks, with a session for the organization; without one nothing is filed", ctx do
    {:ok, row} = create(scope(ctx.ids.member, ctx.org_id, :member), %{})
    ask = fn role, reason -> Feedback.ask(ctx.console, role, @operator, row.id, reason) end
    assert ask.(:operator_readonly, "ticket 7") == :forbidden
    assert ask.(:operator_admin, " ") == :reason_required
    assert ask.(:operator_admin, "ticket 7") == :denied
    {:ok, _} = Impersonation.open(@operator, :operator_admin, ctx.org_id, "ticket 7")
    assert ask.(:operator_admin, "ticket 7") == :requested
    assert ask.(:operator_admin, "ticket 7") == :already_requested
    assert [%{org_id: org_id, action: :reveal_feedback}] = Repo.all(Samen.Reveal.RevealRequest) |> Enum.map(&Map.update!(&1, :action, fn a -> String.to_existing_atom(to_string(a)) end))
    assert org_id == ctx.org_id

    # an admin of the organization says yes, and the page of this operator shows the text; that of another stays masked
    assert_masked_dom!(operator_html(ctx), @text)
    [request] = Repo.all(Samen.Reveal.RevealRequest)
    {:ok, _} = Samen.Reveal.Grants.approve(request.id, %{granted_by: ctx.admin.credential.id, org_id: ctx.org_id})
    assert operator_html(ctx) =~ @text
    {:ok, [%{feedback: %{body: body}}]} = Feedback.all(ctx.console, "op-another", nil)
    assert_plane_masked!(body, @text)
  end

  test "in another language every word of both pages is translated, with what was sent and what the page answers", ctx do
    pseudo_only!()
    names = ["Security Probe", ctx.owner.org.name]
    conn = send!(ctx.member, ctx, %{"kind" => "wrong", "surface" => "/deals", "body" => @text})
    assert_translated!(Browser.follow(conn), [@text, "/deals" | names])
    assert ctx.viewer |> page(ctx) |> html_response(200) |> assert_translated!(names)
    assert_translated!(operator_html(ctx), ["/deals" | names])
    assert assert_messages!(Feedback) > 5
  end
end
