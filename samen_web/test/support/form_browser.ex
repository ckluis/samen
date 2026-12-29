defmodule Samen.WebTest.FormBrowser do
  @moduledoc """
  A browser with no script, over `Samen.WebTest.SecurityEndpoint` or the one a test names (`use_endpoint/1`): it opens a page with the CSRF check in force, finds a
  form in the served HTML by its id, and submits it with its hidden fields and what a person typed.
  """
  import ExUnit.Assertions
  import Phoenix.ConnTest, only: [dispatch: 4, dispatch: 5, html_response: 2, recycle: 1, redirected_to: 1]

  @doc "The browser of this test goes to `endpoint` from now on."
  def use_endpoint(endpoint), do: Process.put(__MODULE__, endpoint)
  defp endpoint, do: Process.get(__MODULE__, Samen.WebTest.SecurityEndpoint)

  @doc "Open `path` as the logged-in person (`RoleHarness.log_in/1`) or go on from a served page."
  def open(%{conn: conn}, path), do: conn |> csrf() |> dispatch(endpoint(), :get, path)
  def open(%Plug.Conn{} = served, path), do: served |> recycle() |> csrf() |> dispatch(endpoint(), :get, path)

  @doc "Submit the form `id` of `served` with `typed`, and go nowhere: the answer to the POST."
  def submit(served, id, typed) do
    form = form(html_response(served, 200), id) || flunk("the page has no form #{id}")
    assert form =~ ~s(method="post")
    refute form =~ "phx-", "the form posts the same way with and without a script"
    [_, to] = Regex.run(~r/action="([^"]*)"/, form)
    hidden = for [_, name, value] <- Regex.scan(~r/<input type="hidden" name="([^"]*)" value="([^"]*)"/, form), into: %{}, do: {name, value}
    assert Map.has_key?(hidden, "_csrf_token")
    # `action[key]` is `key` in `action`, as in a browser's own request
    hidden = hidden |> URI.encode_query() |> Plug.Conn.Query.decode()
    sent = Map.merge(hidden, typed, fn _name, a, b -> if is_map(a) and is_map(b), do: Map.merge(a, b), else: b end)
    served |> recycle() |> csrf() |> dispatch(endpoint(), :post, to, sent)
  end

  @doc "The page a POST led to."
  def follow(answered), do: answered |> open(redirected_to(answered)) |> html_response(200)

  @doc "The HTML of the form `id`, or `nil`."
  def form(html, id) do
    case Regex.run(~r/<form[^>]*id="#{id}".*?<\/form>/s, html) do
      [form] -> form
      nil -> nil
    end
  end

  defp csrf(conn), do: Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)
end
