defmodule Macaw.Live.Stream.Carrier do
  @moduledoc false
  # The page's side of a contained cell's drawing segments (spec/05 §9.1, §9.3): which
  # carrier each changed segment takes, the markup entries the cell's component renders,
  # and the frames sent to the page's channel. Held in the cell's `run` as `stream`:
  #
  #   seq       the instance's last frame sequence, kept across restarts so a later frame
  #             of a key always has the greater one
  #   token     the drawing token last carried, nil before the first (or after a crash)
  #   order     the segment keys in drawing order
  #   segments  each key's `{token, iodata}`, the bytes a re-send carries
  #   entries   each key's `{token, base64 | nil}`, its markup entry
  #
  # A segment whose key and token the held drawing has is unchanged: its entry is kept as it
  # is, so its markup is not resent. A changed one is carried by a frame when the page's
  # channel is joined and the cell has drawn before; else, the first drawing after a mount
  # or a restart, and every one with no channel, as base64 in its entry.

  alias Macaw.Live.Stream.Frame

  @doc false
  @spec new() :: map()
  def new, do: %{seq: 0, token: nil, order: [], segments: %{}, entries: %{}}

  @doc false
  # The held drawing forgotten, its sequence kept: the next drawing is the first.
  @spec reset(map() | nil) :: map()
  def reset(nil), do: new()
  def reset(held), do: %{new() | seq: held.seq}

  @doc false
  # A drawing carried: `{held, frames}`, the frames in drawing order for `channel` (a pid,
  # or nil with no channel joined).
  @spec carry(map() | nil, Macaw.Live.Stream.drawing(), pid() | nil, String.t()) ::
          {map(), [iodata()]}
  def carry(nil, drawing, channel, instance), do: carry(new(), drawing, channel, instance)

  def carry(held, {token, segments}, channel, instance) do
    stream? = is_pid(channel) and held.token != nil

    {order, kept, entries, frames, seq} =
      Enum.reduce(segments, {[], %{}, %{}, [], held.seq}, fn {key, t, bytes},
                                                             {order, kept, entries, frames, seq} ->
        kept = Map.put(kept, key, {t, bytes})

        case {Map.fetch(held.segments, key), stream?} do
          {{:ok, {^t, _bytes}}, _stream?} ->
            {[key | order], kept, Map.put(entries, key, Map.fetch!(held.entries, key)), frames,
             seq}

          {_changed, true} ->
            {:ok, frame} = Frame.encode(instance, t, key, seq + 1, bytes)
            {[key | order], kept, Map.put(entries, key, {t, nil}), [frame | frames], seq + 1}

          {_changed, false} ->
            {[key | order], kept, Map.put(entries, key, {t, base64(bytes)}), frames, seq}
        end
      end)

    held = %{
      seq: seq,
      token: token,
      order: Enum.reverse(order),
      segments: kept,
      entries: entries
    }

    {held, Enum.reverse(frames)}
  end

  @doc false
  # Keys the client asks for again under `token` (spec/05 §9.4): with a channel, each
  # current key's bytes as a new frame; without one, each such entry rendered as base64
  # in place. A token that is not the held drawing's, or a key it doesn't hold, re-sends
  # nothing: a newer drawing is on its way. `{held, frames, rerendered?}`.
  @spec resend(map(), String.t(), [String.t()], pid() | nil, String.t()) ::
          {map(), [iodata()], boolean()}
  def resend(%{token: token} = held, token, keys, channel, instance) when token != nil do
    asked = keys |> Enum.uniq() |> Enum.filter(&Map.has_key?(held.segments, &1))

    if is_pid(channel) do
      {frames, seq} =
        Enum.map_reduce(asked, held.seq, fn key, seq ->
          {t, bytes} = Map.fetch!(held.segments, key)
          {:ok, frame} = Frame.encode(instance, t, key, seq + 1, bytes)
          {frame, seq + 1}
        end)

      {%{held | seq: seq}, frames, false}
    else
      entries =
        Enum.reduce(asked, held.entries, fn key, entries ->
          {t, bytes} = Map.fetch!(held.segments, key)
          Map.put(entries, key, {t, base64(bytes)})
        end)

      {%{held | entries: entries}, [], asked != [] and entries != held.entries}
    end
  end

  def resend(held, _token, _keys, _channel, _instance), do: {held, [], false}

  @doc false
  # What the cell's component renders (spec/05 §9.3): the drawing token and each entry,
  # `{key, token, base64 | nil}`, in drawing order.
  @spec rendered(map()) :: %{token: String.t(), entries: [{String.t(), String.t(), term()}]}
  def rendered(held) do
    %{
      token: held.token,
      entries:
        Enum.map(held.order, fn key ->
          {t, c} = Map.fetch!(held.entries, key)
          {key, t, c}
        end)
    }
  end

  # Padded standard base64, as markup carries a segment (macaw_frame spec/10 §4.5).
  defp base64(bytes), do: bytes |> IO.iodata_to_binary() |> Base.encode64()
end
