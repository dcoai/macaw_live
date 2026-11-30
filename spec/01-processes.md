# 01 — Mounting, processes and the event path {#live-processes}

How a host mounts a surface in a LiveView (§2), what it renders (§3), which processes exist and what a crash takes down (§4), how an event travels from a click to the cells it changes (§5), the host's calls on a mounted surface (§6), time (§7), pages and containers (§8) and navigation (§9).

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live` | `mount/3`, `mount_page/3` and the host's calls on a mounted surface (§2, §6) | `Visualize.Components.Board` (`forward/2`'s role), otherwise new |
| `Macaw.Live.Supervisor` | the supervisor a host adds to its tree (§1) | `Visualize.Board.Supervisor` |
| `Macaw.Live.Page` | the runtime value the page process holds, in the socket's private data (§4.1) | `Visualize.Board.Server` (its loop; its state is replaced by `Macaw.State`) |
| `Macaw.Live.Mounted` | the render-stable part of a mounted surface, in the socket's assigns (§3) | new |
| `Macaw.Live.Surface` | the function component a template renders a mounted surface with (§3.1) | `Visualize.Components.Board` |
| `Macaw.Live.CellComponent` | one `Phoenix.LiveComponent` per cell, so a cell's diff is its own (§3.2) | `Visualize.Components.Board.Cell` |
| `Macaw.Live.Proof` | a cell's render, proved in a process of its own (§3.3) | `Visualize.Components.Chart` (its drawing process, D-206, D-216) |
| macaw_data's `Macaw.Data.Clock`, `.System`, `.Manual` | the runtime's clock as a behavior, the system's and a manual one for tests (§7), moved to macaw_data with the managers | new |
| `Macaw.Live.Navigation`, `.Message` | the navigation behavior and its default (§9) | new |

## 1. The supervisor {#live-proc-supervisor}

**The library starts no process of its own** (visualize spec/15 §8.1, D-146). It has no application callback that starts anything; a host adds one supervisor to its tree, names it, and passes the name wherever the runtime is used:

```elixir
children = [
  {Macaw.Live.Supervisor, name: MyApp.Macaw, notify: {Macaw.Live.Notify.PubSub, MyApp.PubSub}},
  MyAppWeb.Endpoint
]
```

`Macaw.Live.Supervisor.start_link(opts)` answers `{:ok, pid}` or `{:error, faults}`; `child_spec/1` places it in a tree. Its options:

| Option | Default | Meaning |
|---|---|---|
| `name:` | required | the supervisor's registered name, an atom the host chooses; every other name below is derived from it |
| `notify:` | `{Macaw.Live.Notify.Local, nil}` | the notification behavior and its argument ([03 §7](03-live-data.md#live-data-notify)) |
| `owners:` | the supervisor's own `Registry` | where `:shared` owners are registered (source managers are per node, in the supervisor's own `Registry` always, [03 §2](03-live-data.md#live-data-monitor)): a module of the `:via` protocol (`register_name/2`, `whereis_name/1`, `unregister_name/1`, `send/2`) and its prefix, `{module, prefix}`; a host of several nodes names `:global` or its own ([04 §1](04-cross-process.md#live-edges-protocol)) |
| `assets:` | `{Macaw.Live.Assets.Store.Memory, limit: 4_096}` | the store of generated stylesheets and proxy routes ([06 §2](06-assets.md#live-assets-stylesheets)) |
| `proxy_cache:` | `{Macaw.Live.Proxy.Cache.Memory, entries: 10_000, bytes: 268_435_456}` | the proxy's response cache ([06 §1.5](06-assets.md#live-assets-proxy-cache)) |
| `renders:` | `{Macaw.Live.Renders.Memory, entries: 10_000, bytes: 268_435_456}` | the render memo (§3.4) |

Its children, `:one_for_one`:

| Child | What it holds |
|---|---|
| a `Registry` (`keys: :unique`), `<name>.Registry` | each page process by its transport, each region by its transport and name, and the default owners ([04](04-cross-process.md)) |
| a `Registry` (`keys: :duplicate`), `<name>.Topics` | the default notification behavior's subscribers ([03 §7](03-live-data.md#live-data-notify)) |
| a `DynamicSupervisor`, `<name>.Cells` | every contained cell, `:temporary` ([02](02-contained-cells.md)) |
| a `DynamicSupervisor`, `<name>.Owners` | every `:shared` owner ([04](04-cross-process.md)) and derived process ([03 §3.1](03-live-data.md#live-data-derived)), `:transient` |
| a `Task.Supervisor`, `<name>.Tasks` | turns ([03 §2.1](03-live-data.md#live-data-turns)) and proofs (§3.3) |
| macaw_data's `Macaw.Data.Manager.Supervisor`, `<name>.Managers` | the source managers, their registry, their turns and the heir of their tables, which keeps a table a grace past its manager's end, a derived process's as well; started with the host's `notify:`, `detectors:` and `memory:` ([03 §2](03-live-data.md#live-data-monitor)) |
| `Macaw.Live.Assets.Store` | the asset store's process, when the store needs one ([06 §2](06-assets.md#live-assets-stylesheets)) |
| `Macaw.Live.Proxy.Cache` | the proxy cache's process, when the cache needs one ([06 §1.5](06-assets.md#live-assets-proxy-cache)) |
| `Macaw.Live.Renders` | the render memo's process, when the memo needs one (§3.4) |

**Faults** are values, every one at once: a missing `name:` is `{[:name], :required}`, a name that isn't an atom `{[:name], {:type, :atom}}`, an unknown option `{[key], :unknown_key}`, and a `notify:`, `owners:`, `assets:`, `proxy_cache:` or `renders:` that isn't `{module, arg}` of a loaded module implementing its behavior `{[key], {:type, behavior}}`. `start_link!/1` raises them for a host at boot.

```test:live-proc-supervisor-rule
the supervisor starts its nine children under the host's name, nothing runs before a host starts it, and every bad option is a fault at once by key, start_link!/1 raising them; two supervisors of different names coexist in one test
```

## 2. Mounting a surface {#live-proc-mount}

**One call in `mount/3` mounts a surface** ([macaw 00 goal 2](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals)). The host writes no `handle_event/3` and no `handle_info/2` for it:

```elixir
def mount(_params, _session, socket) do
  Macaw.Live.mount(socket, surface,
    live: MyApp.Macaw,
    sources: %{"services" => {%MyApp.Services{}, nil}},
    registry: MyApp.registry(),
    ceiling: 5_000
  )
end
```

```heex
<Macaw.Live.surface macaw={@macaw} name="status" />
```

```elixir
@spec mount(Phoenix.LiveView.Socket.t(), surface, keyword()) ::
        {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Layers.Fault.t()]}
      when surface: Macaw.Surface.t() | {:ok, Macaw.Surface.t()} | {:error, list()} | keyword() | map()
