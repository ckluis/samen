defmodule SamenCore.Support.SkeletonKms do
  @moduledoc """
  A `Samen.Kms` adapter somebody has begun and not written: it says so with `__kms_skeleton__?/0`, answers
  `{:error, :not_implemented}`, and a production start on it is refused (`Samen.Kms.assert_prod_adapter_ready!/2`).
  """
  @behaviour Samen.Kms

  @doc "The marker the boot guard reads."
  def __kms_skeleton__?, do: true

  @impl true
  def generate_subject_key(_subject_id), do: {:error, :not_implemented}
  @impl true
  def unwrap(_subject_id), do: {:error, :not_implemented}
  @impl true
  def shred(_subject_id), do: {:error, :not_implemented}
  @impl true
  def attest(_subject_id), do: {:error, :not_implemented}
  @impl true
  def key_material_present?(_subject_id), do: true
  @impl true
  def backups_disabled?, do: false
  @impl true
  def pseudonym(_subject_id, _target_subject_id), do: {:error, :not_implemented}
  @impl true
  def list_active_subjects, do: {:error, :unsupported}
end
