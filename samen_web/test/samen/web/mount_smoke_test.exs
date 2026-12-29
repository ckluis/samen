defmodule Samen.Web.MountSmokeTest do
  @moduledoc """
  WS-F4 QA — the THIN mount smoke sweep for the framework LiveView fleet (ADR-009).

  ONE mount assertion per framework LiveView, driven through the REAL `mount/3` +
  `handle_params/3` + `render/1` lifecycle a mounted `live_session` route runs
  (`Samen.WebTest.DataCase.mount_smoke/3` — the signed-session round-trip +
  `CurrentOrg.resolve/3` + the initial load + render). This guards the class of a
  documented past production 500: a page that renders fine in an isolated component
  test but 500s on mount through the router (session deserialization, current-org
  resolution, the initial keyset read). It is deliberately NOT an event sweep — no
  `handle_event/3` is driven here (that scope was declined; thin smoke only).

  The sweep is data-driven so every LiveView gets its own assertion and ALL mount
  failures surface in one run (a raise is captured per-entry, then the whole set is
  asserted green) — a new framework LiveView that forgets its mount path is caught
  the moment it is added to `Samen.Web.Router.__routes__/2`.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.WebTest.Pages

  setup do
    Pages.seed!()
  end

  test "every framework LiveView mounts through the real router/live_session path (no 500)", ctx do
    surfaces = Pages.all(ctx)

    failures =
      Enum.reduce(surfaces, [], fn {label, module, mount, params}, acc ->
        try do
          html = mount_smoke(module, mount, params, Pages.extra(label))
          if is_binary(html) and byte_size(html) > 0, do: acc, else: [{label, "empty render"} | acc]
        rescue
          e -> [{label, Exception.format(:error, e, __STACKTRACE__) |> String.slice(0, 400)} | acc]
        catch
          kind, reason -> [{label, "#{kind}: #{inspect(reason)}"} | acc]
        end
      end)

    assert failures == [],
           "the following framework LiveViews failed to mount:\n" <>
             Enum.map_join(Enum.reverse(failures), "\n\n", fn {l, e} -> "  * #{l}: #{e}" end)

    # Non-vacuity: the sweep actually covered the whole fleet (guards an empty table).
    assert length(surfaces) >= 30
  end
end