```

- **Its first argument** is the LiveView's socket, given in `mount/3`. A call anywhere else is a wrong call: LiveView refuses `attach_hook/4` outside a mount, and that refusal is the function's contract.
- **Its second** is what `Macaw.Surface.show/2` takes: a surface, a pipe from `new/1` or `build/2`, or attrs ([macaw 06 §3.7](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-show)).
- **Its `env`** is `show/2`'s, with the same defaults, less `now:` and `mode:` (the runtime's clock and the socket decide them, §7, §3.1), plus the runtime's own keys:

| Key | Default | Meaning |
|---|---|---|
| `sources:`, `registry:`, `ceiling:`, `viewer:`, `theme:`, `heading_level:`, `width:`, `row_height:`, `timeout:`, `links:`, `state:` | as `show/2` | as `show/2` ([macaw 06 §3.7](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-show)); `ceiling:` and `sources:` required; `timeout:` is the liveness bound of the first render's fetches ([03 §9](03-live-data.md#live-data-first)) |
| `live:` | required | the `Macaw.Live.Supervisor`'s name (§1) |
| `host:` | `%{}` | the host's values for `{:host, key}` initials, as `Macaw.State.new/2` takes them |
| `persistence:` | `nil` | `nil` for none, or `[module: module, to: fun]`: a `Macaw.State.Persistence` module and, for `Url`, the host's function from params to a path, which the runtime `push_patch`es after a change (§5); it carries every held scope but `:session` and `:viewer`, which go through their own carriers ([04 §5](04-cross-process.md#live-edges-scopes)), so neither reaches a URL |
| `clock:` | `{Macaw.Data.Clock.System, nil}` | the clock (§7) |
| `debounce:` | `250` | milliseconds a data-driven pulse waits for more marks ([03 §3](03-live-data.md#live-data-pulses)) |
| `tick:` | `1_000` | milliseconds between a manager's polls of a source that doesn't push, and between the page's moves of a sliding window; a failed read's first retry ([03 §2](03-live-data.md#live-data-monitor)) |
| `stale_after:` | `nil` | milliseconds a live source unanswered is drawn `stale`, its manager's; `nil` never stale by age |
| `first_wait:` | `1_000` | milliseconds the connected mount waits for its first data before it renders ([03 §9](03-live-data.md#live-data-first)) |
| `max_heap:` | `25_000_000` | the most words any cell's heap limit may be ([02 §6](02-contained-cells.md#live-cells-heap)) |
| `cell_timeout:` | `30_000` | milliseconds a contained cell may take over one batch ([02 §7](02-contained-cells.md#live-cells-liveness)) |
| `render_timeout:`, `render_reductions:` | `1_000`, `50_000_000` | the bounds of a proof (§3.3) |
| `navigation:` | `{Macaw.Live.Navigation.Message, nil}` | the navigation behavior (§9) |
| `shared_key:` | `nil` | the instance of the surface's `:shared` scope beside its name ([04 §4](04-cross-process.md#live-edges-shared)) |
| `page:`, `viewer_id:` | `nil` | the instances of the `:page` scope (the page's path; the LiveView's module when not given) and the `:viewer` scope (the host's id for the viewer), each a non-empty string ([04 §5](04-cross-process.md#live-edges-scopes)) |
| `session_persistence:` | `nil` | `nil` for none, or `[module: module, carrier: carrier]`: the host's persistence of `:session` state, which the visit restores at its start and writes after each change; the first page of a transport gives it ([04 §5](04-cross-process.md#live-edges-scopes)) |
| `viewer_persistence:` | `nil` | `nil` for none, or `[module: module, carrier: carrier]`: the host's persistence of `:viewer` state, one that knows the viewer, which the page restores at mount and writes after each change ([04 §5](04-cross-process.md#live-edges-scopes)) |
| `event_budget:` | `[per_second: 20, burst: 40]` | the visit's event budget (§5.1): `[per_second: n, burst: n]`, each a positive integer and each defaulting as shown, or `:unlimited`; the page takes it from its first mount |

**What it does,** in order:
1. reads `env` and answers every fault at once (below);
2. builds the surface and validates it, `Macaw.Surface.validate/3` against the registry and sources;
3. builds the state: `state:` when given, else `Macaw.State.new/2` with `host:`;
4. reads `connected?/1`. **Not connected** (the first render of the HTTP request): it fetches once with `Macaw.Surface.fetch/2` through the host's source managers ([03 §9](03-live-data.md#live-data-first)), proves every cell (§3.3), and assigns the mounted surface. It starts no process of its own that outlives the call; the managers it reads linger ([03 §2](03-live-data.md#live-data-monitor)). **Connected:** it starts the surface's contained cells ([02](02-contained-cells.md)), subscribes its readers to their managers ([03](03-live-data.md)), joins its edges ([04](04-cross-process.md)), waits up to `first_wait:` for their answers, proves and assigns;
5. attaches its hooks, once per socket however many surfaces it mounts: `attach_hook(socket, :macaw_live, :handle_event, …)` for the runtime's events (§5, [05 §7](05-client.md#live-client-wire)), `:handle_info` for its messages, and `:handle_params` when a mounted surface's persistence is `Url`. Each hook halts on what is the runtime's and continues on everything else, so a host's own clauses run as before;
6. answers `{:ok, socket}` with `socket.assigns.macaw` the `%Macaw.Live.Mounted{}` (§3) and the runtime's `%Macaw.Live.Page{}` in the socket's private data (`Phoenix.LiveView.put_private/3`), never an assign, so a change to it renders nothing by itself.

**Several surfaces in one LiveView** are several calls; each is held under its name. Slots of two surfaces reading one source with one request's params subscribe to one manager ([03 §5](03-live-data.md#live-data-pool-page)).

**Its faults,** every one at once, in this order: `show/2`'s faults for a first argument and an `env` (every key it shares, as `show/2` words them); then the runtime's keys: `{[:live], :required}`, `{[:live], {:not_running, name}}` for a supervisor not started, `{[key], {:type, :pos_integer}}` for a bad number, `{[key], {:type, :non_neg_integer}}` for `debounce:`, `{[:clock], {:type, :clock}}`, `{[:navigation], {:type, :navigation}}`, `{[:persistence], …}` by key (`{[:persistence, :module], {:type, :persistence}}`, `{[:persistence, :to], :not_a_function}`), `{[:host], {:type, :map}}`, `{[:derived], {:type, :engine}}`, then the scope keys' ([04 §5](04-cross-process.md#live-edges-scopes)): `{[:page], {:type, :string}}`, `{[:viewer_id], {:type, :string}}`, and `{[key], {:type, :keyword}}`, `{[key, :module], {:type, :persistence}}`, `{[key, :module], :required}` and `{[key, name], :unknown_key}` for `session_persistence:` and `viewer_persistence:`; then `event_budget:`'s (§5.1): `{[:event_budget], {:type, :event_budget}}` for what is neither a keyword list nor `:unlimited`, `{[:event_budget, key], :unknown_key}`, and `{[:event_budget, key], {:type, :pos_integer}}` for a rate or burst that isn't a positive integer; then validation's faults, unchanged; then `Macaw.State.new/2`'s; then `{[:surface], {:mounted, name}}` for a name this socket already mounts. Nothing is started, attached or assigned when any fault is answered. `mount!/3` raises them.

```test:live-proc-mount-rule
a surface mounts with one call and renders with its function component; the host's own handle_event, handle_info and handle_params clauses still run for events and messages that aren't the runtime's; two surfaces mount in one LiveView and a third under a mounted name is {:mounted, name}
```

```test:live-proc-mount-faults
over generated surfaces and envs, mount/3 answers {:ok, socket} or every fault at once in the stated order, show/2's faults as show/2 words them, and starts, attaches and assigns nothing on a fault; mount!/3 raises them; it never raises on a document, a source map or an env value
```

## 3. Rendering {#live-proc-render}

**What a template reads is render-stable.** `socket.assigns.macaw` is a `%Macaw.Live.Mounted{surfaces: %{name => %{chrome, cells}}}`: each surface's chrome (`Macaw.Surface.chrome/2`, [00 §5](00-overview.md#live-overview-amendments)) and its cells in reading order, each `%{instance, classes, init}`. It changes only when a surface is mounted, remounted or unmounted, a surface's chrome and theme sheet only when the viewer's theme changes ([06 §2.4](06-assets.md#live-assets-theme)), and its `limited` only when the visit's event budget turns (§5.1). Every later change reaches a cell's component directly (§3.2), so **an event that writes no theme never re-renders the surface's chrome or touches a cell it doesn't affect.**

```test:live-proc-stable-assigns
after a mount, a hundred events and data pulses leave socket.assigns.macaw identical, and the LiveView's diff for each holds only the affected cells' components
```

### 3.1 The first render {#live-proc-first-render}

**`Macaw.Live.surface/1`**, a function component with the attributes `macaw` (the `%Macaw.Live.Mounted{}`, required) and `name` (a mounted surface's name, required), renders:

```html
<div id="mw-live-status" phx-hook="MacawSurface" data-mw-live>
  <div class="mw-surface" id="status">            <!-- the chrome, Macaw.Surface.chrome/2 -->
    <h2 class="mw-surface-title">Service status</h2>
    <div class="mw-grid">
      <div class="mw-cell mw-col-1 mw-span-6 mw-row-1 mw-rows-2" id="status-latency">…</div>  <!-- a CellComponent -->
    </div>
  </div>
