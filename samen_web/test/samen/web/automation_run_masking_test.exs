defmodule Samen.Web.AutomationRunMaskingTest do
  @moduledoc """
  The page of a run on both planes (ADR-061 §6). It shows two protected things: the note of a decision, and the card of the
  record. For each: clear for the organisation; `••••` for an operator without a grant, with neither the text nor a token of the
  vault; and the proof that the mask assertion can fail.
  """
  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  import Samen.VaultTokenAssert

  require Ash.Query

  alias Samen.Web.Automation.{RunLive, RunReads}
  alias Samen.Web.Mount
  alias Samen.WebTest.AutomationRuns, as: R
  alias Samen.WebTest.Automation.Transition
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  @note "NOTE-SENTINEL ask Quentin first"
  @name "Quillon Recordname"

  setup do
    R.wire!()
    ctx = H.setup_accounts()
    record = R.person!(ctx.org_id)

    wf =
      R.workflow!(ctx.org_id, SpineAccounts.user_id(ctx.owner, ctx.org_id), [R.ask(%{"role" => "admin"}, [R.out("yes", "end")])], %{
        resource_key: inspect(Samen.WebTest.Crm.Person)
      })

    run = R.start!(wf, record)
    admin = %Samen.Scope{actor: %{id: SpineAccounts.user_id(ctx.admin, ctx.org_id), org_id: ctx.org_id, role: :admin, plane: :tenant, kind: :tenant}}
    {:ok, :decided} = Samen.Automation.Decide.decide(admin, run.id, run.step_seq, "yes", note: @note)
    Map.merge(ctx, %{run: run, tenant: mount(:tenant, ctx), operator: mount(:operator, ctx)})
  end

  # The mounts carry the namespaces a host gives them, so that the card of the record is found.
  defp mount(plane, ctx) do
    base = build_mount(:automation, plane: plane, target_org_id: ctx.org_id)
    %{base | labels: Map.merge(base.labels || %{}, %{identity_namespace: Samen.WebTest.Operator})}
  end

  defp page(mount, ctx), do: render_live(RunLive, mount, [ctx.org_id, ctx.run.id])

  test "the organisation reads the note, the name of who decided, and the record", ctx do
    page = page(ctx.tenant, ctx)
    assert page =~ @note
    assert page =~ @name
    assert page =~ ctx.admin.email
    refute_vault_token(page)
  end

  test "an operator without a grant sees the same page with every protected value masked", ctx do
    page = page(ctx.operator, ctx)
    assert page =~ "Is the price right?"
    assert page =~ ~s(class="run-note")
    assert page =~ ~s(id="run-record")
    assert_masked_dom!(page, [@note, "NOTE-SENTINEL", @name, "Quillon", "quillon@example.test", ctx.admin.email])
    refute_vault_token(page)
  end

  test "the note is masked in the value itself, not only on the page", ctx do
    note = fn mount -> mount |> RunReads.history(Mount.scope(mount, ctx.org_id), ctx.run) |> elem(1) |> List.last() |> Map.fetch!(:note) end
    assert_plane_clear!(note.(ctx.tenant), @note)
    assert_plane_masked!(note.(ctx.operator), @note)
  end

  test "the stored note is a token of the vault", ctx do
    %{rows: rows} = Samen.WebTest.Repo.query!("SELECT pii_wtr_note FROM wtr_transition WHERE wtr_run_id = $1 AND pii_wtr_note IS NOT NULL", [Ecto.UUID.dump!(ctx.run.id)])
    assert [["vt_" <> _]] = rows
    assert Transition |> Ash.Query.filter(run_id == ^ctx.run.id) |> Ash.count!(authorize?: false) == 2
  end

  test "the mask assertion fails on a page that shows the note or the record", ctx do
    clear = page(ctx.tenant, ctx)
    assert_leak_detected!(clear, @note)
    assert_leak_detected!(clear, @name)
    assert_raise ExUnit.AssertionError, fn -> assert_masked_dom!(clear, [@note]) end
    assert_raise ExUnit.AssertionError, fn -> assert_masked_dom!(clear, [@name]) end
  end
end
