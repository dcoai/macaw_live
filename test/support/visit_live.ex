defmodule Macaw.Live.Test.VisitLive do
  @moduledoc false
  # A visit of several pages over one transport (spec/04 §5): the page shown is a child
  # LiveView, `Macaw.Live.Test.VisitPageLive` mounting that page's fixtures, and a navigation
  # replaces it with the next page's, as a live navigation ends one page and joins the
  # next over the same socket. Its session names the supervisor (`"live"`) and each page's
  # mounts (`"pages"`, a map of page number to `[{fixture, overrides}]`). `{:also, page}`
  # shows another page beside it over the same transport, as two LiveViews of one tab do.
  use Phoenix.LiveView, log: false

  @impl true
  def mount(_params, session, socket),
    do: {:ok, assign(socket, live: session["live"], pages: session["pages"], page: 1, also: [])}

  @impl true
  def handle_info({:navigate, page}, socket), do: {:noreply, assign(socket, page: page)}

  def handle_info({:also, page}, socket),
    do: {:noreply, assign(socket, also: socket.assigns.also ++ [page])}

  @impl true
  def render(assigns) do
    ~H"""
    <div :for={page <- [@page | @also]}>
      {live_render(@socket, Macaw.Live.Test.VisitPageLive,
        id: "page-#{page}",
        session: %{"live" => @live, "mounts" => Map.fetch!(@pages, page)}
      )}
    </div>
    """
  end
end

defmodule Macaw.Live.Test.VisitPageLive do
  @moduledoc false
  # One page of `Macaw.Live.Test.VisitLive`'s visit: a child LiveView mounting its
  # fixtures as `Macaw.Live.Test.HostLive` does, with no handle_params (a child has none),
  # and answering the test's asks.
  use Phoenix.LiveView, log: false

  alias Macaw.Live.Test.Fixtures

  @impl true
  def mount(params, session, socket) do
    socket = assign(socket, names: [], faults: [])

    Enum.reduce_while(session["mounts"], {:ok, socket}, fn {fixture, overrides}, {:ok, socket} ->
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

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <main><Macaw.Live.surface :for={name <- @names} macaw={@macaw} name={name} /></main>
    """
  end
end
