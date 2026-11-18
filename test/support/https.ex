defmodule Macaw.Live.Test.Https do
  @moduledoc false
  # A local HTTPS server for the opt-in `:tls` test of the default fetcher over OTP's
  # httpc (spec/06 §1.6; the default suite drives the fetcher over a transport of its own and
  # opens no socket): a certificate authority of the test's own, a server certificate for
  # `host` (localhost unless given), and a handful of answers by path. Each request is
  # reported to the test as `{:hit, path, request_head}`.

  @doc false
  # Starts a server owned by the caller: `%{port:, cacerts:}`, the authority the fetcher
  # must be given to trust it.
  def start(host \\ "localhost") do
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, String.to_charlist(host)}]}

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{root: key, intermediates: [], peer: key ++ [extensions: [san]]},
        client_chain: %{root: key, intermediates: [], peer: key}
      })

    {:ok, listen} =
      :ssl.listen(0, [:binary, active: false, reuseaddr: true] ++ data.server_config)

    {:ok, {_address, port}} = :ssl.sockname(listen)
    test = self()
    acceptor = spawn_link(fn -> accept(listen, test) end)
    :ok = :ssl.controlling_process(listen, acceptor)
    %{port: port, cacerts: data.client_config[:cacerts]}
  end

  defp accept(listen, test) do
    with {:ok, socket} <- :ssl.transport_accept(listen),
         handler = spawn(fn -> handle(test) end),
         :ok <- :ssl.controlling_process(socket, handler) do
      send(handler, {:socket, socket})
      accept(listen, test)
    end
  end

  defp handle(test) do
    receive do
      {:socket, socket} ->
        with {:ok, socket} <- :ssl.handshake(socket, 5_000) do
          serve(socket, test, "")
        end
    end
  end

  # Each request on a kept-alive connection, read up to its blank line and answered.
  defp serve(socket, test, buffer) do
    case String.split(buffer, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [_method, path | _] = String.split(head, " ", parts: 3)
        send(test, {:hit, path, head})
        answer(socket, path)
        serve(socket, test, rest)

      [_partial] ->
        case :ssl.recv(socket, 0) do
          {:ok, data} -> serve(socket, test, buffer <> data)
          {:error, _closed} -> :ok
        end
    end
  end

  defp answer(socket, "/hang"), do: :ssl.recv(socket, 0)

  defp answer(socket, "/big.png") do
    size = 1_000_000

    _ =
      :ssl.send(
        socket,
        "HTTP/1.1 200 OK\r\ncontent-type: image/png\r\ncontent-length: #{size}\r\n\r\n"
      )

    chunk = :binary.copy("x", 10_000)

    Enum.reduce_while(1..div(size, 10_000), :ok, fn _i, :ok ->
      case :ssl.send(socket, chunk) do
        :ok -> {:cont, :ok}
        {:error, _closed} -> {:halt, :closed}
      end
    end)
  end

  defp answer(socket, path) do
    {status, headers, body} =
      case path do
        "/ok.png" ->
          {"200 OK",
           [
             {"content-type", "image/png"},
             {"cache-control", "max-age=60"},
             {"set-cookie", "a=b"}
           ], "PNG"}

        "/redirect" ->
          {"302 Found", [{"location", "/ok.png"}], ""}

        _other ->
          {"404 Not Found", [], ""}
      end

    head = Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    _ =
      :ssl.send(
        socket,
        "HTTP/1.1 #{status}\r\n#{head}content-length: #{byte_size(body)}\r\n\r\n#{body}"
      )
  end
end
