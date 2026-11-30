defmodule Samen.Schema.KernelRevealTest do
  @moduledoc """
  The kernel schema makes a reveal POSSIBLE (ADR-055), proven on the test host with the same sequence the generated-app flagship
  probe runs: a reveal is denied before any grant, returns the plaintext once a distinct approver grants it, and is denied
  again after the revoke.

  What matters is where the suspension table comes from. The reveal path checks the operator's suspension flag and FAILS CLOSED
  when the table cannot be read, so a database without `osp_operator_suspension` denies every reveal, grant or not. Here the
  scratch database is the test host's own migrations with that table removed, and the kernel delegate has to create it: if the
  delegate skipped the suspension table, the reveal after approval is denied and this test is red.

  The denial before the grant is attributed to the GRANT: the suspension check answers `{:ok, false}` (readable, not suspended)
  for that operator, so it is not the unreadable-table denial in disguise.
  """
  use ExUnit.Case, async: false

  alias Samen.Masked
  alias Samen.OperatorPlane.Suspension
  alias Samen.Reveal
  alias Samen.Reveal.Grants
  alias SamenCore.Support.RevealDomain.RevealPerson
  alias Samen.SchemaScratch, as: Scratch

  @version 20_300_801_000_000

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  defmodule OkVault do
    def reveal(_masked, _repo, _opts \\ []), do: {:ok, "plaintext@revealed.test"}
  end

  @repo_keys [:reveal_grant_repo, :operator_suspension_repo]

  setup_all do
    Scratch.start_all!("reveal")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    Scratch.migrate_host!()
    # the delegate must be what brings the suspension table (and the chain) to this database
    Scratch.Repo.query!("DROP TABLE osp_operator_suspension")
    Scratch.migrate(Scratch.Repo, [{@version, Delegate}])

    previous = for key <- @repo_keys, into: %{}, do: {key, Application.fetch_env(:samen_core, key)}
    for key <- @repo_keys, do: Application.put_env(:samen_core, key, Scratch.Repo)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:samen_core, key, v)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    :ok
  end

  # The grant is a row (`Grants.request/approve` write through resources bound to the test host's own repo, which this scratch
  # database is not; the flagship probe runs those calls in a generated app). What is under test is the suspension table the
  # kernel delegate brings: the grant gate reads it for every reveal.
  defp grant(requestor, subject) do
    %{rows: [[id]]} =
      Scratch.Repo.query!(
        """
        INSERT INTO rvg_reveal_grant (rvg_request_id, rvg_subject_id, rvg_requestor_id, rvg_granted_by, rvg_reason, rvg_expires_at, rvg_inserted_at, rvg_updated_at)
        VALUES (gen_random_uuid(), $1, $2, 'kernel-reveal-approver', 'kernel reveal test', now() + interval '1 hour', now(), now())
        RETURNING rvg_id
        """,
        [subject, requestor]
      )

    id
  end

  defp reveal(requestor, subject) do
    masked = Masked.new("vt_kernel_reveal", :emails)

    Reveal.reveal(requestor, masked, :reveal_email, RevealPerson, repo: Scratch.Repo, subject_id: subject, grant: Grants, vault: OkVault)
  end

  defp names, do: {"kernel-reveal-subject-#{System.unique_integer([:positive])}", "kernel-reveal-requestor-#{System.unique_integer([:positive])}"}

  test "a reveal is denied before any grant, returns the plaintext after approval, and is denied again after the revoke" do
    {subject, requestor} = names()

    # the denial is the GRANT's: the suspension table exists and says this operator is not suspended
    assert {:ok, false} = Suspension.status(requestor, repo: Scratch.Repo)
    assert {:error, :denied} = reveal(requestor, subject)

    grant_id = grant(requestor, subject)
    assert {:ok, "plaintext@revealed.test"} = reveal(requestor, subject)

    Scratch.Repo.query!("UPDATE rvg_reveal_grant SET rvg_revoked_at = now() WHERE rvg_id = $1", [grant_id])
    assert {:error, :denied} = reveal(requestor, subject)
  end

  test "POSITIVE CONTROL for the suspension table: an operator who IS suspended is denied even with a live grant" do
    {subject, requestor} = names()
    grant(requestor, subject)
    assert {:ok, "plaintext@revealed.test"} = reveal(requestor, subject)

    Scratch.Repo.query!(
      "INSERT INTO osp_operator_suspension (osp_operator_id, osp_reason, osp_suspended_at, osp_inserted_at, osp_updated_at) VALUES ($1, 'r', now(), now(), now())",
      [requestor]
    )

    assert {:ok, true} = Suspension.status(requestor, repo: Scratch.Repo)
    assert {:error, :denied} = reveal(requestor, subject)
  end
end
