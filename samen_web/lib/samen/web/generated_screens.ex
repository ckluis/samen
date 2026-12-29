# text of this file: a developer reads it, in the output of a check or a test
defmodule Samen.Web.GeneratedScreens do
  @moduledoc """
  Test macros for the list, page and form that `mix samen.gen.resource --live` writes. They ship in lib, as `Samen.RedPath`
  does, so that a generated test file is a few lines that state the fields.

      use MyApp.DataCase, async: false
      import Samen.Web.GeneratedScreens

  `field_screens/1` proves that the fields a person stated are on the three screens, and that a form saved untouched changes
  nothing. `open_screens/1` proves that a screen which is already open acts with the role its person has now.
  """

  import ExUnit.Assertions

  require Ash.Query

  alias Samen.RedPath

  @doc """
  Options: `:resource`; `:index`, `:show`, `:form` (the LiveViews); `:values` and `:refs` as in `Samen.RedPath.field_round_trip/1`;
  `:shown` (field to the text its page shows); `:listed` (the fields that are a column of the list).
  """
  defmacro field_screens(opts) do
    quote do
      @field_screens unquote(opts)

      test "the list shows its columns, and no vault value or long text" do
        Samen.Web.GeneratedScreens.assert_list!(@field_screens)
      end

      test "the page of an entry shows every field" do
        Samen.Web.GeneratedScreens.assert_page!(@field_screens)
      end

      test "the form holds every value, and saved untouched it changes none" do
        Samen.Web.GeneratedScreens.assert_form!(@field_screens)
      end

      test "the form for a new entry has a control for every field" do
        Samen.Web.GeneratedScreens.assert_new_form!(@field_screens)
      end
    end
  end

  @doc "Options: `:resource`, `:index`, `:form`, `:otp_app`, `:user` and `:membership` (the app's Identity resources)."
  defmacro open_screens(opts) do
    quote do
      @open_screens unquote(opts)

      setup do
        app = Keyword.fetch!(@open_screens, :otp_app)
        before = Application.fetch_env(app, :auth_required?)

        on_exit(fn ->
          case before do
            {:ok, value} -> Application.put_env(app, :auth_required?, value)
            :error -> Application.delete_env(app, :auth_required?)
          end
        end)
      end

      test "an open form: an admin saves (the positive control), a demoted one is refused, a suspended one is halted" do
        Samen.Web.GeneratedScreens.assert_role_now!(@open_screens, :form, "save")
      end

      test "an open list: an admin adds an entry (the positive control), a demoted one is refused, a suspended one is halted" do
        Samen.Web.GeneratedScreens.assert_role_now!(@open_screens, :index, "save_new")
      end
    end
  end

  @doc false
  def assert_list!(opts) do
    {record, _attrs, org_id} = record!(opts)
    html = html(opts[:index], mount!(opts[:index], %{"org" => org_id}))
    assert html =~ record.id

    for {name, text} <- opts[:shown] do
      if name in opts[:listed],
        do: assert(html =~ escaped(text), "the list does not show #{name}"),
        else: refute(html =~ escaped(text), "the list shows #{name}")
    end

    Samen.VaultTokenAssert.refute_vault_token(html)
  end

  @doc false
  def assert_page!(opts) do
    {record, _attrs, org_id} = record!(opts)
    html = html(opts[:show], mount!(opts[:show], %{"org" => org_id, "id" => record.id}))
    for {name, text} <- opts[:shown], do: assert(html =~ escaped(text), "the page does not show #{name} as #{inspect(text)}")
    for {name, title} <- titles(record, opts), do: assert(html =~ escaped(title), "the page does not name the entry #{name} points at")
    Samen.VaultTokenAssert.refute_vault_token(html)
  end

  @doc false
  def assert_form!(opts) do
    {record, attrs, org_id} = record!(opts)
    socket = mount!(opts[:form], %{"org" => org_id, "id" => record.id})
    html = html(opts[:form], socket)
    fields = Map.keys(opts[:values]) ++ Keyword.keys(opts[:refs] || [])

    sent =
      for field <- fields, into: %{} do
        assert html =~ ~s(name="form[#{field}]"), "the form has no control for #{field}"
        text = sent(socket.assigns.form[field].value)
        assert text != "" and html =~ escaped(text), "the form does not hold the value of #{field}"
        {to_string(field), text}
      end

    Samen.VaultTokenAssert.refute_vault_token(html)

    {:noreply, saved} = opts[:form].handle_event("save", %{"form" => sent}, socket)
    assert {:live, :redirect, _} = saved.redirected, "the untouched form was not saved: #{inspect(errors(saved))}"
    RedPath.assert_fields_read_back!(opts[:resource], record.id, org_id, Map.take(attrs, fields))
  end

  @doc false
  def assert_new_form!(opts) do
    org_id = Ash.UUID.generate()

    for {view, open} <- [{opts[:form], & &1}, {opts[:index], &event(opts[:index], &1, "new", %{})}] do
      html = html(view, open.(mount!(view, %{"org" => org_id})))
      for field <- Map.keys(opts[:values]) ++ Keyword.keys(opts[:refs] || []), do: assert(html =~ ~s(name="form[#{field}]"))
    end
  end

  @doc false
  def assert_role_now!(opts, view, save) do
    view = Keyword.fetch!(opts, view)
    org_id = Ash.UUID.generate()
    form = opts[:resource] |> Samen.Factory.attrs(org_id) |> Map.delete(:org_id) |> Map.new(fn {k, v} -> {to_string(k), v} end)
    count = fn -> opts[:resource] |> Ash.Query.filter(org_id == ^org_id) |> Ash.read!(authorize?: false) |> length() end

    open = fn ->
      {socket, membership} = opts |> person!(org_id, :admin) |> then(fn {ref, m} -> {Phoenix.Component.assign(mount!(view, %{"org" => org_id}), samen_principal_ref: ref), m} end)
      Application.put_env(opts[:otp_app], :auth_required?, true)
      {socket, membership}
    end

    before = count.()
    {socket, _membership} = open.()
    event(view, socket, save, %{"form" => form})
    assert count.() == before + 1, "an admin's entry was not saved"

    for {change, access} <- [{%{role: :viewer}, :ok}, {%{status: "suspended"}, :denied}] do
      Application.put_env(opts[:otp_app], :auth_required?, false)
      {socket, membership} = open.()
      membership |> Ash.Changeset.for_update(:update, change, authorize?: false) |> Ash.update!()
      socket = event(view, socket, save, %{"form" => form})
      assert count.() == before + 1, "an entry was saved after #{inspect(change)}"
      assert socket.redirected == nil
      assert socket.assigns.access == access
    end
  end

  # --- driving a LiveView without an endpoint: its own mount, events through its lifecycle hooks, its own render -------

  defp mount!(view, params) do
    socket = %Phoenix.LiveView.Socket{}

    socket = %{
      socket
      | assigns: Map.put(socket.assigns, :flash, %{}),
        private: Map.put(socket.private, :lifecycle, %Phoenix.LiveView.Lifecycle{})
    }

    {:ok, socket} = view.mount(params, %{}, socket)
    socket
  end

  defp event(view, socket, name, params) do
    case Phoenix.LiveView.Lifecycle.handle_event(name, params, socket) do
      {:halt, socket} ->
        socket

      {:cont, socket} ->
        {:noreply, socket} = view.handle_event(name, params, socket)
        socket
    end
  end

  defp html(view, socket) do
    socket.assigns |> Map.put(:__changed__, %{}) |> view.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end

  defp record!(opts) do
    org_id = Ash.UUID.generate()
    attrs = RedPath.field_attrs(opts[:resource], org_id, opts[:values], opts[:refs] || [])
    {Samen.Factory.create!(opts[:resource], attrs, authorize?: false), attrs, org_id}
  end

  # What the page calls each entry a reference points at: its name, or the start of its id.
  defp titles(record, opts) do
    for {field, target} <- opts[:refs] || [] do
      entry = Ash.get!(target, Map.fetch!(record, field), authorize?: false)
      {field, Samen.UI.Value.title(entry, opts[:ref_titles][field])}
    end
  end

  # A person with a membership of the organisation; the screen resolves their role from it, as for a real session.
  defp person!(opts, org_id, role) do
    user = Samen.Factory.create!(opts[:user], %{org_id: org_id, handle: "p-#{System.unique_integer([:positive])}", status: "active"}, authorize?: false)
    membership = Samen.Factory.create!(opts[:membership], %{org_id: org_id, user_id: user.id, role: role, status: "active"}, authorize?: false)
    {{:user, user.id}, membership}
  end

  # The text a browser sends for a value.
  defp sent(%DateTime{} = value), do: "datetime-local" |> Phoenix.HTML.Form.normalize_value(value) |> escape_free()
  defp sent(value), do: value |> Samen.UI.Value.input() |> to_string()

  defp escape_free({:safe, text}), do: IO.iodata_to_binary(text)

  defp escaped(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp errors(socket), do: socket.assigns[:form] && socket.assigns.form.errors
end
