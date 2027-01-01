# The generated app's signed-in journey, walked over HTTP with sign-in ENFORCED.
#
# `gen_app_flagship_probe.exs` copies this file (and `gen_journey_frontier.exs`, when there is one) into the freshly generated web + API
# app and runs it in a SECOND boot of that app: `MIX_ENV=test mix run --no-start gen_app_journey.exs`. The server is
# on a scratch port with a real database pool and the tenant-auth gate ARMED, as production runs it. Every request is
# real HTTP (`:httpc`, `autoredirect: false`), one hand-rolled cookie jar per person (anonymous, owner, teammate,
# stranger, operator), CSRF tokens read from the pages. No websocket client (one raw upgrade check aside), no browser,
# no new dependency. The script never calls a kernel auth function to get past a step: whatever a person does here, a
# person could do through the app's own pages.
#
# The only runtime overrides it applies, printed at start: the endpoint's server flag and port, the repo pool, the key
# directory, `start_repo?`, and the gate (`auth_required?: true`). A mail-delivery override
# (`config :samen_core, :delivery_env`, or a delivery variable in the environment) stops the run.
#
# THE FRONTIER. Every strand is complete, so there is no frontier file and every step must pass. While a strand was not
# complete, the step that could not pass was declared in `gen_journey_frontier.exs`: per strand, the first step
# that fails and the text its failure must contain (or the step of another strand that blocks the whole strand).
#   * every step before a strand's frontier must pass;
#   * the frontier step must FAIL, and its failure message must contain the declared reason;
#   * a frontier step that passes fails the run (move the frontier forward);
#   * a frontier step that fails for another reason fails the run;
#   * steps after the frontier are listed as NOT YET REACHABLE with a count;
#   * a step that cannot run (crashes, needs something an earlier step did not produce, returns no context) FAILS: there
#     is no skip;
#   * `JOURNEY_STRICT=1` ignores the frontier and requires every step to pass.
# The ratchet test (`samen_core/test/meta/gen_journey_ratchet_test.exs`) refuses a frontier that moves backwards against the merge base, and a frontier file that comes back.
#
# The step order lives in ONE place: `Journey.Steps.order/0` below. The probe, the ratchet test and the self-tests read
# it from here. Loading this file with `JOURNEY_LIB_ONLY=1` defines the modules and runs nothing.

defmodule Journey.Fail do
  @moduledoc false
  defexception [:message]
end

defmodule Journey.Html do
  @moduledoc false

  def unescape(s) do
    s
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&#x27;", "'")
    |> String.replace("&amp;", "&")
  end

  @doc "The visible text of a page: scripts, styles and tags removed, entities decoded, whitespace collapsed."
  def text(html) do
    html
    |> String.replace(~r/<(script|style)\b[^>]*>.*?<\/\1>/s, " ")
    |> String.replace(~r/<[^>]*>/s, " ")
    |> unescape()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def attrs(str) do
    Regex.scan(~r/([\w:@.\-]+)(?:=(?:"([^"]*)"|'([^']*)'))?/s, str)
    |> Map.new(fn
      [_, k] -> {String.downcase(k), ""}
      [_, k, v] -> {String.downcase(k), unescape(v)}
      [_, k, "", v] -> {String.downcase(k), unescape(v)}
    end)
  end

  def csrf_meta(html) do
    case Regex.run(~r/<meta\b[^>]*name="csrf-token"[^>]*content="([^"]+)"/, html) do
      [_, token] -> token
      _ -> nil
    end
  end

  def hrefs(html) do
    Regex.scan(~r/<a\b[^>]*\bhref="([^"]*)"/, html) |> Enum.map(fn [_, h] -> unescape(h) end)
  end

  @doc "Every `<form>` of a page with its action, method and the fields a browser would submit."
  def forms(html) do
    Regex.scan(~r/<form\b([^>]*)>(.*?)<\/form>/s, html)
    |> Enum.map(fn [_, attr_str, inner] ->
      a = attrs(attr_str)

      inputs =
        for [_, s] <- Regex.scan(~r/<input\b([^>]*)>/s, inner), i = attrs(s), i["name"] not in [nil, ""], reduce: [] do
          acc ->
            cond do
              i["type"] in ["submit", "button", "image", "reset", "file"] -> acc
              i["type"] in ["checkbox", "radio"] and not Map.has_key?(i, "checked") -> acc
              true -> acc ++ [{i["name"], i["value"] || ""}]
            end
        end

      selects =
        for [_, s, body] <- Regex.scan(~r/<select\b([^>]*)>(.*?)<\/select>/s, inner), sa = attrs(s), sa["name"] do
          opts = Regex.scan(~r/<option\b([^>]*)>/s, body) |> Enum.map(fn [_, o] -> attrs(o) end)
          chosen = Enum.find(opts, &Map.has_key?(&1, "selected")) || List.first(opts) || %{}
          {sa["name"], chosen["value"] || ""}
        end

      textareas =
        for [_, s, body] <- Regex.scan(~r/<textarea\b([^>]*)>(.*?)<\/textarea>/s, inner), ta = attrs(s), ta["name"] do
          {ta["name"], unescape(body)}
        end

      %{
        id: a["id"],
        action: a["action"],
        method: String.downcase(a["method"] || "get"),
        fields: inputs ++ selects ++ textareas
      }
    end)
  end
end

defmodule Journey.Http do
  @moduledoc false

  @agent __MODULE__

  def start(port) do
    {:ok, _} = Agent.start_link(fn -> %{port: port, jars: %{}} end, name: @agent)
    :ok
  end

  def port, do: Agent.get(@agent, & &1.port)

  def jar(who), do: Agent.get(@agent, &Map.get(&1.jars, who, %{}))
  def cookie(who, name), do: Map.get(jar(who), name)

  def set_cookie(who, name, value),
    do: Agent.update(@agent, fn s -> %{s | jars: Map.update(s.jars, who, %{name => value}, &Map.put(&1, name, value))} end)

  defp absorb(who, headers) do
    for {~c"set-cookie", raw} <- headers do
      [pair | attrs] = raw |> to_string() |> String.split(";")
      [name, value] = String.split(pair, "=", parts: 2) |> pad()
      gone? = Enum.any?(attrs, &(String.downcase(String.trim(&1)) == "max-age=0")) or value == ""

      Agent.update(@agent, fn s ->
        jar = Map.get(s.jars, who, %{})
        jar = if gone?, do: Map.delete(jar, String.trim(name)), else: Map.put(jar, String.trim(name), value)
        %{s | jars: Map.put(s.jars, who, jar)}
      end)
    end

    :ok
  end

  defp pad([a]), do: [a, ""]
  defp pad(l), do: l

  def request(who, method, path, form \\ nil) do
    url = String.to_charlist("http://127.0.0.1:#{port()}#{path}")
    cookie = jar(who) |> Enum.map_join("; ", fn {k, v} -> "#{k}=#{v}" end)
    headers = if cookie == "", do: [], else: [{~c"cookie", String.to_charlist(cookie)}]

    req =
      case method do
        :get -> {url, headers}
        :post -> {url, headers, ~c"application/x-www-form-urlencoded", URI.encode_query(form || [])}
      end

    label = "#{method |> to_string() |> String.upcase()} #{path}"

    case :httpc.request(method, req, [autoredirect: false, timeout: 60_000, connect_timeout: 15_000], body_format: :binary) do
      {:ok, {{_, status, _}, hdrs, body}} ->
        absorb(who, hdrs)
        location = for({~c"location", v} <- hdrs, do: to_string(v)) |> List.first()
        %{status: status, headers: hdrs, body: body, location: location, req: label, path: path}

      other ->
        raise Journey.Fail, message: "#{label}: no HTTP answer (#{inspect(other, limit: 5)})"
    end
  end

  def get(who, path), do: request(who, :get, path)
  def post(who, path, form), do: request(who, :post, path, form)
end

defmodule Journey.A do
  @moduledoc false
  alias Journey.Html

  def fail!(msg), do: raise(Journey.Fail, message: msg)

  def status!(r, code, why \\ nil) do
    if r.status != code, do: fail!("#{r.req} -> #{r.status} (expected #{code}#{why && ": " <> why})")
    r
  end

  def redirect!(r, expected) do
    cond do
      r.status not in [301, 302, 303] ->
        fail!("#{r.req} -> #{r.status} (expected a redirect#{if is_binary(expected), do: " to " <> inspect(expected)})")

      is_binary(expected) and r.location != expected ->
        fail!("#{r.req} -> #{r.status} location #{inspect(r.location)} (expected #{inspect(expected)})")

      is_function(expected, 1) and not expected.(r.location) ->
        fail!("#{r.req} -> #{r.status} location #{inspect(r.location)} is not an acceptable redirect target")

      true ->
        r
    end
  end

  def has_text!(r, needle, why \\ nil) do
    unless String.contains?(Html.text(r.body), needle),
      do: fail!("#{r.req} -> #{r.status}, the page does not say #{inspect(needle)}#{why && " (" <> why <> ")"}")

    r
  end

  def has_text_ci!(r, needle) do
    unless String.contains?(String.downcase(Html.text(r.body)), String.downcase(needle)),
      do: fail!("#{r.req} -> #{r.status}, the page does not say #{inspect(needle)}")

    r
  end

  def lacks_text!(r, needle) do
    if String.contains?(Html.text(r.body), needle),
      do: fail!("#{r.req} -> #{r.status}, the page says #{inspect(needle)}")

    r
  end

  def has_raw!(r, needle) do
    unless String.contains?(r.body, needle),
      do: fail!("#{r.req} -> #{r.status}, the page has no #{inspect(needle)}")

    r
  end

  def form!(r, pred, what) do
    case Enum.find(Html.forms(r.body), pred) do
      nil -> fail!("#{r.req} -> #{r.status}, no #{what} on the page")
      f -> f
    end
  end

  def need!(ctx, key, from) do
    case get_in(ctx, List.wrap(key)) do
      nil -> fail!("cannot run: needs #{inspect(key)} from step #{from}, which did not produce it")
      v -> v
    end
  end