</div>
```

- **The wrapper is the runtime's only addition** to the surface's markup ([00 §2](00-overview.md#live-overview-socketless)): it carries the `MacawSurface` hook ([05 §1](05-client.md#live-client-module)), which measures the cells and keeps focus. Its id is `mw-live-<surface>`.
- **The chrome is macaw's** and each cell is `Macaw.Surface.cells/3`'s spec rendered by its component (§3.2), so the markup inside the wrapper is `Macaw.Surface.render/3`'s by construction.
- **The mode** is `:socketless` before the socket connects and `:live` after, as `Phoenix.LiveView.connected?/1` reads it, which is `show/2`'s rule. In `:socketless`, `links:` gives each cell its link builder as `render/3` does ([macaw 03 §3.3](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-persistence-links)).
- **A name the `Mounted` doesn't hold** renders nothing and is a wrong call: a template naming a surface it never mounted is the host's bug.

```test:live-proc-first-render-rule
the first render, its wrapper and LiveView's data-phx attributes removed, equals Macaw.Surface.render/3 in socketless byte for byte for every fixture surface; connected, the mode is live; the wrapper carries the MacawSurface hook and its id
```

### 3.2 One component per cell {#live-proc-cells}

**Each cell is a `Macaw.Live.CellComponent`**, a `Phoenix.LiveComponent` whose id is the cell's instance id (`"<surface>-<cell>"`), so **the diff a change costs is that cell's alone** (visualize spec/15 §9.1).
- **Its root** is the cell's `div` with the layout's classes and the instance's id, as `render/3` writes it; LiveView adds its `data-phx-component` there.
- **It places what the proof rendered** (§3.3): a pure cell's update carries its proof's placed render, which the component places in its root **without calling the component's render again**, so a change renders a pure cell once. A safe value is placed whole. A HEEx render (`%Phoenix.LiveView.Rendered{}`) is placed as the proof answered it, with LiveView's change tracking: LiveView evaluates of it only what that tracking finds changed, and **a keyed comprehension sends only the entries that changed**, an entry whose variables equal those LiveView last sent evaluated not at all.
- **A keyed render is placed by key** (§3.3): its `head`, `gap_before`, `gap_after` and `tail` as they are, and its `rows` as a keyed comprehension, one entry per row under its key, each part an assign of the component's own, so LiveView sends only the parts that moved. An entry binds the row's key and markup alone, never its version, which moves for every row of a changed chunk: bound, every row of that chunk would be sent again. So a one-row change sends that row, an append the rows appended, a re-sort no row's markup (the rows move), and a live table's range move ([macaw 05 §6.1](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-table)) its gaps and the rows entering the range, never its head. Flattened, the placement is the render's bytes.
- **A connected contained cell is rendered by its component**, its process having proved the render ([02 §4](02-contained-cells.md#live-cells-proof)): as a function component is called, `module.render(kind, assigns)` with the seven assigns ([macaw_component 02 §1](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-assigns)), `context`, `settings`, `declarations`, `drawn`, `deliveries`, `value` and `prepared` (what the component's `prepare/2` built for the placement), and LiveView's change tracking passed through, so an expression that reads only unchanged assigns is not evaluated and not sent, a nested read (`@value.segments`) is tracked by its own value, and a keyed comprehension sends only the entries that changed. A component that keeps a part as its own key of its value (visualize D-205) gets that part's economy with no help from the runtime, and its value crosses from its process once, as itself ([07 §5](07-performance.md#live-perf-boundary)).
- **Its assigns** are the placed render, or for a connected contained cell the seven, with the module, kind and the sequence number of the last update it took.
- **It takes its first assigns from `init`** and later ones only by `send_update/3` from the page carrying a sequence number greater than the one it holds. A re-render of the parent passes `init` again, and the component ignores it.
- **A cell whose markup couldn't be proved** renders `Macaw.Component.Drawn.render(:crashed, context)` in its root in place of the component's render.

```test:live-proc-cell-component
an update to one cell's component sends only that component in the diff; an update carrying an older sequence is ignored, and a parent re-render keeps every cell's assigns; a keyed comprehension in a component's render sends only changed entries; a cell that can't be proved renders its crashed notice
```

```test:live-proc-keyed
a keyed render is placed by key: one changed row of the 1,000-row table sends that row alone, an append that row, a sort no row's markup, and a range move its gaps and the rows entering, never the head
```

### 3.3 Proved renders {#live-proc-proof}

**No component's render runs first in the page's process.** A component's raise is its host's to take ([macaw 06 §3.6](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-surface-render)), and a raise in the page's process would take down the page that carries the visitor's state and observation ([macaw 05 §4](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-states)). So every cell's markup is **proved** in a process of its own before the page places it, and **the markup proved is the markup placed**: a proof answers what it rendered, and the page places that, never rendering the same assigns again:
- **A render is a pure function of its assigns** ([macaw_component 02 §7](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-contained); a render reads no clock and holds no process), so assigns that rendered whole in one process render, whole or in part, in another. That is what makes the proof sound; the page never places or renders assigns that were not proved.
- **What a proof renders** is `Macaw.Live.Proof.render/3`, run in the proof's process: a safe value written out (`Phoenix.HTML.Safe.to_iodata/1`) to one binary, `{:safe, binary}`, which the proof's answer and the component's update copy by reference; a **keyed render** answered as the struct it is, each of its parts and each row's markup written out to a binary of its own, which they copy by reference likewise, so the page places its rows by key (§3.2); or a `%Phoenix.LiveView.Rendered{}`, written out whole there, which proves it, and answered as it is, so its change tracking is kept: the page's LiveView evaluates of it only the expressions that tracking finds changed, the same assigns' expressions, which rendered whole in the proof. (Evaluating it into a tree of values instead was measured on a 1,000-row keyed table: the proof cost 16% more and the tree copied about 420,000 words into the page and again through the update, against LiveView's tracked evaluation of one changed row at about 46,000 reductions.)
- **A keyed render** (`Macaw.Live.Keyed`) is a component's render answered as keyed parts, which the runtime knows by its shape and never by its module (it is generic, [00 §1](00-overview.md#live-overview-model)): a struct implementing `Phoenix.HTML.Safe` with `head`, `gap_before`, `gap_after` and `tail`, each iodata, and `rows`, `[{key, version, markup}]` in the order drawn, each key unique within the render and `version` what the markup reads beyond the render's `scope` (`nil` for markup never to be reused). Flattened it is the head, the gap before, each row's markup in order, the gap after and the tail. macaw's built-in table answers one ([macaw 05 §6.1](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-table)).
- **A pure cell** is proved by `Macaw.Live.Proof.pure/4`: `Macaw.Data.Bounded.run/2` of `render/3`, under `render_timeout:` and `render_reductions:`, the process's heap limited as a contained cell's is ([02 §6](02-contained-cells.md#live-cells-heap)). Several affected pure cells are proved concurrently. Its answer is what it rendered, never the assigns, which the page holds. The page's assigns hand each slot its read ([03 §2.2](03-live-data.md#live-data-hold)): the proof resolves them from their managers' tables in its own process (`Macaw.Live.Proof.resolved/1`), so the rows it renders end with it; a slot whose window is no longer held is left out and the cell drawn `loading`.
- **A contained cell** is proved in its own process after each batch ([02 §4](02-contained-cells.md#live-cells-proof)), and its component renders the proved value with change tracking (§3.2). Before the socket connects, where no cell process exists, `Macaw.Live.Proof.contained/4` runs the value's whole path (`init/2`, every delivery in slot order, every bound value in name order, then `size/2`, as `render/3` builds it) and the proof in one bounded process, and answers the value with what it rendered, which the page places.
- **What a failed proof answers:** `{:crashed, reason}`, `reason` one of `{:raised, module}` (the exception's module, never its message, which may hold data), `:killed` (its heap limit), `:hung` and `{:reductions, spent}`. The cell is drawn `crashed` (§3.2) and the reason is in `info/1` (§6).
- **The liveness bound times a render blocked, never its code loading.** A render's first call of a module not yet loaded waits on the node's one code server, which a loaded host can keep past `render_timeout:`, and the cell would be drawn crashed `:hung`, a crash its same assigns keep. So the supervisor loads the node's application code before it starts its children (§1), as a release in embedded mode has it loaded.
- **A pure cell is tried again on its next change**, never on a timer: its render is a function of its assigns, so the same assigns would fail the same way. A contained cell is restarted with its backoff ([02 §5](02-contained-cells.md#live-cells-restart)).

```elixir
@type placed :: {:safe, binary()} | Macaw.Live.Keyed.t() | Phoenix.LiveView.Rendered.t()
@spec render(module(), atom(), map()) :: placed
@spec pure(module(), atom(), map(), keyword()) :: {:ok, placed} | {:crashed, reason}
@spec contained(module(), atom(), inputs :: map(), keyword()) ::
        {:ok, value :: term(), placed} | {:crashed, reason}
