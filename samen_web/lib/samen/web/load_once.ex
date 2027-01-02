defmodule Samen.Web.LoadOnce do
  # The pages that load in both callbacks without it, each with its reason. `Samen.Web.LoadOnceTest` names a page that is neither here nor uses it.
  @left_alone [
    # text: a developer reads it, in the documentation
    {"Samen.Web.Chat.ThreadLive", "it may subscribe to its conversation only after the load let the person in, so its second load is what shows a message sent in between"}
  ]

  @moduledoc """
  A page that loads in `mount/3` and again in `handle_params/3` reads everything four times to be opened once: LiveView renders the page
  for the browser's request, then the browser connects and the page is mounted again, and each time `handle_params/3` follows `mount/3`.

      def mount(params, session, socket) do
        org_id = …
        {:ok, LoadOnce.mounted(socket, session, org_id, &load(&1, org_id))}
      end

      def handle_params(params, uri, socket) do
        org_id = …
        {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(&1, org_id))}
      end

  `asked` is everything the load depends on (the organisation, the id of the record, the filters).

    * **`handle_params/3` right after `mount/3`** loads only when it asks for something else. Every later call loads, so a navigation always
      shows what the database has then. It is `mount/3` that loads, because a page rendered inside another one has no `handle_params/3`.
    * **The mount of the connection** runs the whole load again: who acts is resolved again, and the guards of the page are attached.
      Only the reads that go through `Samen.Web.Reads.Guard` answer what they answered for the request, once, when it is at most ten seconds
      ago, in the same browser session, for the same page, question and acting person, and in the same order. From the first read that differs
      on, all of them ask the database.

  What the request read is kept in the memory of this node only (`Samen.Web.LoadOnce.Kept`), up to one megabyte for a page and 64 for all of them. A connection to
  another node, or a later one after a lost connection, reads as if nothing was kept.

  Nothing is kept of a page on the operator plane. What an operator reads there depends on the impersonation session and on reveal grants, which can end
  between the two, so its connection asks for them again with everything else.

  A page that subscribes to messages does so before it loads, and says `reuse: false`: its connection reads for itself, because a message sent
  between the request and the connection reached nobody. It still loads once for each of the two.

  A person's membership (`Samen.Web.Settings.Reads.current_membership_result/4`) is read again for the connection, on every page.

  The pages that load in both callbacks and do not use it:

  #{Enum.map_join(@left_alone, "\n", fn {page, reason} -> "    * `#{page}`: #{reason}" end)}
  """

  import Phoenix.LiveView, only: [connected?: 1, put_private: 3]

  alias Samen.Web.LoadOnce.Kept
  alias Samen.Web.Mount

  # who may do what is asked again for the connection, never answered from the request
  @never_kept [:settings_current_membership, :current_org_spine_authorized_orgs]

  @doc """
  Runs `load` and, for a page of the router, remembers for the next `params/3` what was loaded, and for the connection what was read.
  With `reuse: false` nothing is handed to the connection.
  """
  @spec mounted(Phoenix.LiveView.Socket.t(), map(), term(), (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t()), reuse: boolean()) :: Phoenix.LiveView.Socket.t()
  def mounted(socket, session, asked, load, opts \\ [])
  def mounted(%{router: nil} = socket, _session, _asked, load, _opts), do: load.(socket)

  def mounted(socket, session, asked, load, opts) do
    # a list starts as its address says (`Samen.Web.ListLive`), so another address is another question
    key = key(socket, session, {asked, socket.private[:samen_list_address]})

    socket =
      cond do
        not Keyword.get(opts, :reuse, true) or operator?(socket.assigns[:samen_mount]) ->
          load.(socket)

        connected?(socket) ->
          with_reads({:answer, Kept.take(key)}, fn -> load.(socket) end) |> elem(0)

        true ->
          {socket, reads} = with_reads({:record, []}, fn -> load.(socket) end)
          with {:record, reads} <- reads, do: Kept.put(key, Enum.reverse(reads))
          socket
      end

    put_private(socket, :samen_loaded, {:asked, asked})
  end

  @doc false
  @spec left_alone() :: [{String.t(), String.t()}]
  def left_alone, do: @left_alone

  @doc "Runs `load`, unless `mounted/4` did so just before for the same `asked`."
  @spec params(Phoenix.LiveView.Socket.t(), term(), (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t())) :: Phoenix.LiveView.Socket.t()
  def params(socket, asked, load) do
    loaded = socket.private[:samen_loaded]
    socket = put_private(socket, :samen_loaded, nil)
    if loaded == {:asked, asked}, do: socket, else: load.(socket)
  end

  @doc """
  What `fun` reads, or while `mounted/4` loads for a connection what the request read under this `name` and `scope`. Every read of
  `Samen.Web.Reads.Guard` goes through here; a page names a read of its own that does not go through the guard. A read inside a read is part of it.
  """
  @spec read(atom(), term(), (-> value)) :: value when value: term()
  def read(name, _scope, fun) when name in @never_kept, do: fun.()

  def read(name, scope, fun) do
    if operator?(scope), do: failed()

    case Process.get(__MODULE__) do
      nil ->
        fun.()

      {:record, reads} ->
        # while it runs, what it reads itself is not recorded; one that raises leaves it so, and nothing of this load is kept
        Process.put(__MODULE__, {:answer, []})
        value = fun.()
        unless Process.get(__MODULE__) == :failed, do: Process.put(__MODULE__, {:record, [{name, scope, value} | reads]})
        value

      {:answer, [{^name, ^scope, value} | reads]} ->
        Process.put(__MODULE__, {:answer, reads})
        value

      {:answer, _another} ->
        Process.put(__MODULE__, {:answer, []})
        fun.()

      :failed ->
        fun.()
    end
  end

  @doc "A read of this load failed and something was shown in its place, or its answer may not outlast it: nothing of the load is kept, and the connection reads again."
  @spec failed() :: :ok
  def failed do
    if Process.get(__MODULE__), do: Process.put(__MODULE__, :failed)
    :ok
  end

  # the plane of the page, or of who reads: a page of an app may not have the mount of the framework
  defp operator?(%Mount{plane: %{kind: kind}}), do: kind == :operator
  defp operator?(%Samen.Scope{actor: %{plane: plane}}), do: plane == :operator
  defp operator?(_scope), do: false

  defp with_reads(reads, fun) do
    Process.put(__MODULE__, reads)
    {fun.(), Process.get(__MODULE__)}
  after
    Process.delete(__MODULE__)
  end

  # the session has the sign-in and the mount of the page (its plane); the browser's token in it tells two browsers of one person apart
  defp key(socket, session, asked),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({socket.view, socket.assigns[:samen_mount], session, asked}, [:deterministic]))
end
