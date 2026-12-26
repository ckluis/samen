defmodule Samen.Web.OutcomeTest do
  # What a plain POST did is worded by the page it goes back to, and by no other address.
  use Samen.WebTest.DataCase, async: false

  import Phoenix.ConnTest

  alias Samen.Web.Outcome
  alias Samen.WebTest.RoleHarness, as: H

  @endpoint Samen.WebTest.SecurityEndpoint

  setup do
    H.setup_accounts()
  end

  defp signed(page, org_id, code), do: Map.new(Outcome.query(put_in(build_conn().private[:phoenix_endpoint], @endpoint), page, org_id, code), fn {k, v} -> {to_string(k), to_string(v)} end)
  defp shown(login, path, params), do: login.conn |> get(path <> "?" <> URI.encode_query(params)) |> html_response(200)

  test "a code counts with its signature, for its page and its organisation, and for a minute" do
    params = signed(:records, "org-1", :saved)
    assert Outcome.code(@endpoint, :records, "org-1", params) == "saved"

    refute Outcome.code(@endpoint, :records, "org-2", params)
    refute Outcome.code(@endpoint, :members, "org-1", params)
    refute Outcome.code(@endpoint, :records, "org-1", %{params | "status" => "invalid"})
    refute Outcome.code(@endpoint, :records, "org-1", Map.delete(params, "signed"))
    refute Outcome.code(@endpoint, :records, "org-1", %{params | "signed" => ["x"]})

    old = Phoenix.Token.sign(@endpoint, "samen.web.outcome.v1", {:records, "org-1", "saved"}, signed_at: System.system_time(:second) - 61)
    refute Outcome.code(@endpoint, :records, "org-1", %{params | "signed" => old})
  end

  test "each page that words an outcome does it for a signed code only", ctx do
    login = H.log_in(ctx.owner)

    for {page, path, org_id, code, text} <- [
          {:records, "/records", ctx.org_id, "saved", "Record saved."},
          {:records, "/records", ctx.org_id, "invalid", "Some values were not accepted."},
          {:reveal_approvals, "/protected-settings/reveal-approvals", ctx.org_id, "approved", "Reveal approved."},
          {:members, "/protected-settings/members", ctx.org_id, "removed", Samen.Web.Settings.Members.message("removed")},
          {:privacy, "/protected-settings/privacy", ctx.org_id, "asked", Samen.Web.Settings.Privacy.message("asked")},
          {:password, "/protected-settings/security/password", nil, "changed", "Your password was changed."}
        ] do
      assert shown(login, path, Map.put(signed(page, org_id, code), "org", ctx.org_id)) =~ text
      refute shown(login, path, %{"org" => ctx.org_id, "status" => code}) =~ text
    end
  end
end
