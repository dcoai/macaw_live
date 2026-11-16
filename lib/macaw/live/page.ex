defmodule Macaw.Live.Page do
  @moduledoc """
  The runtime's value a page process holds (spec/01 §4.1), in the socket's private data
  (`Phoenix.LiveView.put_private/3`), never an assign, so a change to it renders nothing by
  itself. Its loop is visualize's `Visualize.Board.Server`'s, adapted; its state is
  replaced by `Macaw.State` (spec/08).

  | Field | Holds |
  |---|---|
  | `surfaces` | by name: the validated surface, its `Macaw.State`, its env, its readers, and per cell its last proved assigns, its pending inputs, its process and restarts |
  | `monitors` | one `Macaw.Data.Monitor` per source the page reads (spec/03 §2) |
  | `derived` | the page's `Macaw.Data.Derived.Engine`, when any derived source is declared (spec/03 §3) |
  | `mirrors` | the values of other processes' nodes this page reads, each with its sequence (spec/04 §1) |
  | `turn` | the running turn, its waiting marks, or `nil` (spec/03 §2.1) |
  | `pulse` | the marks waiting for the next pulse and its timer (spec/03 §3) |
  | `instances` | each mounted cell's instance id to its surface and cell |
  | `now` | the instant of the last pulse (spec/01 §7) |

  **It holds no copy of a value another place holds:** a state's values are its
  `Macaw.State`'s, a delivery is its monitor's or, once proved, its cell's assigns'.
  """

  defstruct surfaces: %{},
            monitors: %{},
            derived: nil,
            mirrors: %{},
            turn: nil,
            pulse: nil,
            instances: %{},
            now: nil,
            params: %{},
            hooks: []

  @typedoc """
  A cell as the page holds it: its name, instance, module, kind and classes, the assigns it
  last rendered (proved, or tried and failed), the outcome of that proof, the sequence its
  component last took, and for a contained cell its process and restarts.
  """
  @type cell :: %{
          name: String.t(),
          instance: String.t(),
          module: module(),
          kind: atom(),
          classes: String.t(),
          assigns: map(),
          drawn: :ok | {:crashed, term()},
          seq: non_neg_integer(),
          pending: term(),
          pid: pid() | nil,
          restarts: non_neg_integer()
        }

  @typedoc "One mounted surface as the page holds it."
  @type surface :: %{
          validated: Macaw.Surface.Validated.t(),
          state: Macaw.State.t(),
          env: keyword(),
          readers: [map()],
          order: [String.t()],
          cells: %{String.t() => cell()}
        }

  @type t :: %__MODULE__{
          surfaces: %{String.t() => surface()},
          monitors: map(),
          derived: term(),
          mirrors: map(),
          turn: term(),
          pulse: term(),
          instances: %{String.t() => {String.t(), String.t()}},
          now: DateTime.t() | nil,
          params: map(),
          hooks: [atom()]
        }

  @key :macaw_live

  @doc false
  # The page a socket holds, or `nil` for one the runtime never mounted.
  @spec get(Phoenix.LiveView.Socket.t()) :: t() | nil
  def get(%Phoenix.LiveView.Socket{private: private}), do: Map.get(private, @key)

  @doc false
  @spec put(Phoenix.LiveView.Socket.t(), t()) :: Phoenix.LiveView.Socket.t()
  def put(socket, %__MODULE__{} = page), do: Phoenix.LiveView.put_private(socket, @key, page)

  @doc false
  # A surface added under its name, its cells' instances indexed.
  @spec put_surface(t(), String.t(), surface()) :: t()
  def put_surface(%__MODULE__{} = page, name, surface) do
    instances =
      for {cell, %{instance: instance}} <- surface.cells,
          into: page.instances,
          do: {instance, {name, cell}}

    %{page | surfaces: Map.put(page.surfaces, name, surface), instances: instances}
  end

  @doc false
  # A surface removed, with its instances.
  @spec drop_surface(t(), String.t()) :: t()
  def drop_surface(%__MODULE__{} = page, name) do
    instances = for {i, {s, _c} = at} <- page.instances, s != name, into: %{}, do: {i, at}
    %{page | surfaces: Map.delete(page.surfaces, name), instances: instances}
  end

  @doc false
  # The runtime's `:handle_event` hook (spec/01 §5): `"mw-event"` is the runtime's and
  # halts; every other event continues to the host's own clauses.
  @spec handle_event(String.t(), term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  def handle_event("mw-event", _params, socket), do: {:halt, socket}
  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  # The runtime's `:handle_info` hook: its own messages halt, everything else continues.
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) ::
          {:halt, Phoenix.LiveView.Socket.t()} | {:cont, Phoenix.LiveView.Socket.t()}
  def handle_info(_message, socket), do: {:cont, socket}

  @doc false
  # The runtime's `:handle_params` hook, attached when a surface persists in the URL.
  @spec handle_params(map(), String.t(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def handle_params(_params, _uri, socket), do: {:cont, socket}

  @doc false
  # The runtime's present state (spec/01 §6): per surface its state values, per cell its
  # drawn state, crash reason, process, restarts and last sequence; the monitors' statuses
  # by reader; the turn's state; the edges' sequences.
  @spec info(t()) :: map()
  def info(%__MODULE__{} = page) do
    %{
      now: page.now,
      surfaces:
        Map.new(page.surfaces, fn {name, surface} ->
          {name,
           %{
             state: Macaw.State.values(surface.state),
             cells:
               Map.new(surface.cells, fn {cell, held} ->
                 {cell,
                  %{
                    instance: held.instance,
                    drawn: drawn(held),
                    reason: reason(held.drawn),
                    pid: held.pid,
                    restarts: held.restarts,
                    seq: held.seq
                  }}
               end)
           }}
        end),
      monitors: Map.new(page.monitors, fn {source, monitor} -> {source, monitor} end),
      turn: turn(page.turn),
      edges: Map.new(page.mirrors, fn {node, %{seq: seq}} -> {node, seq} end)
    }
  end

  defp drawn(%{drawn: {:crashed, _reason}}), do: :crashed
  defp drawn(%{assigns: %{drawn: drawn}}), do: drawn

  defp reason({:crashed, reason}), do: reason
  defp reason(:ok), do: nil

  defp turn(nil), do: :idle
  defp turn(%{cells: cells, waiting: waiting}), do: %{running: cells, waiting: waiting}
end
