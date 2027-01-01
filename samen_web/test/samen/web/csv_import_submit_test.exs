defmodule Samen.Web.CsvImportSubmitTest do
  @moduledoc """
  The CSV import page from the browser's side: a signed-in member picks a file and presses Import. LiveView's channel process
  is stood in for by `Samen.WebTest.UploadChannel`, as in `files_upload_submit_test.exs`.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Phoenix.LiveView.UploadConfig
  alias Samen.Scopes.Crm.Company
  alias Samen.Web.Csv
  alias Samen.Web.Csv.ImportLive
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.UploadChannel

  @five_mb 5_242_880

  setup do
    H.setup_accounts()
  end

  defp page(ctx) do
    socket = H.live_socket(H.log_in(ctx.member), ImportLive, "/csv/import/:resource", ctx.org_id, %{"resource" => "Company"})
    H.params(ImportLive, socket, %{"resource" => "Company"})
  end

  defp put_conf(socket, conf),
    do: %{socket | assigns: Map.update!(socket.assigns, :uploads, &Map.put(&1, :csv_upload, conf))}

  defp choose(socket, name, size) do
    entry = %{"ref" => "0", "name" => name, "type" => "text/csv", "size" => size, "last_modified" => 0}
    {_, conf} = UploadConfig.put_entries(socket.assigns.uploads.csv_upload, [entry])
    put_conf(socket, conf)
  end

  defp arrived(socket, content) do
    path = Path.join(System.tmp_dir!(), "live_csv_#{System.unique_integer([:positive])}")
    Elixir.File.write!(path, content)
    on_exit(fn -> Elixir.File.rm(path) end)
    {:ok, pid} = UploadChannel.start_link(path)

    conf = socket.assigns.uploads.csv_upload
    conf = %{conf | entry_refs_to_pids: Map.put(conf.entry_refs_to_pids, "0", pid)}
    put_conf(socket, UploadConfig.update_progress(conf, "0", 100))
  end

  defp import_file(ctx, content), do: ctx |> page() |> choose("companies.csv", byte_size(content)) |> arrived(content) |> submit()
  defp submit(socket), do: H.event(ImportLive, "import", %{}, socket)
  defp html(socket), do: render_html(ImportLive, socket.assigns)

  defp names(ctx) do
    org_id = ctx.org_id
    Company |> Ash.Query.filter(org_id == ^org_id) |> Ash.Query.ensure_selected([:name]) |> Ash.read!(authorize?: false) |> Enum.map(& &1.name)
  end

  test "CSVSTORED the rows of a picked file are imported and counted", ctx do
    socket = import_file(ctx, "name\nZebra Freight\nYak Freight\n")
    assert socket.assigns.import_error == nil
    assert socket.assigns.report.created == 2
    assert Enum.sort(names(ctx)) == ["Yak Freight", "Zebra Freight"]
  end

  test "CSVUNFINISHED Import pressed before the file arrived does not take the page down", ctx do
    socket = ctx |> page() |> choose("companies.csv", 20) |> submit()
    assert socket.assigns.import_error =~ "has not arrived"
    assert names(ctx) == []
  end

  test "CSVTOOLARGE a file over the limit is named when it is picked, and pressing Import answers in words", ctx do
    socket = ctx |> page() |> choose("big.csv", @five_mb + 1)
    assert html(socket) =~ "file exceeds the 5 MB size limit"
    assert submit(socket).assigns.import_error == "file exceeds the 5 MB size limit"

    # control: one byte less is offered
    refute ctx |> page() |> choose("fits.csv", @five_mb) |> html() =~ "size limit"
  end

  test "CSVCANCEL a picked file can be taken back; a ref the page does not hold changes nothing", ctx do
    socket = ctx |> page() |> choose("companies.csv", 20)
    assert html(H.event(ImportLive, "cancel-upload", %{"ref" => "77"}, socket)) =~ "companies.csv"
    refute html(H.event(ImportLive, "cancel-upload", %{"ref" => "0"}, socket)) =~ "companies.csv"
  end

  test "CSVBOM the file a spreadsheet saves as UTF-8 is read: the mark in front of the first column is no part of its name", ctx do
    assert import_file(ctx, "\uFEFFname\r\nZoë Freight\r\n").assigns.report.created == 1
    assert names(ctx) == ["Zoë Freight"]
  end

  test "CSVNOTTEXT a file in another encoding is refused whole, in words, and is no outage", ctx do
    for bytes <- [<<"name\nFirst\nZo", 0xEB, "\n">>, <<"name\nFirst\nA", 0, "\n">>] do
      socket = import_file(ctx, bytes)
      assert socket.assigns.report == nil
      assert socket.assigns.import_error =~ "UTF-8"
    end

    assert names(ctx) == []
  end

  test "CSVWORDS no answer shows a term of the code", ctx do
    assert import_file(ctx, "name\n").assigns.import_error =~ "the file has no rows"
    assert submit(page(ctx)).assigns.import_error == "choose a CSV file first"
  end

  test "CSVMANYERRORS of many failed rows the first hundred are shown, and all are counted", ctx do
    errors = for n <- 1..101, do: %{row: n, error: "forbidden"}
    many = ctx |> page() |> Phoenix.Component.assign(:report, %Csv.Report{total: 101, errors: errors}) |> html()
    assert length(String.split(many, "csv-error-row")) == 101
    assert many =~ "101 row(s) could not be imported."
    assert many =~ "The first 100 are shown."

    hundred = ctx |> page() |> Phoenix.Component.assign(:report, %Csv.Report{total: 100, errors: tl(errors)}) |> html()
    assert length(String.split(hundred, "csv-error-row")) == 101
    refute hundred =~ "are shown."
  end
end
