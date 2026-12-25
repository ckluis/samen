defmodule Samen.Web.UnsubscribePageTest do
  @moduledoc """
  The link to unsubscribe in a marketing email (ADR-014 §7), through a host's router: opening it asks, a POST without a session
  unsubscribes, and no answer says who the person is.
  """
  use Samen.WebTest.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Plug.Conn, only: [get_resp_header: 2, put_req_header: 3]
  import Plug.Test, only: [conn: 2, conn: 3]
  import Samen.VaultTokenAssert

  alias Samen.Marketing.{Consent, Unsubscribe}
  alias Samen.Web.RateLimit
  alias Samen.WebTest.Marketing.{ConsentEvent, Subscriber, Suppression}
  alias Samen.WebTest.{Repo, Seeds, UnsubscribeRouter}

  setup do
    keys = [Samen.Delivery.AuthMailer, Unsubscribe]
    before = for key <- keys, do: {key, Application.fetch_env(:samen_core, key)}
    RateLimit.reset()

    on_exit(fn ->
      RateLimit.reset()
      Application.delete_env(:samen_web, RateLimit)

      for {key, value} <- before do
        with {:ok, value} <- value, do: Application.put_env(:samen_core, key, value), else: (:error -> Application.delete_env(:samen_core, key))
      end
    end)

    Application.put_env(:samen_core, Samen.Delivery.AuthMailer, base_url: "https://app.example.test")
    Application.put_env(:samen_core, Unsubscribe, paths: %{Samen.WebTest.Marketing => "/unsubscribe"})

    %{org_id: org_id, marketing: %{active_subscriber: person}} = Seeds.seed_all()
    claims = %{org_id: org_id, kind: :subscriber, person_id: person.id, send_id: Ash.UUID.generate()}
    {:ok, link} = Unsubscribe.link(Samen.WebTest.Marketing, claims)
    %{org_id: org_id, person: person, claims: claims, path: URI.parse(link).path}
  end

  defp call(conn), do: UnsubscribeRouter.call(conn, UnsubscribeRouter.init([]))
  defp open(path), do: call(conn(:get, path))
  defp press(path), do: call(conn(:post, path))

  defp state(ctx) do
    {:ok, consent} = Consent.state_result(ConsentEvent, ctx.org_id, ctx.person.id)
    entries = Repo.aggregate(from(l in Suppression, where: l.subscriber_id == ^ctx.person.id and l.reason == ^:unsubscribed), :count)
    {Repo.get!(Subscriber, ctx.person.id).status, consent == :withdrawn, entries}
  end

  @subscribed {:active, false, 0}
  @gone {:unsubscribed, true, 1}

  test "opening the link asks with one button and changes nothing; the button unsubscribes, and doing it again is fine", ctx do
    page = open(ctx.path)
    assert page.status == 200
    assert page.resp_body =~ ~s(<form method="post"><button type="submit">Unsubscribe</button></form>)
    # mail scanners open links, also without the body
    conn(:head, ctx.path) |> Plug.Head.call([]) |> call()
    assert state(ctx) == @subscribed

    for _ <- 1..2 do
      done = press(ctx.path)
      assert done.status == 200
      assert done.resp_body =~ "You are unsubscribed."
      assert state(ctx) == @gone
    end
  end

  test "a mail program's own unsubscribe button works: a POST without a session (RFC 8058)", ctx do
    answer =
      conn(:post, ctx.path, "List-Unsubscribe=One-Click")
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> call()

    assert answer.status == 200
    assert get_resp_header(answer, "set-cookie") == []
    assert state(ctx) == @gone
  end

  test "a link that is not valid changes nothing, whoever's it is", ctx do
    for path <- [String.slice(ctx.path, 0..-2//1), ctx.path <> "x", "/unsubscribe/" <> String.duplicate("A", 108), "/no-marketing" <> String.replace_prefix(ctx.path, "/unsubscribe", "")],
        answer <- [open(path), press(path)] do
      assert {path, answer.status} == {path, 404}
      assert answer.resp_body =~ "This link is not valid."
    end

    assert state(ctx) == @subscribed
  end

  test "what could not be written is never confirmed", ctx do
    Repo.query!("ALTER TABLE wmv_consent_event RENAME TO outage")
    {answer, _log} = with_log(fn -> press(ctx.path) end)
    Repo.query!("ALTER TABLE outage RENAME TO wmv_consent_event")
    assert answer.status == 503
    assert answer.resp_body =~ "you are not unsubscribed yet"
    refute answer.resp_body =~ "You are unsubscribed."
    assert state(ctx) == @subscribed
    # CONTROL
    assert press(ctx.path).status == 200
  end

  test "no answer names the person, is kept, or gives the link to another site", ctx do
    for answer <- [open(ctx.path), press(ctx.path), open(ctx.path <> "x")] do
      refute answer.resp_body =~ Seeds.active_subscriber_email()
      refute answer.resp_body =~ ctx.person.id
      refute_vault_token(answer.resp_body)
      assert get_resp_header(answer, "cache-control") == ["no-store"]
      assert get_resp_header(answer, "referrer-policy") == ["no-referrer"]
      assert get_resp_header(answer, "x-robots-tag") == ["noindex, nofollow"]
      assert [policy] = get_resp_header(answer, "content-security-policy")
      assert policy =~ "default-src 'none'" and policy =~ "form-action 'self'"
    end

    # the app's own heading is text, not markup
    assert open("/no-marketing/x").resp_body =~ "<h1>&lt;Acme&gt;</h1>"
  end

  test "the limit counts one link, not the address the requests come from", ctx do
    Application.put_env(:samen_web, RateLimit, limits: %{unsubscribe_link: {1, Samen.WebTest.OpenWindow.ms()}})
    assert press(ctx.path).status == 200
    assert press(ctx.path).status == 429
    {:ok, link} = Unsubscribe.link(Samen.WebTest.Marketing, %{ctx.claims | send_id: Ash.UUID.generate()})
    assert press(URI.parse(link).path).status == 200
  end
end
