defmodule Samen.AI.EvalDataset do
  @moduledoc """
  A dataset for evals of an AI feature that an organisation keeps in its database (ADR-063 §2). `Samen.AI.Eval.Dataset` says what it holds and
  refuses text that looks like personal data. A dataset that belongs to the code is a JSON file with the same content instead.

  Each row is one version and is never changed: `new_version/2` writes the next one for the name, which needs an admin. Members read them.
  """
  use Samen.Resource,
    framework: true,
    otp_app: :samen_core,
    domain: Samen.AI.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    abbrev: "aed"

  require Ash.Query
  require Samen.Repo

  alias Samen.AI.Eval.Dataset

  resource do
    description("One immutable version of a dataset for evals of an AI feature. A change is a new version, never an edit.")
  end

  postgres do
    table("ai_eval_dataset")
    repo(Samen.Repo.compiled!(:samen_ai_eval_dataset_repo))
  end

  attributes do
    attribute(:name, :string, public?: true, allow_nil?: false, description: "The dataset's name; every version of one dataset shares it.")

    attribute(:version, :integer,
      public?: true,
      allow_nil?: false,
      writable?: false,
      description: "The version number, counted from 1 for each organization and dataset name."
    )

    attribute(:feature, :string, public?: true, allow_nil?: false, description: "The AI feature the cases are for: a built-in verb, or a name the app lists.")

    attribute(:bar, :float, public?: true, allow_nil?: false, default: 0.9, description: "The share of cases that must pass, above 0 and at most 1.")

    attribute(:cases, {:array, :map},
      public?: true,
      allow_nil?: false,
      description: "The cases: an id, an input, params and expectations each. Text that looks like personal data is refused."
    )

    attribute(:digest, :string,
      public?: true,
      allow_nil?: false,
      writable?: false,
      description: "A digest of the feature and the cases. Two results can be compared only when it is the same."
    )
  end

  identities do
    identity(:name_version, [:org_id, :name, :version])
  end

  actions do
    defaults([:read])

    create :new_version do
      description("Write the next version of a dataset. Refuses cases that are not well formed or hold text that looks like personal data.")
      accept([:org_id, :name, :feature, :bar, :cases])
      change(&__MODULE__.checked/2)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(Samen.Policy.OrgScope)
    end

    policy action_type(:create) do
      forbid_unless(Samen.Policy.OrgScope)
      forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
      authorize_if(always())
    end
  end

  @doc false
  def checked(changeset, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      get = &Ash.Changeset.get_attribute(changeset, &1)
      version = next_version(get.(:org_id), get.(:name))
      content = %{"name" => get.(:name), "version" => version, "feature" => get.(:feature), "bar" => get.(:bar), "cases" => get.(:cases)}

      case Dataset.new(content) do
        {:ok, dataset} -> Ash.Changeset.force_change_attributes(changeset, version: version, digest: dataset.digest)
        {:error, why} -> Ash.Changeset.add_error(changeset, field: :cases, message: why)
      end
    end)
  end

  # Runs in the transaction of the create; the identity refuses the second of two writes at one time.
  defp next_version(org_id, name) do
    last = __MODULE__ |> Ash.Query.filter(org_id == ^org_id and name == ^name) |> Ash.max!(:version, authorize?: false)
    (last || 0) + 1
  end

  @doc "Write the content of a dataset (string keys, as in a JSON file; its `version` is not read) as the next version of its name."
  @spec new_version(Samen.Scope.t(), map()) :: {:ok, Ash.Resource.Record.t()} | {:error, term()}
  def new_version(%Samen.Scope{} = scope, %{} = content) do
    attrs = for key <- [:name, :feature, :bar, :cases], Map.has_key?(content, to_string(key)), into: %{org_id: scope.actor.org_id}, do: {key, content[to_string(key)]}
    __MODULE__ |> Ash.Changeset.for_create(:new_version, attrs, scope: scope) |> Ash.create()
  end

  @doc "A version of a dataset, or the `:latest`, as the scope may read it."
  @spec fetch(Samen.Scope.t(), String.t(), pos_integer() | :latest) :: {:ok, Dataset.t()} | {:error, :not_found | term()}
  def fetch(%Samen.Scope{} = scope, name, version \\ :latest) do
    query = __MODULE__ |> Ash.Query.filter(name == ^name) |> Ash.Query.sort(version: :desc) |> Ash.Query.limit(1)
    query = if version == :latest, do: query, else: Ash.Query.filter(query, version == ^version)

    case Ash.read(query, scope: scope) do
      {:ok, [row]} -> Dataset.new(%{"name" => row.name, "version" => row.version, "feature" => row.feature, "bar" => row.bar, "cases" => row.cases})
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end
end
