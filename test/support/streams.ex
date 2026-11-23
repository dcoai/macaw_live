defmodule Macaw.Live.Test.Streams do
  @moduledoc false
  # The binary stream from the client's side (spec/05 §9): a page's channel joined as its
  # hook joins it, the frames it pushes read off the wire as the socket's serializer writes
  # them, and the live module's receive path (§9.4) as a reference model, so a move's frames
  # and markup can be delivered in either order and what is drawn compared. The model is
  # the live module's rule step for step (`received`, `settle`): no Node runs here
  # (macaw#355), and the tests read the JavaScript for the same steps as text.

  import Phoenix.ChannelTest

  alias Macaw.Live.Stream.Frame
  alias Macaw.Live.Test.Host

  @endpoint Macaw.Live.Test.Endpoint

  # The page's stream joined with the token its wrapper renders, the test process as the
  # transport, so each push arrives as the V2 serializer's `{:socket_push, :binary, bytes}`.
  # Answers the joined socket (its `channel_pid` the channel) once the page holds it.
  def join(view) do
    %{topic: topic, token: token} = Host.page(view).stream
    socket = %{socket(Macaw.Live.Test.Socket) | serializer: Phoenix.Socket.V2.JSONSerializer}
    {:ok, _reply, joined} = join(socket, Macaw.Live.Stream, topic, %{"token" => token})
    held(view, joined.channel_pid, 1_000)
    joined
  end

  defp held(_view, _pid, 0), do: raise("the page never took its stream")

  defp held(view, pid, n) do
    if Host.page(view).stream.pid == pid, do: :ok, else: held(view, pid, n - 1)
  end

  # A join with any token or topic: the channel's answer.
  def try_join(topic, params) do
    socket = %{socket(Macaw.Live.Test.Socket) | serializer: Phoenix.Socket.V2.JSONSerializer}
    join(socket, Macaw.Live.Stream, topic, params)
  end

  # The frames the channel pushed so far, in order, each as the socket's bytes on the
  # wire and the frame its payload decodes to. A round trip to the channel first, so every
  # push the page's frames caused is in the mailbox.
  def pushed(%Phoenix.Socket{channel_pid: channel}), do: pushed(channel)

  def pushed(channel) do
    if is_pid(channel) and Process.alive?(channel), do: _ = :sys.get_state(channel, :infinity)
    collect([])
  end

  defp collect(acc) do
    receive do
      {:socket_push, :binary, wire} ->
        wire = IO.iodata_to_binary(wire)

        <<0, jlen, tlen, elen, _join::binary-size(jlen), _topic::binary-size(tlen),
          _event::binary-size(elen), payload::binary>> = wire

        {:ok, frame} = Frame.decode(payload)
        collect([%{wire: byte_size(wire), frame: frame, payload: payload} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # -- the live module's receive path, as a model (spec/05 §9.4) ---------------------------

  # A client: per instance, each key's bytes by token with the frame's sequence, the
  # markup last seen, the token last drawn, and what it drew, in order.
  def client, do: %{bytes: %{}, markup: %{}, drawn: %{}, draws: []}

  # A frame received: kept by instance, key and token unless a later frame of that key is
  # already held, then its instance settled.
  def received(client, payload) do
    {:ok, f} = Frame.decode(payload)
    keys = Map.get(client.bytes, f.instance, %{})
    held = Map.get(keys, f.key, %{})

    if Enum.any?(held, fn {_t, {seq, _bytes}} -> seq > f.seq end) do
      client
    else
      held = Map.put(held, f.token, {f.seq, f.bytes})
      client = put_in(client, [:bytes, f.instance], Map.put(keys, f.key, held))
      settle(client, f.instance)
    end
  end

  # The markup after a patch: every stream element read and its instance settled.
  def patched(client, html) do
    streams = streams(html)
    client = %{client | markup: Map.merge(client.markup, streams)}
    Enum.reduce(Map.keys(streams), client, &settle(&2, &1))
  end

  # An instance settled: its markup's token drawn once every entry's bytes are held, an
  # entry's from its base64 or else from the frame of its key and token; a token drawn
  # before is not drawn again; a token missing bytes waits (`due/1` is what it asks once
  # its wait passes, §9.4). Bytes of a key under a token the markup no longer names, and
  # no newer, are dropped.
  def settle(client, instance) do
    case Map.fetch(client.markup, instance) do
      :error ->
        client

      {:ok, %{token: token, entries: entries}} ->
        keys = Map.get(client.bytes, instance, %{})

        found =
          Enum.map(entries, fn {k, t, c} ->
            case c do
              nil ->
                case get_in(keys, [k, t]) do
                  {_seq, bytes} -> {:ok, k, t, bytes}
                  nil -> {:missing, k}
                end

              c ->
                {:ok, k, t, Base.decode64!(c)}
            end
          end)

        missing = for {:missing, k} <- found, do: k
        keys = prune(keys, entries)
        client = put_in(client, [:bytes, instance], keys)

        cond do
          missing != [] ->
            client

          Map.get(client.drawn, instance) == token ->
            client

          true ->
            bytes = for {:ok, _k, _t, bytes} <- found, into: <<>>, do: bytes

            %{
              client
              | drawn: Map.put(client.drawn, instance, token),
                draws: client.draws ++ [{instance, token, bytes}]
            }
        end
    end
  end

  # What the client asks for once its wait has passed (spec/05 §9.4): for each instance
  # whose markup names a key it holds no bytes for, `{instance, token, keys}`.
  def due(client) do
    for {instance, %{token: token, entries: entries}} <- Enum.sort(client.markup),
        keys = Map.get(client.bytes, instance, %{}),
        missing =
          for({k, t, nil} <- entries, get_in(keys, [k, t]) == nil, do: k),
        missing != [],
        do: {instance, token, missing}
  end

  # The mw-request params of an ask, as the live module pushes them.
  def ask({instance, token, keys}),
    do: %{
      "instance" => instance,
      "name" => "mw:segments",
      "payload" => %{"token" => token, "keys" => keys}
    }

  # Each key keeps the bytes of the token its entry names and any frame newer than those.
  defp prune(keys, entries) do
    named = Map.new(entries, fn {k, t, _c} -> {k, t} end)

    Map.new(keys, fn {k, held} ->
      case Map.fetch(named, k) do
        {:ok, t} ->
          floor =
            case Map.fetch(held, t) do
              {:ok, {seq, _bytes}} -> seq
              :error -> -1
            end

          {k, Map.filter(held, fn {tk, {seq, _b}} -> tk == t or seq > floor end)}

        :error ->
          {k, held}
      end
    end)
  end

  defp parse(html) do
    if html =~ ~r/\A\s*<(!doctype|html)/i,
      do: LazyHTML.from_document(html),
      else: LazyHTML.from_fragment(html)
  end

  # Every stream element of `html`: by instance, its token and entries `{key, token,
  # base64 | nil}` in order.
  def streams(html) do
    html
    |> parse()
    |> LazyHTML.query("[data-mw-stream]")
    |> Enum.map(fn node ->
      [attrs] = LazyHTML.attributes(node)
      attrs = Map.new(attrs)

      entries =
        node
        |> LazyHTML.query("i[data-k]")
        |> LazyHTML.attributes()
        |> Enum.map(fn a ->
          a = Map.new(a)
          {a["data-k"], a["data-t"], a["data-c"]}
        end)

      {attrs["data-mw-stream"], %{token: attrs["data-mw-token"], entries: entries}}
    end)
    |> Map.new()
  end
end
