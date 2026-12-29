# text of this file: a page for the developer, on a development machine only
defmodule Samen.Web.DevMailboxController do
  @moduledoc false
  # The development mailbox: `GET /dev/mailbox` lists the messages `Samen.Delivery.LocalSink` captured, newest
  # first, and `GET /dev/mailbox/:id` shows one with its subject, its text body and its action link as a real link.
  # A plain controller and plain HTML (no LiveView, no layout, no session), so it answers the same to a browser and
  # to a script.
  #
  # Mounted by `Samen.Web.Router.samen_dev_mailbox_routes/0`, which expands to no routes unless
  # `config :samen_web, dev_mailbox: true` is set when the router is compiled. A production build refuses to start
  # with that flag set (`Samen.Delivery.ProdGuard`).
  #
  # The page shows what the sink kept: subject, text body, action link, capture time and the opaque ids the sink
  # logs. The sink's envelope carries no recipient address, so none is shown.
  use Phoenix.Controller, formats: [:html]

  import Plug.Conn

  alias Samen.Delivery.LocalSink

  def index(conn, _params) do
    base = "/" <> Enum.join(conn.path_info, "/")

    rows =
      for m <- LocalSink.messages() do
        ~s(<li><a href="#{esc(base)}/#{esc(m.id)}">#{esc(m.subject || "(no subject)")}</a> ) <>
          ~s(<small>#{esc(stamp(m.captured_at))} · #{esc(m.template || "mail")}</small></li>)
      end

    page(conn, "Development mailbox", """
    <h1>Development mailbox</h1>
    <p>#{length(rows)} captured message(s), newest first. Nothing here was delivered.</p>
    <ul id="mailbox-list">#{Enum.join(rows)}</ul>
    """)
  end

  def show(conn, %{"id" => id}) do
    # where the pages are mounted: this page's own path without its message id
    base = "/" <> (conn.path_info |> Enum.drop(-1) |> Enum.join("/"))

    case LocalSink.message(id) do
      nil ->
        conn |> put_status(404) |> page("Not found", "<h1>No such message</h1><p><a href=\"#{esc(base)}\">Back to the mailbox</a></p>")

      m ->
        page(conn, m.subject || "Message", """
        <p><a href="#{esc(base)}">Back to the mailbox</a></p>
        <h1 id="mail-subject">#{esc(m.subject || "(no subject)")}</h1>
        <p><small>#{esc(stamp(m.captured_at))} · #{esc(m.template || "mail")} · message #{esc(m.id)} · recipient #{esc(m.to_subscriber_id)}</small></p>
        #{link(m.action_link)}
        <pre id="mail-text">#{esc(m.text_body || "")}</pre>
        """)
    end
  end

  defp link(link) when is_binary(link) do
    if safe_href?(link),
      do: ~s(<p id="mail-link"><a href="#{esc(link)}">#{esc(link)}</a></p>),
      else: ""
  end

  defp link(_), do: ""

  # A link the page makes clickable is an http(s) address (any case of the scheme) or a site path: "/" followed by a
  # character that is neither "/" nor "\\". Whitespace and control characters anywhere make it text only.
  defp safe_href?(link) do
    not Regex.match?(~r/[\x00-\x20\x7f]/, link) and
      (Regex.match?(~r{\Ahttps?://}i, link) or Regex.match?(~r{\A/[^/\\]}, link))
  end

  # date: a page for the developer, which a program reads too
  defp stamp(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp stamp(_), do: ""

  defp esc(nil), do: ""
  defp esc(value), do: value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp page(conn, title, body) do
    html = """
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <title>#{esc(title)}</title>
    <style>body{font:16px/1.5 system-ui,sans-serif;max-width:46rem;margin:2rem auto;padding:0 16px}pre{white-space:pre-wrap;background:#f4f4f5;padding:12px;border-radius:6px}li{margin:6px 0}</style>
    </head><body>#{body}</body></html>
    """

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("text/html")
    |> send_resp(conn.status || 200, html)
  end
end
