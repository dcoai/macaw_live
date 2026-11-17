defmodule Macaw.Live.Shortcuts do
  @moduledoc """
  The page-shortcut registry and its dialog (spec/05 §6). Page-wide shortcuts go only
  through it: each mounted cell's declared shortcuts (`%{key, action, description}`,
  macaw_component spec/01 §1.6), each entry identified as `"<instance>.<action>"`, and the
  runtime's own help entry, `"mw-live.help"` on `?`.

  - **Built at mount** by `build/1`: two shortcuts on one key across the page refuse the
    mount. Until the core adds a placement's acceptance list (macaw#165), every declared
    shortcut is accepted.
  - **The viewer controls every single-character shortcut** through the `shortcuts`
    preference, a map from an entry's id to its key, or `nil` for off: `active/2` is the
    registry with it applied, and `change/4` refuses a remap onto a key already in use,
    the preference unchanged.
  - **The dialog**, `dialog/1` (`<Macaw.Live.shortcuts macaw={@macaw} />`), lists every
    active shortcut for assistive technology and for every viewer, as data attributes the
    live module reads; it holds no JSON.
  """

  use Phoenix.Component

  defstruct entries: []

  @typedoc "One shortcut of the page: its id, the instance it is for, its action, key and description."
  @type entry :: %{
          id: String.t(),
          instance: String.t(),
          action: String.t(),
          key: String.t(),
          description: String.t()
        }

  @typedoc "The page's registry: every entry as declared, by id."
  @type t :: %__MODULE__{entries: [entry()]}

  @typedoc "The viewer's `shortcuts` preference: an entry's id to its key, or `nil` for off."
  @type preference :: %{String.t() => String.t() | nil}

  @help %{
    id: "mw-live.help",
    instance: "mw-live",
    action: "help",
    key: "?",
    description: "Show the keyboard shortcuts"
  }

  @doc "The runtime's own entry, the help dialog's, on `?` (spec/05 §6)."
  @spec help() :: entry()
  def help, do: @help

  @doc """
  The registry of a page's mounted cells (spec/05 §6): `entries` is each instance with the
  shortcuts its cell declares, `[{instance, [%{key, action, description}]}]` or a map of
  the same. `{:ok, registry}`, its entries the help entry's and every cell's, in id order;
  or `{:error, faults}`: `{[:shortcuts, key], {:duplicate_shortcut, key, [id, id]}}` for each
  key two or more entries share, their ids in order, and `{[:shortcuts], {:type, :list}}`
  for entries of another shape.
  """
  @spec build([{String.t(), [map()]}] | %{String.t() => [map()]}) ::
          {:ok, t()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def build(entries) when is_map(entries) and not is_struct(entries),
    do: build(Enum.to_list(entries))

  def build(entries) when is_list(entries) do
    if Enum.all?(entries, &declared?/1) do
      all =
        [@help | for({instance, list} <- entries, s <- list, do: entry(instance, s))]
        |> Enum.sort_by(& &1.id)

      case clashes(all) do
        [] -> {:ok, %__MODULE__{entries: all}}
        faults -> {:error, faults}
      end
    else
      {:error, [{[:shortcuts], {:type, :list}}]}
    end
  end

  def build(_other), do: {:error, [{[:shortcuts], {:type, :list}}]}

  defp declared?({instance, list}) when is_binary(instance) and is_list(list),
    do:
      Enum.all?(
        list,
        &match?(
          %{key: k, action: a, description: d}
          when is_binary(k) and is_binary(a) and is_binary(d),
          &1
        )
      )

  defp declared?(_other), do: false

  defp entry(instance, %{key: key, action: action, description: description}),
    do: %{
      id: instance <> "." <> action,
      instance: instance,
      action: action,
      key: key,
      description: description
    }

  defp clashes(entries) do
    for {key, [_, _ | _] = same} <- Enum.group_by(entries, & &1.key, & &1.id),
        do: {[:shortcuts, key], {:duplicate_shortcut, key, Enum.sort(same)}}
  end

  @doc """
  The registry's entries with the viewer's preference applied (spec/05 §6), in id order:
  a single-character entry the preference maps to `nil` is off and absent, one it maps to
  another key takes it; every other entry keeps its declared key. A preference naming an
  entry the registry doesn't hold changes nothing.
  """
  @spec active(t(), preference()) :: [entry()]
  def active(%__MODULE__{entries: entries}, preference) when is_map(preference) do
    for entry <- entries,
        key = key(entry, preference),
        key != nil,
        do: %{entry | key: key}
  end

  @doc """
  The registry's off entries under the preference: each single-character entry it turns
  off, in id order, as declared, so the dialog can offer to turn it on again.
  """
  @spec off(t(), preference()) :: [entry()]
  def off(%__MODULE__{entries: entries}, preference) when is_map(preference),
    do: for(entry <- entries, single?(entry.key), key(entry, preference) == nil, do: entry)

  defp key(entry, preference) do
    if single?(entry.key) and Map.has_key?(preference, entry.id),
      do: Map.fetch!(preference, entry.id),
      else: entry.key
  end

  defp single?(key), do: String.length(key) == 1

  @doc """
  The viewer's change to one entry (spec/05 §6): `key` a single character to remap it, or
  `nil` to turn it off. `{:ok, preference}`, or `{:error, faults}` with the preference
  unchanged: `{[:shortcuts, id], :unknown}` for an id the registry doesn't hold,
  `{[:shortcuts, id], :not_single_character}` for an entry whose declared key is a named
  key, which the viewer doesn't control, `{[:shortcuts, id], {:type, :key}}` for a key that
  is no single character, and `{[:shortcuts, id], {:key_in_use, key, other}}` for a remap
  onto a key another active entry has.
  """
  @spec change(t(), preference(), String.t(), String.t() | nil) ::
          {:ok, preference()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def change(%__MODULE__{} = registry, preference, id, key) when is_map(preference) do
    with {:ok, entry} <- fetch(registry, id),
         :ok <- controlled(entry),
         :ok <- valid_key(id, key),
         :ok <- free(registry, preference, id, key) do
      {:ok, Map.put(preference, id, key)}
    end
  end

  defp fetch(registry, id) do
    case Enum.find(registry.entries, &(&1.id == id)) do
      nil -> {:error, [{[:shortcuts, id], :unknown}]}
      entry -> {:ok, entry}
    end
  end

  defp controlled(entry) do
    if single?(entry.key),
      do: :ok,
      else: {:error, [{[:shortcuts, entry.id], :not_single_character}]}
  end

  defp valid_key(_id, nil), do: :ok

  defp valid_key(id, key) do
    if is_binary(key) and String.length(key) == 1 and String.trim(key) != "",
      do: :ok,
      else: {:error, [{[:shortcuts, id], {:type, :key}}]}
  end

  defp free(_registry, _preference, _id, nil), do: :ok

  defp free(registry, preference, id, key) do
    case Enum.find(active(registry, preference), &(&1.key == key and &1.id != id)) do
      nil -> :ok
      other -> {:error, [{[:shortcuts, id], {:key_in_use, key, other.id}}]}
    end
  end

  attr(:macaw, Macaw.Live.Mounted, required: true, doc: "the `@macaw` assign mount/3 set")

  @doc """
  The shortcuts dialog (spec/05 §6), placed once by the host as
  `<Macaw.Live.shortcuts macaw={@macaw} />`: a `<dialog id="mw-shortcuts">` listing each
  active shortcut as a `<dt><kbd>` key and a `<dd>` description, each entry carrying
  `data-mw-shortcut` (its id), `data-mw-key`, `data-mw-for` (the instance) and
  `data-mw-action`. A single-character entry has a control to turn it off and a form to
  remap it, each a form sending `"mw-shortcut"` (with no `key` to turn it off); an entry
  turned off is listed with a control to turn it on again and no key. The dialog opens on `?` and holds no JSON.
  """
  @spec dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def dialog(assigns) do
    ~H"""
    <dialog id="mw-shortcuts" aria-labelledby="mw-shortcuts-title"><h2 id="mw-shortcuts-title">Keyboard shortcuts</h2><dl><div :for={entry <- @macaw.shortcuts.active} data-mw-shortcut={entry.id} data-mw-key={entry.key} data-mw-for={entry.instance} data-mw-action={entry.action}><dt><kbd>{entry.key}</kbd></dt><dd>{entry.description}<.controls :if={String.length(entry.key) == 1} entry={entry} /></dd></div><div :for={entry <- @macaw.shortcuts.off} data-mw-shortcut={entry.id} data-mw-for={entry.instance} data-mw-action={entry.action}><dt>off</dt><dd>{entry.description}<form phx-submit="mw-shortcut" phx-value-id={entry.id}><input type="hidden" name="key" value={entry.key} /><button type="submit">Turn on</button></form></dd></div></dl><form method="dialog"><button type="submit">Close</button></form></dialog>
    """
  end

  attr(:entry, :map, required: true)

  defp controls(assigns) do
    ~H"""
    <form phx-submit="mw-shortcut" phx-value-id={@entry.id}><button type="submit">Turn off {@entry.key}</button></form><form phx-submit="mw-shortcut" phx-value-id={@entry.id}><label>New key <input type="text" name="key" maxlength="1" required /></label><button type="submit">Remap</button></form>
    """
  end
end