```

```test:live-proc-proof-rule
a pure component raising in render, looping and growing its heap is drawn crashed with its reason, the page process alive and every other cell drawn; the reason names the exception's module and no message; the same assigns are not tried again, and the next change of the cell's inputs is; a component that renders is drawn from exactly the proved assigns
```

```test:live-proc-proof-loaded
a supervisor loads its node's application code before it starts, so no proof's first call of a module waits on the code server past its liveness bound
```

```test:live-proc-proof-placed
a changed pure cell renders once per change, in its proof; what the proof answers is placed with the markup rendering in the component gives, for every built-in fixture and a HEEx render with a keyed comprehension, whose diff still sends only the entries that changed; a safe render crosses from the proof and through its component's update as one referenced binary, a keyed render as its parts' binaries
```

```test:live-proc-proof-socketless
before the socket connects, a contained component raising in init, a transition or render is drawn crashed and the HTTP request answers the page; the value a proof answers equals the transitions folded in render/3's order
```

### 3.4 The render memo {#live-proc-memo}

**A render many viewers see is proved once per change.** Every page under one supervisor reads one memo, `Macaw.Live.Renders` (the supervisor's `renders:` option, §1), mapping a pure cell's render inputs to what its proof rendered (§3.3). Before proving a pure cell whose assigns moved, the page looks its key up: a hit is placed as a proof's answer would be, unproved; a proof that renders a safe value or a keyed render puts it there. A dashboard's viewers read the same chunks (cross-page pools hand pages the same ones, [03 §6](03-live-data.md#live-data-pool-pages)), so the first page to prove a change pays for it and every other places its markup.
- **The key is built by the runtime from what the render reads, never by hand** (`Macaw.Live.Renders.key/4`): the component's module and kind, and its assigns, each delivery's table replaced by its chunk identity, each chunk's `{id, version}` and the run of its rows the table reads, with the table's names and sort. A chunk's version is its content's digest ([macaw_data 01 §1.1.3](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-table-chunk-identity)), so the identity names the rows without reading them. Every other assign (settings with the state bound in, context with size, mode, theme, `now`, links and heading level, declarations, drawn, prepared) is in the key as it is. A render is a pure function of its assigns ([macaw_component 02 §7](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-contained)), so **equal keys render equal markup, and any input that moves moves the key**.
- **`now` is in the key**, since a render may read it: pages share a render when they render the change at one instant, as pages on one clock reading one pulse do. Pages pulsing at their own instants (§7) each prove it; a key that drops `now` for a component that doesn't read the time is macaw_live#70.
- **A viewer-dependent cell is the viewer's alone:** a cell with a slot whose source isn't `viewer_independent` has the viewer (the env's `viewer:` and `viewer_id:`) in its key, so no viewer is placed another's render of such a source.
- **A table with a chunk of no version** (a step's output not yet persisted) leaves its cell unkeyed: proved each time, never held.
- **A safe render and a keyed render are held**, as the binaries their proof wrote, so a hit copies references: about 30 reductions to build the key and 6 to look it up on the table of §5, where proving the 1,000-row table costs about 455,000. A keyed render's bytes, for the memo's bound, are its flattened markup's. A HEEx render carries its change tracking and is proved each time.
- **A keyed render's rows are held one by one** (`Macaw.Live.Renders.written/3`), so pages whose cell keys differ (their own instants, sizes or ranges) share the rows they draw alike. A row's key (`row_key/4`) is the row's key, its content version (its chunk's version, its place in the chunk and its mark, [macaw 05 §6.1](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-table)) and the render's `scope` (for macaw's table: the instance, whether events work, the columns and the identity field), with the viewer as the cell's key has it, so **a viewer-dependent row is never another viewer's**. Rows of equal scope and version have equal markup, so a pure cell's proof writing a keyed render takes each row the memo holds as the binary held, and writes and holds only the others: a row is written once between the pages that draw it, and its one binary is shared. A row of no version, or a render of no scope, holds nothing. A version is its chunk's, so a changed row moves the version of every row of its chunk (up to `Macaw.Data.Table.chunk_rows/0`), and a source manager lays a snapshot in one chunk: a one-row change writes the chunk's rows again, once between pages. Each row the page or the memo holds is handed to the render undrawn (below). Each row is an entry of its own under the memo's bounds.
- **The default memo**, `Macaw.Live.Renders.Memory`, is an ETS table its process owns under the supervisor, `<name>.Renders`, holding at most `entries:` renders (10,000) and `bytes:` bytes of markup (256 MiB), the oldest dropped past either, and never a render larger than `bytes:`. A read sends nothing. A put is a message to its process, so no page waits on the memo: a page that looks a key up before the memo has taken its put misses it and proves the render again, which costs that page a proof and changes no markup (#108). The oldest goes first because a change leaves its old keys unread; dropping a render with the chunks it was built from comes with the source managers' routing versions (macaw#108).

```elixir
@type held :: {:safe, binary()} | Macaw.Live.Keyed.t()
@callback get(arg, key) :: {:ok, held} | :miss
@callback put(arg, key, held) :: :ok
@spec key(module(), atom(), assigns :: map(), viewer :: term()) :: {:ok, key} | :none
@spec row_key(scope :: term(), key :: term(), version :: term(), viewer :: term()) :: {:ok, key} | :none
@spec written(live :: atom(), viewer :: term(), Macaw.Live.Keyed.t()) :: Macaw.Live.Keyed.t()
```

```test:live-proc-memo-key
equal keys render equal markup for generated inputs, and moving any read (a setting, a context field, a delivery's rows or a chunk's version, the viewer) moves the key; a chunk of no version leaves the cell unkeyed
```

```test:live-proc-memo-rule
pages of one surface render a changed pure cell once between them; a viewer-dependent cell is never placed another viewer's render; the memory memo keeps its entry and byte bounds, the oldest dropped, never a render over its bytes
```

```test:live-proc-memo-rows
a keyed render's rows are held by key, content version and scope: one changed row on 10 pages renders one row; pages proving a table their memo keys don't share write none of its rows; a viewer-dependent row is never another viewer's
```

**A keyed render is handed the rows already held, and doesn't draw them** (#102, #103, macaw#465). A render may take the rows its host holds through macaw_component's `held` assign ([its 02 §1.2](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-held)), a map from `{scope, version}` to markup, and macaw's table does ([macaw 05 §6.1](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-table)). The runtime builds it by the keyed shape alone (§3.3), never by the component:
- **The page keeps the rows it placed beside the cell** (`held`, §4.1; `Macaw.Live.Keyed.kept/2`): after each proof, each row with a version under the render's scope, its markup the binary placed. A row the map already holds costs a lookup and changes nothing, so a render whose every row was held leaves the map the same value; new rows are added; past four times the rows placed (at least 1,000 entries) it starts again from the rows just placed. A render that isn't keyed keeps nothing, and a crash keeps what the cell had.
- **The proof hands it to the render** (`Macaw.Live.Proof.render/4`'s `held:`), and when the cell's deliveries moved since its last proof, so that another page may already have drawn the new rows, merges the memo's rows under the cell's last scope and viewer into it, read in the proof's process (`Macaw.Live.Renders.held/3`, the optional memo callback `rows/3`; `Renders.Memory` keeps an ordered index of its rows by the digest of their scope and viewer, dropped with the row). A memo without `rows/3` adds none.
- **`held` is in neither the cell's assigns nor its memo key:** held rows change no render's bytes, so two pages holding different rows still share a render, and the page's "same assigns, same outcome" (§3.3) is unchanged.

Where it hits and misses is spec/07 §13's: rows are versioned by their chunk, so a sort to an order no page drew reads new chunks and draws every row, as a one-row change does; a sort back to an order drawn, a scroll of a live range, an append's earlier chunks and an unchanged refetch take the rows held, and a page whose key differs from another's takes the rows it drew.

```test:live-proc-memo-held
the page keeps the rows it placed beside the cell, the same map when every row was kept, growing with new rows and starting again past its bound; the memo answers its rows by scope and viewer, none of another's, and drops a row's entry with the row
```

## 4. Processes {#live-proc-tree}

```
host's tree
 └ Macaw.Live.Supervisor               the host adds it (§1)
    ├ Registry                         pages and regions by transport; default owners
    ├ DynamicSupervisor  Cells         every contained cell, :temporary, restarted by its page
    ├ DynamicSupervisor  Owners        :shared owners and derived processes, :transient
    ├ Task.Supervisor    Tasks         turns and proofs
    ├ Macaw.Data.Manager.Supervisor  Managers
    │                                  macaw_data's: the source managers, :transient, their
    │                                  registry, their turns and their tables' heir
    ├ the asset store                  when it has a process
    └ the render memo                  when it has a process (§3.4)

LiveView's own tree
 └ the page's LiveView                 the host's: holds %Macaw.Live.Page{}
    ├ (monitors) contained cells       one per contained cell of each mounted surface
    ├ (monitors) its turns             while a read runs
    ├ (monitors) its derived processes while a surface runs derived sources (03 §3.1)
    ├ (monitors) its source managers   while a reader reads one
    └ sticky region LiveViews          one per persistent region, their own processes (04 §3)
