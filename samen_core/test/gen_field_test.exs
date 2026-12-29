defmodule Samen.Gen.FieldTest do
  @moduledoc """
  `mix samen.gen.resource` with field specs and `mix samen.gen.field`, on an app's files without its database. That the
  generated app compiles, migrates, shows the fields and passes its own gate is proven by `priv/gen_post_probe.exs`.
  """
  use ExUnit.Case, async: true

  alias Samen.Gen.{Field, FieldEdit, FieldSpec, Post}

  @types ~w(number:string:required note:text site:url mail:email:vault mobile:phone:vault count:integer:default=3 rate:decimal
            discount:percent grade:score effort:duration amount:money:required paid:boolean:default=false
            status:enum:draft,sent,paid urgency:priority due_on:date sent_at:datetime client:ref:Client)

  setup do
    dir = Path.join(System.tmp_dir!(), "gen_field_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    for {rel, content} <- %{
          "mix.exs" => "defmodule Widgetco.MixProject do\n  def project, do: [app: :widgetco]\n  def application, do: [mod: {Widgetco.Application, []}]\nend\n",
          "lib/widgetco/crm.ex" => "defmodule Widgetco.Crm do\n  use Ash.Domain\n\n  resources do\n  end\nend\n",
          "lib/widgetco_web/router.ex" => "defmodule WidgetcoWeb.Router do\n  scope \"/\", WidgetcoWeb do\n    pipe_through(:browser)\n  end\nend\n"
        } do
      File.mkdir_p!(Path.dirname(Path.join(dir, rel)))
      File.write!(Path.join(dir, rel), content)
    end

    %{dir: dir}
  end

  defp resource!(dir, name, abbrev, specs, opts \\ []) do
    [app_dir: dir, scope: "Crm", resource: name, abbrev: abbrev, live: true, description: "Something this team keeps, for a test.", fields: FieldSpec.parse_all!(specs)]
    |> Keyword.merge(opts)
    |> Post.build_resource_spec()
    |> tap(&Post.validate_resource!(&1, %{}))
    |> Post.write_resource!()
  end

  defp field!(dir, spec, opts \\ []) do
    plan = Field.plan!(dir, "Invoice", FieldSpec.parse!(spec), Keyword.merge([rows: fn _ -> {:ok, false} end], opts))
    Field.write!(dir, plan)
    plan
  end

  defp read(dir, rel), do: File.read!(Path.join(dir, rel))
  defp tree(dir), do: for(f <- Path.wildcard(Path.join(dir, "**/*")), File.regular?(f), into: %{}, do: {Path.relative_to(f, dir), File.read!(f)})
  defp parse_all!(dir), do: for({rel, src} <- tree(dir), do: assert({:ok, _} = Code.string_to_quoted(src), rel))

  @resource "lib/widgetco/crm/invoice.ex"
  @index "lib/widgetco_web/crm/invoice_index_live.ex"
  @show "lib/widgetco_web/crm/invoice_show_live.ex"
  @form "lib/widgetco_web/crm/invoice_form_live.ex"

  test "the tests of a resource name the people the app has: the framework's, the app's own mount, or its operator namespace", %{dir: dir} do
    config = Path.join(dir, "config/config.exs")
    File.mkdir_p!(Path.dirname(config))
    lists = &"import Config\n# Samen.Scopes.Identity is not listed by a comment\nconfig :samen_core, :host_domains, [Widgetco.Crm#{&1}]\n"

    for {name, abbrev, domains, operator, expected} <- [
          {"Client", "clt", ", Samen.Scopes.Identity", nil, "Samen.Scopes.Identity"},
          {"Invoice", "ivo", "", "defmodule Widgetco.Operator do\n  use Samen.Scopes.Identity, abbrevs: []\nend\n", "Widgetco.Operator"},
          {"Note", "nte", "", nil, "Widgetco.Operator"}
        ] do
      File.write!(config, lists.(domains))
      if operator, do: File.write!(Path.join(dir, "lib/widgetco/operator.ex"), operator), else: File.rm_rf!(Path.join(dir, "lib/widgetco/operator.ex"))
      assert Samen.Gen.AppSource.identity(dir, "Widgetco") == if(name == "Note", do: nil, else: expected)

      resource!(dir, name, abbrev, ["name:string:required"])
      tests = for {"test/" <> rel, source} <- tree(dir), rel =~ Macro.underscore(name), do: source
      named = tests |> Enum.flat_map(&Regex.scan(~r/[A-Z][\w.]*\.(?:Org|User|Membership)\b/, &1)) |> List.flatten() |> Enum.uniq()
      assert Enum.sort(named) == Enum.map(~w(Membership Org User), &"#{expected}.#{&1}"), name
      parse_all!(dir)
    end
  end

  test "a resource holds the stated fields and none of the scaffold's", %{dir: dir} do
    resource!(dir, "Client", "clt", ["name:string:required"])
    resource!(dir, "Invoice", "ivo", @types)
    parse_all!(dir)

    source = read(dir, @resource)
    for spec <- @types, name = hd(String.split(spec, ":")), do: assert(source =~ ~r/(attribute|pii_attribute\(|belongs_to) ?:#{name}\b/, name)

    for rel <- [@resource, @index, @show, @form] do
      refute read(dir, rel) =~ ~r/:(label|secret)\b|status_variant|render_secret/, rel
    end

    # A reference stays inside its organisation, and a list never holds a vault value.
    assert source =~ "change({Samen.Policy.SameOrgFk, relationships: [:client]})"
    refute read(dir, @index) =~ "r.mail"
    assert read(dir, @show) =~ "@record.mail"

    # No vault field: no vault block, and no vault test.
    refute read(dir, "lib/widgetco/crm/client.ex") =~ "pii do"
    refute File.exists?(Path.join(dir, "test/crm_client_vault_routing_test.exs"))
    assert File.exists?(Path.join(dir, "test/crm_invoice_vault_routing_test.exs"))
  end

  test "a field added later is written as if it had been stated at the start", %{dir: dir} do
    resource!(dir, "Client", "clt", ["name:string:required"])
    all = ~w(number:string:required paid_on:date mail:email:vault client:ref:Client payer:ref:Client)
    resource!(dir, "Invoice", "ivo", all)
    at_once = Map.take(tree(dir), [@index, @show, @form])
    for rel <- Map.keys(at_once) ++ [@resource], do: File.rm!(Path.join(dir, rel))

    resource!(dir, "Invoice", "ivo", ["number:string:required"])
    for spec <- tl(all), do: field!(dir, spec)
    parse_all!(dir)
    assert Map.take(tree(dir), [@index, @show, @form]) == at_once
  end

  test "what a reference offers is read when the page loads, not in the form", %{dir: dir} do
    resource!(dir, "Client", "clt", ["name:string:required"])
    resource!(dir, "Invoice", "ivo", ~w(number:string client:ref:Client payer:ref:Client))
    [page, form] = dir |> read(@form) |> String.split("def render(assigns) do")

    for name <- ~w(client_id payer_id) do
      assert page =~ "|> assign(#{name}_choices: Samen.Web.References.options(Widgetco.Crm.Client, :name, scope, record && record.#{name}))"
      assert form =~ "options={@#{name}_choices}"
    end

    assert page =~ "|> load_allowed(org_id, id, ref) |> assign_choices(scope(org_id, ref))"
    refute form =~ "References."
  end

  test "on the list, what a reference offers is read when the form for a new entry opens, and with every load while it is open", %{dir: dir} do
    resource!(dir, "Client", "clt", ["name:string:required"])
    resource!(dir, "Invoice", "ivo", ~w(number:string client:ref:Client payer:ref:Client))
    [page, form] = dir |> read(@index) |> String.split("def render(assigns) do")

    for name <- ~w(client_id payer_id) do
      assert page =~ "|> assign(#{name}_choices: Samen.Web.References.options(Widgetco.Crm.Client, :name, scope))"
      assert form =~ "options={@#{name}_choices}"
    end

    assert page =~ "|> assign(new_form: create_form(scope)) |> assign_choices(scope)"
    [_, opened] = String.split(page, ~s|def handle_event("new", _params, socket) do|)
    assert opened |> String.split("  end\n") |> hd() =~ "|> assign_choices(scope("
    assert page =~ "defp assign_choices(%{assigns: %{show_new: false}} = socket, _scope), do: socket"
    refute form =~ "References."
  end

  test "a field goes into a resource of the plain scaffold, screens included", %{dir: dir} do
    resource!(dir, "Invoice", "ivo", [], archivable: true)
    plan = field!(dir, "paid_on:date")
    parse_all!(dir)
    assert length(plan.files) == 6
    for rel <- [@resource, @index, @show, @form], do: assert(read(dir, rel) =~ "paid_on", rel)
    assert read(dir, @index) =~ "records: read_records(scope, show_archived)"
  end

  test "a time is asked for in the reader's zone; a screen that does not convert what its form sent asks for it in UTC", %{dir: dir} do
    resource!(dir, "Invoice", "ivo", ["number:string"])
    converts = "params |> Samen.UI.Form.params() |> "
    older = read(dir, @form) |> String.replace(converts, "params |> ") |> String.replace("Samen.UI.Form.params(params)", "params")
    assert older != read(dir, @form)
    File.write!(Path.join(dir, @form), older)

    field!(dir, "sent_at:datetime")
    parse_all!(dir)
    assert read(dir, @index) =~ ~s(type="datetime-local" in_zone />)
    assert read(dir, @form) =~ ~s(type="datetime-local" />)
  end

  test "the migration adds an empty column and catalogs it, and can go back", %{dir: dir} do
    resource!(dir, "Invoice", "ivo", ["number:string"])
    field!(dir, "paid_on:date")
    [path] = Path.wildcard(Path.join(dir, "priv/repo/migrations/*_add_paid_on_to_invoice.exs"))
    source = File.read!(path)
    for line <- ["phase: :expand", "add(:ivo_paid_on, :date)\n", "catalog_sync(@resources, only: [:paid_on])", "remove(:ivo_paid_on)"], do: assert(source =~ line)
    refute source =~ "SELECT"
  end

  test "red: a required field without a default needs an empty table, here and wherever the migration runs", %{dir: dir} do
    resource!(dir, "Invoice", "ivo", ["number:string"])
    before = tree(dir)
    refused = fn rows, spec -> assert_raise(ArgumentError, fn -> field!(dir, spec, rows: rows) end).message end

    assert refused.(fn "ivo_invoice" -> {:ok, true} end, "count:integer:required") =~ "ivo_invoice has entries, and they would have no count. Give it a default"
    assert refused.(fn _ -> {:error, "no server"} end, "paid_on:date:required") =~ "could not be asked (no server). Leave out `:required`."
    assert tree(dir) == before

    # The controls: with a default nobody is asked; on an empty table it is written, with the check in the migration.
    field!(dir, "count:integer:required:default=1", rows: fn _ -> flunk("asked") end)
    field!(dir, "paid_on:date:required")
    [path] = Path.wildcard(Path.join(dir, "priv/repo/migrations/*_add_paid_on_to_invoice.exs"))
    assert File.read!(path) =~ "SELECT EXISTS (SELECT 1 FROM ivo_invoice)"
  end

  test "red: a required field is refused where the resource's own tests make entries without it", %{dir: dir} do
    resource!(dir, "Invoice", "ivo", [])
    assert_raise ArgumentError, ~r/makes entries without paid_on/, fn -> field!(dir, "paid_on:date:required") end
  end

  test "red: a file without the generated shape is named and nothing is written", %{dir: dir} do
    resource!(dir, "Invoice", "ivo", ["number:string"])

    for {rel, line, instead, looked_for} <- [
          {@resource, "  attributes do\n", "  attributes  do\n", "`attributes do`"},
          {@index, ~s[<span class="sr-only">{gettext("Actions")}</span>], "Actions", "the Actions column"},
          {@show, "</table>", "</table >", "the end of the details table"},
          {@form, ~s(variant="primary" type="submit"), ~s(type="submit" variant="primary"), "submit button"}
        ] do
      source = read(dir, rel)
      File.write!(Path.join(dir, rel), String.replace(source, line, instead))
      before = tree(dir)
      message = assert_raise(ArgumentError, fn -> field!(dir, "paid_on:date") end).message
      assert message =~ rel and message =~ looked_for and message =~ "Nothing was changed"
      assert tree(dir) == before
      File.write!(Path.join(dir, rel), source)
    end

    # The control: with every file restored the same field goes in.
    assert %{files: [_ | _]} = field!(dir, "paid_on:date")
  end

  test "red: a field that is there, a missing screen, an unknown resource and an unknown target are refused", %{dir: dir} do
    resource!(dir, "Invoice", "ivo", ["number:string", "mail:email:vault"])
    assert_raise ArgumentError, ~r/has a number already/, fn -> field!(dir, "number:integer") end
    assert_raise ArgumentError, ~r/has a mail already/, fn -> field!(dir, "mail:string") end
    assert_raise ArgumentError, ~r/no resource Client/, fn -> field!(dir, "client:ref:Client") end
    assert_raise ArgumentError, ~r/no resource Bill/, fn -> Field.plan!(dir, "Bill", FieldSpec.parse!("a_day:date"), []) end
    assert_raise ArgumentError, ~r/cannot be required/, fn -> field!(dir, "parent:ref:Invoice:required") end

    File.rm!(Path.join(dir, @show))
    assert_raise ArgumentError, ~r/invoice_show_live.ex is not there/, fn -> field!(dir, "paid_on:date") end
    assert %{notes: ["The screens were left alone (--no-live)."]} = field!(dir, "paid_on:date", live: false)
    refute read(dir, @index) =~ "paid_on"
  end

  test "red: a line that is there twice is not guessed between" do
    assert_raise FieldEdit.Refused, ~r/once/, fn -> FieldEdit.before!("a\na\n", &(&1 == "a"), "`a`", ["b"]) end
    assert FieldEdit.before!("  a\n", &(&1 == "a"), "`a`", ["b"]) == "  b\n  a\n"
  end

  test "the tasks take the resource and its fields as arguments, and refuse what they do not know", %{dir: dir} do
    run = fn task, argv -> ExUnit.CaptureIO.capture_io(fn -> task.run(argv ++ ["--app-dir", dir]) end) end
    made = ~w(--scope Crm --abbrev zqv --no-reserve-abbrevs --description) ++ ["Something this team keeps, for a test."]
    out = run.(Mix.Tasks.Samen.Gen.Resource, ["Invoice", "number:string", "--describe", "number=The number printed on the bill."] ++ made)
    assert out =~ "Stored as clear text: number."
    assert read(dir, @resource) =~ "The number printed on the bill."

    assert run.(Mix.Tasks.Samen.Gen.Field, ["Invoice", "paid_on:date"]) =~ "added paid_on to Widgetco.Crm.Invoice"
    assert read(dir, @resource) =~ "attribute :paid_on, :date do"

    assert_raise Mix.Error, ~r/unexpected positional argument "invoice"/, fn -> run.(Mix.Tasks.Samen.Gen.Resource, ["invoice" | made]) end
    assert_raise Mix.Error, ~r/one resource at a time/, fn -> run.(Mix.Tasks.Samen.Gen.Resource, ["Bill", "Note" | made]) end
    assert_raise Mix.Error, ~r/one field, for example/, fn -> run.(Mix.Tasks.Samen.Gen.Field, ["Invoice"]) end
    assert_raise Mix.Error, ~r/unknown flag --force/, fn -> run.(Mix.Tasks.Samen.Gen.Field, ["Invoice", "a_day:date", "--force"]) end
    assert_raise ArgumentError, ~r/--field-type is the type of the scaffold/, fn -> run.(Mix.Tasks.Samen.Gen.Resource, ["Bill", "a_day:date", "--field-type", "email" | made]) end
  end
end
