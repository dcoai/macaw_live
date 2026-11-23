# 06 — Assets: the proxy, stylesheets and static files {#live-assets}

**Everything a page loads comes from its own origin** ([macaw 10 §1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-csp)). Components declare what that needs ([macaw_component 01 §1.8](https://github.com/dcoai/macaw_component/blob/main/spec/01-contract.md#components-assets)); `macaw_live` serves it: media from elsewhere through one asset proxy (§1), generated stylesheets (§2), and components' static files, hooks among them (§3), so a page holds under the strictest policy of the adopters (§4).

| Module | What it is | From visualize |
|---|---|---|
| `Macaw.Live.Proxy` | the proxy's configuration, its routes and the pure steps of a request (§1) | `Visualize.TileProxy` |
| `Macaw.Live.Proxy.Plug` | the plug a host mounts once (§1.1) | `Visualize.TileProxy.Plug` |
| `Macaw.Live.Proxy.Fetcher`, `.Httpc` | how the proxy fetches upstream, a behavior and its default over OTP's `:httpc` (§1.6) | `Visualize.TileProxy.Fetcher`, `Visualize.TileProxy.Fetcher.Httpc` |
| `Macaw.Live.Proxy.Cache`, `.Memory` | the proxy's cache by upstream URL, a behavior and its bounded in-memory default (§1.5) | new |
| `Macaw.Live.Assets` | registering generated stylesheets and proxy routes, and the index of static files (§2, §3) | `Visualize.Sheets` |
| `Macaw.Live.Assets.Store`, `.Memory` | where registered stylesheets and routes are kept, a behavior and its bounded default (§2.1) | `Visualize.Sheets` (its ETS table) |
| `Macaw.Live.Assets.Plug` | serving stylesheets, static files, the live module and the hooks module (§2.2, §3) | `Visualize.Sheets.Plug` |

## 1. The asset proxy {#live-assets-proxy}

**One generic same-origin proxy** for media a component needs from elsewhere: map tiles first, remote images, a site's images on object storage ([macaw 10 §1.1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-proxy)). visualize's `TileProxy` was the same thing for one kind (D-298); it is replaced by this, not carried over.

### 1.1 Mounting and configuration {#live-assets-proxy-config}

**The host mounts it once,** with its configuration built at boot:

```elixir
proxy = Macaw.Live.Proxy.config!(
  live: MyApp.Macaw,
  origins: %{"https://tile.openstreetmap.org" => [], "https://img.example.com" => [headers: [{"authorization", "Bearer …"}]]}
)

plug Macaw.Live.Proxy.Plug, proxy
```

`Macaw.Live.Proxy.config(opts)` answers `{:ok, config}` or `{:error, faults}`, every fault at once; `config!/1` raises them for a boot:

| Option | Default | Meaning |
|---|---|---|
| `live:` | required | the `Macaw.Live.Supervisor` whose store holds the routes (§1.2) and whose cache is used (§1.5) |
| `origins:` | `%{}` | **the enabled origins**, each `<scheme>://<host>[:<port>]` lower-cased, `https` only, to its options: `headers:`, the host's own credentials for that origin, a list of `{name, value}` |
| `at:` | `"/macaw/proxy"` | the path the proxy answers below |
| `max_bytes:` | `1_048_576` | the largest body answered, in bytes (visualize D-298) |
| `timeout:` | `10_000` | milliseconds for one upstream fetch |
| `fetcher:` | `{Macaw.Live.Proxy.Fetcher.Httpc, []}` | the fetcher (§1.6) |

- **Closed by default.** With no `origins:` the proxy refuses everything. An origin is listed exactly: no wildcard, and a template whose host is a placeholder (`{s}.tile.example`) has each filled host listed one by one (D-298).
- **Faults:** an origin that isn't one (a path, a query, a userinfo, another scheme) `{[:origins, entry], :origin}`; a header that isn't a pair of strings `{[:origins, origin, :headers, i], {:type, :header}}`; a `max_bytes:` or `timeout:` that isn't a positive integer `{[key], {:type, :pos_integer}}`; a fetcher that isn't one `{[:fetcher], {:type, :fetcher}}`; an unknown option `{[key], :unknown_key}`.
- **Credentials come from configuration, never from a document** ([macaw 10 §1.1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-proxy)): a route names a URL template, and only the host's configuration adds headers for an origin.

```test:live-assets-proxy-config-rule
config/1 builds the enabled origins lower-cased, and refuses a non-origin, a wildcard, an http origin, a bad header, a bad bound and an unknown option, every fault at once; config!/1 raises them; with no origins every request is refused
```

### 1.2 Routes {#live-assets-proxy-routes}

**A component declares its proxy routes** among its configured declarations, each `%{name, url, types}` ([macaw_component 01 §1.8](https://github.com/dcoai/macaw_component/blob/main/spec/01-contract.md#components-assets)). A route's template may follow a cell's settings (a tile layer's provider), so two placements of one component may declare one route name with different templates. So:
- **A route is identified by its component, its name and its digest,** the first 16 hex digits of the SHA-256 of `Macaw.Layers.Document.digest/1` of `{url, types}`, and its path is `/macaw/proxy/<component>/<route>/<digest>?<values>`, the values query-encoded in name order (an amendment to `Macaw.Component.Proxy.path/3`, [00 §5](00-overview.md#live-overview-amendments)).
- **The runtime registers every route a mounted cell declares** in the supervisor's asset store (§2.1) when it mounts, before the cell renders a path to it. A request can't create a route: it is only looked up.
- **The store is bounded** (4,096 routes and stylesheets by default, the oldest registered dropped first), and a route is registered again by the next mount that declares it. A route's template is a validated declaration, and the origin it reaches must still be enabled (§1.3), so a registered route grants nothing the host didn't.

```test:live-assets-proxy-routes-rule
a mounted cell's routes are registered before its first render, under their component, name and digest; two placements declaring one route name with different templates get two routes; a request for a route never registered is refused; the store drops its oldest past its limit and a later mount registers the route again
```

### 1.3 A request {#live-assets-proxy-request}

`GET` or `HEAD` of `<at>/<component>/<route>/<digest>?<values>`; every other request below `at` passes on to the next plug only when its path isn't below `at`. In order, every step a value, never a raise:

| Step | Refused with |
|---|---|
| a method other than `GET` or `HEAD` | `405` |
| a path not of four segments below `at` | `404` |
| a route the store doesn't hold | `404` |
| query names other than exactly the template's placeholders, a value empty, longer than 256 bytes, or repeated | `400` |
| the template filled (each value percent-encoded as one path segment or query value, so no value adds a `/`, a `?` or an `@`), its origin not `https` or not enabled | `403` |

- **It never forwards the viewer.** The upstream request is built fresh: no cookie, no authorization, no `x-forwarded-*`, no referrer and none of the viewer's headers; its user agent is `macaw-live-proxy`; the enabled origin's `headers:` are added.
- **No redirect is followed:** a redirect would leave the enabled origin. An upstream `3xx` is answered `502`.

```test:live-assets-proxy-request-rule
over generated paths, methods and queries the plug answers a status and never raises; a declared route filled with good values on an enabled origin is fetched, a wrong method, a bad path, an unknown route, wrong or extra placeholders and a value too long are refused with their statuses; a value cannot change the filled url's origin or add a segment; no header of the viewer's reaches the fetcher and the origin's configured headers do
```

### 1.4 The answer {#live-assets-proxy-answer}

- **Checked:** an upstream `200` whose `content-type`, its parameters dropped and lower-cased, is among the route's declared `types`, with a body of at most `max_bytes:`, is answered `200`. Anything else (another status, another type, a body over the cap, a fetch error or timeout) is `502` with an empty body. The fetcher stops reading at the cap, so an oversized body is never held whole.
- **Headers answered:** the checked `content-type`; `cache-control: public, max-age=<seconds>` with the freshness left (§1.5), or `no-store` when it has none; `x-content-type-options: nosniff`; `content-security-policy: default-src 'none'; sandbox`. No upstream header else passes, `set-cookie` above all.
- **`HEAD`** answers the headers without the body.

```test:live-assets-proxy-answer-rule
a declared type within the cap is answered 200 with its type, nosniff, a sandboxing policy and the freshness left; another type, a body over the cap, a non-200, a redirect and a timeout are 502 with no body; no upstream set-cookie or other header is passed
```

### 1.5 The cache {#live-assets-proxy-cache}

**Responses are cached by the filled upstream URL, with the upstream's freshness** ([macaw 10 §1.1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-proxy)):
- **Fresh for** `s-maxage`, else `max-age`, else `Expires` less `Date`, in seconds; a response with `no-store`, `private` or `no-cache`, or with none of these, is **not stored**: the proxy is a shared cache and guesses no freshness.
- **A fresh entry is answered without a fetch,** its `max-age` the seconds it has left; a stale one is fetched again.
- **`Macaw.Live.Proxy.Cache`** is a behavior over an argument: `get(arg, url, now_ms) :: {:ok, entry} | :miss` and `put(arg, url, entry, fresh_until_ms) :: :ok`. **`.Memory`**, the default, is bounded by entries (10,000) and bytes (256 MiB), dropping the least recently used, its table owned by the supervisor. A host of several nodes may plug a shared one.

```test:live-assets-proxy-cache-rule
a response with max-age is answered from the cache until it expires and fetched after, on the manual clock; no-store, private, no-cache and no freshness are never stored; the memory cache drops its least recently used entry past its entry and byte bounds
```

### 1.6 The fetcher {#live-assets-proxy-fetcher}

```elixir
@callback fetch(arg, url :: String.t(), headers :: [{String.t(), String.t()}], opts :: keyword()) ::
            {:ok, %{status: pos_integer(), headers: [{String.t(), String.t()}], body: binary()}}
            | {:error, :too_large | :timeout | term()}
```

`opts` carries `max_bytes:` and `timeout:`. **`Macaw.Live.Proxy.Fetcher.Httpc`**, the default, is OTP's `:httpc` verifying the peer's certificate against the system's roots with hostname checking, following no redirect, streaming the body and stopping at `max_bytes:` (`{:error, :too_large}`), within `timeout:` (visualize's `TileProxy.Fetcher.Httpc`). Its argument's `transport:`, `{module, arg}`, is what it performs its I/O through, **`Macaw.Live.Proxy.Fetcher.Httpc.Transport`**: `request(arg, request, http_options, options) :: {:ok, ref} | {:error, term}`, `:httpc`'s asynchronous `GET` whose answer comes to the caller as `:httpc`'s `{:http, {ref, ...}}` messages, and `cancel(arg, ref) :: :ok`. **`.Inets`**, OTP's `:httpc`, is the default. The fetcher builds everything else (its `ssl` options, no redirect, the headers, the cap and the timeout), so its test drives it over a recording transport that opens no socket; the real handshake against a local TLS server is an opt-in test (`--include tls`) the default suite excludes. A test passes a fetcher of its own; nothing in the proxy's suite reaches the network.

```test:live-assets-proxy-fetcher-rule
over a recording transport and no socket, the default fetcher asks the peer verified by roots and hostname, no redirect and exact headers, keeps no cookie and stops at the byte cap and timeout; the proxy suite uses a test fetcher and no network
```

## 2. Generated stylesheets {#live-assets-stylesheets}

**A finite set of styles defined at runtime by a document** (a design's motion, a user's theme) is a generated stylesheet, content-addressed and served from `'self'` ([macaw 10 §1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-csp)'s third case). A component declares each as CSS in its `stylesheets`; macaw_component has already refused any `@import` or `url(` that isn't same-origin, and names its path, `Macaw.Component.Stylesheet.path(css)`, `"/assets/<hex>.css"`, `hex` the SHA-256 of its bytes ([macaw_component 01 §1.8](https://github.com/dcoai/macaw_component/blob/main/spec/01-contract.md#components-assets)).

### 2.1 Registering {#live-assets-register}

- **The runtime registers every stylesheet a mounted cell declares** in the supervisor's asset store when it mounts, before the cell renders, as `Macaw.Live.Assets.put_stylesheet(live, css)`, answering its path. Registering one already held is a no-op.
- **`Macaw.Live.Assets.Store`** is a behavior over an argument: `put(arg, key, value)`, `fetch(arg, key) :: {:ok, value} | :error`. **`.Memory`**, the default, is an ETS table the supervisor owns, bounded at 4,096 entries, the oldest dropped first; a dropped stylesheet is registered again by the next render that declares it (visualize D-297).
- **A sheet is per node with the default store:** a request reaching a node that hasn't registered it answers `404` until one of its pages renders it. A host of several nodes without sticky sessions plugs a shared store; a stylesheet's content is a pure function of its document, so any node may serve any registered one.

### 2.2 Serving {#live-assets-serve-sheets}

`Macaw.Live.Assets.Plug`, mounted once (`plug Macaw.Live.Assets.Plug, live: MyApp.Macaw, registry: registry`), answers `GET /assets/<hex>.css` with the registered sheet as `text/css`, `cache-control: public, max-age=31536000, immutable`, since its name is its content. A name not registered, or a path of another shape, is `404`. **The URL never carries content**: a route that reflected CSS from a request would defeat `style-src 'self'` against an injected `<link>` (visualize D-297).

```test:live-assets-stylesheets-rule
a mounted cell's generated stylesheet is registered before its render and served at its content path as immutable text/css; an unregistered hex and another path shape are 404; the same css registers once; a stylesheet dropped past the store's limit is served again after the next mount that declares it
```

### 2.3 Linking {#live-assets-links}

`<Macaw.Live.stylesheets macaw={@macaw} />`, which the host places once in its layout, renders one `<link rel="stylesheet" href="…">` per stylesheet the page needs, each once, in this order: `macaw_component`'s drawn-state notices (`Drawn.stylesheet_url/0`), each mounted surface's layout stylesheet (`Macaw.Surface.stylesheet/1`, registered as a generated sheet), the theme's, then every generated stylesheet of every mounted cell in reading order. It changes only when a surface is mounted or unmounted, since declarations are fixed at validation, and when the viewer's theme changes (§2.4) ([macaw_component 01 §1.1](https://github.com/dcoai/macaw_component/blob/main/spec/01-contract.md#components-parameters)). Outside the surfaces' markup, it leaves their first render equal to `render/3`'s ([00 §2](00-overview.md#live-overview-socketless)).

```test:live-assets-links-rule
the stylesheets component links the drawn-state sheet, each surface's layout sheet, the theme's and each cell's generated sheets once each in the stated order, and is unchanged by events
```

### 2.4 The viewer's theme {#live-assets-theme}

**The theme's sheet follows the viewer's theme, live, with no reload** (macaw#446 need 3, macaw#450). macaw applies the viewer's `theme` preference in render ([macaw 03 §1.7.3](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-preferences)): every cell's context carries the chosen theme, the surface's `div` carries its class, `mw-theme-<name>`, and `Macaw.Surface.theme/2` answers the theme's sheet at its content address. So the page links the sheet of the theme a render applies:

- **At mount,** the theme the surface's state applies (`Macaw.Surface.theme/2` with its state), so a theme already chosen, as a URL restores it, is linked by the first render. With no theme chosen it is the env's `theme:`, else `Macaw.Layers.Theme.default/0`: the sheet a mount always linked.
- **On a change of `theme`,** at the pulse it runs ([01 §5](01-processes.md#live-proc-events) step 6, [03 §3](03-live-data.md#live-data-pulses)), whatever wrote it, an event, a restore or an edge: the new theme's sheet is registered in the asset store (§2.1), the surface's theme path in `@macaw`'s `sheets` replaced by it in place, and its chrome (`Macaw.Surface.chrome/2`) put in `@macaw`'s `surfaces` at its class, so `<Macaw.Live.stylesheets>` and the surface's `div` follow it. The cells render again in its context, as a preference reaches every cell (macaw 03 §1.7.3). `@macaw` is assigned again only when the sheet or the chrome moved.
- **A pane follows it too** ([01 §8](01-processes.md#live-proc-page)). The theme is a preference, held at `:viewer` or `:session` scope, so a change reaches every surface of the page on one edge ([04 §5](04-cross-process.md#live-edges-scopes)), which puts each surface's new state before it runs any surface's pulse. The container's cell renders again in the new theme's context, and its update carries each pane it shows as an entry whose chrome (`Macaw.Surface.chrome/2`) is built at the pane's new state, so the pane's `div` takes the class in the same turn. A pane opened later is built at the state it holds. Each pane's theme sheet is relinked like a mounted surface's.
- **Unset, the markup is byte-identical:** an event that writes no theme assigns nothing, and the links and the surface's markup are what the mount rendered.
- **A theme the registry doesn't hold** is macaw's fault, `{[:state, "theme"], {:unknown_theme, name}}`, and its fallback: the default sheet and no class. The page links the fallback and reports the fault in `Macaw.Live.info/1`'s surface entry, `theme`, as it reports a refused relink (a sheet the store refuses, which leaves the links as they were); `[]` once a theme is applied whole.

```test:live-assets-theme-rule
a live theme write links the chosen theme's sheet in place of the default's and puts its class on the surface, with no reload, the sheet served from 'self'; unset, the links and the surface's markup are byte-identical across an event and @macaw is not assigned again
```

```test:live-assets-theme-panes
on a page, a live theme write puts its class on the surface that wrote it and on the pane its container shows, in the same turn; a pane shown after it opens at the theme
```

```test:live-assets-theme-unknown
a theme the registry doesn't hold keeps the default sheet and no class, macaw's unknown_theme fault reported in info/1; choosing a theme it holds then clears it
```

## 3. Static files {#live-assets-static}

**Components' hooks and static assets are files in their packages** ([macaw_component 01 §1.8](https://github.com/dcoai/macaw_component/blob/main/spec/01-contract.md#components-assets)), served from `'self'` by the same plug:
- **Only declared files are served.** At start the plug builds its index from the registry: each enabled component's `hooks:` and `assets:` paths, relative to its OTP application's directory, each read once and digested. A path not in the index is `404`, so nothing outside a declaration is reachable, and `..` was refused at compile time.
- **Their URLs** are `Macaw.Live.Assets.url(module, path)`: `/macaw/static/<app>/<path>?v=<hex>`, `hex` the first 16 hex digits of the file's SHA-256, answered with the type its extension names (`.js`, `.css`, `.svg`, `.png`, `.webp`, `.woff2`, `.json`) and `cache-control: public, max-age=31536000, immutable`.
- **The plug also serves** the live module at `/macaw_live/live.js`, the generated hooks module at `/macaw/hooks.js` ([05 §2](05-client.md#live-client-hooks)) and `macaw_component`'s client module at `/macaw_component/client.js` and drawn-state sheet at `/macaw_component/drawn.css`, so a host mounts one plug for every file the runtime and its components load.

```test:live-assets-static-rule
every declared hook and asset of the enabled packages is served at its url with its type and an immutable cache, its version its digest; a path no component declares, a disabled package's file and a traversal are 404; the live module, the hooks module and the client module are served
```

## 4. The strict policy {#live-assets-csp}

**A page mounted by the runtime works under** ([macaw 10 §1](https://github.com/dcoai/macaw/blob/main/spec/10-web.md#web-csp)):

```
script-src 'self' 'sha256-…'; style-src 'self'; connect-src 'self'; img-src 'self' data:;
object-src 'none'; base-uri 'none'; frame-ancestors 'none'
```

| What | How it holds |
|---|---|
| hooks, the live module, the hooks module | static files from `'self'` (§3) |
| styles | classes in static sheets and generated sheets from `'self'` (§2); no `style` attribute or element in any markup the runtime writes |
| media from elsewhere | same-origin proxy paths (§1) |
| live values after the first paint | set through the CSSOM by trusted hooks |
| the socket | `connect-src 'self'` |

```test:live-assets-csp-rule
the example page, every built-in component and the reference grid mounted, loads and interacts under the strict policy with no violation reported; no markup the runtime writes holds a style attribute, a style element or an inline script
```

## Decisions made in this file {#live-assets-decisions}

- **A proxy route is identified by its digest as well as its name,** and its path carries the digest (an amendment to `Proxy.path/3`), because a route's template may follow a cell's settings and two placements must never collide.
- **Routes and stylesheets are registered by the runtime at mount, never by a request,** in one bounded store, oldest dropped and registered again by the next mount; a request only looks up.
- **The proxy answers `https` origins only and guesses no freshness:** a response with no freshness is not stored, and private or no-store ones never are.
- **The proxy's answer carries `nosniff` and a sandboxing policy,** and passes no upstream header but its checked type.
- **One assets plug serves every file the runtime and its components load,** from an index of declared files built at start; nothing undeclared is reachable.
- **Stylesheets are per node by default,** as visualize's sheets were (D-297); a host of several nodes plugs a shared store.
