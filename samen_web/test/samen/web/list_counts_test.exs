defmodule Samen.Web.ListCountsTest do
  @moduledoc "A list says how long it is, can be narrowed to one value of a field, and says when it stops."
  use Samen.WebTest.DataCase, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.Scopes.Crm.Company
  alias Samen.Web.{ListLive, ListState, Page, Reads}
  alias Samen.Web.Files.UploadLive
  alias Samen.Web.Operator.DeskLive
  alias Samen.Web.Support.TicketsLive
  alias Samen.WebTest.{Crowd, Seeds}

  defp companies!(org, n), do: for(i <- 1..n, do: Company |> Ash.Changeset.for_create(:create, %{org_id: org, name: "Firm #{i}"}, authorize?: false) |> Ash.create!())
  defp scope(org), do: Samen.Web.Mount.scope(build_mount(:crm), org)
  defp page(org, state, opts \\ []), do: Reads.page!(Company, state, [scope: scope(org), filter_fields: [:name], count: true] ++ opts)

  describe "the number of a list" do
    test "is that of the whole list with its filter, on every page, and of this organization alone" do
      org = Ash.UUID.generate()
      companies!(org, 12)
      companies!(Ash.UUID.generate(), 3)
      first = page(org, %ListState{page_size: 5, sort: {:name, :asc}})
      assert {length(first.items), first.total_estimate} == {5, 12}
      last = page(org, %ListState{page_size: 5, sort: {:name, :asc}, cursor: Reads.cursor_for(List.last(first.items), {:name, :asc})})
      assert last.total_estimate == 12
      assert page(org, %ListState{page_size: 2, filter: "firm 1"}).total_estimate == 4
    end

    test "costs no statement when every row is on the page, and is not read unless it is asked for" do
      org = Ash.UUID.generate()
      companies!(org, 4)
      {page, one} = Crowd.statements(fn -> page(org, %ListState{page_size: 5}) end)
      {_page, two} = Crowd.statements(fn -> page(org, %ListState{page_size: 3}) end)
      assert page.total_estimate == 4
      assert length(two) == length(one) + 1
      assert Reads.page!(Company, %ListState{page_size: 3}, scope: scope(org)).total_estimate == nil
    end

    test "is shown with a plus where it is not the whole" do
      count = fn page -> render_component(&Samen.UI.list_count/1, page: page) end
      assert count.(%Page{items: [1], total_estimate: 12}) =~ ">12<"
      assert count.(%Page{items: [1], total_estimate: Reads.most_counted() + 1}) =~ ">10000+<"
      assert count.(%Page{items: [1, 2], has_more: true}) =~ ">2+<"
      assert count.(%Page{items: [1, 2]}) =~ ">2<"
    end
  end

  test "a list without pages says that it stops, and a shorter one says nothing" do
    assert render_component(&Samen.UI.list_cut/1, shown: Enum.to_list(1..200)) =~ "The list stops at 200."
    refute render_component(&Samen.UI.list_cut/1, shown: Enum.to_list(1..199)) =~ "stops"
  end

  describe "the inbox" do
    setup do
      org = Seeds.seed_all().org_id
      for {subject, status, priority, hours} <- [{"Middle", :closed, :urgent, -2}, {"Newest", :open, :urgent, -1}, {"Oldest", :open, :low, -3}], do: ticket!(org, subject, status, priority, hours)
      socket = %Phoenix.LiveView.Socket{} |> Phoenix.Component.assign(samen_mount: build_mount(:support), samen_acting_as: false) |> TicketsLive.load(org)
      %{socket: socket}
    end

    defp ticket!(org, subject, status, priority, hours) do
      Samen.WebTest.Support.Ticket
      |> Ash.Changeset.for_create(:create, %{org_id: org, subject: subject, status: status, priority: priority}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:inserted_at, DateTime.add(DateTime.utc_now(), hours, :hour))
      |> Ash.create!()
    end

    defp event(socket, name, params), do: ListLive.handle_list_event(name, params, socket) |> elem(1)
    defp subjects(socket), do: for(t <- socket.assigns.page.items, t.subject in ~w(Oldest Middle Newest), do: t.subject)

    test "has the newest ticket first", %{socket: socket} do
      assert subjects(socket) == ~w(Newest Middle Oldest)
    end

    test "can be narrowed by status and by priority, and shown whole again", %{socket: socket} do
      open = event(socket, "choose", %{"only" => %{"status" => "open", "priority" => ""}})
      assert subjects(open) == ~w(Newest Oldest)
      assert render_html(TicketsLive, open.assigns) =~ ~r/<option value="open" selected/
      assert socket |> event("choose", %{"only" => %{"status" => "open", "priority" => "urgent"}}) |> subjects() == ~w(Newest)

      none = event(socket, "choose", %{"only" => %{"status" => "on_hold"}})
      html = render_html(TicketsLive, none.assigns)
      assert html =~ "Nothing in this list is what you chose." and html =~ ~s(phx-click="clear_filters")
      refute html =~ "No tickets yet."
      assert none |> event("clear_filters", %{}) |> subjects() == ~w(Newest Middle Oldest)
    end

    test "a field or a value that is no choice narrows nothing", %{socket: socket} do
      for only <- [%{"org_id" => "x"}, %{"status" => "no_such_status"}, %{"subject" => "Newest"}, %{"status" => ["open"]}],
          do: assert(socket |> event("choose", %{"only" => only}) |> subjects() == ~w(Newest Middle Oldest), inspect(only))
    end
  end

  test "the choices of a page are values its records can have" do
    for {view, resource} <- [{TicketsLive, Samen.WebTest.Support.Ticket}, {DeskLive, Samen.WebTest.Support.Ticket}, {UploadLive, Samen.Scopes.Primitives.File}],
        {field, values} <- view.__list_config__().choices do
      assert Enum.sort(values) == Enum.sort(Ash.Resource.Info.attribute(resource, field).constraints[:one_of]), inspect({view, field})
    end
  end
end
