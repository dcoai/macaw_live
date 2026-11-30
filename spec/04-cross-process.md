# 04 — Cross-process edges {#live-edges}

**Most of a page's DAG lives in one process, the page's.** Three things put a node in another: a persistent region runs in its own LiveView process ([macaw 06 §4](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-persistent)), `:shared` state has one owner across every viewer's process ([macaw 03 §2.1](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-scopes-later)), and a source's data is its source manager's, read for many pages ([03 §6](03-live-data.md#live-data-pool-pages)). An edge into or out of such a node crosses processes, and **`macaw_live` carries marked changes along it** ([macaw 03 §6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)). One protocol serves the first two (§1); a manager publishes in its own table and tells its readers ([03 §2](03-live-data.md#live-data-monitor)). This file settles [macaw 14](https://github.com/dcoai/macaw/blob/main/spec/14-open.md#open-deferred)'s deferred row.

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live.Edge` | the owner–mirror protocol: publish, join, catch up (§1) | new |
| `Macaw.Live.Region` | a persistent region's sticky LiveView (§3) | new |
| `Macaw.Live.Shared` | the owner of one surface instance's `:shared` state (§4) | new (visualize's shared board state lived in `Visualize.Board.Server`) |
| `Macaw.Live.Visit` | the holder of a visit's `:session` state across live navigation (§5) | new |

## 1. The edge protocol {#live-edges-protocol}

**An owner holds a node; a mirror in each reading process holds its last value.**
- **The owner** is the one process that changes the node: the page for `:page` state and its surfaces' exports, a region for its `:region` state and its exports, a `:shared` owner, a pool. It keeps the node's current values and a **sequence number**, increased by one at each change it publishes.
- **It publishes only changes:** after a pulse or an event that changed the node, `{:macaw_live, :edge, key, seq, values}`, `values` only the names that changed and their new values. An unchanged result is never published, so propagation stops at the owner as it stops inside a process ([03 §3](03-live-data.md#live-data-pulses)).
- **A mirror joins** with `Macaw.Live.Edge.join(owner, key, pid)`, answering `{:ok, seq, values}`, every current value. The owner monitors the joiner when it sends to it directly.
- **A mirror applies a publication** whose `seq` is the next it expects: its values merge over the held ones, and the names that changed are **marks at rank 0** of the reader's next pulse, run at once as an event's are ([03 §3](03-live-data.md#live-data-pulses)). A publication at or below the held `seq` is a repeat and ignored. **One past the next is a gap**: the mirror joins again and takes the answer whole, so no change is applied twice or lost (the handoff of [macaw_data 01 §4.1](https://github.com/dcoai/macaw_data/blob/main/spec/01-sources.md#sources-push-numbering), one level up).
- **An owner that ends** is a `:DOWN` the mirror reads. The mirror keeps its values, joins the restarted or next owner when one is registered, and takes its answer whole; until then its readers draw what they held.
- **A restarted owner's sequence starts past every sequence its predecessor published:** an owner starts it at the system's microseconds. A late publication of the old owner is then a repeat, and the new owner's first a gap the mirror rejoins at, so a mirror never applies one owner's change over another's values, whatever order the two owners' messages arrive in.
- **Values are judged where they land.** A state value carried by a mirror is put into the reader's `Macaw.State` by `Macaw.State.put/2` (an amendment, [00 §5](00-overview.md#live-overview-amendments)), judged by the reader's own declaration as `restore/3` judges a stored value; a value it refuses is dropped and reported in `info/1`, the reader's value unchanged.

**Two transports,** one message shape:
- **Within one browser page** (a page and its regions), every process shares the LiveView transport, so they find each other in the supervisor's local `Registry` by the transport's pid and send directly. These edges never leave the node.
- **Across viewers** (`:shared` owners), the owner is found through the supervisor's `owners:` and publishes through the notification behavior on its topic ([03 §7](03-live-data.md#live-data-notify)), reaching every node the host's PubSub reaches.

```test:live-edges-protocol-rule
over generated interleavings of publications, losses, repeats, joins and owner restarts, a mirror's values equal the owner's after each publication it applies, no change is applied twice or lost, a gap rejoins, and an unchanged owner publishes nothing; a value the reader's declaration refuses is dropped and reported; the protocol is checked against its extla model
```

## 2. Where edges occur {#live-edges-where}

| Node | Owner | Readers | Transport |
|---|---|---|---|
| `:page` state, read by a surface in a persistent region | the page | each region | direct |
| an export of a page's surface, read by a region | the page | each region | direct |
| `:region` state and a region's exports, read by the page | the region | the page | direct |
| `:shared` state of a surface instance | its `Macaw.Live.Shared` | every viewer's page or region mounting it | notification |
| a source's chunks | its `Macaw.Data.Manager` (macaw_data's) | every reader subscribed to it, on any page | its ETS table, and a message to each page of a reader a change concerns ([03 §2](03-live-data.md#live-data-monitor)) |
| `:session` state | the visit's `Macaw.Live.Visit` | the page and its regions | direct |

**The runtime creates no edge the validated page doesn't declare.** Each edge is a binding of the page's DAG whose two ends the runtime placed in different processes; which bindings those are follows from the page document and the scopes, never from a component.

```test:live-edges-where-rule
for a page with a persistent region reading page state and an export, and the page reading the region's export, each crossing binding has exactly one edge and each in-process binding none
```

## 3. Persistent regions {#live-edges-regions}

**A region marked `persistent: true` is a sticky LiveView** ([macaw 06 §4](https://github.com/dcoai/macaw/blob/main/spec/06-pages.md#pages-persistent)), `Macaw.Live.Region`, rendered by the page's template with `Macaw.Live.Region.live_render(socket, name)`, which is `live_render(socket, Macaw.Live.Region, id: "mw-region-<name>", sticky: true, session: %{"mw_region" => name, "mw_live" => live})`. It is a process of its own that survives live navigation between pages sharing the region:
- **It holds its own `%Macaw.Live.Page{}`** of its surfaces, mounted as [01 §2](01-processes.md#live-proc-mount) mounts them, with its own subscriptions, cells and pulses. The page's document and env reach it from the page through the edge's join, never through the session, which holds only the region's name and the supervisor's, whose `Registry` it finds its page in.
- **It registers by its transport** (`{:region, transport_pid, name}`) and the page by its (`{:page, transport_pid}`), in the supervisor's `Registry`. Each finds the other there and joins its edges; each monitors the other.
- **On live navigation** the old page process ends and the new one registers. The region reads the old page's `:DOWN`, keeps its mirrors' values, and joins the new page's edges when it registers, taking its values whole: `:page` state is the new page's, its own `:region` state is untouched.
- **Its components keep their processes and state across navigation;** a contained cell in a region is the region's, and its warm state survives. **Focus inside it is kept** ([05 §5](05-client.md#live-client-focus)).
- **When a layer fills the region differently,** the region unmounts the surfaces no longer in it and mounts the new ones; the old content's state follows its scope ([macaw 03 §2](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-scopes)): `:region` state goes with it, `:session` state stays with the visit.
- **A crashed region** is LiveView's to rejoin; it mounts again and joins the page's edges, its `:region` state starting from its initial values.

```test:live-edges-regions-rule
a persistent region's contained cell keeps its process and value across a live navigation, its mirrors rejoining the new page and taking its page state; a region refilled differently loses its region state and keeps session state; a region and its page find each other by transport and nothing else
```

## 4. The `:shared` owner {#live-edges-shared}

**`:shared` state has one owner per surface instance, across every viewer's process** ([macaw 03 §2.1](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-scopes-later)): a wall display's selection, set by anyone watching it, seen by everyone.

- **Its key** is the surface's name, the env's `shared_key:` (the host's instance, such as a tenant, `nil` by default) and the digest of the validated surface, so two versions of a surface never share an owner.
- **It is a `Macaw.Live.Shared`** process, registered through `owners:` and started under `<live>.Owners`, `:transient`, by the first page that mounts the instance; racing pages take the one started first. It holds a `Macaw.State` of the validated surface, starting at its initial values, and uses only its `:shared` names.
- **Viewers join** its edge at mount and put its values into their own state before their first render.
- **A viewer's event that writes `:shared` state** is applied by the viewer to its other scopes (`Macaw.State.apply/3` with `scopes:` all but `:shared`, an amendment, [00 §5](00-overview.md#live-overview-amendments)) and sent to the owner, `Shared.apply(owner, event)`, a cast. The owner **applies events in arrival order** with `scopes: [:shared]`, publishes what changed, and every viewer, the sender among them, takes the change from its mirror. No viewer applies a `:shared` write itself, so every viewer sees the owner's order.
- **Faults** of an event at the owner (a value its declaration refuses) change nothing and are reported in its `info/1`.
- **It lives** while a viewer is joined and `linger:` (60,000 ms) after the last leaves, so a wall display that reloads finds its state; a host that wants it longer persists it through its persistence behavior, which the owner calls as a page does ([01 §5](01-processes.md#live-proc-events)).
- **A crashed owner** is restarted by `Owners` at its initial values (or its persisted ones); its viewers' mirrors rejoin and take them whole.
- **Its reading** is its viewers': each viewer's page subscribes its own surface's readers, and a viewer-independent source has one manager for all of them ([03 §6](03-live-data.md#live-data-pool-pages)), so a shared surface watched by many costs one read per change.

```test:live-edges-shared-rule
two viewers of a shared surface see one selection; events from both are applied in the owner's arrival order and every viewer's state equals the owner's after each publication; a viewer's other writes stay its own; a second version of the surface gets its own owner; the owner lingers after the last viewer and a crashed owner is rejoined at its initial values
```

## 5. Where each scope's values live {#live-edges-scopes}

| Scope | Held by | Across processes |
|---|---|---|
| `:local` | the browser, on the client bus ([05 §3](05-client.md#live-client-bus)); never on the server | — |
| `:surface` | the process that mounts the surface: the page, or a region | — |
| `:page` | the page | to regions, by edge |
| `:region` | the region | to the page, by edge |
| `:session` | the visit's `Macaw.Live.Visit`: one per transport, registered by its pid, started by the first page of the transport, ending with the transport; restored at its start and written after each change through the host's persistence; and the visitor's overlay of each source a surface's actions change, `{:overlay, source}` ([01 §5.4](01-processes.md#live-proc-submit)) | to the page and regions, by edge |
| `:viewer` | the page, restored at mount and written after each change through the host's persistence, which knows the viewer | — |
| `:shared` | its `Macaw.Live.Shared` (§4) | to every viewer, by edge |

**A process applies an event to the scopes it holds** and forwards a write of another's to its owner: `:shared` to its owner (§4), `:session` to the visit, `:page` from a region to the page. The owner's publication returns the change to every reader, the sender among them. `Macaw.Live.Scopes` says which scopes each process holds (`held/1`: a page holds `:surface`, `:page`, `:region` and `:viewer`) and carries what the core's pure functions give ([macaw 03 §2.1](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-scopes-later)): `Macaw.State.apply/3` with `scopes:`, `put/2`, `restore/3`, `persist/3` and `follow/3`, never a reimplementation.
- **Which writes are forwarded** is the core's answer, `Macaw.State.writes/2` ([macaw 03 §1.5](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-value)): the states the event's actions write, by identity. A page forwards the event to the visit when one of them is `:session`, and a region to the page when one is `:page`, whatever the values; it never reads the state's own fields to decide. The standard writes, `selection` and `window`, aren't in that answer, and need no check of their own: both live at `:surface` scope ([macaw 03 §1.2](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-standard)), and a surface that declares either is refused `{:standard, name}`, so neither is ever another process's to apply.
- **The instances** are given to `Macaw.State.new/2` as `instances:`: the page's path from the env's `page:` (the LiveView's module when not given), the viewer's from `viewer_id:` (none when the host doesn't know the viewer), and the visit's own token once the page joins it. A `page:` or `viewer_id:` that isn't a non-empty string is `{[key], {:type, :string}}`.
- **An owner of a scope for several surfaces** (the visit's `:session`, the page's `:page` for its regions) is a `Macaw.Live.Scopes`: an edge of the scope's values by name and each joined surface's state. Two surfaces declaring one name at one scope in one instance hold one value: the write is applied on the surface it came from with `scopes: [scope]`, put into every other with `put/2`, each judging it by its own declaration, and published once. Two surfaces of one page declaring one name at `:page` or `:viewer` hold one value the same way. **A `:page` write's other surfaces are read from the page DAG's index**, `Macaw.Page.Graph.sharing/2` ([macaw 03 §6.2](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)), the page's own surfaces and the regions' joined to its edge alike, at a cost independent of the page's surfaces (`Macaw.Live.Scopes.sharers/3`); never a walk of them. A surface `mount/3` mounts outside the page's DAG, every surface of a page `mount_page/3` didn't place among them, is put every `:page` write, and its own write, like a `:viewer` write, which no index holds, reaches every surface declaring it.
- **The visit** is started under `<live>.Owners` by the first connected mount of the transport that declares `:session` state, registered as `{:visit, transport_pid}` in the supervisor's `Registry`, and ends at its transport's `:DOWN`. Each page joins it with its surfaces' states (`Macaw.Live.Visit.join/4`) and takes its values before its first render; before the socket connects, a page reads its `:session` values from the host's carrier and starts nothing.
- **The page's `:page` edge** is keyed `{:page, transport_pid}`, the key it registers by once a connected mount holds `:page` state. A region joins it with its surface's state (`Macaw.Live.Scopes.join/5`), forwards its `:page` writes (`forward/4`) and takes each publication, sent to it directly. A page that finds the key held (the old page of a navigation, still ending) watches the holder and takes the key at its `:DOWN`. The region's side of `:region` and its sticky LiveView are §3's.
- **Persistence by scope:** `session_persistence:` and `viewer_persistence:`, each `nil` or `[module: module, carrier: carrier]`, are the host's persistence of `:session` state (the visit's, given by the first page of the transport) and of `:viewer` state (the page's, one that knows the viewer). Each carrier holds its scope's values only: a scope is restored with `restore/3` and only its values taken, and written with `persist/3` of `follow/3`'s state keeping only that scope, the carrier `store/3` answers kept for the next write. `persistence:` carries the other held scopes, never `:session` or `:viewer`, so neither reaches a URL. Faults: a value that isn't a keyword list, `{[key], {:type, :keyword}}`; a module that isn't a persistence, `{[key, :module], {:type, :persistence}}`; none, `{[key, :module], :required}`; another key, `{[key, name], :unknown_key}`.

```test:live-edges-scopes-rule
a session state written on one page is read on the next page of the same visit after a live navigation; a page state written in a region reaches the page through its owner; a viewer state is restored at mount through the host's persistence; local state never reaches the server
```

## 6. Exports across processes {#live-edges-exports}

**Others bind only to exports, never to internals** ([macaw 03 §5](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-exports)). An export read in the process that holds it is read directly. One read in another process is a node of the owner's edge: the owner publishes the export's value when it changes, under the export's name, and the reader binds to its mirror as to any source. Rearranging a surface inside changes no edge, since only the export crosses.

```test:live-edges-exports-rule
a region's surface reading a page surface's export updates when the export changes and not when an internal state does; renaming the internal state behind the export changes no edge
```

## 7. No cycles, no loops {#live-edges-acyclic}

- **The page's DAG is validated whole,** across every process the runtime will place its nodes in, so an edge can never close a cycle ([macaw 03 §6](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-dag)).
- **State changes only at events.** A mirror's change is an event's change carried; no stage of a pulse writes state, here or at an owner, so a publication can never cause another publication of the same node.
- **Each publication is one owner's, in its order.** Two owners never publish one node.

```test:live-edges-acyclic-rule
a page whose bindings would form a cycle through a persistent region is refused at mount naming the cycle; for generated event sequences across a page, a region and a shared owner, every publication is caused by an event or a fetch and none by another publication of the same node
```

## Decisions made in this file {#live-edges-decisions}

- **One protocol for every crossing edge:** an owner with a sequence publishing only changes, mirrors that join for the whole and rejoin on a gap. Regions, `:shared` owners and pools differ only in where the owner lives and how it is found.
- **Two transports.** A page and its regions share a LiveView transport and find each other by it in the local `Registry`; owners shared across viewers are found through `owners:` and publish through the notification behavior.
- **No viewer applies a `:shared` write itself.** The owner applies in arrival order and everyone, the writer included, takes its publication, so every viewer agrees with the owner at every step; the cost is one round trip for the writer.
- **A `:shared` owner is keyed by the surface's name, the host's `shared_key:` and the surface's digest,** and lingers 60,000 ms after its last viewer.
- **`:session` state lives in a per-transport `Macaw.Live.Visit`** across live navigation and is persisted through the host's behavior across reloads.
- **A region gets its document from the page through the edge's join,** never through the LiveView session, which is signed into the HTML and holds only the region's name and the supervisor's.
