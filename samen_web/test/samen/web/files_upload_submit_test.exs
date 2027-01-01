defmodule Samen.Web.FilesUploadSubmitTest do
  @moduledoc """
  The upload page from the browser's side: a signed-in member picks a file and presses Upload.

  LiveView keeps an uploaded file in a channel process and hands it to the page through `consume_uploaded_entries/3`.
  `Channel` below answers as that process does, so the page's own `handle_event("upload", …)` runs from the entry to the
  stored row and what the person is told. Without it the page's answer to a successful upload was never exercised: it
  stored the file and said "no file selected".
  """
  use Samen.WebTest.DataCase, async: false

  alias Phoenix.LiveView.UploadConfig
  alias Samen.Files.Storage.Local
  alias Samen.Scopes.Primitives.File, as: FileResource
  alias Samen.Web.Files.UploadLive
  alias Samen.WebTest.RoleHarness, as: H

  @submit_off ~r/<button[^>]* disabled[^>]*id="upload-submit"/

  defmodule Channel do
    @moduledoc "Stands in for `Phoenix.LiveView.UploadChannel`: hands over the received file once."
    use GenServer

    def start_link(path), do: GenServer.start_link(__MODULE__, path)
    @impl true
    def init(path), do: {:ok, path}
    @impl true
    def handle_call(:consume_start, _from, path), do: {:reply, {:ok, %{path: path}}, path}
    def handle_call(:consume_done, _from, path), do: {:reply, :ok, path}
  end

  setup do
    ctx = H.setup_accounts()
    root = Path.join(System.tmp_dir!(), "files_submit_#{System.unique_integer([:positive])}")
    Elixir.File.mkdir_p!(root)
    prev = Application.get_env(:samen_core, Samen.Files, [])

    on_exit(fn ->
      Application.put_env(:samen_core, Samen.Files, prev)
      Elixir.File.rm_rf!(root)
    end)

    configure(root)
    Map.put(ctx, :root, root)
  end

  defp configure(root, extra \\ []) do
    base = [
      file_module: FileResource,
      repo: Samen.WebTest.Repo,
      storage: Local,
      storage_config: %{root: root},
      allowed_content_types: ~w(text/plain),
      max_bytes: 1_048_576
    ]

    Application.put_env(:samen_core, Samen.Files, Keyword.merge(base, extra))
  end

  defp page(ctx) do
    socket = H.live_socket(H.log_in(ctx.member), UploadLive, "/files", ctx.org_id)
    H.params(UploadLive, socket, %{})
  end

  defp put_conf(socket, conf),
    do: %{socket | assigns: Map.update!(socket.assigns, :uploads, &Map.put(&1, :file_upload, conf))}

  defp choose(socket, name, type, size) do
    entry = %{"ref" => "0", "name" => name, "type" => type, "size" => size, "last_modified" => 0}
    {_, conf} = UploadConfig.put_entries(socket.assigns.uploads.file_upload, [entry])
    put_conf(socket, conf)
  end

  # The file has arrived: the channel holds it and the entry is done.
  defp arrived(socket, content) do
    path = Path.join(System.tmp_dir!(), "live_upload_#{System.unique_integer([:positive])}")
    Elixir.File.write!(path, content)
    on_exit(fn -> Elixir.File.rm(path) end)
    {:ok, pid} = Channel.start_link(path)

    conf = socket.assigns.uploads.file_upload
    conf = %{conf | entry_refs_to_pids: Map.put(conf.entry_refs_to_pids, "0", pid)}
    put_conf(socket, UploadConfig.update_progress(conf, "0", 100))
  end

  defp submit(socket), do: H.event(UploadLive, "upload", %{}, socket)
  defp html(socket), do: render_html(UploadLive, socket.assigns)

  test "UPLOADTOLD a file that was stored is reported as stored, and is in the list", ctx do
    socket = ctx |> page() |> choose("zebra-notes.txt", "text/plain", 5) |> arrived("hello") |> submit()

    assert socket.assigns.upload_error == nil
    assert %{status: :quarantined, filename: "zebra-notes.txt"} = file = socket.assigns.upload_result
    assert {:ok, "hello"} = Local.get(file.storage_key, %{root: ctx.root})
    assert html(socket) =~ ~s(id="upload-success")
    assert html(socket) =~ "zebra-notes.txt"
  end

  test "UPLOADNOSCANNER the page says whether files will ever open: not in an app without a virus scanner", ctx do
    assert ctx |> page() |> html() =~ ~s(id="no-scanner")

    configure(ctx.root, scanner: Samen.Files.Scanner.Noop)
    refute ctx |> page() |> html() =~ ~s(id="no-scanner")
    socket = ctx |> page() |> choose("a.txt", "text/plain", 5) |> arrived("hello") |> submit()
    assert html(socket) =~ ~s(id="upload-scan-running")
  end

  test "UPLOADREFUSED a file of a type the app does not take is refused in words, without a warning in the log", ctx do
    socket = ctx |> page() |> choose("x.bin", "application/x-thing", 5) |> arrived("hello")

    {socket, log} = ExUnit.CaptureIO.with_io(:stderr, fn -> submit(socket) end)
    assert socket.assigns.upload_error =~ "application/x-thing"
    assert socket.assigns.upload_result == nil
    refute log =~ "consuming uploads requires"
    assert Elixir.File.ls!(ctx.root) == []
  end

  test "UPLOADPERSON the stored file names the person who uploaded it", ctx do
    socket = ctx |> page() |> choose("a.txt", "text/plain", 5) |> arrived("hello") |> submit()
    assert socket.assigns.upload_result.uploaded_by_id == socket.assigns.acting_scope.actor.id
    assert is_binary(socket.assigns.upload_result.uploaded_by_id)
  end

  test "UPLOADTOOLARGE a file over the limit is named when it is picked, and pressing Upload answers in words", ctx do
    configure(ctx.root, max_bytes: 2_097_152)
    socket = ctx |> page() |> choose("big.txt", "text/plain", 2_097_153)
    assert html(socket) =~ "file exceeds the 2 MB size limit"
    assert html(socket) =~ @submit_off

    socket = submit(socket)
    assert socket.assigns.upload_error == "file exceeds the 2 MB size limit"
    assert Elixir.File.ls!(ctx.root) == []

    # control: one byte less is offered
    socket = ctx |> page() |> choose("fits.txt", "text/plain", 2_097_152)
    refute html(socket) =~ "size limit"
    refute html(socket) =~ @submit_off
  end

  test "UPLOADUNFINISHED Upload pressed before the file arrived does not take the page down", ctx do
    socket = ctx |> page() |> choose("a.txt", "text/plain", 5) |> submit()
    assert socket.assigns.upload_error =~ "has not arrived"
  end

  test "UPLOADCANCEL a picked file can be taken back; a ref the page does not hold changes nothing", ctx do
    socket = ctx |> page() |> choose("a.txt", "text/plain", 5)
    assert html(socket) =~ "a.txt"

    kept = H.event(UploadLive, "cancel-upload", %{"ref" => "77"}, socket)
    assert html(kept) =~ "a.txt"
    refute html(H.event(UploadLive, "cancel-upload", %{"ref" => "0"}, socket)) =~ "a.txt"
  end

  test "UPLOADUNREADY a deployment that cannot take files says so instead of offering a form", ctx do
    socket = page(ctx)
    assert html(socket) =~ ~s(id="upload-form")
    assert html(socket) =~ "up to 1 MB. Accepted: .txt."

    for missing <- [[file_module: nil], [allowed_content_types: []], [storage: Samen.Files.Storage.S3]] do
      configure(ctx.root, missing)
      assert html(socket) =~ ~s(id="upload-unavailable"), inspect(missing)
      refute html(socket) =~ ~s(id="upload-form"), inspect(missing)

      refused = socket |> choose("a.txt", "text/plain", 5) |> arrived("hello") |> submit()
      assert refused.assigns.upload_error =~ "not configured"
      assert Elixir.File.ls!(ctx.root) == []
    end
  end
end