end

defmodule Journey.Steps do
  @moduledoc false
  import Journey.A
  alias Journey.Html
  alias Journey.Http

  @password "correct horse battery staple"
  @dev_texts ["scaffolded by", "Seed the demo", "No tenant accounts yet", "Samen vertical"]
  @links_floor 10

  # THE ONE DEFINITION OF THE STEP ORDER. Each id is a function of this module taking and returning the context.
  @steps [
    tenant: [
      t0: "anonymous /plan and /plan?org=x are sent to /login",
      t1: "GET /signup serves the form",
      t2: "POST /signup sends the person to the code page, which says where the code was sent",
      t3: "exactly one verification message with a six-digit code and a /verify/<token> link can be read",
      t4: "POST /verify/resend answers alike for a known and an unknown address and sends a second message with a new code and link",
      t5: "a wrong code is refused, the right code signs in and lands on /home, and the link of the same mail is then refused",
      t6: "POST /login renews the session and lands on the person's page, not on /",
      t7: "a new owner's landing is the setup wizard; a person whose setup is done lands on the org, the person and the role, and no developer text; / sends a signed-in person there",
      t8: "/onboarding with no ?org= is the owner's wizard",
      t9: "the wizard names the org, shows the plan step and invites a teammate by mail",
      t10: "the teammate accepts the invite",
      t11: "the teammate signs in and lands as a member",
      t12: "the teammate cannot see another org through ?org=",
      t13: "the teammate cannot open the operator console",
      t14: "sign-out: POST needs the CSRF token, ends the session, GET /logout changes nothing"
    ],
    operator: [
      o0: "anonymous /operator/accounts is sent to /login",
      o1: "the operator bootstrap command makes an operator who signs in, lands on the console and sees it; an owner of an organisation does not",
      o2: "the account list shows the org that signed up",
      o3: "New account with the pre-filled plan saves",
      o4: "New account with an owner email sends an invite the owner accepts; the account is listed"
    ],
    crawl: [
      c1: "every link and form action on every signed-in page of the owner and the teammate answers without a 404 or 500",
      c2: "the websocket upgrade answers 101 for the app's own origin and 403 for a foreign one",
      c3: "every link and form action on every signed-in page of the operator answers without a 404 or 500"
    ],
    record: [
      r1: "the generated screen creates a record whose secret is a vault token at rest",
      r2: "the owner sees the secret in clear",
      r3: "the operator acting in the account sees it masked",
      r4: "the operator asks for a reveal, the owner approves it, the operator sees the value",
      r5: "the owner's Security page lists the grant and the access"
    ],
    people: [
      p1: "the owner's members page lists the teammate and changes their role, which counts at once",
      p2: "the owner removes the teammate after a confirm step; their session loses the org",
      p3: "the owner changes their own password: this session stays, the old password is refused and the new one signs in",
      p4: "the owner finds the removed teammate under Personal data, downloads the export, and erases the record with typed words; the page says when it is done"
    ]
  ]

  @doc "The step order: `[strand: [step_id, ...]]`. The only list of steps."
  def order, do: for({strand, steps} <- @steps, do: {strand, Keyword.keys(steps)})

  def titles, do: Map.new(for {_, steps} <- @steps, {id, title} <- steps, do: {id, title})

  @doc "The runnable strands: `[{strand, [{id, title, fun}]}]`."
  def strands do
    for {strand, steps} <- @steps do
      {strand, for({id, title} <- steps, do: {id, title, Function.capture(__MODULE__, id, 1)})}
    end
  end

  # ---------------------------------------------------------------- context and helpers

  defp cfg(ctx), do: ctx.cfg
  defp cookie_name(ctx), do: "_#{cfg(ctx).otp_app}_key"

  @producers %{owner: "t2", teammate: "t9", stranger: "t7", operator: "o1", customer: "o4"}

  defp person(ctx, key), do: need!(ctx, [key], Map.fetch!(@producers, key))

  def new_person(ctx, key, label) do
    n = ctx.cfg.run

    %{
      key: key,
      email: "#{label}-#{n}@journey.example.test",
      password: @password,
      first: String.capitalize(label),
      last: "Journey",
      org_name: "#{String.capitalize(label)} Freight #{n}"
    }
    |> then(&Map.put(ctx, key, &1))
  end

  # Submit a form the way a browser would: the page's own hidden fields and defaults, with `overrides` on top.
  defp submit(who, form, overrides, base_path) do
    fields =
      Enum.map(form.fields, fn {k, v} -> {k, Map.get(overrides, k, v)} end) ++
        for {k, v} <- overrides, not List.keymember?(form.fields, k, 0), do: {k, v}

    action = form.action || base_path
    Http.post(who, action, fields)
  end

  # Follow redirects (at most `max`), each hop a real request; returns the final response.
  defp follow(who, r, max \\ 4)
  defp follow(_who, r, 0), do: fail!("#{r.req} -> #{r.status}: more than 4 redirects in a row")

  defp follow(who, %{status: s, location: loc} = _r, max) when s in [301, 302, 303] and is_binary(loc),
    do: follow(who, Http.get(who, loc), max - 1)

  defp follow(_who, r, _max), do: r

  defp login!(ctx, who, p) do
    page = Http.get(who, "/login") |> status!(200, "the sign-in page")
    form = form!(page, &(&1.id == "login-form"), "sign-in form")
    before = Http.cookie(who, cookie_name(ctx))
    r = submit(who, form, %{"login[email]" => p.email, "login[password]" => p.password}, "/login")

    redirect!(r, &(is_binary(&1) and String.starts_with?(&1, "/") and not String.starts_with?(&1, "/login")))
    after_cookie = Http.cookie(who, cookie_name(ctx))

    if after_cookie == nil or after_cookie == before,
      do: fail!("#{r.req} -> #{r.status}: the session cookie did not change on sign-in (the old session id must not survive)")

    r
  end

  # ---- mail: whatever the app exposes over HTTP, the development mailbox page. A message names no address (the
  # delivery envelope is token-only), so a step takes the mailbox before it acts and reads what is new after.
  defp mailbox_paths do
    list = Http.get(:anon, "/dev/mailbox")

    if list.status != 200,
      do: fail!("no mailbox page is served: GET /dev/mailbox -> #{list.status} (expected 200 listing the messages the app sent)")

    Html.hrefs(list.body) |> Enum.filter(&Regex.match?(~r{^/dev/mailbox/[^/?#]+$}, &1)) |> Enum.uniq()
  end

  # The messages that appeared since `before` (a list of mailbox paths): `[%{path, body}]`, oldest first.
  defp mail_since(before) do
    for path <- Enum.reverse(mailbox_paths() -- before), m = Http.get(:anon, path), m.status == 200 do
      %{path: path, body: m.body}
    end
  end

  # The recipient id a message's page names (the delivery envelope carries no address, only this opaque id).
  defp recipient_of(%{body: body}) do
    case Regex.run(~r/recipient ([0-9a-f\-]{36}|\S+)/, Html.text(body)) do
      [_, id] -> id
      _ -> fail!("a mailbox message names no recipient")
    end
  end

  # The six-digit codes the messages carry (the mailbox page shows the mail's text).
  defp code_in(messages) do
    for m <- messages, [_, c] <- [Regex.run(~r/confirmation code is ([0-9]{6})/, Html.text(m.body))], do: c
  end

  defp token_in(messages, kind) do
    for m <- messages, [_, t] <- [Regex.run(~r|/#{kind}/([A-Za-z0-9_\-]{16,})|, m.body)], do: t
  end

  # ---------------------------------------------------------------------------- tenant

  def t0(ctx) do
    for path <- ["/plan", "/plan?org=x"] do
      Http.get(:anon, path) |> redirect!("/login?" <> URI.encode_query(return_to: path))
    end

    Http.get(:anon, "/login") |> status!(200) |> has_raw!("login-form")

    # `/` is the signed-out page: the app's name, the two ways in, nothing else
    root = Http.get(:anon, "/") |> status!(200) |> has_text!("Sign in") |> has_text!("Create account")
    links = Html.hrefs(root.body)
    for l <- ["/login", "/signup"], do: if(l not in links, do: fail!("GET /: no link to #{l} (links: #{inspect(links)})"))
    for t <- @dev_texts, do: lacks_text!(root, t)
    ctx
  end

  def t1(ctx) do
    r = Http.get(:anon, "/signup") |> status!(200) |> has_text!("Create your account")
    form = form!(r, &(&1.id == "registration-form" and &1.action == "/signup" and &1.method == "post"), "sign-up form posting to /signup")
    names = Enum.map(form.fields, &elem(&1, 0))

    for n <- ["_csrf_token" | Enum.map(~w(org_name first_name last_name email password), &"registration[#{&1}]")] do
      unless n in names, do: fail!("GET /signup: the sign-up form has no field #{n}")
    end

    if Html.csrf_meta(r.body) == nil, do: fail!("GET /signup: the page carries no csrf-token meta tag")
    ctx
  end

  def t2(ctx) do
    ctx = new_person(ctx, :owner, "owner")
    p = ctx.owner
    page = Http.get(:owner, "/signup") |> status!(200)
    form = form!(page, &(&1.id == "registration-form"), "sign-up form")
    ctx = put_in(ctx, [:owner, :mail_before], mailbox_paths())

    r =
      submit(:owner, form, %{
        "registration[org_name]" => p.org_name,
        "registration[first_name]" => p.first,
        "registration[last_name]" => p.last,
        "registration[email]" => p.email,
        "registration[password]" => p.password
      }, "/signup")

    redirect!(r, "/verify/code")
    Http.get(:owner, r.location) |> status!(200) |> has_text!("We sent a code to") |> has_text!(p.email)
    ctx
  end

  def t3(ctx) do
    p = person(ctx, :owner)
    before = need!(ctx, [:owner, :mail_before], "t2")
    msgs = mail_since(before)

    unless length(msgs) == 1,
      do: fail!("GET /dev/mailbox lists #{length(msgs)} new messages after the sign-up of #{p.email}, expected exactly one")

    code =
      case code_in(msgs) do
        [code] -> code
        other -> fail!("the message after the sign-up of #{p.email} carries #{length(other)} six-digit codes, expected exactly one")
      end

    has_valid? = Enum.all?(msgs, &String.contains?(Html.text(&1.body), "valid for 15 minutes"))
    unless has_valid?, do: fail!("the sign-up message does not say how long the code is valid (15 minutes)")

    case token_in(msgs, "verify") do
      [token] ->
        ctx
        |> put_in([:owner, :verify_token], token)
        |> put_in([:owner, :code], code)
        |> put_in([:owner, :recipient], recipient_of(hd(msgs)))

      other ->
        fail!("the message after the sign-up of #{p.email} carries #{length(other)} /verify/<token> links, expected exactly one")
    end
  end

  def t4(ctx) do
    p = person(ctx, :owner)
    first = need!(ctx, [:owner, :verify_token], "t3")
    unknown = "nobody-#{ctx.cfg.run}@journey.example.test"
    page = Http.get(:anon, "/signup") |> status!(200)
    csrf = Html.csrf_meta(page.body) || fail!("GET /signup: no csrf token")
    before = mailbox_paths()

    answers =
      for email <- [p.email, unknown] do
        Http.post(:anon, "/verify/resend", [{"_csrf_token", csrf}, {"resend[email]", email}])
      end

    [known, unk] = answers
    for r <- answers, do: redirect!(r, &is_binary/1)

    if known.location != unk.location,
      do: fail!("POST /verify/resend answers differ: known -> #{known.location}, unknown -> #{unk.location} (must be uniform)")

    page_known = Http.get(:anon, known.location) |> status!(200)
    page_unk = Http.get(:anon, unk.location) |> status!(200)

    if Html.text(page_known.body) != Html.text(page_unk.body),
      do: fail!("the page after POST /verify/resend differs for a known and an unknown address (must be uniform)")

    # the known address got one new message, the unknown address none
    msgs = mail_since(before)

    unless length(msgs) == 1,
      do: fail!("GET /dev/mailbox lists #{length(msgs)} new messages after a resend for a known and an unknown address, expected exactly one")

    owner_recipient = need!(ctx, [:owner, :recipient], "t3")

    unless recipient_of(hd(msgs)) == owner_recipient,
      do: fail!("the one new message after the resends is not addressed to the person who signed up (a different recipient id than the sign-up message)")

    second =
      case token_in(msgs, "verify") do
        [second] when second != first -> second
        _ -> fail!("the resend produced no second, different /verify/<token> link")
      end

    first_code = need!(ctx, [:owner, :code], "t3")

    second_code =
      case code_in(msgs) do
        [c] when c != first_code -> c
        _ -> fail!("the resend produced no second, different six-digit code")
      end

    # the older code no longer works: it is refused on the code page (and the newest code is still the live one)
    page = Http.get(:owner, "/verify/code") |> status!(200)
    form = form!(page, &(&1.id == "confirm-code-form"), "code form")
    old = submit(:owner, form, %{"code[code]" => first_code}, "/verify/code") |> redirect!("/verify/code?error=wrong")
    Http.get(:owner, old.location) |> status!(200) |> has_text!("That code is not right")
    # ...and so does the older link
    Http.get(:anon, "/verify/#{first}") |> status!(200) |> has_text!("Couldn't verify this link")

    ctx |> put_in([:owner, :verify_token], second) |> put_in([:owner, :code], second_code)
  end

  def t5(ctx) do
    token = need!(ctx, [:owner, :verify_token], "t4")
    code = need!(ctx, [:owner, :code], "t4")
    wrong = if code == "000000", do: "000001", else: "000000"

    # not signed in yet: the tenant pages are behind the sign-in
    Http.get(:owner, "/home") |> redirect!(&(is_binary(&1) and String.starts_with?(&1, "/login")))

    # a wrong code is refused, in words, and signs nobody in
    page = Http.get(:owner, "/verify/code") |> status!(200)
    form = form!(page, &(&1.id == "confirm-code-form"), "code form")
    bad = submit(:owner, form, %{"code[code]" => wrong}, "/verify/code") |> redirect!("/verify/code?error=wrong")
    Http.get(:owner, bad.location) |> status!(200) |> has_text!("That code is not right")
    Http.get(:owner, "/home") |> redirect!(&(is_binary(&1) and String.starts_with?(&1, "/login")))

    # the right code signs the person in: a new session cookie, and the landing a right password lands on
    before = Http.cookie(:owner, cookie_name(ctx))
    page = Http.get(:owner, "/verify/code") |> status!(200)
    form = form!(page, &(&1.id == "confirm-code-form"), "code form")
    ok = submit(:owner, form, %{"code[code]" => code}, "/verify/code") |> redirect!("/home")
    after_cookie = Http.cookie(:owner, cookie_name(ctx))

    if after_cookie == nil or after_cookie == before,
      do: fail!("#{ok.req} -> #{ok.status}: the session cookie did not change when the code signed the person in")

    # signed in: the page is not the sign-in page (a new owner is sent to set up the organisation first)
    Http.get(:owner, "/home") |> redirect!(&(is_binary(&1) and String.starts_with?(&1, "/onboarding")))

    # the link of the same mail was ended by the code
    Http.get(:anon, "/verify/#{token}") |> status!(200) |> has_text!("Couldn't verify this link")
    ctx
  end

  def t6(ctx) do
    p = person(ctx, :owner)
    r = login!(ctx, :owner, p)

    if r.location != "/home",
      do: fail!("POST /login -> #{r.status} location #{inspect(r.location)}: the person is not sent to /home, the page of their own")

    put_in(ctx, [:owner, :landing], r.location)
  end

  def t7(ctx) do
    owner = person(ctx, :owner)
    landing = need!(ctx, [:owner, :landing], "t6")

    # a new owner is an admin of an organisation whose setup is not finished: the landing sends them to the wizard first
    # ...and the redirect names the owner's own organisation
    wiz = Http.get(:owner, "/onboarding") |> status!(200)
    wf = form!(wiz, &(&1.id == "onboarding-org-form"), "the owner's workspace-name form")
    owner_org = elem(List.keyfind(wf.fields, "org_id", 0) || fail!("GET /onboarding as the owner names no org"), 1)
    Http.get(:owner, landing) |> redirect!("/onboarding?org=#{owner_org}")

    # `/` is not a second landing: a signed-in person asking for it is sent to their own page
    Http.get(:owner, "/") |> redirect!(landing)

    # the landing itself, for a person whose setup is done: a second account signs up, signs in, finishes setup
    ctx = new_person(ctx, :stranger, "stranger")
    s = ctx.stranger
    page = Http.get(:stranger, "/signup") |> status!(200)
    form = form!(page, &(&1.id == "registration-form"), "sign-up form")
    mail_before = mailbox_paths()

    submit(:stranger, form, %{
      "registration[org_name]" => s.org_name,
      "registration[first_name]" => s.first,
      "registration[last_name]" => s.last,
      "registration[email]" => s.email,
      "registration[password]" => s.password
    }, "/signup") |> redirect!("/verify/code")

    # the second account confirms its address by the link in its mail (the link signs nobody in), then signs in
    stranger_msgs = mail_since(mail_before)

    stranger_token =
      case token_in(stranger_msgs, "verify") do
        [t] -> t
        other -> fail!("the sign-up of #{s.email} sent #{length(other)} /verify/<token> links, expected exactly one")
      end

    # opening the link asks; the button confirms
    asked = Http.get(:stranger, "/verify/#{stranger_token}") |> status!(200) |> form!(&(&1.id == "confirm-form"), "the form that confirms the address")
    link = submit(:stranger, asked, %{}, "/verify/#{stranger_token}") |> redirect!("/verify/#{stranger_token}?verified=1")
    Http.get(:stranger, link.location) |> status!(200) |> has_text!("Email verified")
    # the used link is refused on a second visit
    submit(:stranger, asked, %{}, "/verify/#{stranger_token}") |> redirect!("/verify/#{stranger_token}?error=invalid_token")
    Http.get(:stranger, "/verify/#{stranger_token}") |> status!(200) |> has_text!("Couldn't verify this link")
    Http.get(:stranger, "/home") |> redirect!(&(is_binary(&1) and String.starts_with?(&1, "/login")))

    r = login!(ctx, :stranger, s)
    if r.location != "/home", do: fail!("POST /login (second account) -> #{r.status} location #{inspect(r.location)}: not /home")
    wizard = Http.get(:stranger, "/onboarding") |> status!(200)
    f = form!(wizard, &(&1.id == "onboarding-org-form"), "the second account's workspace-name form")
    org_id = elem(List.keyfind(f.fields, "org_id", 0) || fail!("GET /onboarding as the second account names no org"), 1)

    # setup comes first, and the redirect names the organisation that needs it
    Http.get(:stranger, "/home") |> redirect!("/onboarding?org=#{org_id}")

    done = Http.get(:stranger, "/onboarding?step=invite") |> status!(200)
    fin = form!(done, &(&1.id == "onboarding-finish-form"), "finish-setup form")
    submit(:stranger, fin, %{}, "/onboarding/finish") |> redirect!(&String.starts_with?(&1, "/onboarding?org=#{org_id}"))

    r = Http.get(:stranger, "/home") |> status!(200)
    r |> has_text!(s.org_name) |> has_text!("#{s.first} #{s.last}") |> has_text_ci!("owner")
    for t <- @dev_texts, do: lacks_text!(r, t)
    Http.get(:stranger, "/") |> redirect!("/home")

    # nobody's page names the other account's organisation
    lacks_text!(r, owner.org_name)
    put_in(ctx, [:stranger, :org_id], org_id)
  end

  def t8(ctx) do
    p = person(ctx, :owner)
    r = Http.get(:owner, "/onboarding") |> status!(200) |> lacks_text!("No tenant accounts yet") |> has_text!("Set up your workspace")
    form = form!(r, &(&1.id == "onboarding-org-form"), "workspace-name form")

    unless {"org[name]", p.org_name} in form.fields,
      do: fail!("GET /onboarding: the workspace-name field does not hold the owner's org #{inspect(p.org_name)}")

    org_id = List.keyfind(form.fields, "org_id", 0)
    if org_id == nil, do: fail!("GET /onboarding: the wizard form names no org (hidden org_id)")
    put_in(ctx, [:owner, :org_id], elem(org_id, 1))
  end

  def t9(ctx) do
    p = person(ctx, :owner)
    _ = need!(ctx, [:owner, :org_id], "t8")
    ctx = new_person(ctx, :teammate, "teammate")
    mate = ctx.teammate
    new_name = p.org_name <> " Ltd"

    page = Http.get(:owner, "/onboarding") |> status!(200)
    form = form!(page, &(&1.id == "onboarding-org-form"), "workspace-name form")
    named = submit(:owner, form, %{"org[name]" => new_name}, "/onboarding/name_org")
    redirect!(named, &(is_binary(&1) and String.contains?(&1, "step=plan")))
    Http.get(:owner, named.location) |> status!(200) |> has_text!("No plans configured yet")

    invite_page = Http.get(:owner, String.replace(named.location, "step=plan", "step=invite")) |> status!(200)
    inv = form!(invite_page, &(&1.id == "onboarding-invite-form"), "teammate-invite form")
    before = mailbox_paths()
    sent = submit(:owner, inv, %{"invitation[email]" => mate.email, "invitation[role]" => "member"}, "/onboarding/invite")

    redirect!(sent, &(is_binary(&1) and String.contains?(&1, "invited=1")))
    invited_page = Http.get(:owner, sent.location) |> status!(200) |> has_raw!("onboarding-invite-sent")

    # the owner finishes setup: from here the owner's landing is the page, not the wizard
    owner_org = need!(ctx, [:owner, :org_id], "t8")
    fin = form!(invited_page, &(&1.id == "onboarding-finish-form"), "finish-setup form")
    submit(:owner, fin, %{}, "/onboarding/finish") |> redirect!(&String.starts_with?(&1, "/onboarding?org=#{owner_org}"))

    msgs = mail_since(before)

    case token_in(msgs, "invite") do
      [token] ->
        ctx |> put_in([:owner, :org_name], new_name) |> put_in([:teammate, :invite_token], token)

      other ->
        fail!("the invite mail for #{mate.email} carries #{length(other)} /invite/<token> links, expected exactly one")
    end
  end

  def t10(ctx) do
    mate = person(ctx, :teammate)
    token = need!(ctx, [:teammate, :invite_token], "t9")
    page = Http.get(:teammate, "/invite/#{token}") |> status!(200) |> has_text!("Set a password to join")
    form = form!(page, &(&1.id == "invite-accept-form"), "invite-accept form")
    r = submit(:teammate, form, %{"accept[password]" => mate.password}, "/invite/#{token}")
    redirect!(r, "/invite/#{token}?joined=1")
    Http.get(:teammate, r.location) |> status!(200) |> has_text!("You're in")
    ctx
  end

  def t11(ctx) do
    mate = person(ctx, :teammate)
    owner = person(ctx, :owner)
    r = login!(ctx, :teammate, mate)
    if r.location == "/", do: fail!("POST /login -> #{r.status} location \"/\": the teammate is sent to the developer home")
    page = follow(:teammate, Http.get(:teammate, r.location)) |> status!(200)
    page |> has_text!(owner.org_name) |> has_text_ci!("member")
    for t <- @dev_texts, do: lacks_text!(page, t)
    put_in(ctx, [:teammate, :landing], r.location)
  end

  def t12(ctx) do
    _ = person(ctx, :owner)
    _ = person(ctx, :teammate)
    s = person(ctx, :stranger)
    other = need!(ctx, [:stranger, :org_id], "t7")

    own = need!(ctx, [:owner, :org_id], "t8")
    if own == other, do: fail!("the owner and the stranger share an org")

    # control: the teammate IS served their own org through the same selector
    Http.get(:teammate, "/plan?org=#{own}") |> status!(200)

    r = Http.get(:teammate, "/plan?org=#{other}")

    cond do
      r.status in [302, 303, 403, 404] -> :ok
      r.status == 200 and not String.contains?(r.body, s.org_name) and not String.contains?(r.body, other) -> :ok
      true -> fail!("#{r.req} -> #{r.status}: the teammate is shown the other org (#{s.org_name})")
    end

    ctx
  end

  def t13(ctx) do
    _ = person(ctx, :teammate)
    Http.get(:teammate, "/operator/accounts") |> redirect!("/login")
    Http.get(:teammate, "/login") |> status!(200) |> has_raw!("login-form")
    ctx
  end

  def t14(ctx) do
    _ = person(ctx, :teammate)
    landing = need!(ctx, [:teammate, :landing], "t11")
    name = cookie_name(ctx)

    sign_out = &(&1.action == "/logout" and &1.method == "post")

    # the form is on the owner's landing and on the teammate's
    owner_landing = need!(ctx, [:owner, :landing], "t6")
    follow(:owner, Http.get(:owner, owner_landing)) |> status!(200) |> form!(sign_out, "sign-out form (POST /logout)")

    page = follow(:teammate, Http.get(:teammate, landing)) |> status!(200)
    form = form!(page, sign_out, "sign-out form (POST /logout)")
    {"_csrf_token", token} = List.keyfind(form.fields, "_csrf_token", 0) || fail!("the sign-out form carries no _csrf_token")
    old_cookie = Http.cookie(:teammate, name)

    # GET /logout changes nothing: the session still works afterwards
    Http.get(:teammate, "/logout") |> redirect!(&is_binary/1)
    follow(:teammate, Http.get(:teammate, landing)) |> status!(200)

    # POST without the token is refused and changes nothing
    Http.post(:teammate, "/logout", []) |> status!(403, "a sign-out without the CSRF token")
    follow(:teammate, Http.get(:teammate, landing)) |> status!(200)

    # POST with the token ends the session
    Http.post(:teammate, "/logout", [{"_csrf_token", token}]) |> redirect!(&is_binary/1)
    Http.get(:teammate, landing) |> redirect!(&String.starts_with?(&1, "/login"))

    # the old cookie is dead
    Http.set_cookie(:replay, name, old_cookie)
    Http.get(:replay, landing) |> redirect!(&String.starts_with?(&1, "/login"))
    ctx
  end

  # -------------------------------------------------------------------------- operator

  def o0(ctx) do
    Http.get(:anon, "/operator/accounts") |> redirect!("/login?return_to=%2Foperator%2Faccounts")
    Http.get(:anon, "/login") |> status!(200) |> has_raw!("login-form")
    ctx
  end

  def o1(ctx) do
    ctx = new_person(ctx, :operator, "operator")
    op = ctx.operator
    task = "#{cfg(ctx).otp_app}.operator.create"

    unless Mix.Task.get(task),
      do: fail!("the app has no operator bootstrap command: mix task #{task} is not defined")

    out = run_task(task, [op.email])

    password =
      case Regex.run(~r/^password: (\S+)$/m, out) do
        [_, pw] -> pw
        _ -> fail!("mix #{task} printed no `password:` line")
      end

    if String.contains?(out, "/invite/"), do: fail!("mix #{task} printed an invitation link: it must make the account itself")

    ctx = put_in(ctx, [:operator, :password], password)
    login!(ctx, :operator, ctx.operator)

    # the first operator's landing is the console; a person who owns an organisation and is no operator is refused it
    Http.get(:operator, "/home") |> redirect!("/operator/accounts")
    Http.get(:operator, "/operator/accounts") |> status!(200) |> has_text!("Operator plane")
    _ = person(ctx, :owner)
    Http.get(:owner, "/operator/accounts") |> redirect!("/login")
    ctx
  end

  defp run_task(task, args) do
    {:ok, io} = StringIO.open("")
    leader = Process.group_leader()
    Process.group_leader(self(), io)

    try do
      Mix.Task.rerun(task, args)
    after
      Process.group_leader(self(), leader)
    end

    {_, out} = StringIO.contents(io)
    StringIO.close(io)
    out
  end

  def o2(ctx) do
    owner = person(ctx, :owner)
    _ = person(ctx, :operator)

    Http.get(:operator, "/operator/accounts")
    |> status!(200)
    |> has_text!(owner.org_name, "the operator's account list must show the org that signed up")

    ctx
  end

  defp new_account_form(who) do
    page = Http.get(who, "/operator/accounts") |> status!(200)

    case Enum.find(Html.forms(page.body), fn f -> List.keymember?(f.fields, "form[name]", 0) and f.method == "post" end) do
      nil ->
        link =
          Html.hrefs(page.body)
          |> Enum.find(&Regex.match?(~r{/operator/accounts/new}, &1)) ||
            fail!("GET /operator/accounts: the New account form has no POST (it is a LiveView-only form) and no page of its own")

        p2 = Http.get(who, link) |> status!(200)
        {form!(p2, fn f -> List.keymember?(f.fields, "form[name]", 0) end, "New account form"), link}

      form ->
        {form, "/operator/accounts"}
    end
  end

  def o3(ctx) do
    _ = person(ctx, :operator)
    {form, base} = new_account_form(:operator)
    name = "Account #{ctx.cfg.run} Plan"
    submit(:operator, form, %{"form[name]" => name}, base) |> redirect!(&is_binary/1)
    Http.get(:operator, "/operator/accounts") |> status!(200) |> has_text!(name)
    ctx
  end

  def o4(ctx) do
    _ = person(ctx, :operator)
    ctx = new_person(ctx, :customer, "customer")
    c = ctx.customer
    {form, base} = new_account_form(:operator)

    email_fields = for {n, _} <- form.fields, String.contains?(n, "email"), into: %{}, do: {n, c.email}

    if email_fields == %{},
      do: fail!("the New account form has no owner email field (fields: #{inspect(Enum.map(form.fields, &elem(&1, 0)))})")

    before = mailbox_paths()
    submit(:operator, form, Map.merge(%{"form[name]" => c.org_name}, email_fields), base) |> redirect!(&is_binary/1)

    token =
      case token_in(mail_since(before), "invite") do
        [t] -> t
        other -> fail!("the invite mail for #{c.email} carries #{length(other)} /invite/<token> links, expected exactly one")
      end

    page = Http.get(:customer, "/invite/#{token}") |> status!(200) |> has_text!("Set a password to join")
    f = form!(page, &(&1.id == "invite-accept-form"), "invite-accept form")
    submit(:customer, f, %{"accept[password]" => c.password}, "/invite/#{token}") |> redirect!("/invite/#{token}?joined=1")
    login!(ctx, :customer, c)
    Http.get(:operator, "/operator/accounts") |> status!(200) |> has_text!(c.org_name)
    ctx
  end

  # ---------------------------------------------------------------------------- crawl

  @page_cap 120

  # Walk the pages reachable from the landing and the setup wizard, and nothing seeded by hand. Every internal link is
  # fetched; a redirect is followed ONCE (a redirect to the sign-in page is a failure, the target must answer neither 404
  # nor 500); a GET form is fetched; a POST form action is checked against the app's router (posting `/logout` would end
  # the crawl's own session). Reaching the page cap fails ("crawl truncated"). Returns `{pages, found}`.
  # The operator starts at the console (its landing: `/home` redirects there, and a redirect is checked, not walked).
  defp crawl(ctx, who, p, found, seeds \\ nil) do
    r0 = login!(ctx, who, p)
    router = Module.concat(["#{cfg(ctx).module}Web", "Router"])
    walk(who, router, seeds || [r0.location, "/onboarding"], MapSet.new(), found, 0)
  end

  defp walk(_who, _router, [], seen, found, _n), do: {seen, found}

  defp walk(_who, _router, _queue, _seen, _found, n) when n >= @page_cap,
    do: fail!("crawl truncated: the page cap #{@page_cap} was reached with links left to visit")

  defp walk(who, router, [path | rest], seen, found, n) do
    if MapSet.member?(seen, path) do
      walk(who, router, rest, seen, found, n)
    else
      r = Http.get(who, path)
      seen = MapSet.put(seen, path)

      cond do
        r.status == 200 ->
          links =
            Html.hrefs(r.body)
            |> Enum.filter(&(String.starts_with?(&1, "/") and not String.starts_with?(&1, "//")))
            |> Enum.map(&(&1 |> String.split("#") |> hd()))
            |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "/assets") or String.starts_with?(&1, "/api")))

          forms = for f <- Html.forms(r.body), is_binary(f.action), String.starts_with?(f.action, "/"), do: f
          {gets, posts} = Enum.split_with(forms, &(&1.method == "get"))

          for f <- posts, Phoenix.Router.route_info(router, "POST", URI.parse(f.action).path, "localhost") == :error,
              do: fail!("form post #{f.action} on #{path} has no route")

          queue = links ++ Enum.map(gets, & &1.action)
          found = Enum.reduce(links ++ Enum.map(forms, & &1.action), found, &MapSet.put(&2, {:link, &1}))
          walk(who, router, rest ++ queue, seen, found, n + 1)

        r.status in [301, 302, 303] and is_binary(r.location) ->
          cond do
            String.starts_with?(r.location, "/login") ->
              fail!("#{r.req} -> #{r.status} location #{r.location}: a link on a signed-in page sends the person to sign-in")

            not String.starts_with?(r.location, "/") ->
              fail!("#{r.req} -> #{r.status} location #{r.location}: leaves the site")

            true ->
              t = Http.get(who, r.location)

              if t.status not in [200, 301, 302, 303],
                do: fail!("#{r.req} -> #{r.status} location #{r.location} -> #{t.status} (a link on a signed-in page)")

              walk(who, router, rest, seen, MapSet.put(found, {:link, path}), n + 1)
          end

        true ->
          fail!("#{r.req} -> #{r.status} (a link on a signed-in page)")
      end
    end
  end

  def c1(ctx) do
    _ = need!(ctx, [:owner, :landing], "t6")
    people = [owner: person(ctx, :owner), teammate: person(ctx, :teammate)]

    {_, found} =
      Enum.reduce(people, {MapSet.new(), MapSet.new()}, fn {key, p}, {_s, f} ->
        crawl(ctx, :"crawl_#{key}", p, f)
      end)

    links = for {:link, l} <- found, do: l
    if length(links) < @links_floor, do: fail!("the crawl found only #{length(links)} internal links, expected at least #{@links_floor}")

    ctx
  end

  def c2(ctx) do
    _ = person(ctx, :owner)
    port = cfg(ctx).port
    origin = cfg(ctx).origin
    cookie = Http.jar(:crawl_owner) |> Enum.map_join("; ", fn {k, v} -> "#{k}=#{v}" end)
    ok = ws_upgrade(port, origin, cookie)
    foreign = ws_upgrade(port, "http://foreign.example", cookie)

    unless ok == 101, do: fail!("GET /live/websocket with the app's own Origin (#{origin}) -> #{ok} (expected 101)")
    unless foreign == 403, do: fail!("GET /live/websocket with a foreign Origin -> #{foreign} (expected 403)")
    ctx
  end

  def c3(ctx) do
    p = person(ctx, :operator)
    {_, found} = crawl(ctx, :crawl_operator, p, MapSet.new(), ["/operator/accounts"])

    links = for {:link, l} <- found, do: l
    if length(links) < @links_floor, do: fail!("the operator's crawl found only #{length(links)} internal links, expected at least #{@links_floor}")
    ctx
  end

  defp ws_upgrade(port, origin, cookie) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 10_000)

    req =
      "GET /live/websocket?vsn=2.0.0 HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nOrigin: #{origin}\r\nCookie: #{cookie}\r\n\r\n"

    :ok = :gen_tcp.send(s, req)
    res = :gen_tcp.recv(s, 0, 10_000)
    :gen_tcp.close(s)

    case res do
      {:ok, <<"HTTP/1.1 ", code::binary-size(3), _::binary>>} -> String.to_integer(code)
      other -> fail!("the websocket handshake got no answer: #{inspect(other)}")
    end
  end

  # ---------------------------------------------------------------------------- record

  defp record_field(form, suffix),
    do: Enum.find_value(form.fields, fn {n, _} -> String.ends_with?(n, "[#{suffix}]") && n end)

  def r1(ctx) do
    _ = person(ctx, :owner)
    secret = "JOURNEY-SECRET-#{ctx.cfg.run}"
    name = "JourneyRecord-#{ctx.cfg.run}"
    page = Http.get(:owner, "/records")

    if page.status != 200,
      do: fail!("no record screen is mounted: GET /records -> #{page.status} (expected 200 with a form that creates a record)")

    form = form!(page, fn f -> f.method == "post" and record_field(f, "secret") != nil end, "form creating a record")
    over = %{record_field(form, "name") => name, record_field(form, "secret") => secret}
    over = if record_field(form, "segment"), do: Map.put(over, record_field(form, "segment"), "alpha"), else: over
    submit(:owner, form, over, "/records") |> redirect!(&is_binary/1)

    {table, abbrev} = {cfg(ctx).record_table, cfg(ctx).record_abbrev}
    repo = Module.concat(cfg(ctx).module, Repo)

    %{rows: rows} =
      Ecto.Adapters.SQL.query!(repo, "SELECT pii_#{abbrev}_secret FROM #{table} WHERE #{abbrev}_name = $1", [name])

    case rows do
      [[raw]] when is_binary(raw) ->
        unless String.starts_with?(raw, "vt_") and raw != secret,
          do: fail!("the record's secret is not a vault token at rest")

      other ->
        fail!("expected one stored record named #{name}, found #{length(other)}")
    end

    ctx |> Map.put(:record, %{name: name, secret: secret})
  end

  def r2(ctx) do
    rec = need!(ctx, [:record], "r1")
    Http.get(:owner, "/records") |> status!(200) |> has_text!(rec.secret, "the owner reads their own fields in clear")
    ctx
  end

  def r3(ctx) do
    rec = need!(ctx, [:record], "r1")
    owner = person(ctx, :owner)
    _ = person(ctx, :operator)
    accounts = Http.get(:operator, "/operator/accounts") |> status!(200)

    # the account's own page, then its records: links a person follows
    account =
      Html.hrefs(accounts.body)
      |> Enum.filter(&Regex.match?(~r|^/operator/accounts/[0-9a-f-]{36}$|, &1))
      |> Enum.uniq()
      |> Enum.map(&Http.get(:operator, &1))
      |> Enum.find(&String.contains?(Html.text(&1.body), owner.org_name)) ||
        fail!("GET /operator/accounts: no link leads to the owner's account (#{owner.org_name})")

    records =
      Html.hrefs(account.body) |> Enum.find(&String.starts_with?(&1, "/operator/records/")) ||
        fail!("#{account.req}: no link to the account's records")

    # no session yet: the reason form and no record
    closed = Http.get(:operator, records) |> status!(200)
    lacks_text!(closed, rec.name)
    form = form!(closed, &(&1.id == "open-session-form" and &1.method == "post"), "form opening an audited session")
    submit(:operator, form, %{"reason" => "ticket #{cfg(ctx).run}"}, form.action) |> redirect!(records)

    page = Http.get(:operator, records) |> status!(200)
    page |> has_text!(rec.name) |> has_text!("••••")
    lacks_text!(page, rec.secret)
    Map.put(ctx, :operator_records, records)
  end

  def r4(ctx) do
    rec = need!(ctx, [:record], "r1")
    records = need!(ctx, [:operator_records], "r3")
    page = Http.get(:operator, records) |> status!(200)

    request_form =
      Enum.find(Html.forms(page.body), fn f -> f.method == "post" and String.contains?(f.action || "", "reveal") end) ||
        fail!("no operator screen requests a reveal: GET #{records} as the operator has no reveal-request form")

    # the record the request names: what the owner's Security page must show in r5
    id = elem(List.keyfind(request_form.fields, "record_id", 0) || fail!("the reveal-request form names no record"), 1)
    submit(:operator, request_form, %{}, request_form.action) |> redirect!(records)

    # asking shows nothing
    Http.get(:operator, records) |> status!(200) |> lacks_text!(rec.secret)

    approvals = Http.get(:owner, "/settings/reveal-approvals") |> status!(200)

    approve =
      Enum.find(Html.forms(approvals.body), fn f -> f.method == "post" and String.contains?(f.action || "", "approve") end) ||
        fail!("GET /settings/reveal-approvals: the pending request has no approve form (the approval is LiveView-only)")

    submit(:owner, approve, %{}, approve.action) |> redirect!(&is_binary/1)
    Http.get(:operator, records) |> status!(200) |> has_text!(rec.secret)
    Map.put(ctx, :revealed_id, id)
  end

  def r5(ctx) do
    rec = need!(ctx, [:record], "r1")
    id = need!(ctx, [:revealed_id], "r4")
    page = Http.get(:owner, "/settings/security") |> status!(200)
    has_text!(page, "Reveal requested", "the Security page must list the reveal request")
    has_text!(page, "Reveal granted", "the Security page must list the reveal grant")
    has_text!(page, id, "the Security page must name the revealed record")
    has_text!(page, "all protected fields of this record", "the Security page must say what the grant covers")
    lacks_text!(page, rec.name)
    lacks_text!(page, rec.secret)

    # the link leads to the record on the owner's own screen
    link =
      Enum.find(Html.hrefs(page.body), &(String.starts_with?(&1, "/records?") and String.contains?(&1, id))) ||
        fail!("GET /settings/security: the revealed record is not a link to the record screen")

    Http.get(:owner, link) |> status!(200) |> has_text!("Record " <> id) |> has_text!(rec.secret)
    ctx
  end

  # ---------------------------------------------------------------------------- people

  # The table row of a person on the members page, by the address it shows, and the membership id its row carries.
  defp member_row(page, email) do
    Regex.scan(~r|<tr[^>]*id="member-([0-9a-f-]{36})".*?</tr>|s, page.body)
    |> Enum.find_value(fn [row, id] -> if String.contains?(row, email), do: {row, id} end)
  end

  def p1(ctx) do
    mate = person(ctx, :teammate)
    owner = person(ctx, :owner)
    login!(ctx, :teammate, mate)
    Http.get(:teammate, "/settings/members") |> status!(200) |> has_raw!("members-admin-only") |> lacks_text!(owner.email)

    page = Http.get(:owner, "/settings/members") |> status!(200)
    {_row, id} = member_row(page, mate.email) || fail!("GET /settings/members: the teammate is not listed")
    form = form!(page, &(&1.id == "member-role-form-#{id}"), "role form of the teammate")
    submit(:owner, form, %{"role" => "admin"}, form.action) |> redirect!(&(&1 =~ "status=role_changed"))

    # the session the teammate already had is an admin's now
    Http.get(:teammate, "/settings/members") |> status!(200) |> has_text!(owner.email)
    put_in(ctx, [:teammate, :membership_id], id)
  end

  def p2(ctx) do
    mate = person(ctx, :teammate)
    owner = person(ctx, :owner)
    id = need!(ctx, [:teammate, :membership_id], "p1")
    confirm = Http.get(:owner, "/settings/members?confirm=#{id}") |> status!(200)
    form = form!(confirm, &(&1.id == "member-remove-form"), "confirm form of the removal")
    r = submit(:owner, form, %{}, form.action) |> redirect!(&(&1 =~ "status=removed"))

    after_removal = Http.get(:owner, r.location) |> status!(200)
    if member_row(after_removal, mate.email), do: fail!("#{after_removal.req}: the removed teammate is still listed")
    gone = follow(:teammate, Http.get(:teammate, "/settings/members"))
    lacks_text!(gone, owner.email)
    ctx
  end

  def p4(ctx) do
    mate = person(ctx, :teammate)
    _ = need!(ctx, [:teammate, :membership_id], "p1")
    start = Http.get(:owner, "/settings/privacy") |> status!(200)

    page =
      Html.hrefs(start.body)
      |> Enum.filter(&(&1 =~ "kind="))
      |> Enum.map(&(Http.get(:owner, &1) |> status!(200)))
      |> Enum.find(&String.contains?(&1.body, mate.email)) || fail!("GET /settings/privacy: no kind of record lists the teammate")

    [_, id] =
      Regex.scan(~r|<tr id="privacy-row-([0-9a-f-]{36})".*?</tr>|s, page.body)
      |> Enum.find(fn [row, _id] -> String.contains?(row, mate.email) end)

    path = "/settings/privacy/#{id}"
    record = Http.get(:owner, path) |> status!(200) |> has_text!(mate.email)
    form = form!(record, &(&1.id == "privacy-export-form"), "export form")
    submit(:owner, form, %{}, form.action) |> status!(200) |> has_raw!(mate.email) |> has_raw!("not_included")

    form = form!(record, &(&1.id == "privacy-erase-form"), "erasure form")
    submit(:owner, form, %{"typed" => "ERASE"}, form.action) |> redirect!(&(&1 =~ "status=wrong_words"))
    submit(:owner, form, %{"typed" => "ERASE " <> String.slice(id, -8, 8)}, form.action) |> redirect!(&(&1 =~ "status=asked"))

    Http.get(:owner, "/settings/privacy/erasures") |> status!(200) |> has_raw!(id) |> has_text!("waits for its turn")

    # The app runs in the test environment, whose queues do not run by themselves: this runs what is due in the queue, once.
    case Oban.drain_queue(queue: :erasure) do
      %{success: 1, failure: 0} -> :ok
      other -> fail!("the queue :erasure did not do the one erasure asked for: #{inspect(other)}")
    end

    # nothing backs up the key directory of a development or test build, so the erasure is complete at once
    Http.get(:owner, "/settings/privacy/erasures") |> status!(200) |> has_raw!("<strong>complete</strong>")
    Http.get(:owner, path) |> status!(200) |> lacks_text!(mate.email)
    ctx
  end

  def p3(ctx) do
    owner = person(ctx, :owner)
    new = "a second long journey sentence"
    path = "/settings/security/password"
    page = Http.get(:owner, path) |> status!(200)
    form = form!(page, &(&1.id == "password-form"), "change-password form")
    typed = %{"password[current]" => owner.password, "password[new]" => new, "password[again]" => new}

    submit(:owner, form, Map.put(typed, "password[current]", "not the password"), path) |> redirect!(&(&1 =~ "status=wrong_password"))
    submit(:owner, form, typed, path) |> redirect!(&(&1 =~ "status=changed"))
    Http.get(:owner, path) |> status!(200) |> has_raw!("password-form")

    # a browser with no session: the old password is refused, the new one signs in
    sign_in = Http.get(:fresh, "/login") |> status!(200) |> form!(&(&1.id == "login-form"), "sign-in form")
    old = submit(:fresh, sign_in, %{"login[email]" => owner.email, "login[password]" => owner.password}, "/login")
    redirect!(old, &String.starts_with?(&1, "/login"))
    login!(ctx, :fresh, %{owner | password: new})
    put_in(ctx, [:owner, :password], new)
  end
end

defmodule Journey.Verdict do
  @moduledoc false

  @type declared :: :complete | {atom(), String.t()} | {:blocked_by, atom()}

  @doc "Problems with a frontier declaration against the step order (empty when well formed)."
  def validate(frontier, order) when is_map(frontier) do
    strands = Map.new(order)

    for {strand, declared} <- frontier, problem <- check(strand, declared, strands, order), do: problem
  end

  def validate(other, _order), do: ["the frontier must be a map of strand => declaration, got #{inspect(other)}"]

  defp check(strand, declared, strands, order) do
    case {Map.fetch(strands, strand), declared} do
      {:error, _} ->
        ["frontier names an unknown strand #{inspect(strand)}"]

      {{:ok, _}, :complete} ->
        []

      {{:ok, ids}, {id, reason}} when is_atom(id) and id != :blocked_by and is_binary(reason) ->
        cond do
          id not in ids -> ["frontier #{inspect(strand)} names #{inspect(id)}, which is not one of its steps"]
          String.trim(reason) == "" -> ["frontier #{inspect(strand)} #{inspect(id)} has an empty reason"]
          true -> []
        end

      {{:ok, _}, {:blocked_by, id}} when is_atom(id) ->
        if Enum.any?(order, fn {_, ids} -> id in ids end),
          do: [],
          else: ["frontier #{inspect(strand)} is blocked by #{inspect(id)}, which is no step"]

      {_, other} ->
        ["frontier #{inspect(strand)} is malformed: #{inspect(other)}"]
    end
  end

  @doc "What each step of a strand must do: `[{id, :pass | {:fail, reason} | :unreached}]`."
  def expectations(ids, declared, strict?) do
    cond do
      strict? or declared in [nil, :complete] ->
        Enum.map(ids, &{&1, :pass})

      match?({:blocked_by, _}, declared) ->
        Enum.map(ids, &{&1, :unreached})

      true ->
        {frontier, reason} = declared
        {before, [_ | rest]} = Enum.split_while(ids, &(&1 != frontier))
        Enum.map(before, &{&1, :pass}) ++ [{frontier, {:fail, reason}}] ++ Enum.map(rest, &{&1, :unreached})
    end
  end

  @doc "Judge one step's outcome against what was expected of it: `:ok | {:violation, text}`."
  def judge(id, :pass, :pass), do: {id, :ok}

  def judge(id, {:fail, msg}, :pass),
    do: {id, {:violation, "step #{id} failed (it must pass): #{msg}"}}

  def judge(id, :pass, {:fail, reason}),
    do:
      {id,
       {:violation,
        "step #{id} PASSED but the frontier declares it fails (#{inspect(reason)}): move the frontier in gen_journey_frontier.exs to the next failing step"}}

  def judge(id, {:fail, msg}, {:fail, reason}) do
    if String.contains?(msg, reason),
      do: {id, :ok},
      else: {id, {:violation, "step #{id} failed for a different reason than the frontier declares.\n    declared: #{reason}\n    actual:   #{msg}"}}
  end

  @doc "Frontier rank of a declaration within a strand: higher is further along."
  def rank(_ids, nil), do: :infinity
  def rank(_ids, :complete), do: :infinity
  def rank(_ids, {:blocked_by, _}), do: -1

  def rank(ids, {id, _reason}) do
    case Enum.find_index(ids, &(&1 == id)) do
      nil -> :unknown
      i -> i
    end
  end

  defp lt?(a, b), do: a != :infinity and (b == :infinity or a < b)

  @doc """
  The ratchet: violations when `head` moves a strand backwards from `base`, or drops a strand `base` declared. A
  strand absent from `base` is new and free. `head == nil` (the file deleted) is allowed.
  """
  def ratchet(_base, nil, _order), do: []
  def ratchet(nil, _head, _order), do: []

  def ratchet(base, head, order) do
    strands = Map.new(order)

    for {strand, declared} <- base, problem <- one(strand, declared, Map.fetch(head, strand), Map.get(strands, strand)), do: problem
  end

  @doc """
  The ratchet over the two FILES: `base`/`head` are `{:ok, frontier_map}` or `:missing`. A deleted head file is allowed
  (the probe then requires every step to pass); a file that reappears after the journey existed without one is refused.
  """
  def ratchet_files(base, head, script_at_base?, order)
  def ratchet_files(_base, :missing, _script_at_base?, _order), do: []

  def ratchet_files(:missing, {:ok, _}, true, _order),
    do: ["the frontier file is back after it was deleted: a finished journey keeps no frontier"]

  def ratchet_files(:missing, {:ok, _}, false, _order), do: []
  def ratchet_files({:ok, base}, {:ok, head}, _script_at_base?, order), do: ratchet(base, head, order)

  defp one(strand, _declared, :error, _ids),
    do: ["strand #{inspect(strand)} was declared at the merge base and is gone: a finished strand is declared :complete, not removed"]

  defp one(strand, _declared, _head, nil), do: ["strand #{inspect(strand)} is declared at the merge base but is no longer a strand of the journey"]

  defp one(strand, declared, {:ok, head_declared}, ids) do
    {b, h} = {rank(ids, declared), rank(ids, head_declared)}

    cond do
      b == :unknown -> ["strand #{inspect(strand)}: the merge base's frontier step #{inspect(elem(declared, 0))} is no longer a step"]
      h == :unknown -> ["strand #{inspect(strand)}: the frontier step #{inspect(elem(head_declared, 0))} is not a step"]
      lt?(h, b) -> ["strand #{inspect(strand)} moved BACKWARDS: #{inspect(short(declared))} at the merge base, #{inspect(short(head_declared))} now"]
      true -> []
    end
  end

  defp short({id, _}), do: id
  defp short(other), do: other
end

defmodule Journey.Runner do
  @moduledoc false
  alias Journey.Verdict

  # One step. Anything but a context map is a FAILURE: a step that cannot run never counts as passed or skipped.
  def exec(fun, ctx) do
    case fun.(ctx) do
      %{} = new_ctx -> {:pass, new_ctx}
      other -> {{:fail, "step returned #{inspect(other, limit: 3)} instead of its context: a step that cannot run is a failure"}, ctx}
    end
  rescue
    e in Journey.Fail -> {{:fail, e.message}, ctx}
    e -> {{:fail, "step crashed: " <> Exception.message(e)}, ctx}
  catch
    kind, value -> {{:fail, "step #{kind}: #{inspect(value, limit: 5)}"}, ctx}
  end

  @doc """
  Run the strands. `frontier` is a map (or nil: every step must pass); `strict?` ignores it. Returns
  `%{violations: [text], reports: [report], lines: [text], results: %{id => outcome}}`.
  """
  def run(strands, frontier, opts) do
    strict? = Keyword.get(opts, :strict, false)
    ctx0 = Keyword.get(opts, :ctx, %{})
    printer = Keyword.get(opts, :print, fn _ -> :ok end)
    order = Enum.map(strands, fn {s, steps} -> {s, Enum.map(steps, &elem(&1, 0))} end)

    problems = if strict? or frontier == nil, do: [], else: Verdict.validate(frontier, order)

    if problems != [] do
      %{violations: problems, reports: [], results: %{}}
    else
      run_all(strands, frontier, strict?, ctx0, printer)
    end
  end

  defp run_all(strands, frontier, strict?, ctx0, printer) do
    {reports, results, violations, _ctx} =
      Enum.reduce(strands, {[], %{}, [], ctx0}, fn {strand, steps}, {reps, res, viol, ctx} ->
        declared = if strict? or frontier == nil, do: nil, else: Map.get(frontier, strand)
        ids = Enum.map(steps, &elem(&1, 0))
        exp = Verdict.expectations(ids, declared, strict?)
        {rep, res2, viol2, ctx2} = run_strand(strand, steps, exp, declared, strict?, printer, ctx, res)
        {reps ++ [rep], res2, viol ++ viol2, ctx2}
      end)

    # a strand declared blocked by a step must see that step NOT pass
    blocked =
      for {strand, {:blocked_by, blocker}} <- (if strict? or frontier == nil, do: %{}, else: frontier),
          Map.get(results, blocker) == :pass do
        "strand #{strand} is declared blocked by #{blocker}, but #{blocker} passes: move the frontier"
      end

    %{violations: violations ++ blocked, reports: reports, results: results}
  end

  defp run_strand(strand, steps, exp, declared, strict?, printer, ctx, res) do
    titles = Map.new(steps, fn {id, title, _} -> {id, title} end)
    funs = Map.new(steps, fn {id, _, fun} -> {id, fun} end)

    {outcomes, viol, ctx, res, _stop?} =
      Enum.reduce(exp, {[], [], ctx, res, false}, fn {id, expect}, {outs, viol, ctx, res, stop?} ->
        cond do
          expect == :unreached ->
            {outs ++ [{id, :unreached}], viol, ctx, res, stop?}

          stop? and not strict? ->
            {outs ++ [{id, :not_run}], viol, ctx, res, stop?}

          true ->
            {outcome, new_ctx} = exec(funs[id], ctx)
            {_, verdict} = Verdict.judge(id, outcome, expect)
            printer.(line(strand, id, titles[id], outcome, expect, verdict))

            case verdict do
              :ok -> {outs ++ [{id, outcome}], viol, new_ctx, Map.put(res, id, outcome), stop?}
              {:violation, text} -> {outs ++ [{id, outcome}], viol ++ [text], new_ctx, Map.put(res, id, outcome), true}
            end
        end
      end)

    passed = Enum.count(outcomes, &(elem(&1, 1) == :pass))
    unreached = Enum.count(outcomes, &(elem(&1, 1) == :unreached))
    not_run = Enum.count(outcomes, &(elem(&1, 1) == :not_run))

    if unreached > 0, do: printer.("JOURNEY #{strand}: NOT YET REACHABLE (#{unreached} steps: #{for({i, :unreached} <- outcomes, do: i) |> Enum.join(", ")})")
    if not_run > 0, do: printer.("JOURNEY #{strand}: #{not_run} steps NOT RUN after a failure")

    rep = %{
      strand: strand,
      total: length(steps),
      passed: passed,
      unreached: unreached,
      not_run: not_run,
      declared: declared,
      failed: for({i, {:fail, _}} <- outcomes, do: i)
    }

    {rep, res, viol, ctx}
  end

  defp line(strand, id, title, :pass, _expect, _verdict), do: "JOURNEY #{strand} #{id} PASS  #{title}"

  defp line(strand, id, title, {:fail, msg}, {:fail, _}, :ok),
    do: "JOURNEY #{strand} #{id} FAIL  #{title}\n    (the declared frontier) #{msg}"

  defp line(strand, id, title, {:fail, msg}, _expect, _verdict), do: "JOURNEY #{strand} #{id} FAIL  #{title}\n    #{msg}"

  @doc "The one-line summary per strand."
  def summary(reports) do
    Enum.map_join(reports, "; ", fn r ->
      tail =
        case r.declared do
          {:blocked_by, b} -> "blocked by #{b}, #{r.unreached} not yet reachable"
          {id, _} -> "frontier #{id}, #{r.unreached} not yet reachable"
          _ -> if r.failed == [], do: "complete", else: "failed #{Enum.join(r.failed, ", ")}"
        end

      "#{r.strand} #{r.passed}/#{r.total} passed, #{tail}"
    end)
  end
end

defmodule Journey.Main do
  @moduledoc false

  def run do
    cfg = config()
    strict? = System.get_env("JOURNEY_STRICT") == "1"
    refuse_mail_override!()

    overrides = [
      "endpoint: server true, http 127.0.0.1:#{cfg.port}",
      "repo: pool DBConnection.ConnectionPool, start_repo? true",
      "key directory: #{cfg.kms_dir}",
      "gate: #{cfg.otp_app} auth_required? true"
    ]

    IO.puts("JOURNEY runtime overrides (the only ones): " <> Enum.join(overrides, " | "))
    IO.puts("JOURNEY mode: " <> if(strict?, do: "STRICT (every step must pass; the frontier is ignored)", else: "frontier"))

    File.mkdir_p!(cfg.kms_dir)
    Application.put_env(:samen_core, :kms_key_dir, cfg.kms_dir)
    Application.put_env(cfg.otp_app, :start_repo?, true)
    Application.put_env(cfg.otp_app, :auth_required?, true)
    endpoint = Module.concat([inspect(cfg.module) <> "Web", "Endpoint"])
    repo = Module.concat(cfg.module, Repo)
    Application.put_env(cfg.otp_app, repo, Application.get_env(cfg.otp_app, repo) |> Keyword.put(:pool, DBConnection.ConnectionPool))

    Application.put_env(
      cfg.otp_app,
      endpoint,
      Application.get_env(cfg.otp_app, endpoint) |> Keyword.merge(server: true, http: [ip: {127, 0, 0, 1}, port: cfg.port])
    )

    url = Application.get_env(cfg.otp_app, endpoint)[:url] || []
    cfg = Map.put(cfg, :origin, "http://#{url[:host] || "localhost"}")

    {:ok, _} = Application.ensure_all_started(cfg.otp_app)
    Mix.ensure_application!(:inets)
    {:ok, _} = Application.ensure_all_started(:inets)
    Journey.Http.start(cfg.port)

    frontier = load_frontier()
    printer = &IO.puts/1

    result =
      Journey.Runner.run(Journey.Steps.strands(), frontier, strict: strict?, ctx: %{cfg: cfg}, print: printer)

    refuse_mail_override!()
    IO.puts("JOURNEY: " <> Journey.Runner.summary(result.reports))

    case result.violations do
      [] ->
        IO.puts(if strict?, do: "JOURNEY: ALL STEPS PASS", else: "JOURNEY: OK (the frontier is honoured)")
        System.halt(0)

      violations ->
        for v <- violations, do: IO.puts("JOURNEY VIOLATION: #{v}")
        IO.puts("JOURNEY: FAILED (#{length(violations)} violation(s))")
        System.halt(1)
    end
  end

  defp load_frontier do
    path = System.get_env("JOURNEY_FRONTIER") || Path.join(__DIR__, "gen_journey_frontier.exs")

    if File.exists?(path) do
      {frontier, _} = Code.eval_file(path)
      frontier
    else
      IO.puts("JOURNEY: no frontier file: every step must pass")
      nil
    end
  end

  defp config do
    fetch = fn k -> System.get_env(k) || (IO.puts("JOURNEY: #{k} is not set"); System.halt(2)) end

    %{
      otp_app: String.to_atom(fetch.("JOURNEY_APP")),
      module: Module.concat([fetch.("JOURNEY_MODULE")]),
      port: String.to_integer(fetch.("JOURNEY_PORT")),
      kms_dir: fetch.("JOURNEY_KMS_DIR"),
      record_table: fetch.("JOURNEY_RECORD_TABLE"),
      record_abbrev: fetch.("JOURNEY_RECORD_ABBREV"),
      run: Base.encode32(:crypto.strong_rand_bytes(4), case: :lower, padding: false)
    }
  end

  defp refuse_mail_override! do
    offending =
      (if Application.get_env(:samen_core, :delivery_env) != nil, do: ["config :samen_core, :delivery_env"], else: []) ++
        for {k, _} <- System.get_env(), Regex.match?(~r/^(SAMEN_)?.*(DELIVERY|SMTP)/, k), do: "environment variable #{k}"

    if offending != [] do
      IO.puts("JOURNEY: refusing to run, a mail-delivery override is present: #{Enum.join(offending, ", ")}")
      System.halt(2)
    end
  end
end

if System.get_env("JOURNEY_LIB_ONLY") != "1", do: Journey.Main.run()
