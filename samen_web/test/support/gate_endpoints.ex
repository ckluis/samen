defmodule Samen.WebTest.GateUnloadedEndpoint do
  @moduledoc """
  A compiled Phoenix endpoint that no test starts, so a test can unload it from the VM (its beam stays on disk) and call the
  production boot guard while the module is on the code path but not loaded.
  """
  use Phoenix.Endpoint, otp_app: :samen_web_tenant_gate_secret_test_app
end
