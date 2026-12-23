defmodule Samen.WebTest.FormBrowser do
  @moduledoc """
  A browser with no script, over `Samen.WebTest.SecurityEndpoint`: it opens a page with the CSRF check in force, finds a
  form in the served HTML by its id, and submits it with its hidden fields and what a person typed.
  """
  import ExUnit.Assertions
  import Phoenix.ConnTest

  @endpoint Samen.WebTest.SecurityEndpoint

  @doc "Open `path` as the logged-in person (`RoleHarness.log_in/1`) or go on from a served page."
  def open(%{conn: conn}, path), do: conn |> csrf() |> get(path)
  def open(%Plug.Conn{} = served, path), do: served |> recycle() |> csrf() |> get(path)

  @doc "Submit the form `id` of `served` with `typed`, and go nowhere: the answer to the POST."
  def submit(served, id, typed) do
    form = form(html_response(served, 200), id) || flunk("the page has no form #{id}")
    assert form =~ ~s(method="post")
    refute form =~ "phx-", "the form posts the same way with and without a script"
    [_, to] = Regex.run(~r/action="([^"]*)"/, form)
    hidden = for [_, name, value] <- Regex.scan(~r/<input type="hidden" name="([^"]*)" value="([^"]*)"/, form), into: %{}, do: {name, value}
    assert Map.has_key?(hidden, "_csrf_token")
    served |> recycle() |> csrf() |> post(to, Map.merge(hidden, typed))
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