```

| Process | Holds | Lives | A crash takes down |
|---|---|---|---|
| **the page** (the host's LiveView) | `%Macaw.Live.Page{}` (§4.1) | the LiveView's life | itself, its contained cells (each stops on the page's `:DOWN`) and its turn; LiveView rejoins and mounts again |
| **a contained cell** ([02](02-contained-cells.md)) | one contained value | from the connected mount to the page's end | itself only: drawn `crashed`, restarted by the page with a backoff |
| **a turn** ([03 §2.1](03-live-data.md#live-data-turns)) | a manager's read, a page's reads of its readers' windows, or a derived process's copy of its `Macaw.Data.Derived.Engine` value | one read or pulse | itself only: a manager reads again after its backoff, a page's readers keep what they held, an engine is kept as it was |
| **a proof** (§3.3) | one cell's assigns | one render | itself only: the cell is drawn `crashed` |
| **a region** ([04 §3](04-cross-process.md#live-edges-regions)) | a `%Macaw.Live.Page{}` of its own surfaces | across live navigation | itself and its cells; LiveView rejoins it |
| **a `:shared` owner** ([04 §4](04-cross-process.md#live-edges-shared)) | one surface instance's shared state | while viewers are joined, then `linger:` | itself; restarted by `Owners` at its initial values, its viewers rejoining |
| **a source manager** ([03 §2](03-live-data.md#live-data-monitor)) | one source's chunks on the host, for one params, `as_of` and viewer, published in its ETS table | while a reader is subscribed, then `linger:` | itself; restarted by the managers' supervisor, its pages subscribing again and keeping what their cells hold until it answers |
| **a derived process** ([03 §3.1](03-live-data.md#live-data-derived)) | one engine of a surface's derived sources over its inputs' managers, its outputs published in its ETS table | while a page holds the surface, then 5,000 ms | itself; restarted by `Owners` with its engine as defined, its pages joining again, its outputs' managers keeping the last output they hold |

**Nothing is linked to the page, and the page traps no exits.** A LiveView's process belongs to LiveView, and trapping exits there would change how it ends with its transport. So the page **monitors** every process it starts, and each contained cell and turn **monitors the page** and stops when it goes. A crash below the page is a `:DOWN` the page reads; the page's end is a `:DOWN` each of them reads.

```test:live-proc-crash-scope
a contained cell, a turn and a proof each crashing leave the page and every other cell running, the crashed cell drawn crashed; the page ending stops its cells and turn within one message each; the page traps no exits and no runtime process is linked to it
```

### 4.1 What the page holds {#live-proc-page-value}

`%Macaw.Live.Page{}` is a value, held in the socket's private data, and changed only by the runtime's hooks:

| Field | Holds |
|---|---|
| `surfaces` | by name: the validated surface, its `Macaw.State`, its env, its readers ([03 §1](03-live-data.md#live-data-readers)), and per cell its last proved assigns and what they rendered, the rows of a keyed render it keeps for its next proof (§3.4), referencing the binaries placed, its pending inputs, its process and restarts; and `plain`, the written names it has learned declare no `values_from` (§5.2) |
| `sources` | each source manager the page's readers subscribe to, by key, with the page's readers of it ([03 §2](03-live-data.md#live-data-monitor)) |
| `readers` | each managed reader: its cell and slot, its manager's key, its window and budget ([03 §1](03-live-data.md#live-data-readers)) |
| `reads` | each managed reader's last read of its window: its status and its read, never its rows ([03 §2.2](03-live-data.md#live-data-hold)), a derived source's output's among them |
| `derived` | by surface, the host's process running its derived sources, its key and its monitor, when it declares any ([03 §3.1](03-live-data.md#live-data-derived)) |
| `mirrors` | the values of other processes' nodes this page reads, each with its sequence ([04 §1](04-cross-process.md#live-edges-protocol)) |
| `reading` | the running read turns ([03 §2.1](03-live-data.md#live-data-turns)) |
| `pulse` | the marks waiting for the next pulse and its timer ([03 §3](03-live-data.md#live-data-pulses)) |
| `instances` | each mounted cell's instance id to its surface and cell |
| `now` | the instant of the last pulse (§7) |
| `budget` | the visit's event budget, a `Macaw.Live.Visit.Budget` built from `event_budget:` at the first client event, or `nil` before it and for `:unlimited` (§5.1) |

**It holds no copy of a value another place holds:** a state's values are its `Macaw.State`'s, a source's chunks are its manager's table's alone (a reader holds its read, [03 §2.2](03-live-data.md#live-data-hold)), a derived source's output its manager's table's ([03 §3.1](03-live-data.md#live-data-derived)), a contained value is its cell's and, once proved, its component's assigns.

```test:live-proc-page-value-rule
the page's value holds each state only in its Macaw.State, each reader's last read of its manager's chunks, its derived value and the last proved assigns of each cell; info/1 reports them; rebuilding it from the surfaces, the same events and the same deliveries gives an equal value
```

## 5. The event path {#live-proc-events}

**One LiveView event, `"mw-event"`, carries every component's events** ([macaw 03 §1.6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-wire), [macaw_component 02 §8.3](https://github.com/dcoai/macaw_component/blob/main/spec/02-rendering.md#components-client-events)), whether a rendered `Client.event/3` element sent it or a hook's `emit`. The runtime's `:handle_event` hook takes it and halts:

1. **Route.** `Macaw.State.instance/1` reads the payload's instance; `instances` names its surface. An instance this page doesn't hold is dropped.
2. **Read.** `Macaw.State.event(validated, params, now)` builds the event at the page's now (§7). Faults drop it: the payload is the viewer's, and a wrong one changes nothing.
3. **Apply.** `Macaw.State.apply/3` with every scope this process holds ([04 §5](04-cross-process.md#live-edges-scopes)); an event that writes `:shared` state is also sent to the surface's owner, whose change returns as an edge ([04 §4](04-cross-process.md#live-edges-shared)). Faults change nothing. **`changed` empty stops here: nothing is fetched, rendered or sent.**
4. **Persist.** With `persistence:` set, `Macaw.State.persist/3` writes the changed state: `Url` through `push_patch` to the host's `to.(params)`, `Session` handed to the host as `{:macaw_live, :session, surface, session}` (a LiveView's session is read-only, [macaw 03 §3.1](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-persistence-behavior)).
5. **Publish.** Each changed state another process reads is published on its edge ([04 §1](04-cross-process.md#live-edges-protocol)).
6. **Pulse.** `Macaw.State.affected(state, changed)` gives the slots to fetch and the cells to render; they are the pulse's marks, and **a visitor's event runs its pulse at once**, with no debounce ([03 §3](03-live-data.md#live-data-pulses)): cells whose bound settings changed and whose slots didn't are rendered now; slots whose requests moved are asked of the monitor, and their cells render when the answer arrives, once each.
7. **Navigate.** Each `navigate` step the core answers (macaw#165) goes to the navigation behavior after the state's changes are rendered (§9).

**Only affected cells re-render, and an unchanged one sends nothing.** A pure cell in `render` is proved and updated; a contained cell receives its changed bound values as a batch ([02 §3](02-contained-cells.md#live-cells-batches)). A cell whose proved assigns equal the ones its component holds is not updated, so its component sends no diff.

```test:live-proc-event-path
a click on a sort button reaches mw-event, is applied, and only the cells bound to the changed state re-render, in reading order; an event changing nothing renders and sends nothing; an unknown instance, a malformed payload and an undeclared name are dropped with the page alive; the host's own handle_event never sees mw-event
```

```test:live-proc-event-persist
with Url persistence a changed sort is push_patched to the host's path and a reload restores it through the attached handle_params; with Session the host receives the session to write; with none nothing is written
```

```test:live-proc-event-order
two events arriving while a read runs apply in arrival order, each its own changed names, and the readers they move take the answers of their managers, the held read made once; a cell affected by both renders once with both
```

### 5.1 The event budget {#live-proc-budget}

**A public page takes events from anonymous visitors, so how fast one visitor's events are acted on is bounded by the runtime, not by a wrapper the host writes around each event** (macaw#446, need 7). `macaw_plug` bounds HTTP requests; this bounds the live events that follow them.

- **A token bucket, `Macaw.Live.Visit.Budget`, kept by the page process the visit's events arrive at.** It holds `burst` events and refills at `per_second`, in integer milli-events, so one spend is constant work: refill by the milliseconds since the last spend, then take one event.
- **Set by the host,** as `event_budget:` (§2): `[per_second: 20, burst: 40]` unless given, either key alone taking the other's default, or `:unlimited`, which spends nothing. The page takes it from its first mount, as it takes its clock.
- **Spent once per client event the runtime acts on,** before the event is read: `"mw-event"` (§5), `"mw-submit"` (§5.4), `"mw-request"`, `"mw-size"` and `"mw-shortcut"` ([05 §6, §7](05-client.md#live-client-wire)). A form's submit is spent before `Macaw.State.submit/4` reads it, so a row past the budget is never judged by the host's rules nor added. A host's `Macaw.Live.apply/3` is the host's own and spends nothing; an event the host's own clauses take is never the runtime's.
- **Read on the page's clock** (§7): `Macaw.Data.Clock.monotonic_ms/1`, once per client event, so a test steps the refill with `Macaw.Data.Clock.Manual.advance/2` and never sleeps. A reading earlier than the last spend refills nothing.
- **Past the budget the event is dropped, never acted on and never a crash.** Its fault, `{[:event], {:over_budget, %{per_second: n, burst: n}}}`, is kept and counted, and `Macaw.Live.info/1` reports `budget: %{per_second:, burst:, dropped:, limited:, fault:}` (`:unlimited` for none). **The visit is told it was limited:** `@macaw.limited` (§3, `Macaw.Live.Mounted`) turns true at the first event dropped and false at the next one admitted, assigned only when it turns, so a template can say so and a flood re-renders nothing per dropped event.
- **The bucket is the page's, not `Macaw.Live.Visit`'s process.** A live navigation's next page and a persistent region's process each keep their own: joining a channel is the transport's to bound, as `macaw_plug` bounds the socket's connects, and costs a visitor far more than the burst a fresh bucket admits.

```test:live-proc-budget-rule
with the default budget, sixty events at one instant act on forty and drop twenty, the page alive, info/1 reporting twenty dropped with the over_budget fault and @macaw.limited true; advancing the manual clock a second admits twenty more and turns limited false; ten events a second for twenty seconds drop none; an unlimited budget drops none of sixty; no test sleeps
```

```test:live-proc-budget-faults
event_budget: is judged with mount's other keys: a value neither a keyword list nor :unlimited, an unknown key and a rate or burst that isn't a positive integer are each a fault by path, every one at once, and nothing is mounted
```

```test:live-proc-budget-cost
a spend costs constant reductions whatever the events before it, gated with Work.gate; the page's handling of a client event admitted under the budget, and of one dropped past it, each costs its pinned reductions on the handler's path
```

```test:live-proc-budget-submit
mw-submit is spent from the event budget: past it a row is dropped, never judged or added, and counted among the dropped
```

### 5.2 Legal values from the data {#live-proc-event-legal}

**A state whose values come from the data is written against the values the data holds now** ([macaw 03 §1.7.1](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-values-from), [macaw 07 §2.2](https://github.com/dcoai/macaw/blob/main/spec/07-documents.md#documents-request-check)). `Macaw.State.apply/3` refuses a change to a `values_from` state with no current legal values given, `{:unchecked, :values_from}`, so step 3 reads them first:

- **Only the states the event writes are read.** The page asks the core which states the event's actions write (`Macaw.State.writes/2`) and reads the values of those that declare `values_from` with `Macaw.Surface.legal/3` and those `names:` (macaw#456), reading no field of macaw's validated surface itself: each affected `"source.field"` is one lookup through the host's source with the page's viewer, its declared values when its schema has them, else the distinct values of one bounded fetch. A state the event doesn't write costs nothing, however many the surface declares, and an event that writes none reads nothing. A written state that declares no `values_from` is asked once: `legal/3` answers no entry for it, which the surface's validation fixed, so the page keeps it among the surface's `plain` names (§4) and never asks for it again, and an event writing only such states makes no call.
- **The write is judged against them,** `apply/3` with `legal:`: a value the data holds is applied, and one it doesn't is refused, `{:not_allowed, value}` at `[:state, name]`, nothing applied. A source that can't answer refuses the event with its fault at `[:state, name, :values_from]`.
- **They travel with the event** to the owner of each scope the page doesn't hold, which judges its writes against them: `Macaw.Live.Shared.apply/3` to the `:shared` owner, `Macaw.Live.Visit.apply/4` to the visit, `Macaw.Live.Scopes.forward/5` from a region to the page ([04 §4, §5](04-cross-process.md#live-edges-scopes)). An owner reads no source of its own.

```test:live-proc-event-legal-rule
connected, a live write of a value a values_from state's data holds is applied and one it doesn't hold is refused with {:not_allowed, value}, on the page's own state and on a :session state the visit applies; only the written states' sources are read
```

```test:live-proc-event-legal-cost
an event writing one values_from state costs one lookup of its source: the read counts the same within 2 % whether or not the surface declares four more values_from states, over four other sources, that the event doesn't write, and the handler's reductions are pinned
```

### 5.3 Declared controls offer the data's values {#live-proc-controls}

**A declared view control offers its states' current legal values, live as without a socket** ([macaw 05 §6.7](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-controls), macaw#452). `macaw.sort`, `macaw.filter` and `macaw.theme_switch` are `Macaw.Control`s: each `set` action on the event a control chooses with is a choice, and its options are the state's closed `values`, the registry's themes for `theme`, or, for a `values_from` state, the legal values the render is handed as `legal:`. `Macaw.Surface.cell/4` reads none itself, and a control handed none for a `values_from` state draws `loading`. So the page hands them:

- **Read with the lookup the write check makes** (§5.2): `Macaw.Surface.legal/3` with `names:` the `values_from` states the rendered controls offer, read from the validated surface's own declaration of them (a control cell's `choices` among the surface's `offered`), through the host's source with the page's viewer. Each control cell is handed the values of its own offered states as `legal:`; no other cell is handed any. Closed values and themes need no lookup.
- **Once a turn.** The values the event's write check read are handed on to the pulse it runs (§5 step 6), and its render reads only the offered names they lack, one `legal/3` for every control it renders. Which controls a change renders is the core's `Macaw.State.affected/2`, which names a control among the readers of each state it chooses (macaw#463, #464): a filter's event is checked and its control rendered at the new current in one turn, with one lookup. A refused write changes no state and renders nothing. Each live form carries a stable id (macaw#464), so LiveView recovers it after a reconnect. A render with no event before it (a mount's, a delivery's, an edge's) reads them once for all its controls. When one source can't answer, each name is read alone, so only that source's controls draw `loading`.
- **A page with no controls pays no lookup.** A surface whose controls offer no `values_from` state answers at its first clause, whatever states it declares, so neither its renders nor its deliveries read anything for controls.
- **A delivery re-reads them.** When a source's manager delivers to a reader of the page, every control offering a state whose `values_from` reads that source is rendered again with its values read anew; an unchanged answer leaves its proved assigns equal, and it sends nothing (§5). A control over another source is not rendered. The values are read from the host's source, as the write check reads them, so a change reaches a control as it reaches the source: a change notice ([03 §7](03-live-data.md#live-data-notify)) or a poll that delivers it.

```test:live-proc-controls-rule
connected, each declared control draws its options, which equal the data's values: a filter of a fetched field's hosts, one of a field's declared values and a sort of closed values; a filter's event is checked and its control rendered at the new current with one lookup of its source, the render handed what the check read; no control's form lacks an id
```

```test:live-proc-controls-delivery
a delivery of the source a control's values_from state reads renders the control again with the values the data holds now; a control over another source is not rendered again
```

```test:live-proc-controls-cost
a page with no controls pays no lookup: over a surface declaring five values_from states and no control, the render's read of its controls' legal values and the controls a delivery renders again cost their pinned reductions and fetch nothing
```

### 5.4 Forms and a visitor's row changes {#live-proc-submit}

**A visitor adds a row and removes one, for that visitor only, live as with no socket** ([macaw 13 §3](https://github.com/dcoai/macaw/blob/main/spec/13-writes.md#writes-overlay), macaw#446 needs 4 and 5, #94). macaw holds the changes in the state, an **overlay** of each source a cell's `add` or `remove` action changes, never written to the source, and parses and applies every form a page sends with `Macaw.State.submit/4`. The runtime routes the forms, decides where the overlays are held, and reads through them.

- **The host's policy is passed at mount,** `overlays:` among the env's keys (§2), as `host:` is, and given to `Macaw.State.new/2`: each changed source's row rules, whether this viewer may write, where the changes are held, its params' filters and its cap ([macaw 13 §3.1](https://github.com/dcoai/macaw/blob/main/spec/13-writes.md#writes-overlay-policy)). The runtime reads no Application env and holds no global state for it. A surface whose actions change a source given no policy is `new/2`'s `{[:overlays, source], :required}`, so nothing mounts.
- **The visit holds the overlays** ([04 §5](04-cross-process.md#live-edges-scopes)): an overlay is `:session` state, `{:session, visit, {:overlay, source}}`, so a surface holding one joins its transport's `Macaw.Live.Visit` as one declaring `:session` state does, and the visit alone applies an `add`, a `remove` and a `reset: :all`, in arrival order, publishing the overlay to every joined page. **A visit's changes survive its live navigations and end with it.** Held `:visit`, the policy's default, that is all; held `:session`, the visit also writes them through the host's `session_persistence:` and restores them at its start, as it does `:session` values. A URL never carries them.
- **`"mw-submit"`, an add form's row.** The runtime's `:handle_event` hook takes it and halts, spent from the budget first (§5.1). The payload's instance routes it as step 1 routes `"mw-event"`; then `Macaw.State.submit/4` judges it against the page's state at the page's now, with the legal values of the states its event writes (§5.2). The changes a socketless page carries in its forms (`"mw-changes"`) are left out: live, the visit holds them.
  - **Refused,** the page's state holds the cell's feedback, the text entered and each fault by field, and **the form's cell alone renders again**, showing each refusal at its field in macaw's words or the host rule's own ([macaw 05 §6.8](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-changes)). Nothing is sent to the visit, and no reader is read.
  - **Taken,** the cell's feedback is cleared and its event, the row read at this edge by the source's schema as its value, goes by §5's path from step 3: forwarded to the visit, which applies the `add`.
  - **Any other payload,** a remove control's or a reset's sent as a form, is read as `"mw-event"` is.
- **A remove control and the reset control send `"mw-event"`** (§5): the remove's identity and a `reset: :all` are forwarded to the visit as `:session` writes; the reset's view states are the page's own, applied in step 3.
- **Exactly the affected cells render again.** The visit's publication lands the overlay in each surface changing that source (`Macaw.Live.Scopes.land/2`), its name `{:overlay, source}` among the changed names; `Macaw.State.affected/2` answers the slots reading the source and the cells changing it. The overlay moves no request, so the pulse reads those readers again through it ([03 §2.5](03-live-data.md#live-data-overlay)), and their cells and the changers render; no other cell does, and another visitor's page reads the same manager and renders nothing.
- **Faults** of a forwarded change the visit refuses (a row its policy refuses, a removal by a viewer who may not write, `:forbidden`) change nothing and are kept in the visit's `info/1`.

```test:live-proc-changes-visitor
live, a row added through the add form and one removed through its control show in that visitor's table alone, the changers rendered again and no other cell; another visitor's page over the same manager shows the source's rows, which its manager holds unchanged; the changes survive a live navigation within the visit and end with it
```

```test:live-proc-changes-refused
live, a refused row shows its faults at their fields, macaw's words and the host rule's text, the entered text kept, the visit holding no change and the table not rendered again; the next row taken clears them
```

```test:live-proc-changes-reset
live, after rows added and removed, the reset control's reset: all restores the source's rows in the table and leaves the visit holding no change
```

## 6. The host's calls {#live-proc-api}

| Function | Contract |
|---|---|
| `Macaw.Live.state(socket, surface)` | `{:ok, %Macaw.State{}}` the mounted surface's state, or `:error` for a name not mounted |
| `Macaw.Live.apply(socket, surface, event)` | a host's or the system's `%Macaw.Data.Event{}` (initiator `:system`), applied by §5's path from step 3: `{:ok, socket}` or `{:error, faults}`, nothing changed on a fault; `{[:surface], {:not_mounted, name}}` for a name not mounted |
| `Macaw.Live.put_sources(socket, surface, sources)` | the surface's sources replaced: readers rebuilt, the readers of a source whose entry changed subscribed to its new manager, a slot whose source is gone or malformed drawn `invalid` as `fetch/2` draws it: `{:ok, socket}` or `{:error, faults}` |
| `Macaw.Live.unmount(socket, surface)` | the surface's cells stopped, its readers unsubscribed from their managers, its edges left and its entry removed from `Mounted`: `{:ok, socket}`, or `{:error, [{[:surface], {:not_mounted, name}}]}` |
| `Macaw.Live.notify(live, source)` | change notification for a source name ([03 §7](03-live-data.md#live-data-notify)): `:ok` |
| `Macaw.Live.announce(socket, instance, attrs)` | a server announcement ([05 §4](05-client.md#live-client-announcer)) |
| `Macaw.Live.focus(socket, id)` | focus moved to an element by id ([05 §5](05-client.md#live-client-focus)) |
| `Macaw.Live.info(socket)` | the runtime's present state: per surface its state values, and per cell its drawn state, crash reason, process, restarts and last sequence; `sources`, each managed reader's status by source and reader; the turns' state; the edges' sequences, and the values a mirror dropped ([04 §1](04-cross-process.md#live-edges-protocol)); the visit's event budget (§5.1); and `json_library`, the module Phoenix encodes the wire with (`Phoenix.json_library/0`), so a host on another than `JSON` sees it ([07 §10](07-performance.md#live-perf-wire)) |

Each takes a socket the runtime mounted; one it didn't is a wrong call.

```test:live-proc-api-rule
apply/3 changes the state as a click would and renders only what it affects; put_sources/3 refetches only pools whose source changed; unmount/2 stops the surface's cells and readers and leaves the other surface running; info/1 reports every field; every function answers faults by path for a name not mounted
```

## 7. Time {#live-proc-time}

**A page reads the clock in one place, once per pulse** ([macaw_data 01 §6.2](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-running-pages)). That instant is the surface's now: every request's `now`, every cell's context `now`, every event's `time`. **A source manager reads it once for the reads of a burst**, their `now`, since it serves every page of the host ([03 §2](03-live-data.md#live-data-monitor)). No source, component, cell or turn reads a clock.

**The clock is macaw_data's** (`Macaw.Data.Clock`, moved with the managers that read it, macaw_live#137), so a page, its turns and the managers read one clock a test steps. It is a behavior over an argument, so a test's clock can hold state without a global:

```elixir
@callback now(arg) :: DateTime.t()                     # UTC
@callback monotonic_ms(arg) :: integer()               # for debounces, ticks, backoffs, timeouts
@callback send_after(arg, pid(), term(), non_neg_integer()) :: reference()
@callback cancel(arg, reference()) :: :ok
```

- **`Macaw.Data.Clock.System`** is the system's (`DateTime.utc_now/0`, `System.monotonic_time(:millisecond)`, `Process.send_after/3`).
- **`Macaw.Data.Clock.Manual`**, shipped in macaw_data's `lib/` as test code its rules allowlist names: `start_link(at: datetime)`, `advance(clock, ms)` fires every timer due by then, in due order, and `set(clock, datetime)` moves the wall time. A test drives every debounce, tick, backoff and timeout with it and never sleeps ([macaw 00 §4.4](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#core-tests-state) rule 1).

```test:live-proc-clock
in a pulse every request's now, every context's now and every event's time is one instant read once; with the manual clock, advancing fires debounces, ticks, backoffs and timeouts in due order and no test sleeps
```

## 8. Pages, regions and containers {#live-proc-page}

**A page mounts as its surfaces do.** Once the core's page value exists (macaw#165), `Macaw.Live.mount_page(socket, page, env)` mounts it: the template stack is the core's to resolve, and each region's surfaces are mounted by §2 in the process that holds them:
- **a region that isn't persistent** lives in the page's process: its surfaces are mounted there and share the page's subscriptions and pulses;
- **a persistent region** is a sticky LiveView of its own process, `Macaw.Live.Region` ([04 §3](04-cross-process.md#live-edges-regions)), rendered by the page's template with `live_render/3` and `sticky: true`.

`mount_page/3` answers `{:ok, socket}` or every fault at once: the page's validation's (the page DAG's cycles among them, [macaw 03 §6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)), then each surface's as §2 orders them, at `[:regions, region, i | path]`.

**A container's panes compute eagerly and render lazily** ([macaw 05 §5](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-containers)):
- a closed pane's surface is mounted: its state exists, its readers are subscribed while some node outside the pane reads its exports, and its derived sources run;
- its cells have no components rendered and no contained processes until it opens;
- opening it is a view change, an event on the container's state, which renders the pane's cells and starts its contained cells; closing it stops them and keeps the pane's state.

**How a pane is held and rendered.** `mount_page/3` mounts every surface `Macaw.Page.surfaces/1` answers for the regions this process holds, panes among them, in page order, so a container's surface is mounted before its panes; a persistent region mounts its own the same way. A pane its container doesn't show (`Macaw.Container.shown/3` at the container's state) is mounted closed: its state is held, it joins its scopes' edges, takes and publishes its exports and runs its derived sources, and it has no cell, so no reader, no component and no process. A pulse that renders a container first opens each pane it now shows, built as §2 builds a surface (its readers joined, its first data awaited up to `first_wait:`, its cells proved and its contained cells started), and closes each it no longer shows, panes inside it with it. The container's cell is handed each shown pane's markup as the marker `<!--mw-pane:<surface>-->`, and its component's update carries each shown pane's entry, its chrome and cells as `%Macaw.Live.Mounted{}` holds a surface's; `Macaw.Live.CellComponent` renders the container's markup with each marker replaced by the pane rendered as `Macaw.Live.surface/1` renders a surface, one component per cell, so a pane's cell changes by its own update. A pane is not in `@macaw`'s surfaces: it reaches the template through its container. `info/1` reports each surface's `shown`. A surface `mount/3` mounts alone holds no panes, and its containers draw their one empty pane.

**The first render fills every mirror** ([macaw 03 §6.3](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag-pulses)). Before the socket connects, `mount_page/3` builds each of its surfaces' states as a mount does, with what persistence restores at mount (`state:`, the `:viewer` and `:session` carriers, a running `:shared` owner's values), and runs the page's pulse once over them with `Macaw.Page.Pulse.new/3`: every surface the page holds, a persistent region's at its initial values, since the region holds nothing until the socket connects ([04 §3](04-cross-process.md#live-edges-regions)). It then builds each surface with the state the pulse answers, so every mirror (`from: {:export, surface, name}`) holds its export's value in the socketless render, for bots, visitors with no script and the first paint. A mirror's refused value is left out, as the pulse leaves it. URL persistence restores in `handle_params/3`, after the mount, and the page's pulse for those values carries the exports they move. The cost is one pulse at the first render. A connected mount is unchanged: each surface is built as it mounts, and its exports are carried once all are ([04 §6](04-cross-process.md#live-edges-exports)).

```test:live-proc-page-socketless
before the socket connects, a surface mirroring another's export renders the export's value, and the restored value when persistence restores the exported state
```

**A Scene is such a container** (macaw spec/05 §5): its panes are cells in its own coordinates, each with its own process, state and failure isolation, so the Scene is the core's or this runtime's, never `macaw_frame`'s. `macaw_frame` specifies only what a Scene draws through `Macaw.Draw`: its camera, its furniture and its panes' boxes (macaw_frame 01 §8).

```test:live-proc-page-mount
a page mounts each region's surfaces in its process, a persistent region in its own; a cycle across surfaces is refused naming its members; a closed pane's surface computes what another surface reads and starts no cell until it opens, and its state survives closing
```

## 9. Navigation {#live-proc-navigation}

**The library never navigates** ([macaw 06 §5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-actions)). A `navigate` action's step goes to the host's navigation behavior ([macaw 00 goal 3](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals)):

```elixir
@callback navigate(arg, Phoenix.LiveView.Socket.t(), target :: term(), params :: map()) ::
            {:ok, Phoenix.LiveView.Socket.t()} | {:error, [Macaw.Layers.Fault.t()]}
