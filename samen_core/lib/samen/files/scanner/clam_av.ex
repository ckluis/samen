defmodule Samen.Files.Scanner.ClamAV do
  @moduledoc """
  Asks a ClamAV that YOU installed. Samen brings none: ClamAV is a program of its own, under a licence of its own (GPL version 2), and
  this module only talks to it over a socket, in the protocol its manual describes. Nothing of it is part of samen or of an app made
  with samen.

      config :samen_core, Samen.Files,
        scanner: Samen.Files.Scanner.ClamAV,
        scanner_config: %{address: "scanner.internal:3310"}

  `address` is the host and port of `clamd` (`"127.0.0.1:3310"`, `"[::1]:3310"`) or the absolute path of its socket
  (`"/run/clamav/clamd.ctl"`). `timeout` is how long, in milliseconds, to wait for an answer (default three minutes).

  `clamd` speaks without a password and without encryption: let only the app reach its port, on the same machine or in a private network.

  What to set in `clamd.conf`: `StreamMaxLength` at least as large as `max_bytes` of the app, or a larger file is not scanned and stays
  locked; and `AlertExceedsMax yes`, because without it ClamAV calls a file clean of which it read only a part.

  Answers: `{:ok, :clean}` only for `clamd`'s own `stream: OK`; `{:ok, :infected}` when it names a find, which is logged; everything
  else is an error, and the file stays locked: `:not_configured` (no usable address), `:unreachable`, `:timeout`, `:too_large`,
  `:connection_lost`, `:unexpected_answer`.
  """
  @behaviour Samen.Files.Scanner

  require Logger

  @chunk 65_536
  @connect_timeout 5_000
  @timeout 180_000
  @longest_answer 4_096

  @impl Samen.Files.Scanner
  def scan(binary, config) when is_binary(binary) and is_map(config) do
    timeout = Map.get(config, :timeout) || @timeout

    with {:ok, host, port} <- address(Map.get(config, :address)),
         {:ok, socket} <- connect(host, port, timeout) do
      try do
        ask(socket, binary, timeout)
      after
        :gen_tcp.close(socket)
      end
    end
  end

  def scan(_binary, _config), do: {:error, :invalid_argument}

  @doc "Reads an address: `{:ok, host, port}` for `:gen_tcp.connect/4`, or `{:error, :not_configured}`."
  @spec address(term()) :: {:ok, term(), :inet.port_number()} | {:error, :not_configured}
  def address("/" <> _ = path), do: {:ok, {:local, path}, 0}

  def address(address) when is_binary(address) do
    with [_, host, port] <- Regex.run(~r/\A(\[[0-9a-fA-F:.]+\]|[^\s:\/\[\]]+):(\d{1,5})\z/, address),
         port when port in 1..65_535 <- String.to_integer(port) do
      host = host |> String.trim_leading("[") |> String.trim_trailing("]") |> String.to_charlist()

      case :inet.parse_address(host) do
        {:ok, ip} -> {:ok, ip, port}
        {:error, _name} -> {:ok, host, port}
      end
    else
      _ -> {:error, :not_configured}
    end
  end

  def address(_none), do: {:error, :not_configured}

  defp connect(host, port, timeout) do
    family = if is_tuple(host) and tuple_size(host) == 8, do: [:inet6], else: []

    case :gen_tcp.connect(host, port, family ++ [:binary, active: false, packet: :raw, send_timeout: timeout], @connect_timeout) do
      {:ok, socket} -> {:ok, socket}
      {:error, _reason} -> {:error, :unreachable}
    end
  end

  # A stream that is too long is answered, and the connection closed, while the bytes are still on their way: the answer is read then too.
  defp ask(socket, binary, timeout) do
    sent = with :ok <- :gen_tcp.send(socket, "zINSTREAM\0"), do: send_chunks(socket, binary)

    case {sent, answer(socket, "", System.monotonic_time(:millisecond) + timeout)} do
      {_sent, {:ok, "INSTREAM size limit exceeded" <> _}} -> {:error, :too_large}
      {:ok, {:ok, answer}} -> verdict(answer)
      {:ok, {:error, reason}} -> {:error, reason}
      {{:error, _reason}, _answer} -> {:error, :connection_lost}
    end
  end

  defp send_chunks(socket, <<chunk::binary-size(@chunk), rest::binary>>) do
    with :ok <- :gen_tcp.send(socket, [<<@chunk::32>>, chunk]), do: send_chunks(socket, rest)
  end

  defp send_chunks(socket, ""), do: :gen_tcp.send(socket, <<0::32>>)
  defp send_chunks(socket, last), do: :gen_tcp.send(socket, [<<byte_size(last)::32>>, last, <<0::32>>])

  # An answer ends with a zero byte. One that is cut off before it is no answer.
  defp answer(_socket, read, _deadline) when byte_size(read) > @longest_answer, do: {:error, :unexpected_answer}

  defp answer(socket, read, deadline) do
    case :gen_tcp.recv(socket, 0, max(deadline - System.monotonic_time(:millisecond), 0)) do
      {:ok, more} ->
        case String.split(read <> more, "\0", parts: 2) do
          [answer, _rest] -> {:ok, answer}
          [unfinished] -> answer(socket, unfinished, deadline)
        end

      {:error, :timeout} ->
        {:error, :timeout}

      {:error, _closed} ->
        {:error, :connection_lost}
    end
  end

  defp verdict("stream: OK"), do: {:ok, :clean}

  defp verdict("stream: " <> found) do
    if String.ends_with?(found, " FOUND") do
      Logger.warning("[Samen.Files.Scanner.ClamAV] found " <> String.replace(found, ~r/[^A-Za-z0-9 ._:\-]/, "?"))
      {:ok, :infected}
    else
      {:error, :unexpected_answer}
    end
  end

  defp verdict(_other), do: {:error, :unexpected_answer}
end
