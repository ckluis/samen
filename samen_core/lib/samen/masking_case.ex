defmodule Samen.MaskingCase do
  @moduledoc """
  Per-plane masking-test helpers (WS-E E2i.1) — the green/red/sabotage assertion
  shape from the shipped masking red-paths (WS-A notifications inbox, WS-E E2.2
  file preview), encoded as a helper library so every new PII surface (E3 CSV
  export, E4 search projection, E5 profile self-edit, E7.2 flagship probe) writes
  the SAME non-vacuous three-part proof instead of re-deriving it by hand.
  Sibling of `Samen.RedPath`/`Samen.Factory` (WS-D D1): test infra shipped in
  lib so hosts and verticals consume it too.

  ## The per-plane masking-test pattern (masking watch-list discipline)

  Every surface that renders a vault-routed (🔒) field ships THREE proofs:

    1. **GREEN** — the tenant plane (and operator-WITH-grant) resolves the field
       CLEAR: the plaintext, not a `%Samen.Masked{}`. → `assert_plane_clear!/2`
    2. **RED** — the operator-without-grant plane resolves to `%Samen.Masked{}`:
       renders `••••`, NEVER the plaintext, NEVER a `vt_*` vault token.
       → `assert_plane_masked!/2`, `assert_masked_dom!/2`, `assert_two_plane!/3`
    3. **SABOTAGE twin (anti-tautology)** — the red assertion is REFUTABLE: the
       same record flipped to the tenant plane goes clear (the resolver is the
       gate, not a blanket mask), and a deliberately-leaked render IS detected
       by the same scan. → `assert_leak_detected!/2` + a plane flip via
       `resolve_on_plane/4`

  A masking test with only half of this is vacuous — see the reference
  consumers: `samen_web/test/samen/web/file_preview_masking_test.exs` (first
  consumer, WS-E E2.2) and `samen_web/test/samen/web/notifications_masking_test.exs`.

  ## Usage

      use Samen.MaskingCase   # imports the helpers below

      resolved = resolve_on_plane(record, MyApp.Notification, :operator,
                   repo: MyApp.Repo, grant: DenyAllGrant)
      assert_plane_masked!(resolved.rendered_body, @secret)

  `resolve_on_plane/4` runs `Samen.Api.PiiResolution.resolve/4` — the SAME seam
  every framework read surface (`Samen.Web.Files.Reads`, list/detail Reads, CSV
  export cells, search projections) resolves through — with the canonical
  per-plane actor shape (`plane_actor/1`).
  """

  import ExUnit.Assertions

  alias Samen.Masked

  @mask "••••"

  defmacro __using__(_opts) do
    quote do
      import Samen.MaskingCase
    end
  end

  @doc "The canonical mask string a `%Samen.Masked{}` renders as."
  def mask, do: @mask

  @doc """
  The canonical per-plane actor for masking tests: `:tenant` → the org's own
  plane (PII clear); `:operator` → an impersonating operator (PII masked unless
  a reveal grant covers the subject).
  """
  def plane_actor(:tenant), do: %{plane: :tenant}

  def plane_actor(:operator),
    do: %{plane: :operator, impersonation: %{session_id: "op-session"}}

  @doc """
  Resolve one record through `Samen.Api.PiiResolution.resolve/4` on `plane` —
  the same seam the framework read surfaces run on every result. `opts` pass
  through to the resolver (`:repo` required; `:grant` injects the reveal
  authority for operator cases).
  """
  def resolve_on_plane(record, resource, plane, opts \\ []) do
    [resolved] = Samen.Api.PiiResolution.resolve([record], resource, plane_actor(plane), opts)
    resolved
  end

  @doc """
  GREEN half: the resolved value on this plane is the CLEAR plaintext — equal to
  `plaintext` and not a `%Samen.Masked{}`. Returns the value.
  """
  def assert_plane_clear!(value, plaintext) do
    assert value == plaintext,
           "expected the plane to resolve CLEAR to #{inspect(plaintext)}, got: #{inspect(value)}"

    refute match?(%Masked{}, value)
    value
  end

  @doc """
  RED half: the resolved value on the operator-without-grant plane is a
  `%Samen.Masked{}` — renders exactly `••••`, never the plaintext, never a
  `vt_*` vault token. Pass the plaintext (when known) so the not-the-plaintext
  refutation is explicit. Returns the value.
  """
  def assert_plane_masked!(value, plaintext \\ nil) do
    assert match?(%Masked{}, value),
           "expected a %Samen.Masked{} on the operator plane, got: #{inspect(value)}"

    if plaintext != nil, do: refute(value == plaintext)
    assert to_string(value) == @mask
    Samen.VaultTokenAssert.refute_vault_token(to_string(value))
    value
  end

  @doc """
  Both directions on the SAME record — tenant clear ∧ operator masked. The only
  difference between the two reads is the plane, so this is the anti-tautology
  proof that masking is the resolver's per-plane decision.
  """
  def assert_two_plane!(tenant_value, operator_value, plaintext) do
    assert tenant_value == plaintext
    refute match?(%Masked{}, tenant_value)
    refute operator_value == plaintext
    assert to_string(operator_value) == @mask
    :ok
  end

  @doc """
  DOM green half for a masked render: the mask string is present; every entry
  in `plaintexts` is ABSENT (mask-by-omission); no `vt_*` vault token anywhere
  in the DOM. Returns the html.
  """
  def assert_masked_dom!(html, plaintexts) do
    assert html =~ @mask, "expected the masked render to show #{@mask}"

    Enum.each(List.wrap(plaintexts), fn plaintext ->
      refute html =~ plaintext,
             "mask-by-omission FAILED: plaintext #{inspect(plaintext)} leaked into the DOM"
    end)

    Samen.VaultTokenAssert.refute_vault_token(html, "a vt_* vault token leaked into the DOM")
    html
  end

  @doc """
  SABOTAGE twin: prove the mask scan is refutable — a render fed the LEAKED
  plaintext (a modeled broken resolver) IS caught by the same scan that the
  masked render passes. A `refute html =~ plaintext` that could never fail is a
  tautology; this makes the flip explicit.
  """
  def assert_leak_detected!(leaked_html, plaintext) do
    assert leaked_html =~ plaintext,
           "the sabotage render was expected to LEAK #{inspect(plaintext)} (proving the " <>
             "mask scan is refutable), but the leak was not present — the sabotage is vacuous"

    leaked_html
  end

  @cursor_params ["page[after]", "page[before]"]

  @doc """
  Every vault-routed leaf found in the pagination cursors of a JSON:API `body` (a decoded map): a leaf that is a
  `%Samen.Masked{}` or shaped like a vault token. `[]` means every cursor in the body's `links` is clean.

  Both cursor formats are decoded here, independently of the framework's own cursor guard: the JSON form (base64 of a
  JSON list) and the signed form (base64 of a 32-byte MAC followed by an Erlang term, read with `:safe`). A cursor
  that decodes in neither form is not a clean cursor: the helper fails instead of passing over it.
  """
  def cursor_leaks(body) when is_map(body) do
    body
    |> link_urls()
    |> Enum.flat_map(&cursors_in/1)
    |> Enum.flat_map(&decode_cursor!/1)
    |> Enum.flat_map(&leaves/1)
    |> Enum.filter(&vault_leaf?/1)
  end

  @doc """
  Refutation half for list pagination: no cursor linked from the JSON:API `body` carries a vault token or a
  `%Samen.Masked{}` value. Returns the body.
  """
  def refute_token_in_cursors!(body) do
    leaks = cursor_leaks(body)

    assert leaks == [],
           "a pagination cursor carries vault-routed values: #{length(leaks)} leaf(s) found"

    body
  end

  @doc """
  SABOTAGE twin of `refute_token_in_cursors!/1`: a body whose links are built from cursors that DO carry a vault
  token IS detected, so the refutation above is not a tautology. Returns the body.
  """
  def assert_cursor_leak_detected!(leaking_body) do
    assert cursor_leaks(leaking_body) != [],
           "the sabotage body was expected to carry a vault token in a cursor (proving the cursor scan is " <>
             "refutable), but none was found — the sabotage is vacuous"

    leaking_body
  end

  defp link_urls(term) when is_map(term) do
    Enum.flat_map(term, fn
      {"links", %{} = links} -> Enum.flat_map(links, fn {_name, link} -> link_url(link) end) ++ link_urls(links)
      {_key, value} -> link_urls(value)
    end)
  end

  defp link_urls(term) when is_list(term), do: Enum.flat_map(term, &link_urls/1)
  defp link_urls(_term), do: []

  defp link_url(url) when is_binary(url), do: [url]
  defp link_url(%{"href" => url}) when is_binary(url), do: [url]
  defp link_url(_other), do: []

  defp cursors_in(url) do
    case URI.parse(url).query do
      nil -> []
      query -> query |> URI.decode_query() |> Enum.filter(fn {k, _v} -> k in @cursor_params end) |> Enum.map(&elem(&1, 1))
    end
  end

  defp decode_cursor!(cursor) do
    with {:ok, raw} <- Base.decode64(cursor),
         {:ok, values} <- decode_json_cursor(raw) || decode_signed_cursor(raw) do
      [values]
    else
      _ -> flunk("a pagination cursor decodes in neither the JSON nor the signed form")
    end
  end

  defp decode_json_cursor(<<"[", _::binary>> = raw) do
    case Jason.decode(raw) do
      {:ok, values} when is_list(values) -> {:ok, values}
      _ -> nil
    end
  end

  defp decode_json_cursor(_raw), do: nil

  defp decode_signed_cursor(<<_mac::binary-size(32), term::binary>>) do
    {:ok, :erlang.binary_to_term(term, [:safe])}
  rescue
    ArgumentError -> :error
  end

  defp decode_signed_cursor(_raw), do: :error

  defp leaves(value) when is_list(value), do: Enum.flat_map(value, &leaves/1)
  defp leaves(value) when is_map(value) and not is_struct(value), do: value |> Map.values() |> Enum.flat_map(&leaves/1)
  defp leaves(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.flat_map(&leaves/1)
  defp leaves(value), do: [value]

  defp vault_leaf?(%Masked{}), do: true
  defp vault_leaf?(value), do: Samen.Vault.token?(value)
end
