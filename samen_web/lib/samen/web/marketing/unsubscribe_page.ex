defmodule Samen.Web.Marketing.UnsubscribePage do
  @moduledoc """
  Unsubscribing from marketing emails with the link in one of them (ADR-014 §7), without signing in.

    * Opening the link (`GET`) asks and changes nothing: mail scanners open links too.
    * `POST` unsubscribes. It is the button of the page, and also what a mail program sends for its own unsubscribe button (RFC 8058).
      Neither carries a session or a CSRF token: the signed link is the proof, and it can only stop emails.
    * The answer never says who the person is, and a link that is not valid says nothing about why.
    * What could not be written is a `503`, never a confirmation.

  A mail provider sends the requests of many people from a few addresses, so the limit (`:unsubscribe_link` of `Samen.Web.RateLimit`)
  counts per link and not per address. A link that is not valid reads nothing from the database.
  """
  use Gettext, backend: Samen.Web.Gettext

  import Plug.Conn

  alias Samen.Marketing.Unsubscribe
  alias Samen.Web.RateLimit

  @spec show(Plug.Conn.t(), term(), keyword()) :: Plug.Conn.t()
  def show(conn, token, opts) do
    case Unsubscribe.verify(opts[:domain], token) do
      {:ok, _claims} -> html(conn, 200, opts, question())
      {:error, reason} -> refused(conn, opts, reason)
    end
  end

  @spec confirm(Plug.Conn.t(), term(), keyword()) :: Plug.Conn.t()
  def confirm(conn, token, opts) do
    with {:ok, claims} <- Unsubscribe.verify(opts[:domain], token),
         :ok <- RateLimit.check(:unsubscribe_link, :send, claims.send_id),
         :ok <- Unsubscribe.confirm(opts[:domain], claims) do
      html(conn, 200, opts, paragraph(gettext("You are unsubscribed. You will get no more of these emails."), "status") <> scope())
    else
      {:error, reason} -> refused(conn, opts, reason)
    end
  end

  # It counts for the record the email was sent to, and the person has to know that.
  defp scope, do: "<p>" <> escaped(gettext("If your address is stored here more than once, another entry can still get emails. The link in those emails stops them.")) <> "</p>"

  # The form goes to the address of the page.
  defp question do
    """
    <p>#{escaped(gettext("Do you want to stop getting these emails?"))}</p>
    <form method="post"><button type="submit">#{escaped(gettext("Unsubscribe"))}</button></form>
    """
  end

  defp refused(conn, opts, :invalid_link),
    do: html(conn, 404, opts, paragraph(gettext("This link is not valid. Please use the link in the email, complete and unchanged."), "alert"))

  defp refused(conn, opts, :rate_limited), do: html(conn, 429, opts, paragraph(gettext("Too many requests. Please try again in a minute."), "alert"))

  defp refused(conn, opts, _unavailable),
    do: html(conn, 503, opts, paragraph(gettext("This did not work, and you are not unsubscribed yet. Please try again later."), "alert"))

  defp paragraph(text, role), do: "<p role=\"#{role}\">" <> escaped(text) <> "</p>"
  defp escaped(text), do: Plug.HTML.html_escape(text)

  defp html(conn, status, opts, body) do
    conn
    |> put_resp_content_type("text/html")
    |> put_resp_header("cache-control", "no-store")
    # the address of the page is the link: it goes to no search engine and to no other site
    |> put_resp_header("x-robots-tag", "noindex, nofollow")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("content-security-policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
    |> send_resp(status, document(Map.get(Map.new(opts[:labels] || %{}), :title, gettext("Unsubscribe")), body))
  end

  defp document(title, body) do
    title = title |> to_string() |> Plug.HTML.html_escape()

    """
    <!doctype html>
    <html lang="#{Samen.Web.Language.tag()}">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>#{title}</title>
    <style>
    :root{color-scheme:light dark}
    body{margin:0;padding:2rem 1rem;font:16px/1.5 system-ui,-apple-system,sans-serif}
    main{max-width:32rem;margin:0 auto}
    h1{font-size:1.4rem;margin:0 0 1rem}
    button{font:inherit;padding:.6rem 1.2rem}
    </style>
    </head>
    <body><main>
    <h1>#{title}</h1>
    #{body}
    </main></body>
    </html>
    """
  end
end