```

- **The default, `Macaw.Live.Navigation.Message`,** sends the page `{:macaw_live, :navigate, target, params}`, which the runtime's `:handle_info` hook passes on to the host's own `handle_info/2`, so a host follows a navigation with `push_navigate/2` and its own routes. This is visualize's drill, made an action ([macaw 06 §5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-actions)).
- **A step runs after the event's state changes are applied and rendered,** so a pick that selects and then navigates shows the selection on the page it leaves, as its record says.
- **A behavior's faults** leave the page where it is; they are reported in `info/1`, as the `navigation` of the surface whose cell took the step, the last step's faults until one succeeds. `Macaw.Page.steps/2`'s faults, a value the target refuses, are reported the same way.
- **A persistent region's step** is sent on to the page the region sits on, so the host reads every step in its page's `handle_info/2`.
- **Live or a full load** ([macaw 06 §5](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-steps), macaw#130): a navigation is live when the target page's plan (the union of its components' declarations, `%Macaw.Page.Validated{}`'s `plan`) equals the page's, since what a page may observe, load and proxy is fixed when its document loads, and a full load when they differ. **`Macaw.Live.Navigation.follow(socket, target, params)`** answers `{:ok, %{href: url, live: boolean}}`, `href` the target's URL at `params` (`Macaw.Page.href/2`): the page itself is always live, and another target's plan is its validated value's. Its faults: `{[:page], :not_mounted}` for a socket that mounts no page, `{[:target], {:unknown_page, target}}`, and `href/2`'s at `[:params | path]`. A host follows a step with `push_navigate/2` when it is live and `redirect/2` when not.
- **Each page is validated once** ([macaw 07 §2](https://github.com/dcoai/macaw/blob/main/spec/07-documents.md#documents-validation-time)): the host validates its pages when they load, at boot or when a page is added, with **`Macaw.Live.validate_pages(env)`**, and passes the answer to each mount as `mount_page/3`'s `pages:`, so no navigation validates a page again. The host holds it, as it holds its surfaces; nothing of it is global ([00 §3](00-overview.md#live-overview-layering)).
  - **`validate_pages/1`** takes `pages:` (the host's pages by name), `surfaces:`, `sources:` and `registry:` (the built-in one unless given), validates each page with `Macaw.Page.validate/3` against the others as its targets, and answers `{:ok, %{name => %Macaw.Page.Validated{}}}` or every page's faults at once at `[:pages, name | path]`. Its env's faults: `{[], {:type, :keyword}}`; `{[key], :required}` and `{[key], {:type, :map}}` for `pages:`, `surfaces:` and `sources:`; `{[:registry], {:type, :registry}}`; `{[key], :unknown_key}`.
  - **A mount's `pages:`** is that answer, `%{}` by default: `pages:` that aren't a map are `{[:pages], {:type, :map}}`, and an entry that isn't a validated page under its own name `{[:pages, name], {:type, :validated_page}}`, among `mount/3`'s env faults.
  - **So a navigation costs its params' check:** `follow/3` reads the target's validated value and checks only `params` against it (`href/2`), its cost the same whatever the target page holds.
- **A persistent region survives a live navigation** between pages that share it, its cells' processes and values kept ([04 §3](04-cross-process.md#live-edges-regions)), and with them the focus inside it.
- **Focus after navigation** is the client's ([05 §5](05-client.md#live-client-focus)).

```test:live-proc-navigate
a navigate action's step reaches the host's handle_info as {:macaw_live, :navigate, target, params} after the set actions of the same event are rendered; a behavior answering faults leaves the page and reports them
```

```test:live-proc-navigate-once
follow/3 to a target of one surface and to one of forty costs the same pinned reductions, its params' check and a lookup, never a validation; validate_pages/1 answers each page validated or every page's faults at once by its name, and a mount's pages: that aren't its answer are refused
```

## Decisions made in this file {#live-proc-decisions}

- **Proved renders.** Every cell's markup is rendered first in a process of its own, and the page renders exactly the proved assigns. A render is pure in its assigns, so the proof is sound, and the page keeps LiveView's change tracking (and with it the wire budget) without ever running a component's code first in its own process. A pure cell costs two renders when it changes; that is the price of a page that survives any component.
- **The runtime's state is private, the template's is stable.** `%Macaw.Live.Page{}` is in the socket's private data and `%Macaw.Live.Mounted{}` in its assigns, changing only on mount and, for a surface's chrome and theme sheet, when the viewer's theme changes (a change every cell renders for anyway); every later change goes to a cell's component by `send_update/3`. So per-event work never grows with the cells an event doesn't touch.
- **Monitors, never links.** The page belongs to LiveView and traps no exits; it monitors its cells and turns, and they monitor it. A cell's crash is a `:DOWN` the page draws; the page's end is a `:DOWN` the cell obeys.
- **A visitor's event pulses at once; data pulses are debounced.** One event is one deliberate change, and the interactive-move budget (100 ms) leaves no room for the 250 ms data debounce. Pushes, ticks and notifications coalesce under `debounce:`.
- **The connected mount waits `first_wait:` (1,000 ms) for its first data,** then renders and lets the rest arrive. The first render already showed the data the HTTP request fetched, so waiting briefly avoids drawing `loading` over it, and bounding the wait keeps a slow source from holding the join (macaw#108).
- **The persistence carrier is written by the runtime only where it can:** a URL through `push_patch`, a session handed to the host, which alone can write it.
- **A visitor's events are bounded by a per-visit budget the host sets, 20 a second with a burst of 40 unless it says otherwise** (§5.1, macaw_live#81). *Who knows the right bound:* the host, from how publicly its page is exposed; that is intent, set at the host's layer, never guessed by the runtime. *Set wrong:* a visitor sending faster than the budget is visibly limited, the event dropped with a reported fault and `@macaw.limited` set, never silently degraded and never a crash. The default admits any human's clicking and a client's coalesced sizes; `:unlimited` is the host's explicit choice for a trusted page. The bucket is the page process's, spent without a message, so the bound adds no round trip and no other process's mailbox to an event's path.
- **A visitor's row changes are the visit's, not the page's** (§5.4, #94). *Who knows:* the host knows the viewer and the row rules, so the policy is its, passed at mount; the visit knows the changes, since it alone outlives a live navigation and ends with the visitor. *Set wrong:* a surface changing a source with no policy fails its mount with `new/2`'s fault; a row the rules refuse is shown at its field and never held. The page judges a form against its own copy only to show the visitor its refusals at once; the visit applies the change, so a page holding a stale copy never decides what the visitor's overlay is.
- **A pure cell that failed is tried again on its next change, not on a timer.** Its failure is a function of its assigns; a contained cell, which holds state, restarts with a backoff.
