defmodule Macaw.Live.Test.HostLive do
  @moduledoc false
  # A host LiveView as a host writes one (spec/01 §2): each surface mounted with one call,
  # each rendered with one function component. Its session names the supervisor (`"live"`)
  # and the fixtures to mount (`"mounts"`, a list of `{fixture, overrides}`, see
  # `Macaw.Live.Test.Fixtures`). Its own handle_event, handle_info and handle_params
  # clauses record what reached them, so a test shows the runtime's hooks pass on what
  # isn't theirs and halt on what is.
  use Phoenix.LiveView, log: false

  alias Macaw.Live.Test.Fixtures

  @impl true
  def mount(params, session, socket) do
    socket =
      assign(socket, host_events: [], host_infos: [], host_params: [], names: [], faults: [])

    Enum.reduce_while(Map.get(session, "mounts", []), {:ok, socket}, fn {fixture, overrides},
                                                                        {:ok, socket} ->
      {surface, env} = Fixtures.mount(fixture, session["live"], params, overrides)

      case Macaw.Live.mount(socket, surface, env) do
        {:ok, socket} ->
          {:cont, {:ok, assign(socket, names: socket.assigns.names ++ [Fixtures.name(fixture)])}}

        {:error, faults} ->
          {:halt, {:ok, assign(socket, faults: faults)}}
      end
    end)
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, assign(socket, host_params: socket.assigns.host_params ++ [params])}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, assign(socket, host_events: socket.assigns.host_events ++ [{event, params}])}

  @impl true
  def handle_info({:call, fun}, socket) when is_function(fun, 1), do: {:noreply, fun.(socket)}

  def handle_info({:reply, to, fun}, socket) when is_function(fun, 1) do
    send(to, {:replied, fun.(socket)})
    {:noreply, socket}
  end

  # A host's call run in the LiveView, its answer sent back and its socket kept.
  def handle_info({:run, to, fun}, socket) when is_function(fun, 1) do
    {answer, socket} = fun.(socket)
    send(to, {:ran, answer})
    {:noreply, socket}
  end

  def handle_info(message, socket),
    do: {:noreply, assign(socket, host_infos: socket.assigns.host_infos ++ [message])}

  @impl true
  def render(assigns) do
    ~H"""
    <Macaw.Live.stylesheets :if={Map.has_key?(assigns, :macaw)} macaw={@macaw} />
    <main><Macaw.Live.surface :for={name <- @names} macaw={@macaw} name={name} /></main>
    <Macaw.Live.shortcuts :if={Map.has_key?(assigns, :macaw)} macaw={@macaw} />
    <ul id="host-events"><li :for={{event, _params} <- @host_events}>{event}</li></ul>
    <ul id="host-infos"><li :for={message <- @host_infos}>{inspect(message)}</li></ul>
    <p id="host-params">{inspect(@host_params)}</p>
    <ul id="faults"><li :for={fault <- @faults}>{inspect(fault)}</li></ul>
    """
  end
end
