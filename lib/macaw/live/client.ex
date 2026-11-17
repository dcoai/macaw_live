defmodule Macaw.Live.Client do
  @moduledoc """
  The server's side of the client (spec/05 §4, §5, §7): the announcements and focus moves
  the runtime pushes to the live module, and the runtime's own client events it reads.
  Adapted from visualize's `Visualize.Hooks.Announcer` (`attrs/1`): the announcer's queue
  is macaw_component's client module's, and a request is built here as the client builds
  it, by `Macaw.Component.Announcement.new/2`.

  `Macaw.Live.announce/3` and `Macaw.Live.focus/2` are this module's, as the host calls
  them.
  """

  alias Macaw.Component.Announcement
  alias Macaw.Live.Page

  # The runtime's own announcing element and the names it declares (spec/05 §1, §4).
  @live "mw-live"
  @own %Macaw.Component.Declarations{announces: ["page", "error"]}

  @doc "The id of the live module's own announcing element, `\"mw-live\"` (spec/05 §1)."
  @spec live_id() :: String.t()
  def live_id, do: @live

  @doc """
  An announcement requested by the server (spec/05 §4): built by
  `Macaw.Component.Announcement.new/2` against the declarations of the cell `instance`
  names, and pushed as `"mw:announce"`, `%{instance, name, text, politeness}`, which the
  live module dispatches on the instance's element, so the client checks the declaration
  again. The instance `"mw-live"` is the runtime's own element, declaring `page` and
  `error`, for a host's error summary.

  `{:ok, socket}`, or `{:error, faults}` with nothing pushed: `Announcement.new/2`'s
  (`{[:name], {:undeclared, name}}`, `{[:text], :empty}`, `{[:politeness], {:politeness,
  value}}`, `{[key], :unknown_key}`), `{[:instance], {:unknown, instance}}` for an instance
  the page doesn't hold, `{[:instance], {:type, :string}}`, `{[:attrs], {:type,
  :keyword}}` for attributes that are neither a keyword list nor a map, and `{[:socket],
  {:type, :socket}}` for anything but a socket the runtime mounted.
  """
  @spec announce(Phoenix.LiveView.Socket.t(), String.t(), keyword() | map()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def announce(socket, instance, attrs) do
    with {:ok, page} <- page(socket),
         :ok <- string(instance, :instance),
         {:ok, attrs} <- attrs(attrs),
         {:ok, declarations} <- declarations(page, instance),
         {:ok, request} <- Announcement.new(declarations, attrs) do
      payload = %{
        instance: instance,
        name: request.name,
        text: request.text,
        politeness: request.politeness
      }

      {:ok, Phoenix.LiveView.push_event(socket, "mw:announce", payload)}
    end
  end

  @doc """
  Moves focus to the element of id `id` (spec/05 §5): pushes `"mw:focus"`, `%{id}`, and
  the live module focuses that element, a host's error summary or first invalid field; an
  id with no element focuses nothing. `{:ok, socket}`, or `{:error, faults}`:
  `{[:id], {:type, :string}}` for an id that is no non-empty string, and `{[:socket],
  {:type, :socket}}` for anything but a socket the runtime mounted.
  """
  @spec focus(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def focus(socket, id) do
    with {:ok, _page} <- page(socket),
         :ok <- string(id, :id),
         do: {:ok, Phoenix.LiveView.push_event(socket, "mw:focus", %{id: id})}
  end

  # The bounds of a measured size, in CSS pixels, and of a root font size (spec/05 §7).
  @extent 1..100_000
  @font 1..1_000
  # A pixel ratio a display reports, at most.
  @ratio 16
  # A request's payload, JSON-encoded, at most the event wire's bound (macaw spec/03 §1.6).
  @payload 8_192

  @doc """
  The sizes `"mw-size"` carries (spec/05 §7), read as untrusted input against the page:
  `%{font: px | nil, sizes: [{instance, {width, height}, ratio | nil}]}`, in the order
  sent, each instance's last. Params of another shape read as `%{font: nil, sizes: []}`;
  an entry of another shape, an instance the page doesn't hold, and a width or height that
  isn't a number from 1 to 100,000 are dropped; a font outside 1 to 1,000 pixels reads as
  `nil`; a ratio, the optional fourth element, that isn't a number above 0 and at most 16
  is dropped and its entry kept. It never raises.
  """
  @spec sizes(Phoenix.LiveView.Socket.t(), term()) :: %{
          font: number() | nil,
          sizes: [{String.t(), {number(), number()}, number() | nil}]
        }
  def sizes(socket, params) do
    with {:ok, page} <- page(socket),
         %{"sizes" => entries} when is_list(entries) <- params do
      sizes =
        entries
        |> Enum.flat_map(&size(page, &1))
        |> Enum.reverse()
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.reverse()

      %{font: font(Map.get(params, "font")), sizes: sizes}
    else
      _other -> %{font: font(is_map(params) && Map.get(params, "font")), sizes: []}
    end
  end

  defp size(page, [instance, width, height | rest])
       when is_binary(instance) and length(rest) <= 1 do
    if Map.has_key?(page.instances, instance) and within?(width, @extent) and
         within?(height, @extent),
       do: [{instance, {width, height}, ratio(rest)}],
       else: []
  end

  defp size(_page, _entry), do: []

  defp within?(n, first..last//_), do: is_number(n) and n >= first and n <= last

  defp ratio([r]) when is_number(r) and r > 0 and r <= @ratio, do: r
  defp ratio(_none), do: nil

  defp font(px) do
    if within?(px, @font), do: px, else: nil
  end

  @doc """
  The request `"mw-request"` carries (spec/05 §7), read as untrusted input: `{:ok,
  {instance, name, payload}}` for an instance the page holds whose component declares the
  name in `requests`, with a payload of at most 8 KiB JSON-encoded, the event wire's bound;
  else `:error`, and the request is dropped. It never raises.

  The runtime's own name, `"mw:segments"`, is the stream's ask for segments again by key
  (spec/05 §9.4), never a component's: `{:ok, {instance, "mw:segments", %{token: token,
  keys: keys}}}` for an instance whose cell draws segments and a payload `{"token":
  string, "keys": [string, …]}` within the same bound; else `:error`.
  """
  @spec request(Phoenix.LiveView.Socket.t(), term()) ::
          {:ok, {String.t(), String.t(), term()}} | :error
  def request(
        socket,
        %{"instance" => instance, "name" => "mw:segments", "payload" => payload}
      )
      when is_binary(instance) do
    with {:ok, page} <- page(socket),
         {:ok, {surface, name}} <- Map.fetch(page.instances, instance),
         %{run: %{stream: %{}}} <- page.surfaces[surface].cells[name],
         %{"token" => token, "keys" => keys} when is_binary(token) and is_list(keys) <- payload,
         true <- Enum.all?(keys, &is_binary/1),
         {:ok, bytes} <- json_size(payload),
         true <- bytes <= @payload do
      {:ok, {instance, "mw:segments", %{token: token, keys: keys}}}
    else
      _dropped -> :error
    end
  end

  def request(_socket, %{"name" => "mw:segments"}), do: :error

  def request(socket, %{"instance" => instance, "name" => name} = params)
      when is_binary(instance) and is_binary(name) do
    payload = Map.get(params, "payload")

    with {:ok, page} <- page(socket),
         {:ok, %{requests: requests}} <- declarations(page, instance),
         true <- name in requests,
         {:ok, bytes} <- json_size(payload),
         true <- bytes <= @payload do
      {:ok, {instance, name, payload}}
    else
      _dropped -> :error
    end
  end

  def request(_socket, _params), do: :error

  # The bytes a payload spells as JSON, counted without writing it (the runtime writes no
  # JSON; ci/json_edge.exs): `{:ok, bytes}` for what LiveView decodes a payload into, and
  # `:error` for any other term.
  defp json_size(v) when is_binary(v) do
    if String.valid?(v),
      do: {:ok, 2 + byte_size(v) + escapes(v)},
      else: :error
  end

  defp json_size(v) when is_integer(v), do: {:ok, byte_size(Integer.to_string(v))}
  defp json_size(v) when is_float(v), do: {:ok, byte_size(Float.to_string(v))}
  defp json_size(v) when is_boolean(v), do: {:ok, if(v, do: 4, else: 5)}
  defp json_size(nil), do: {:ok, 4}

  defp json_size(list) when is_list(list),
    do: sum(list, max(length(list) - 1, 0) + 2, &json_size/1)

  defp json_size(%{} = map) when not is_struct(map) do
    sum(Map.to_list(map), max(map_size(map) - 1, 0) + 2, fn
      {k, v} when is_binary(k) ->
        with {:ok, a} <- json_size(k), {:ok, b} <- json_size(v), do: {:ok, a + b + 1}

      _other ->
        :error
    end)
  end

  defp json_size(_other), do: :error

  # What escaping adds: a quote or a backslash one byte, a control character five.
  defp escapes(v) do
    for <<c <- v>>, reduce: 0 do
      n when c < 0x20 -> n + 5
      n when c in [?", ?\\] -> n + 1
      n -> n
    end
  end

  defp sum(items, base, size) do
    Enum.reduce_while(items, {:ok, base}, fn item, {:ok, n} ->
      case size.(item) do
        {:ok, m} -> {:cont, {:ok, n + m}}
        :error -> {:halt, :error}
      end
    end)
  end

  @doc """
  The viewer's shortcut change `"mw-shortcut"` carries (spec/05 §6, §7), read as untrusted
  input: `{:ok, {id, key}}` for an id that is a string and a key that is a string or
  absent (`nil`, off); else `:error`. Whether the registry holds the id and takes the key
  is `Macaw.Live.Shortcuts.change/4`'s to judge. It never raises.
  """
  @spec shortcut(term()) :: {:ok, {String.t(), String.t() | nil}} | :error
  def shortcut(%{"id" => id} = params) when is_binary(id) do
    case Map.get(params, "key") do
      key when is_binary(key) or is_nil(key) -> {:ok, {id, key}}
      _other -> :error
    end
  end

  def shortcut(_params), do: :error

  defp page(%Phoenix.LiveView.Socket{} = socket) do
    case Page.get(socket) do
      %Page{} = page -> {:ok, page}
      nil -> {:error, [{[:socket], {:type, :socket}}]}
    end
  end

  defp page(_other), do: {:error, [{[:socket], {:type, :socket}}]}

  defp string(value, _key) when is_binary(value) and value != "", do: :ok
  defp string(_value, key), do: {:error, [{[key], {:type, :string}}]}

  defp attrs(attrs) when is_map(attrs) and not is_struct(attrs), do: {:ok, attrs}

  defp attrs(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs), do: {:ok, attrs}, else: {:error, [{[:attrs], {:type, :keyword}}]}
  end

  defp attrs(_other), do: {:error, [{[:attrs], {:type, :keyword}}]}

  # The declarations an announcement is checked against: the runtime's own for its element,
  # else those the instance's cell last rendered with.
  defp declarations(_page, @live), do: {:ok, @own}

  defp declarations(page, instance) do
    with {:ok, {surface, name}} <- Map.fetch(page.instances, instance),
         %{assigns: %{declarations: %Macaw.Component.Declarations{} = declarations}} <-
           page.surfaces[surface].cells[name] do
      {:ok, declarations}
    else
      _unknown -> {:error, [{[:instance], {:unknown, instance}}]}
    end
  end
end
