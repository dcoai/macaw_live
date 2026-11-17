defmodule Macaw.Live.Stream do
  @moduledoc """
  The binary stream (spec/05 §9): one Phoenix channel per page, beside its LiveView,
  joined by the page's `MacawSurface` hook, carrying a contained value's changed drawing
  segments as binary frames (`Macaw.Live.Stream.Frame`), so a live update sends its bytes
  raw and its markup only each segment's key and token. The first render, and every render
  while no channel is joined, carries the segments as base64 in markup, so a page without
  a socket, or whose channel is refused, is complete and never fails (spec/00 §2). A
  neutral or print render carries no stream and no drawing token: it is static (spec/05
  §9.1).

  **The host declares it** in the socket its `LiveSocket` connects to, beside LiveView's
  own channels:

      defmodule MyAppWeb.LiveSocket do
        use Phoenix.LiveView.Socket
        channel "mw:*", Macaw.Live.Stream
      end

  A host that doesn't declare it refuses every join, and its pages stay base64.

  **The seam a component draws through** (spec/05 §9.1) is `segments/2`: a contained
  component exporting `segments/1` hands the runtime its drawing as `{token, [{key, token,
  iodata}]}`, and the runtime decides each segment's carrier.

  **Joining:** a connected page renders its topic, `"mw:<id>"` (`topic/1`, the LiveView's
  id), and a token signed by the endpoint naming the page's process (`token/3`) on each
  surface's wrapper; the hook joins the topic once per page with `{"token": token}`. The
  channel verifies the token, monitors the page and tells it its pid; a token that doesn't
  verify, names another topic or a page that has ended is refused, `{:error, %{reason:
  "refused"}}`. The channel ends with its page.
  """

  use Phoenix.Channel, log_join: :debug

  alias Macaw.Live.Stream.Frame

  @salt "macaw_live stream"
  @max_age 86_400
  @prefix "mw:"
  @event "s"

  @typedoc "One drawing segment as a value hands it over: `{key, token, iodata}` (spec/05 §9.1)."
  @type segment :: {String.t(), String.t(), iodata()}

  @typedoc "A value's drawing: its token and its segments in drawing order (spec/05 §9.1)."
  @type drawing :: {String.t(), [segment()]}

  @doc """
  The drawing a contained value hands the runtime (spec/05 §9.1), read through its
  component's optional `segments/1`: `{:ok, drawing}` for `{token, [{key, token, iodata}]}`,
  each token and key a string of 1 to 255 bytes and every key once; `:none` for a component
  that doesn't export `segments/1`; else `{:error, {:segments, faults}}`, the faults
  `{[:token], …}` or `{[:segments, i, field], …}` as `Macaw.Live.Stream.Frame.encode/5`
  words them, `{[:segments, i], {:duplicate_key, key}}`, or `{[], {:type, :drawing}}` for
  an answer of another shape. A contained cell answering such an error stops with it, as
  one answering a request of no allowed shape does (spec/02 §5).
  """
  @spec segments(module(), term()) ::
          {:ok, drawing()} | :none | {:error, {:segments, [Macaw.Layers.Fault.t(), ...]}}
  def segments(module, value) when is_atom(module) do
    if Code.ensure_loaded?(module) and Macaw.Layers.Callback.exported?(module, :segments, 1),
      do: drawing(module.segments(value)),
      else: :none
  end

  defp drawing({token, segments} = drawing) when is_list(segments) do
    {faults, _keys} =
      segments
      |> Enum.with_index()
      |> Enum.reduce({Frame.name(token, :token), MapSet.new()}, fn
        {{key, token, bytes}, i}, {faults, keys} ->
          at = fn [{[field], reason}] -> [{[:segments, i, field], reason}] end

          found =
            Enum.flat_map(
              [Frame.name(key, :key), Frame.name(token, :token), bytes(bytes)],
              fn
                [] -> []
                fault -> at.(fault)
              end
            )

          found =
            if MapSet.member?(keys, key),
              do: found ++ [{[:segments, i], {:duplicate_key, key}}],
              else: found

          {faults ++ found, MapSet.put(keys, key)}

        {_other, i}, {faults, keys} ->
          {faults ++ [{[:segments, i], {:type, :segment}}], keys}
      end)

    if faults == [], do: {:ok, drawing}, else: {:error, {:segments, faults}}
  end

  defp drawing(_other), do: {:error, {:segments, [{[], {:type, :drawing}}]}}

  defp bytes(bytes) do
    case Frame.size(bytes) do
      {:ok, _n} -> []
      :error -> [{[:bytes], {:type, :iodata}}]
    end
  end

  @doc """
  The topic of a page's stream, `"mw:<id>"`, `id` its LiveView's id (spec/05 §9.3).

      iex> Macaw.Live.Stream.topic("phx-F1")
      "mw:phx-F1"
  """
  @spec topic(String.t()) :: String.t()
  def topic(id) when is_binary(id), do: @prefix <> id

  @doc """
  The token a page renders for its stream (spec/05 §9.3): its topic's id and its process,
  signed by `endpoint` as LiveView signs its own session, valid for a day.
  """
  @spec token(module(), String.t(), pid()) :: String.t()
  def token(endpoint, id, page) when is_binary(id) and is_pid(page),
    do: Phoenix.Token.sign(endpoint, @salt, {id, page})

  @doc "The event a frame is pushed as, `\"s\"` (spec/05 §9.2)."
  @spec event() :: String.t()
  def event, do: @event

  @impl true
  def join(@prefix <> id, %{"token" => token}, socket) when is_binary(token) do
    with {:ok, {^id, page}} when is_pid(page) <-
           Phoenix.Token.verify(socket, @salt, token, max_age: @max_age),
         true <- Process.alive?(page) do
      ref = Process.monitor(page)
      send(page, {:macaw_live, :stream, self()})
      {:ok, socket |> assign(:macaw_page, page) |> assign(:macaw_ref, ref)}
    else
      _refused -> {:error, %{reason: "refused"}}
    end
  end

  def join(_topic, _params, _socket), do: {:error, %{reason: "refused"}}

  @impl true
  # The page's frames, each pushed binary in the order it sent them (spec/05 §9.2).
  def handle_info({:macaw_live, :frames, frames}, socket) do
    for frame <- frames, do: push(socket, @event, {:binary, IO.iodata_to_binary(frame)})
    {:noreply, socket}
  end

  # The page ended: so does its stream.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{assigns: %{macaw_ref: ref}} = socket),
    do: {:stop, :normal, socket}

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  # Nothing the client sends on the stream is read: requests travel on the LiveView's own
  # wire (spec/05 §7).
  def handle_in(_event, _payload, socket), do: {:noreply, socket}
end
