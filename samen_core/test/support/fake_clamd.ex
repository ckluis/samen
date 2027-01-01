defmodule SamenCore.Support.FakeClamd do
  @moduledoc """
  Speaks the protocol of ClamAV's manual (`INSTREAM`: chunks with a length of four bytes, a chunk of length zero at the end, an answer
  that ends with a zero byte), so that `Samen.Files.Scanner.ClamAV` is tested without ClamAV. It reports the test file every scanner knows.

  `mode`: `:scan`; `{:limit, bytes}` answers like `StreamMaxLength`; `{:say, bytes}` answers just that; `:silent` never answers.
  """

  def start(mode \\ :scan, listen \\ [ip: {127, 0, 0, 1}]) do
    {:ok, server} = :gen_tcp.listen(0, [:binary, active: false, packet: :raw] ++ listen)
    pid = spawn_link(fn -> accept(server, mode) end)
    :ok = :gen_tcp.controlling_process(server, pid)
    server
  end

  def address(server) do
    {:ok, {_ip, port}} = :inet.sockname(server)
    "127.0.0.1:#{port}"
  end

  defp accept(server, mode) do
    with {:ok, client} <- :gen_tcp.accept(server) do
      {:ok, "zINSTREAM\0"} = :gen_tcp.recv(client, 10)
      serve(client, mode)
      :gen_tcp.close(client)
      accept(server, mode)
    end
  end

  defp serve(client, mode) do
    limit = with({:limit, n} <- mode, do: n, else: (_ -> :infinity))

    case {read(client, "", limit), mode} do
      {:too_long, _} -> :gen_tcp.send(client, "INSTREAM size limit exceeded. ERROR\0")
      {_, {:say, answer}} -> :gen_tcp.send(client, answer)
      {_, :silent} -> :gen_tcp.recv(client, 0, 5_000)
      {bytes, _} -> :gen_tcp.send(client, if(bytes =~ "EICAR-STANDARD-ANTIVIRUS-TEST-FILE", do: "stream: Eicar-Signature FOUND\0", else: "stream: OK\0"))
    end
  end

  defp read(client, bytes, limit) do
    case :gen_tcp.recv(client, 4) do
      {:ok, <<0::32>>} -> bytes
      {:ok, <<n::32>>} when byte_size(bytes) + n > limit -> with({:ok, _} <- :gen_tcp.recv(client, n), do: :too_long)
      {:ok, <<n::32>>} -> with({:ok, chunk} <- :gen_tcp.recv(client, n), do: read(client, bytes <> chunk, limit))
    end
  end
end
