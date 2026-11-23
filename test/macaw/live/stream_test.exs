defmodule Macaw.Live.StreamTest do
  # The binary stream (spec/05 §9, spec/07 §9): the seam a contained value hands its
  # segments through, the frame, joining and carrying, and the client's receive path,
  # driven as a model with the frames and markup the server sends (`Macaw.Live.Test.Streams`)
  # and read in the live module as text (no Node runs here, macaw#355).
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Stream
  alias Macaw.Live.Stream.{Carrier, Frame}
  alias Macaw.Live.Test.{Canvas, JsText, Moves, Streams, Work}

  doctest Macaw.Live.Stream
  doctest Macaw.Live.Stream.Frame

  setup :start_live

  # A data move changing one row in each of chunks 0, 2 and 5 of the canvas (250 items a
  # segment), to value `v`.
  defp three(v), do: %{10 => v, 600 => v, 1_300 => v}

  # The canvas's drawing as its value holds it: each segment's bytes in drawing order,
  # concatenated, read from the cell's process.
  defp drawing(board) do
    value = :sys.get_state(cell_pid(board.view, board.instance), :infinity).value
    {token, segments} = Canvas.segments(value)
    {token, for({_k, _t, bytes} <- segments, into: <<>>, do: bytes)}
  end

  defp stream(view, instance), do: Map.fetch!(Streams.streams(render(view)), instance)

  defp carried(view, instance) do
    for {k, _t, c} <- stream(view, instance).entries, into: %{}, do: {k, c != nil}
  end

  # -- 9.1 the seam ---------------------------------------------------------------------

  # live-client-stream-seam-rule
  @tag verifies: ["spec/05-client.md#live-client-stream-seam-rule"]
  @tag :capture_log
  test "a contained value's segments/1 reaches the page as {key, token, iodata}; the first drawing after a mount carries every segment as base64 and a later one with the channel joined carries each changed segment as a frame, its entry only its key and token; an unchanged segment sends nothing; a malformed answer stops the cell naming its faults; a value without segments/1 renders no stream",
       context do
    seam(context)
  end

  defp seam(context) do
    board = Moves.mount(context, :canvas, 2_500)

    # The page holds what segments/1 answered: each key's token and bytes.
    {token, bytes} = drawing(board)
    held = cell(board.view, board.instance).run.stream
    assert held.token == token and length(held.order) == 10

    assert for(k <- held.order, into: <<>>, do: elem(Map.fetch!(held.segments, k), 1)) ==
             bytes

    # The first drawing after the mount: every segment base64.
    first = stream(board.view, board.instance)
    assert first.token == "1"
    assert Enum.all?(first.entries, fn {_k, _t, c} -> is_binary(c) end)

    # A later one, joined: each changed segment by a frame, its entry key and token alone,
    # and only the changed entries in the diff.
    joined = Streams.join(board.view)
    m = Moves.data(board, three(1))
    frames = Streams.pushed(joined)
    assert Enum.map(frames, & &1.frame.key) == ["c0", "c2", "c5"]
    assert Enum.all?(frames, &(&1.frame.token == "2" and &1.frame.instance == board.instance))
    assert m.entries == 3

    after_move = stream(board.view, board.instance)
    assert after_move.token == "2"

    for {k, t, c} <- after_move.entries do
      if k in ["c0", "c2", "c5"],
        do: assert({t, c} == {"2", nil}),
        else: assert(t == "1" and is_binary(c))
    end

    # A frame's bytes are the segment's, raw.
    {_token, segments} =
      Canvas.segments(:sys.get_state(cell_pid(board.view, board.instance), :infinity).value)

    raw = Map.new(segments, fn {k, _t, b} -> {k, b} end)
    for f <- frames, do: assert(f.frame.bytes == raw[f.frame.key])

    # The seam read directly: a component without segments/1, a malformed drawing.
    assert Stream.segments(Macaw.Live.Test.Grid, %{}) == :none

    assert {:error, {:segments, faults}} =
             Stream.segments(Canvas, %{bad: true})

    assert {[:segments, 0, :key], {:type, :string}} in faults
    assert {[:segments, 0, :bytes], {:type, :iodata}} in faults
    assert {[:segments, 2], {:duplicate_key, "c0"}} in faults

    assert Stream.segments(Canvas, %{bad: false, drawing: 0, chunks: %{}}) == {:ok, {"0", []}}

    # A malformed answer stops the cell, with its faults as the reason.
    bad = Moves.mount(context, :canvas_bad, 50)
    assert {:crashed, {:exit, {:segments, [_ | _]}}} = cell(bad.view, bad.instance).drawn

    # The reference grid hands no segments: no stream is rendered for it.
    grid = Moves.mount(context, :grid, 50)
    refute render(grid.view) =~ "data-mw-stream="
    assert cell(grid.view, grid.instance).run.stream == nil
  end

  # live-client-stream-seam-modes
  @tag verifies: ["spec/05-client.md#live-client-stream-seam-modes"]
  test "a socketless render and a live render of a contained cell with segments/1 carry its stream element and drawing tokens; a neutral render and a print render carry neither",
       context do
    s = "m#{System.unique_integer([:positive])}"
    mounts = [{{:canvas, s}, [board: 50, ceiling: 5_000, debounce: 0]}]
    instance = "#{s}-grid"

    # Socketless, the first render: the component's own stream element, every segment
    # base64.
    socketless = static(context, mounts)
    assert socketless =~ ~s(data-mw-stream="#{instance}")
    assert socketless =~ "data-mw-token="
    assert socketless =~ "data-c="

    # Live: the runtime's stream element after the component's render.
    {:ok, view, _html} = visit(context, mounts)
    settle(view)
    live = render(view)
    assert live =~ ~s(data-mw-stream="#{instance}")
    assert live =~ "data-mw-token="

    # Neutral and print: static renders, carrying no runtime state (macaw_component 02 §3).
    for mode <- [:neutral, :print] do
      {:ok, html} =
        Macaw.Surface.show(Macaw.Live.Test.Fixtures.surface(:canvas, s),
          registry: Macaw.Live.Test.Fixtures.registry(),
          mode: mode,
          ceiling: 5_000,
          sources: Macaw.Live.Test.Fixtures.board_sources(50),
          now: Macaw.Live.Test.Fixtures.now()
        )

      html = Phoenix.HTML.safe_to_string(html)
      assert html =~ ~s(data-mw-instance="#{instance}")
      refute html =~ "data-mw-stream"
      refute html =~ "data-mw-token"
      refute html =~ "data-t="
      refute html =~ "data-c="
    end
  end

  # -- 9.2 the frame --------------------------------------------------------------------

  defp name, do: StreamData.string(:alphanumeric, min_length: 1, max_length: 255)

  # live-client-stream-frame-rule
  @tag verifies: ["spec/05-client.md#live-client-stream-frame-rule"]
  test "encode/5 writes the header and the bytes unchanged and decode/1 reads them back over generated instances, tokens, keys, sequences and bytes; a name out of range, a sequence out of range and bytes that are no iodata are faults; a truncated or trailing frame is a fault; neither raises" do
    frame_property()
  end

  defp frame_property do
    check all(
            instance <- name(),
            token <- name(),
            key <- name(),
            seq <- StreamData.integer(0..0xFFFFFFFF),
            parts <- StreamData.list_of(StreamData.binary(), max_length: 4)
          ) do
      {:ok, frame} = Frame.encode(instance, token, key, seq, parts)
      frame = IO.iodata_to_binary(frame)
      bytes = IO.iodata_to_binary(parts)
      assert binary_part(frame, byte_size(frame) - byte_size(bytes), byte_size(bytes)) == bytes

      assert Frame.decode(frame) ==
               {:ok, %{instance: instance, token: token, key: key, seq: seq, bytes: bytes}}

      if byte_size(frame) > 0,
        do:
          assert(
            Frame.decode(binary_part(frame, 0, byte_size(frame) - 1)) ==
              {:error, [{[], :truncated}]}
          )

      assert Frame.decode(frame <> <<0>>) == {:error, [{[], :trailing}]}
    end

    long = String.duplicate("a", 256)
    assert Frame.encode(long, "t", "k", 1, "") == {:error, [{[:instance], {:too_long, 255}}]}

    assert Frame.encode("", 1, nil, -1, [:no]) ==
             {:error,
              [
                {[:instance], {:type, :string}},
                {[:token], {:type, :string}},
                {[:key], {:type, :string}},
                {[:seq], {:type, :u32}},
                {[:bytes], {:type, :iodata}}
              ]}

    assert Frame.encode("i", "t", "k", 0x1_0000_0000, "") == {:error, [{[:seq], {:type, :u32}}]}
    assert Frame.decode(:frame) == {:error, [{[], {:type, :binary}}]}
    assert Frame.decode(<<>>) == {:error, [{[], :truncated}]}

    assert Frame.decode(<<0, 0, 0, 0::64>>) ==
             {:ok, %{instance: "", token: "", key: "", seq: 0, bytes: ""}}
  end

  # -- 9.3 joining and carrying ---------------------------------------------------------

  # live-client-stream-carry-rule
  @tag verifies: ["spec/05-client.md#live-client-stream-carry-rule"]
  test "a connected page renders its topic and token on each wrapper and its socketless render neither; its token joins the page's topic and the page takes the channel; a forged token, another topic and an ended page are refused and the page stays base64; with no channel every render carries base64 throughout; the next render after a reconnect carries the drawn state as base64; the channel ends with its page and a page whose channel ended carries base64",
       context do
    carry(context)
  end

  defp carry(context) do
    # The socketless render names no stream, and draws every segment base64 itself.
    static = static(context, [{{:canvas, "st"}, [board: 2_500, ceiling: 5_000]}])
    refute static =~ "data-mw-channel"
    assert %{token: "1", entries: entries} = Map.fetch!(Streams.streams(static), "st-grid")
    assert length(entries) == 10 and Enum.all?(entries, fn {_k, _t, c} -> is_binary(c) end)

    # Connected, each wrapper names the page's topic and token.
    board = Moves.mount(context, :canvas, 2_500)
    html = render(board.view)
    %{topic: topic, token: token} = page(board.view).stream
    assert topic == Stream.topic(board.view.id)
    assert html =~ ~s(data-mw-channel="#{topic}" data-mw-channel-token="#{token}")

    # Refused: a forged token, the page's token on another topic, an ended page.
    assert Streams.try_join(topic, %{"token" => "forged"}) == {:error, %{reason: "refused"}}
    assert Streams.try_join("mw:other", %{"token" => token}) == {:error, %{reason: "refused"}}
    assert Streams.try_join(topic, %{}) == {:error, %{reason: "refused"}}
    assert Streams.try_join("lv:" <> board.view.id, %{"token" => token}) |> elem(0) == :error

    ended = spawn(fn -> :ok end)
    ref = Process.monitor(ended)
    await({:DOWN, ^ref, :process, ^ended, _})
    stale = Stream.token(Macaw.Live.Test.Endpoint, "gone", ended)
    assert Streams.try_join("mw:gone", %{"token" => stale}) == {:error, %{reason: "refused"}}
    assert page(board.view).stream.pid == nil

    # With no channel, every move carries base64 throughout.
    for v <- 1..2 do
      Moves.data(board, three(v))
      assert carried(board.view, board.instance) |> Map.values() |> Enum.all?()
    end

    # Joined, the page takes the channel; a move then goes by frames.
    joined = Streams.join(board.view)
    assert page(board.view).stream.pid == joined.channel_pid
    Moves.data(board, three(3))
    assert length(Streams.pushed(joined)) == 3
    refute carried(board.view, board.instance)["c0"]

    # The channel gone, the page carries base64 again.
    Process.unlink(joined.channel_pid)
    close(joined)
    gone(board.view, 1_000)
    Moves.data(board, three(4))
    assert Streams.pushed(joined) == []
    assert carried(board.view, board.instance) |> Map.values() |> Enum.all?()

    # A reconnect mounts again: its first drawing carries the drawn state base64.
    joined_again = Streams.join(board.view)
    Moves.data(board, three(5))
    assert length(Streams.pushed(joined_again)) == 3
    again = Moves.mount(context, :canvas, 2_500)
    assert carried(again.view, again.instance) |> Map.values() |> Enum.all?()

    # The channel ends with its page.
    page = spawn(fn -> receive do: (:stop -> :ok) end)
    token = Stream.token(Macaw.Live.Test.Endpoint, "fake", page)
    {:ok, _reply, fake} = Streams.try_join("mw:fake", %{"token" => token})
    Process.unlink(fake.channel_pid)
    ref = watch(fake.channel_pid)
    send(page, :stop)
    await({:DOWN, ^ref, :process, _pid, :normal})
  end

  defp close(socket), do: Phoenix.ChannelTest.close(socket)

  defp gone(_view, 0), do: flunk("the page never saw its channel end")

  defp gone(view, n) do
    if page(view).stream.pid == nil, do: :ok, else: gone(view, n - 1)
  end

  # -- 9.4 the receive path -------------------------------------------------------------

  # live-client-stream-receive-rule
  @tag verifies: ["spec/05-client.md#live-client-stream-receive-rule"]
  test "a move's frames and its markup delivered in either order draw the same bytes, equal to the value's segments and to a page with no channel; a drawing superseded before its bytes arrive is never drawn; a dropped frame is asked for by key and recovered, by a frame with the channel and by base64 without it; mw:segments for a token not current re-sends nothing and malformed asks are dropped; the live module reads frames from an ArrayBuffer, draws only complete tokens and asks through mw-request",
       context do
    receive_path(context)
  end

  defp receive_path(context) do
    board = Moves.mount(context, :canvas, 2_500)
    plain = Moves.mount(context, :canvas, 2_500)
    base = Streams.patched(Streams.client(), render(board.view))
    assert [{_, "1", _}] = base.draws

    joined = Streams.join(board.view)
    Moves.data(board, three(1))
    Moves.data(plain, three(1))
    frames = Enum.map(Streams.pushed(joined), & &1.payload)
    html = render(board.view)
    {token, expected} = drawing(board)

    # Frames first, then markup; markup first, then frames.
    a =
      base
      |> then(&Enum.reduce(frames, &1, fn f, c -> Streams.received(c, f) end))
      |> Streams.patched(html)

    b =
      base
      |> Streams.patched(html)
      |> then(&Enum.reduce(frames, &1, fn f, c -> Streams.received(c, f) end))

    assert List.last(a.draws) == {board.instance, token, expected}
    assert List.last(b.draws) == List.last(a.draws)
    assert Streams.due(a) == [] and Streams.due(b) == []

    # A page with no channel draws the same bytes from base64 alone.
    p = Streams.patched(Streams.client(), render(plain.view))
    assert {_, ^token, ^expected} = List.last(p.draws)

    # Superseded: a second move before the first's markup arrives; the first never draws.
    Moves.data(board, %{10 => 7})
    frames2 = Enum.map(Streams.pushed(joined), & &1.payload)
    html2 = render(board.view)
    {token2, expected2} = drawing(board)
    c = base |> Streams.patched(html)
    c = Enum.reduce(frames2, c, &Streams.received(&2, &1))
    c = Streams.patched(c, html2)
    c = Enum.reduce(frames, c, &Streams.received(&2, &1))
    assert Enum.map(c.draws, &elem(&1, 1)) == ["1", token2]
    assert List.last(c.draws) == {board.instance, token2, expected2}

    # A dropped frame: asked for by key, re-sent alone as a frame, then drawn.
    Moves.data(board, three(2))
    [f0, dropped, f2] = Streams.pushed(joined)
    html3 = render(board.view)
    {token3, expected3} = drawing(board)
    d = Enum.reduce([f0, f2], Streams.patched(c, html3), &Streams.received(&2, &1.payload))
    refute Enum.any?(d.draws, &(elem(&1, 1) == token3))
    assert [{_, ^token3, [key]} = ask] = Streams.due(d)
    assert key == dropped.frame.key
    render_hook(board.view, "mw-request", Streams.ask(ask))
    [resent] = Streams.pushed(joined)
    assert resent.frame.key == key and resent.frame.seq > f2.frame.seq
    d = Streams.received(d, resent.payload)
    assert List.last(d.draws) == {board.instance, token3, expected3}

    # A token not current re-sends nothing; malformed asks are dropped.
    render_hook(board.view, "mw-request", Streams.ask({board.instance, "1", [key]}))

    render_hook(board.view, "mw-request", %{
      "instance" => board.instance,
      "name" => "mw:segments",
      "payload" => %{"token" => token3, "keys" => "c0"}
    })

    render_hook(board.view, "mw-request", %{
      "instance" => "nobody",
      "name" => "mw:segments",
      "payload" => %{"token" => token3, "keys" => [key]}
    })

    render_hook(board.view, "mw-request", %{"name" => "mw:segments"})
    assert Streams.pushed(joined) == []

    # Without the channel, a dropped frame is recovered as base64 in its entry.
    Moves.data(board, three(3))
    [g0, lost, g2] = Streams.pushed(joined)
    {token4, expected4} = drawing(board)

    e =
      Enum.reduce(
        [g0, g2],
        Streams.patched(d, render(board.view)),
        &Streams.received(&2, &1.payload)
      )

    [ask] = Streams.due(e)
    Process.unlink(joined.channel_pid)
    close(joined)
    gone(board.view, 1_000)
    render_hook(board.view, "mw-request", Streams.ask(ask))
    assert Streams.pushed(joined) == []
    assert carried(board.view, board.instance)[lost.frame.key]
    e = Streams.patched(e, render(board.view))
    assert List.last(e.draws) == {board.instance, token4, expected4}

    # The live module: frames from an ArrayBuffer, read by the header's layout; a drawing
    # handed over only once complete; the ask through mw-request under the runtime's name.
    live = JsText.code(JsText.live())
    assert live =~ "if (!(buffer instanceof ArrayBuffer) || utf8 === null) return null;"
    assert live =~ "const seq = view.getUint32(at);"
    assert live =~ "const length = view.getUint32(at + 4);"
    assert live =~ "if (at + length !== view.byteLength) return null;"
    assert live =~ ~s(const SEGMENTS = "mw:segments";)
    assert live =~ ~s(const FRAME_EVENT = "s";)
    assert live =~ ~s(const STREAM_EVENT = "macaw:stream";)
    assert live =~ "const ASK_MS = 250;"
    assert live =~ "for (const kept of tokens.values()) if (kept.seq > frame.seq) return;"
    assert live =~ "if (missing.length > 0) {"
    assert live =~ "if (h.drawn === token) return;"

    assert live =~
             "hook.pushEvent(names.request, { instance, name: SEGMENTS, payload: { token, keys } });"

    assert live =~ "live.getSocket().channel(topic, { token });"
    assert live =~ ~s|channel.join().receive("error", () => channel.leave());|
    assert live =~ "new MutationObserver("
    assert Stream.event() == "s"
  end

  # -- spec/07 §9 the stream's bounds ---------------------------------------------------

  # Measured 2026-11-17 on the reference canvas (2,500 items, ten segments of 250 records
  # of 24 bytes), a move of three segments: 24,207 bytes in base64 against 18,336 on the
  # stream (171 of diff, three frames of 6,055), 76%; the page's work 330,000 in base64
  # against 150,000 on the stream.
  @low 0.70
  @high 0.80

  # live-perf-stream-rule
  @tag verifies: ["spec/07-performance.md#live-perf-stream-rule"]
  test "on the reference canvas a 2,500-item move's diff and frames together are between 70% and 80% of the same move's base64 diff; on the stream the page runs no base64 encode, its carry of the move costing under a tenth of the reductions of the encode the base64 carry runs; a dropped frame is recovered by one request re-sending its key alone; the first render carries every segment as base64",
       context do
    stream_bounds(context)
  end

  defp stream_bounds(context) do
    # The first render, before the socket connects: every segment base64.
    static = static(context, [{{:canvas, "first"}, [board: 2_500, ceiling: 5_000]}])
    %{entries: entries} = Map.fetch!(Streams.streams(static), "first-grid")
    assert Enum.all?(entries, fn {_k, _t, c} -> is_binary(c) end)

    board = Moves.mount(context, :canvas, 2_500)
    assert carried(board.view, board.instance) |> Map.values() |> Enum.all?()

    # In base64: the move twice, the second measured, its encodes counted.
    Moves.data(board, three(1))
    {base64, encoded} = encodes(board.view, fn -> Moves.data(board, three(2)) end)
    assert encoded == 3

    joined = Streams.join(board.view)
    Moves.data(board, three(3))
    _ = Streams.pushed(joined)

    channel = joined.channel_pid
    before = reductions(channel)
    held = cell(board.view, board.instance).run.stream
    {streamed, encoded} = encodes(board.view, fn -> Moves.data(board, three(4)) end)
    frames = Streams.pushed(joined)
    spent = reductions(channel) - before
    assert encoded == 0

    wire = streamed.bytes + (frames |> Enum.map(& &1.wire) |> Enum.sum())
    ratio = wire / base64.bytes

    assert ratio >= @low and ratio <= @high,
           "#{wire} bytes on the stream against #{base64.bytes} in base64: #{Float.round(ratio, 3)}"

    # Spec/07 §1 still holds, diff and frames together, the channel's work counted.
    assert streamed.total + spent <= 5_000_000 and wire <= 200 * 1_024

    # In reductions: the page's carry of this move on the stream against the same carry in
    # base64, beside the encode of the move's three segments it saves.
    {_token, segments} =
      Canvas.segments(:sys.get_state(cell_pid(board.view, board.instance), :infinity).value)

    drawing =
      {elem(
         Canvas.segments(:sys.get_state(cell_pid(board.view, board.instance), :infinity).value),
         0
       ), segments}

    {on_stream, _} =
      Work.reductions(fn -> Carrier.carry(held, drawing, self(), board.instance) end)

    {in_base64, _} = Work.reductions(fn -> Carrier.carry(held, drawing, nil, board.instance) end)
    changed = for f <- frames, do: f.frame.bytes
    {encode, _} = Work.reductions(fn -> Enum.map(changed, &Base.encode64/1) end)

    assert in_base64 >= encode and on_stream * 10 <= encode,
           "the carry #{on_stream} on the stream and #{in_base64} in base64, the encode #{encode}"

    # A dropped frame: one request re-sends its key alone.
    Moves.data(board, three(5))
    [_kept, dropped, _also] = Streams.pushed(joined)
    {token, _bytes} = drawing(board)

    render_hook(
      board.view,
      "mw-request",
      Streams.ask({board.instance, token, [dropped.frame.key]})
    )

    assert [resent] = Streams.pushed(joined)
    assert resent.frame.key == dropped.frame.key and resent.frame.bytes == dropped.frame.bytes
  end

  defp reductions(pid), do: pid |> Process.info(:reductions) |> elem(1)

  # What `fun` answers and how many base64 encodes the view's process ran meanwhile, read
  # by tracing its calls of `Base.encode64`.
  defp encodes(view, fun) do
    pid = view.pid
    :erlang.trace_pattern({Base, :encode64, :_}, true, [:local])
    :erlang.trace(pid, true, [:call])
    result = fun.()
    _ = :sys.get_state(pid, :infinity)
    :erlang.trace(pid, false, [:call])
    {result, count_calls(pid, 0)}
  end

  defp count_calls(pid, n) do
    receive do
      # encode64/1 is encode64/2 with its default: each encode counted once.
      {:trace, ^pid, :call, {Base, :encode64, [_bytes, _opts]}} -> count_calls(pid, n + 1)
      {:trace, ^pid, :call, {Base, :encode64, _other}} -> count_calls(pid, n)
    after
      0 -> n
    end
  end
end
