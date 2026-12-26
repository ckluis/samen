defmodule Samen.Schema.Ctx do
  @moduledoc false
  # What a `Samen.Schema.Step` is given (ADR-055): the repo the migration runs against, the calling migration
  # module, the app's Postgres role, the component and version being applied, and the set of tables that
  # ALREADY exist when the step starts (read after every earlier queued command was flushed), and `groups`, the
  # component's recorded `created`/`adopted` origin per table group (`Samen.Schema.Version.groups/2`; what a `down` consults). A step that moves suites
  # (`Samen.Schema.SuiteMove`) also sets `snapshot`, the shape its tables must have under this app's names, and `extras`, what the app
  # declared as its own on them.
  #
  # `app_role` is `nil` unless the delegate passed `otp_app:` and `repo:` (`Samen.OperatorPlane.Migration.app_role!/2`
  # derives it: knob, then the repo's `:username`, else a raise); a step that needs a role and has none raises.

  @enforce_keys [:repo, :caller, :component, :version]
  defstruct [:repo, :caller, :component, :version, :app_role, :snapshot, existing: MapSet.new(), groups: %{}, extras: %{}]

  @type t :: %__MODULE__{
          repo: module(),
          caller: module(),
          component: String.t(),
          version: pos_integer(),
          app_role: String.t() | nil,
          existing: MapSet.t(String.t()),
          groups: %{String.t() => String.t()},
          snapshot: %{String.t() => map()} | nil,
          extras: %{String.t() => [String.t()]}
        }

  @doc "The app role, or a raise naming the missing `otp_app:`/`repo:` options."
  @spec app_role!(t()) :: String.t()
  def app_role!(%__MODULE__{app_role: role}) when is_binary(role), do: role

  def app_role!(%__MODULE__{component: component, version: version}) do
    raise ArgumentError,
          "Samen.Schema #{component} v#{version} needs the app's Postgres role (it REVOKEs UPDATE, DELETE on the " <>
            "append-only audit chain): pass `otp_app:` and `repo:` from the delegate migration"
  end
end
