defmodule Samen.Web.RequestLog do
  @moduledoc """
  Keeps the secret of a link out of the request log. Phoenix logs the path of every request, and the links of a mail carry a secret in
  theirs (`/reset/…`, `/invite/…`, `/verify/…`, `/unsubscribe/…`): whoever reads the log could use one that is still good.

      plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {Samen.Web.RequestLog, :level, []}

  A request whose path has a segment as long as such a secret (40 characters or more; an id has 36) gets no line in the log. Every other
  request is logged as before. The rule asks nothing of the routes, so it holds for a link at a path the app chose.
  """

  @secret_length 40

  @doc "The level a request is logged at: `:info`, and `false` (no line) when its path carries a secret."
  @spec level(Plug.Conn.t()) :: :info | false
  def level(%Plug.Conn{path_info: segments}), do: if(Enum.any?(segments, &(byte_size(&1) >= @secret_length)), do: false, else: :info)
end
