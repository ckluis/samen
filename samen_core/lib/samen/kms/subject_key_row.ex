defmodule Samen.Kms.SubjectKeyRow do
  @moduledoc """
  One row of `kms_subject_key` (`Samen.Kms.StoreSchema.V01`), as `Samen.Kms.DatabaseBacked` reads and writes it. A plain Ecto
  schema, never an Ash resource. `inspect/2` shows neither the wrapped key nor the subject.
  """
  use Ecto.Schema

  @primary_key {:subject_id, :string, source: :kms_subject_id, autogenerate: false, redact: true}
  schema "kms_subject_key" do
    field(:state, :string, source: :kms_state)
    field(:wrapped_key, :binary, source: :kms_wrapped_key, redact: true)
    field(:version, :string, source: :kms_version)
    field(:first_version, :string, source: :kms_first_version)
    field(:destroyed_at, :utc_datetime_usec, source: :kms_destroyed_at)
    field(:attestation_id, :string, source: :kms_attestation_id)
  end
end
