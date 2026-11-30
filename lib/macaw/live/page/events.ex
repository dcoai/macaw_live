defmodule Macaw.Live.Page.Events do
  @moduledoc false
  # The page's events (spec/01 §5, spec/05 §6, §7, §9.4): the runtime's own client events
  # `Macaw.Live.Page.handle_event/3` routes here, each read as untrusted input and dropped
  # when it can't be read, never a raise; an event applied to a mounted surface by §5's
  # path, the scopes the page holds applied and the rest forwarded to their owners (spec/04
  # §5), the change persisted and pulsed; a hook's request to a contained value and a
  # client's ask for segments; the client's measured sizes, pixel ratios and root font
  # size (spec/03 §10); the URL a visit arrived with restored into the surfaces
  # persisted in it; and a form a page sent, `"mw-submit"` (spec/01 §5.4).

  alias Macaw.Live.{Page, Pulse}
  alias Macaw.Live.Page.{Contained, Edges, Legal, Mirrors, Scopes}

  # The scopes the page's `persistence:` carries: `:session` and `:viewer` state go through
  # their own carriers, the visit's and the viewer's (spec/04 §5), never into a URL.
  @carried [:surface, :page, :region, :shared]

  @doc false
  # `"mw-event"` (spec/01 §5): routed by the instance the payload names, read at the page's
  # now; an instance this page doesn't hold, a payload that can't be read and an event the
  # state refuses are dropped, changing nothing (the payload is the viewer's).
  @spec event(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def event(socket, params) do
    page = Page.get(socket)

    with {:ok, instance} <- Macaw.State.instance(params),
         {:ok, {surface, _cell}} <- Map.fetch(page.instances, instance),
         held = Map.fetch!(page.surfaces, surface),
         now = Macaw.Data.Clock.now(held.env[:clock]),
         {:ok, event} <- Macaw.State.event(held.validated, params, now),
         {:ok, socket} <- apply_event(socket, surface, event, now) do
      socket
    else
      _dropped -> socket
    end
  end

  @doc false
  # `"mw-submit"` (spec/01 §5.4, macaw spec/13 §3.5): a form the page sent, read by
  # `Macaw.State.submit/4` at the page's now, routed by the instance its payload names.
  #
  #   * **An add form's row** (`"mw-row"`) is judged by `submit/4` against the page's
  #     state, the visit's last publication: refused, the state holds the cell's feedback
  #     (the text entered and the faults by field) and the form cell alone renders again,
  #     showing each fault at its field; taken, its feedback is cleared and its event, the
  #     row read at this edge by the source's schema as its value, goes by §5's path from
  #     step 3, so the visit applies the `add` to the overlay it holds, in arrival order,
  #     and its publication renders exactly the cells the overlay moves.
  #   * **The changes a page carries with no socket** (`"mw-changes"`) are left out: live,
  #     the visit holds them, so a form can't replace them.
  #   * **Any other payload** (a remove control's, a reset's) is `"mw-event"`'s.
  #
  # An instance this page doesn't hold and params `submit/4` can't read are dropped,
  # changing nothing (the params are the viewer's).
  @spec submit(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def submit(socket, %{"mw-row" => _row} = params) do
    page = Page.get(socket)
    params = Map.delete(params, "mw-changes")

    with {:ok, instance} <- Macaw.State.instance(params),
         {:ok, {surface, cell}} <- Map.fetch(page.instances, instance),
         held = Map.fetch!(page.surfaces, surface),
         now = Macaw.Data.Clock.now(held.env[:clock]),
         {:ok, event} <- Macaw.State.event(held.validated, Map.take(params, ["mw"]), now),
         {:ok, legal, held} <- Legal.read(held, Legal.writes(held.state, event), now) do
      case Macaw.State.submit(held.state, held.validated, params, now: now, legal: legal) do
        {:ok, judged, _changed} ->
          socket = fed(socket, surface, cell, held, judged.feedback, legal)
          {:ok, row} = row(held, cell, event, params)

          case apply_event(socket, surface, %{event | value: row}, now) do
            {:ok, socket} -> socket
            {:error, _faults} -> socket
          end

        {:refused, judged, _faults} ->
          fed(socket, surface, cell, held, judged.feedback, legal)

        {:error, _faults} ->
          socket
      end
    else
      _dropped -> socket
    end
  end

  def submit(socket, params), do: event(socket, params)

  # The cell's feedback as `submit/4` left it, its cell rendered again when it moved.
  defp fed(socket, surface, cell, held, feedback, legal) do
    page = Page.get(socket)
    held = %{held | state: %{held.state | feedback: feedback}}
    socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})

    if Map.get(page.surfaces[surface].state.feedback, cell) == Map.get(feedback, cell),
      do: socket,
      else: Page.rendered(socket, surface, [cell], %{}, legal)
  end

  # The row `submit/4` took, read again at this edge by the source the cell's event adds
  # to (`Macaw.Overlay.read_row/2`), as `submit/4` read it.
  defp row(held, cell, event, params) do
    source =
      Enum.find_value(held.validated.cells[cell].actions, fn
        %{on: on, add: source} when on == event.name -> source
        _other -> nil
      end)

    Macaw.Overlay.read_row(Map.fetch!(held.state.overlays, source), params["mw-row"])
  end

  @doc false
  # `"mw-size"` (spec/05 §7): the root font size and each instance's measured size.
  @spec sized(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def sized(socket, params) do
    read = Macaw.Live.Client.sizes(socket, params)
    socket = if read.font, do: font(socket, read.font), else: socket

    Enum.reduce(read.sizes, socket, fn {instance, size, ratio}, socket ->
      measured(socket, instance, size, ratio)
    end)
  end

  @doc false
  # `"mw-request"` (spec/05 §7, §9.4): a hook's request, or the client's ask for segments.
  @spec requested(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def requested(socket, params) do
    case Macaw.Live.Client.request(socket, params) do
      {:ok, {instance, "mw:segments", %{token: token, keys: keys}}} ->
        resend(socket, instance, token, keys)

      {:ok, {instance, name, payload}} ->
        request(socket, instance, name, payload)

      :error ->
        socket
    end
  end

  @doc false
  # `"mw-shortcut"` (spec/05 §6): the viewer's rebinding of a shortcut, kept in their
  # preference and listed again.
  @spec shortcut(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def shortcut(socket, params) do
    page = Page.get(socket)
    held = page.shortcuts

    with {:ok, {id, key}} <- Macaw.Live.Client.shortcut(params),
         %Macaw.Live.Shortcuts{} = registry <- held.registry,
         {:ok, preference} <- Macaw.Live.Shortcuts.change(registry, held.preference, id, key) do
      shortcuts = %{held | preference: preference}
      mounted = socket.assigns.macaw

      socket
      |> Page.put(%{page | shortcuts: shortcuts})
      |> Phoenix.Component.assign(:macaw, %{mounted | shortcuts: Macaw.Live.listed(shortcuts)})
    else
      _dropped -> socket
    end
  end

  @doc false
  # A hook's request to an instance's contained value (spec/05 §7): passed to its cell in
  # its next batch, after the batch's other inputs and before its tick. The page reads the
  # wire (`"mw-request"`, dco-tek/macaw/macaw_live#4) and calls this with what it took; an
  # instance it doesn't hold, or a pure one, takes nothing.
  @spec request(Phoenix.LiveView.Socket.t(), String.t(), String.t(), term()) ::
          Phoenix.LiveView.Socket.t()
  def request(socket, instance, name, payload) do
    page = Page.get(socket)

    Page.put(
      socket,
      Page.with_cell(page, instance, fn
        %{run: %{}} = cell, held -> Contained.request(cell, name, payload, held)
        cell, _held -> cell
      end)
    )
  end

  @doc false
  # The client's ask for segments of a drawing it holds only the keys of (spec/05 §9.4):
  # re-sent on the page's stream, or rendered as base64 in the cell's markup without one.
  @spec resend(Phoenix.LiveView.Socket.t(), String.t(), String.t(), [String.t()]) ::
          Phoenix.LiveView.Socket.t()
  def resend(socket, instance, token, keys) do
    page = Page.get(socket)
    channel = Page.channel(page)

    Page.put(
      socket,
      Page.with_cell(page, instance, fn cell, _held ->
        Contained.resend(cell, token, keys, channel)
      end)
    )
  end

  @doc false
  # A cell's measured size from the client (spec/03 §10, spec/05 §7), and the display's
  # pixel ratio when its hook reported one: set in the cell's context with `measured:
  # true`, its readers' budgets recomputed at it, each moved one asked of its monitor (a
  # budget-honoring source fetching again, another finished from its holding, a narrower
  # one reduced without a fetch), clamped to the ceiling, a contained cell's heap limit
  # raised at once, and the cell rendered again: a pure cell's render, a contained cell's
  # `size/2`. An instance the page doesn't hold, a size that isn't two positive numbers,
  # and a size and ratio equal to the ones it holds change nothing.
  @spec measured(Phoenix.LiveView.Socket.t(), String.t(), term(), number() | nil) ::
          Phoenix.LiveView.Socket.t()
  def measured(socket, instance, size, ratio \\ nil)

  def measured(socket, instance, {width, height} = size, ratio)
      when is_number(width) and width > 0 and is_number(height) and height > 0 do
    page = Page.get(socket)

    with {:ok, {surface, cell}} <- Map.fetch(page.instances, instance),
         held = Map.fetch!(page.surfaces, surface),
         ratios =
           if(is_number(ratio) and ratio > 0,
             do: Map.put(held.ratios, cell, ratio),
             else: held.ratios
           ),
         true <- Map.get(held.sizes, cell) != size or ratios != held.ratios do
      held = %{held | sizes: Map.put(held.sizes, cell, size), ratios: ratios}
      socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})
      Pulse.ask(socket, surface, [cell])
    else
      _unchanged -> socket
    end
  end

  def measured(socket, _instance, _size, _ratio), do: socket

  @doc false
  # The page's root font size from the client (spec/05 §7): set in every cell's context,
  # each surface whose font it changes rendered again.
  @spec font(Phoenix.LiveView.Socket.t(), number()) :: Phoenix.LiveView.Socket.t()
  def font(socket, px) when is_number(px) and px > 0 do
    page = Page.get(socket)

    Enum.reduce(page.surfaces, socket, fn {surface, held}, socket ->
      if held.font == px do
        socket
      else
        page = Page.get(socket)
        held = %{Map.fetch!(page.surfaces, surface) | font: px}
        socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})
        Pulse.ask(socket, surface, held.order)
      end
    end)
  end

  @doc false
  # The params a visit arrived with kept, as persistence writes into them, and each
  # surface persisted in the URL restoring its state from them; marked done, so the page
  # is live after its first params (`Macaw.Live.Page.live?/1`).
  @spec params(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def params(socket, params) do
    page = %{Page.get(socket) | params: params}
    socket = Page.put(socket, page)

    socket =
      Enum.reduce(page.surfaces, socket, fn {name, held}, socket ->
        if Keyword.get(held.env[:persistence] || [], :module) == Macaw.State.Persistence.Url,
          do: restored(socket, name, held, params),
          else: socket
      end)

    Page.put(socket, %{Page.get(socket) | params_done: true})
  end

  defp restored(socket, name, held, params) do
    {state, _dropped} =
      Macaw.Live.Scopes.restore(held.state, @carried, Macaw.State.Persistence.Url, params)

    changed =
      for {key, value} <- state.values, Map.get(held.state.values, key) != value, do: key

    case changed do
      [] ->
        socket

      changed ->
        page = Page.get(socket)

        socket =
          Page.put(socket, %{
            page
            | surfaces: Map.put(page.surfaces, name, %{held | state: state})
          })

        Pulse.event(socket, name, Enum.sort(changed), Macaw.Data.Clock.now(held.env[:clock]))
    end
  end

  @doc false
  # An event applied to a mounted surface by §5's path from its step 3 (spec/01 §5): the
  # state's change, persisted, and its pulse. `{:ok, socket}`, or the state's faults with
  # nothing changed. A change of nothing stops here: nothing is fetched, rendered or sent.
  @spec apply_event(Phoenix.LiveView.Socket.t(), String.t(), Macaw.Data.Event.t(), DateTime.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def apply_event(socket, surface, event, now) do
    page = Page.get(socket)
    held = Map.fetch!(page.surfaces, surface)

    # The scopes this process holds (spec/04 §5): a :shared state is its owner's (§4) and
    # a :session state the visit's, the event sent to each, applied in its arrival order
    # and carried back as an edge, so no page applies their writes itself. The legal
    # values of the `values_from` states it writes are read first, for those states
    # alone, and travel with it, so each owner judges its writes against them.
    writes = Legal.writes(held.state, event)

    with {:ok, legal, held} <- Legal.read(held, writes, now),
         {:ok, state, changed} <-
           Macaw.State.apply(held.state, event,
             scopes: Macaw.Live.Scopes.held(Edges.role(page)),
             legal: legal
           ) do
      :ok = Mirrors.forward(page, surface, event, legal)
      :ok = Scopes.forward(page, surface, event, writes, legal)

      case changed do
        [] ->
          {:ok, socket |> learned(page, surface, held) |> navigated(held, event)}

        changed ->
          held = %{held | state: state}
          socket = Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})

          {:ok,
           socket
           |> persisted(surface, held)
           |> Scopes.changed(surface, changed, now)
           |> Pulse.event(surface, changed, now, legal)
           |> navigated(held, event)}
      end
    end
  end

  # An event that changed nothing keeps what its legal read learned of its surface's
  # `plain` names (`Macaw.Live.Page.Legal.read/3`), the page put back only when it moved.
  defp learned(socket, page, surface, held) do
    if Map.fetch!(page.surfaces, surface).plain == held.plain,
      do: socket,
      else: Page.put(socket, %{page | surfaces: Map.put(page.surfaces, surface, held)})
  end

  # The event's navigation steps (spec/01 §5 step 7, §9), after its state's changes are
  # rendered: each `navigate` action of its cell, as `Macaw.Page.steps/2` answers them for
  # the page `mount_page/3` mounted, handed in order to the navigation behavior. A
  # behavior's faults, or the steps', leave the page where it is and are kept for
  # `info/1`; a page with no `navigate` action takes none.
  defp navigated(socket, held, event) do
    case Page.get(socket) do
      # A cell of the page's own: a surface the host mounted beside the page has no steps.
      %Page{place: %{validated: %Macaw.Page.Validated{navigations: navigations} = validated}}
      when is_map_key(navigations, event.instance) ->
        case Macaw.Page.steps(validated, event) do
          {:ok, []} -> socket
          {:ok, steps} -> Enum.reduce(steps, socket, &step(&2, held, &1))
          {:error, faults} -> reported(socket, held, faults)
        end

      _other ->
        socket
    end
  end

  defp step(socket, held, %{to: target, params: params}) do
    {module, arg} = held.env[:navigation]

    case module.navigate(arg, socket, target, params) do
      {:ok, %Phoenix.LiveView.Socket{} = socket} -> reported(socket, held, [])
      {:error, faults} when is_list(faults) -> reported(socket, held, faults)
    end
  end

  defp reported(socket, held, faults) do
    page = Page.get(socket)
    surface = held.validated.surface.name

    navigation =
      if faults == [],
        do: Map.delete(page.navigation, surface),
        else: Map.put(page.navigation, surface, faults)

    Page.put(socket, %{page | navigation: navigation})
  end

  # The changed state written to the host's persistence (spec/01 §5 step 4): the URL through
  # push_patch to the host's path, a session handed to the host, which alone can write it.
  defp persisted(socket, surface, held) do
    case held.env[:persistence] do
      nil ->
        socket

      persistence ->
        case Keyword.fetch!(persistence, :module) do
          Macaw.State.Persistence.Url ->
            params =
              Macaw.Live.Scopes.persist(
                held.state,
                @carried,
                Macaw.State.Persistence.Url,
                Page.get(socket).params
              )

            Phoenix.LiveView.push_patch(socket, to: Keyword.fetch!(persistence, :to).(params))

          Macaw.State.Persistence.None ->
            socket

          module ->
            send(
              self(),
              {:macaw_live, :session, surface,
               Macaw.Live.Scopes.persist(held.state, @carried, module, %{})}
            )

            socket
        end
    end
  end
end
