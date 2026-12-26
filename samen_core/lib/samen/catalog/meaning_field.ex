defmodule Samen.Catalog.MeaningField do
  @moduledoc false
  # One `field :name, label: …, synonyms: […], units: …, unused: …` entry of a resource's `meaning do … end` section
  # (`Samen.Catalog`). The attribute's description is NOT here: it stays on the Ash attribute.
  defstruct [:name, :label, :units, synonyms: [], unused: false, __spark_metadata__: nil]

  @type t :: %__MODULE__{
          name: atom(),
          label: String.t() | nil,
          synonyms: [String.t()],
          units: String.t() | nil,
          unused: boolean(),
          __spark_metadata__: term()
        }
end
