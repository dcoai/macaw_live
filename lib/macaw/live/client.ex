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
