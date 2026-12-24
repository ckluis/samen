defmodule Samen.KmsConformanceTest do
  @moduledoc """
  Contract tests: all KMS adapters (FileBacked and DatabaseBacked, the two stores an app
  keeps its keys in, InMemory and AwsKmsDynamo) pass the same cases: they implement the SAME `Samen.Kms` behaviour semantics (ADR-001 §8.1; T1.4).

  AwsKmsDynamo is tested in disabled mode (aws_kms_dynamo_enabled: false) where
  it delegates to InMemory — this verifies the skeleton compiles and passes the
  conformance suite shape without a live AWS account.

  T188: family #1 (KMS, non-ESP, in-core) consumer of the shared
  `Samen.AdapterConformanceCase` kit — its named compile-time `adapter:` guard, and the
  post-shred `unwrap -> :shredded` refusal below now runs through the shared, generalized
  `assert_refusal_table!/1` (WS-C).
  """
  use Samen.AdapterConformanceCase, adapter: Samen.Kms.InMemory
  use ExUnit.Case, async: false

  @adapters [Samen.Kms.FileBacked, Samen.Kms.DatabaseBacked, Samen.Kms.InMemory, Samen.Kms.AwsKmsDynamo]

  setup do
    # InMemory agent is supervised — ensure it is running.
    unless Process.whereis(Samen.Kms.InMemory), do: Samen.Kms.InMemory.start_link()
    # Reset FileBacked outage flag.
    Samen.Kms.FileBacked.simulate_outage(false)
    # AwsKmsDynamo delegates to InMemory in disabled mode; ensure InMemory is running.

    # DatabaseBacked keeps its keys in the vault's repo, under the master keys of a wrapper.
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SamenCore.TestRepo)
    start_supervised!({SamenCore.Support.FakeWrapper, ["k1"]})
    before = for key <- [:vault_repo, :kms_wrapper], do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :vault_repo, SamenCore.TestRepo)
    Application.put_env(:samen_core, :kms_wrapper, SamenCore.Support.FakeWrapper)

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)
  end

  for adapter <- @adapters do
    @adapter adapter

    describe "#{inspect(adapter)}" do
      test "implements the Samen.Kms behaviour" do
        behaviours =
          @adapter.module_info(:attributes)
          |> Keyword.get_values(:behaviour)
          |> List.flatten()

        assert Samen.Kms in behaviours
      end

      test "generate -> unwrap round trip yields a 32-byte DEK" do
        s = subj()
        assert {:ok, _wrapped} = @adapter.generate_subject_key(s)
        assert {:ok, dek} = @adapter.unwrap(s)
        assert byte_size(dek) == 32
      end

      test "generate creates a key once: a second generate returns the stored key" do
        s = subj()
        assert {:ok, first} = @adapter.generate_subject_key(s)
        assert {:ok, ^first} = @adapter.generate_subject_key(s)
        assert {:ok, other} = @adapter.generate_subject_key(subj())
        refute other == first
      end

      test "shredding an erased subject again returns the recorded attestation" do
        s = subj()
        {:ok, _} = @adapter.generate_subject_key(s)
        assert {:ok, first} = @adapter.shred(s)
        assert {:ok, second} = @adapter.shred(s)
        assert second.state == :shredded
        assert second.attestation_id == first.attestation_id
        assert second.destroyed_at == first.destroyed_at
        assert {:ok, %{attestation_id: aid}} = @adapter.attest(s)
        assert aid == first.attestation_id
      end

      test "an erased subject never gets a new key" do
        s = subj()
        {:ok, _} = @adapter.generate_subject_key(s)
        {:ok, %{attestation_id: aid}} = @adapter.shred(s)

        assert {:error, :shredded} = @adapter.generate_subject_key(s)
        assert @adapter.key_material_present?(s) == false
        assert {:ok, %{state: :shredded, attestation_id: ^aid}} = @adapter.attest(s)
      end

      test "attest of active subject reports :active" do
        s = subj()
        {:ok, _} = @adapter.generate_subject_key(s)
        assert {:ok, %{state: :active}} = @adapter.attest(s)
      end

      test "shred yields a positive attestation and denies unwrap" do
        s = subj()
        {:ok, _} = @adapter.generate_subject_key(s)

        assert {:ok, %{state: :shredded, destroyed_at: dt, attestation_id: aid}} =
                 @adapter.shred(s)

        assert dt != nil
        assert is_binary(aid)

        # T188: routed through the shared kit's generalized refusal-semantics assertion
        # instead of a bare `assert` — DRY with the AI/other adapter-family consumers.
        assert_refusal_table!([
          {"#{inspect(@adapter)}.unwrap/1 post-shred", fn -> @adapter.unwrap(s) end, :shredded}
        ])
      end

      test "attest after shred stays :shredded (positive tombstone, not absence) — RED PATH 3" do
        s = subj()
        {:ok, _} = @adapter.generate_subject_key(s)
        {:ok, _} = @adapter.shred(s)
        # ADR-001 red path 3: absent != shredded; must be a POSITIVE tombstone.
        assert {:ok, %{state: :shredded}} = @adapter.attest(s)
      end

      test "key_material_present? tracks ACTUAL DEK destruction, not the tombstone — P2 shred defence-in-depth" do
        s = subj()
        {:ok, _} = @adapter.generate_subject_key(s)
        # Before shred, the wrapped DEK exists.
        assert @adapter.key_material_present?(s) == true

        {:ok, _} = @adapter.shred(s)

        # RED PATH (Gate-0 P2): post-shred, the KEY MATERIAL must actually be gone,
        # independent of the tombstone. If shred only wrote a tombstone but left the
        # DEK, this would be true — and the key would still be recoverable. It MUST
        # be false: deny post-shred depends on real key destruction.
        assert @adapter.key_material_present?(s) == false
      end

      test "key_material_present? is false for a never-seen subject" do
        assert @adapter.key_material_present?("never-#{System.unique_integer()}") == false
      end

      test "attest of unknown subject is :absent (not :shredded)" do
        # :absent is FAIL for a post-shred oracle assertion (ADR-001 §5).
        # This test verifies the adapter correctly distinguishes :absent from :shredded.
        assert {:ok, %{state: :absent}} = @adapter.attest("never-#{System.unique_integer()}")
      end

      test "an id that is no subject name is refused by every callback, and never read as destroyed" do
        for id <- ["", "a/b", ".a", "a.dek", String.duplicate("a", 201)] do
          for answer <- [@adapter.generate_subject_key(id), @adapter.unwrap(id), @adapter.shred(id), @adapter.attest(id)] do
            assert answer == {:error, :invalid_subject}
          end

          assert @adapter.key_material_present?(id)
        end
      end

      # the skeleton lists nothing
      if adapter != Samen.Kms.AwsKmsDynamo do
        test "the subjects it lists are the ones with a key and the ones with a tombstone" do
          {live, erased} = {subj(), subj()}
          for s <- [live, erased], do: {:ok, _} = @adapter.generate_subject_key(s)
          {:ok, _} = @adapter.shred(erased)

          {:ok, active} = @adapter.list_active_subjects()
          {:ok, shredded} = @adapter.list_shredded_subjects()
          assert live in active and erased in shredded
          refute erased in active or live in shredded
        end
      end

      if adapter == Samen.Kms.DatabaseBacked do
        test "backups_disabled? is false for a store in the database, whose backups hold the wrapped keys" do
          assert @adapter.backups_disabled?() == false
        end
      else
        test "backups_disabled? is true for the dev/stub external store" do
          assert @adapter.backups_disabled?() == true
        end
      end

      test "pseudonym is stable pre-shred and denied post-shred — RED PATH 4 (RQ5)" do
        s = subj()
        {:ok, _} = @adapter.generate_subject_key(s)
        assert {:ok, p1} = @adapter.pseudonym(s, s)
        assert {:ok, p2} = @adapter.pseudonym(s, s)
        # Stable: same input always produces same pseudonym.
        assert p1 == p2
        assert byte_size(p1) == 64

        {:ok, _} = @adapter.shred(s)
        # RED PATH 4: after shred, pseudonym key is unreconstructable (RQ5).
        assert {:error, :shredded} = @adapter.pseudonym(s, s)
      end
    end
  end

  defp subj, do: "conf-#{System.unique_integer([:positive])}"
end
