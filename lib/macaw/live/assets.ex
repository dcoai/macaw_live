defmodule Macaw.Live.Assets do
  @moduledoc """
  What a page loads from its own origin (spec/06 §2, §3): the generated stylesheets the
  runtime registers at mount and the links to them. Copied from visualize's
  `Visualize.Sheets` and adapted: the store is a behavior over an argument
  (`Macaw.Live.Assets.Store`), its default table the supervisor's
  (`Macaw.Live.Assets.Store.Memory`), and a sheet's path is
  `Macaw.Component.Stylesheet.path/1`'s, `/assets/<hex>.css`, `hex` the SHA-256 of its bytes.

  **The runtime registers every stylesheet a mounted cell declares** when it mounts,
  before the cell renders (`put_stylesheet/2`), with the surface's layout sheet and its
  theme's, so a page under `style-src 'self'` finds each one. `Macaw.Live.Assets.Plug`
  serves them, and `<Macaw.Live.stylesheets macaw={@macaw} />` links them.
  """

  use Phoenix.Component

  alias Macaw.Component.Stylesheet
  alias Macaw.Layers.Fault

  @typedoc "One mounted surface's sheets, each a path: its layout's, its theme's, its cells'."
  @type sheets :: %{layout: String.t(), theme: String.t(), cells: [String.t()]}

  @doc """
  Registers a generated stylesheet in the asset store of the supervisor `live`
  (spec/06 §2.1): `{:ok, path}`, its content path `/assets/<hex>.css`
  (`Macaw.Component.Stylesheet.path/1`). Registering one already held is a no-op.

  Faults: `{[:live], {:not_running, live}}`; `{[:css], :not_a_string}`, and `{[:css],
  :origin}` for an `@import` or `url(` that isn't same-origin
  (`Macaw.Component.Stylesheet.fault/1`); `{[:assets], {:store, reason}}` for a store that
  answered an error.

      {:ok, "/assets/" <> _} = Macaw.Live.Assets.put_stylesheet(MyApp.Macaw, ".a{opacity:1}")
  """
  @spec put_stylesheet(atom(), String.t()) :: {:ok, String.t()} | {:error, [Fault.t(), ...]}
  def put_stylesheet(live, css) do
    faults =
      running(live) ++
        case Stylesheet.fault(css) do
          nil -> []
          reason -> [{[:css], reason}]
        end

    with [] <- faults,
         :ok <- put(live, {:stylesheet, hex(css)}, css) do
      {:ok, Stylesheet.path(css)}
    else
      [_ | _] = faults -> {:error, faults}
      {:error, reason} -> {:error, [{[:assets], {:store, reason}}]}
    end
  end

  @doc """
  Registers a component's proxy route in the asset store of the supervisor `live`
  (spec/06 §1.2), under its component, its name and its digest
  (`Macaw.Component.Proxy.digest/1`): `{:ok, digest}`. The runtime registers every route a
  mounted cell declares before the cell renders a path to it; a request can only look one
  up. Registering one already held is a no-op.

  Faults: `{[:live], {:not_running, live}}`, `{[:component], {:type, :string}}`, a route's
  own (`{[:route | path], reason}` as macaw_component words them), and `{[:assets],
  {:store, reason}}`.
  """
  @spec put_route(atom(), String.t(), Macaw.Component.Proxy.route()) ::
          {:ok, String.t()} | {:error, [Fault.t(), ...]}
  def put_route(live, component, route) do
    faults =
      running(live) ++
        if(is_binary(component) and component != "",
          do: [],
          else: [{[:component], {:type, :string}}]
        ) ++
        for {[:proxy_routes, 0 | path], reason} <- Macaw.Component.Proxy.routes_faults([route]),
            do: {[:route | path], reason}

    with [] <- faults,
         {:ok, digest} <- Macaw.Component.Proxy.digest(route),
         :ok <-
           put(
             live,
             {:route, component, route.name, digest},
             Map.take(route, [:name, :url, :types])
           ) do
      {:ok, digest}
    else
      [_ | _] = faults ->
        {:error, faults}

      {:error, [{_path, _reason} | _] = faults} ->
        {:error, for({p, r} <- faults, do: {[:route | p], r})}

      {:error, reason} ->
        {:error, [{[:assets], {:store, reason}}]}
    end
  end

  @doc """
  A registered proxy route by its component, name and digest: `{:ok, route}`, or `:error`
  for one not registered, a supervisor not running or anything else.
  """
  @spec route(atom(), String.t(), String.t(), String.t()) ::
          {:ok, Macaw.Component.Proxy.route()} | :error
  def route(live, component, name, digest)
      when is_binary(component) and is_binary(name) and is_binary(digest) do
    if running(live) == [], do: fetch(live, {:route, component, name, digest}), else: :error
  end

  def route(_live, _component, _name, _digest), do: :error

  @doc """
  The registered stylesheet of a hex name, the 64 lowercase hex digits of its path:
  `{:ok, css}`, or `:error` for a name not registered, a supervisor not running or
  anything else.
  """
  @spec stylesheet(atom(), String.t()) :: {:ok, String.t()} | :error
  def stylesheet(live, hex) when is_binary(hex) do
    if running(live) == [] and Regex.match?(~r/\A[0-9a-f]{64}\z/, hex),
      do: fetch(live, {:stylesheet, hex}),
      else: :error
  end

  def stylesheet(_live, _hex), do: :error

  @doc """
  The stylesheets a page links (spec/06 §2.3), each path once, in this order:
  macaw_component's drawn-state notices (`Macaw.Component.Drawn.stylesheet_url/0`), each
  mounted surface's layout sheet in mount order, their themes', then every generated sheet
  of every mounted cell, surface by surface in reading order.
  """
  @spec stylesheets(Macaw.Live.Mounted.t()) :: [String.t()]
  def stylesheets(%Macaw.Live.Mounted{sheets: sheets}) do
    Enum.uniq(
      [Macaw.Component.Drawn.stylesheet_url()] ++
        Enum.map(sheets, &elem(&1, 1).layout) ++
        Enum.map(sheets, &elem(&1, 1).theme) ++
        Enum.flat_map(sheets, &elem(&1, 1).cells)
    )
  end

  attr(:macaw, Macaw.Live.Mounted, required: true, doc: "the `@macaw` assign mount/3 set")

  @doc """
  The page's stylesheet links (spec/06 §2.3), as `Macaw.Live.stylesheets/1`: one
  `<link rel="stylesheet" href="…">` per path of `stylesheets/1`. The host places it once
  in its layout; it changes only when a surface is mounted or unmounted.

      <Macaw.Live.stylesheets macaw={@macaw} />
  """
  @spec links(map()) :: Phoenix.LiveView.Rendered.t()
  def links(assigns) do
    assigns = assign(assigns, :paths, stylesheets(assigns.macaw))

    ~H"""
    <link :for={path <- @paths} rel="stylesheet" href={path} />
    """
  end

  @doc """
  The static URL of a file a component declares (spec/06 §3), by any module of its package
  and its path relative to the package's application directory:
  `{:ok, "/macaw/static/<app>/<path>?v=<hex>"}`, `hex` the first 16 hex digits of the file's
  SHA-256, so a changed file is a new URL and the old one stays cacheable forever.

  The file is the application directory's, or, for a package not built into one (a
  project's own components, run from its checkout), its source root's: the nearest
  directory above the module's source holding a `mix.exs`, where macaw_component checked
  it at compile time.

  Faults: `{[], {:no_application, module}}` for a module in no application, `{[],
  {:unreadable, path}}` for a file neither directory holds, `{[:module], {:type, :atom}}`
  and `{[:path], {:type, :string}}`.
  """
  @spec url(module(), String.t()) :: {:ok, String.t()} | {:error, [Fault.t(), ...]}
  def url(module, path) when is_atom(module) and is_binary(path) do
    with {:ok, file} <- file(module, path),
         do: {:ok, "/macaw/static/#{file.app}/#{path}?v=#{file.version}"}
  end

  def url(module, path) do
    faults =
      if(is_atom(module), do: [], else: [{[:module], {:type, :atom}}]) ++
        if is_binary(path), do: [], else: [{[:path], {:type, :string}}]

    {:error, faults}
  end

  @types %{
    ".js" => "text/javascript",
    ".css" => "text/css",
    ".svg" => "image/svg+xml",
    ".png" => "image/png",
    ".webp" => "image/webp",
    ".woff2" => "font/woff2",
    ".json" => "application/json"
  }

  @typedoc "A declared file as the assets plug serves it."
  @type file :: %{
          app: String.t(),
          path: String.t(),
          version: String.t(),
          type: String.t(),
          bytes: binary()
        }

  @doc """
  The index of static files the assets plug serves (spec/06 §3): every `hooks:` and
  `assets:` path each component of the registry's enabled packages declares, each read
  once and digested, by `{app, path}`. `{:ok, index}`, or every fault at once: a
  package's own at `[package]`, and `url/2`'s for a file at `[:files, component, path]`.
  Nothing outside a declaration is in it, and macaw_component refused `..` in a declared
  path at compile time.
  """
  @spec index(Macaw.Registry.t()) ::
          {:ok, %{{String.t(), String.t()} => file()}} | {:error, [Fault.t(), ...]}
  def index(%Macaw.Registry{} = registry) do
    {files, faults} =
      registry
      |> Macaw.Registry.packages()
      |> Enum.reduce({[], []}, fn package, {files, faults} ->
        case Macaw.Component.Package.components(package) do
          {:ok, components} ->
            {more, wrong} = declared(components)
            {files ++ more, faults ++ wrong}

          {:error, own} ->
            {files, faults ++ for({path, reason} <- own, do: {[package | path], reason})}
        end
      end)

    case faults do
      [] -> {:ok, Map.new(files, &{{&1.app, &1.path}, &1})}
      faults -> {:error, faults}
    end
  end

  def index(_other), do: {:error, [{[], {:type, :registry}}]}

  defp declared(components) do
    for component <- components,
        path <- Enum.uniq(Map.values(component.hooks) ++ component.assets),
        reduce: {[], []} do
      {files, faults} ->
        case file(component.module, path) do
          {:ok, file} ->
            {[file | files], faults}

          {:error, own} ->
            {files,
             faults ++ for({at, reason} <- own, do: {[:files, component.name, path | at], reason})}
        end
    end
    |> then(fn {files, faults} -> {Enum.reverse(files), faults} end)
  end

  # A declared file read and digested.
  defp file(module, path) do
    case Application.get_application(module) do
      nil ->
        {:error, [{[], {:no_application, module}}]}

      app ->
        with {:ok, bytes} <- read(module, app, path) do
          hex = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> binary_part(0, 16)

          {:ok,
           %{
             app: Atom.to_string(app),
             path: path,
             version: hex,
             type: Map.get(@types, Path.extname(path), "application/octet-stream"),
             bytes: bytes
           }}
        end
    end
  end

  defp read(module, app, path) do
    candidates =
      Enum.reject(
        [Path.join(Application.app_dir(app), path), source_root(module, path)],
        &is_nil/1
      )

    Enum.find_value(candidates, {:error, [{[], {:unreadable, path}}]}, fn file ->
      case File.read(file) do
        {:ok, bytes} -> {:ok, bytes}
        {:error, _reason} -> nil
      end
    end)
  end

  defp source_root(module, path) do
    with source when is_list(source) <- module.module_info(:compile)[:source],
         dir when is_binary(dir) <- root(Path.dirname(List.to_string(source))) do
      Path.join(dir, path)
    else
      _none -> nil
    end
  end

  defp root(dir) do
    cond do
      File.regular?(Path.join(dir, "mix.exs")) -> dir
      Path.dirname(dir) == dir -> nil
      true -> root(Path.dirname(dir))
    end
  end

  @doc false
  # Every stylesheet a validated surface's page needs registered, before its first render
  # (spec/06 §2.1, §2.3): its layout's (`Macaw.Surface.stylesheet/1`), its theme's
  # (`Macaw.Layers.Theme.Sheet.rule/1`) and, per cell in reading order, its component's
  # static sheet (a module's `stylesheet/0`, as macaw's built-ins ship theirs) and its
  # declared generated sheets: `{:ok, sheets}`, or the store's or the theme's faults.
  @spec register(atom(), Macaw.Surface.Validated.t(), keyword()) ::
          {:ok, sheets()} | {:error, [Fault.t(), ...]}
  def register(live, validated, env) do
    {_path, layout} = Macaw.Surface.stylesheet(validated)
    theme = env[:theme] || Macaw.Layers.Theme.default()

    cells =
      for name <- validated.order,
          %{module: module, declarations: declarations} = Map.fetch!(validated.cells, name),
          css <- static(module) ++ declarations.stylesheets,
          uniq: true,
          do: css

    routes =
      for name <- validated.order,
          %{module: module, declarations: declarations} = Map.fetch!(validated.cells, name),
          route <- declarations.proxy_routes,
          uniq: true,
          do: {module.__component__().name, route}

    with {:ok, theme} <- theme_sheet(theme),
         {:ok, [layout, theme | cells]} <- put_all(live, [layout, theme | cells]),
         :ok <- put_routes(live, routes) do
      {:ok, %{layout: layout, theme: theme, cells: Enum.uniq(cells)}}
    end
  end

  defp put_routes(live, routes) do
    Enum.reduce_while(routes, :ok, fn {component, route}, :ok ->
      case put_route(live, component, route) do
        {:ok, _digest} -> {:cont, :ok}
        {:error, faults} -> {:halt, {:error, faults}}
      end
    end)
  end

  defp theme_sheet(theme) do
    case Macaw.Layers.Theme.Sheet.rule(theme) do
      {:ok, css} -> {:ok, css}
      {:error, faults} -> {:error, for({path, reason} <- faults, do: {[:theme | path], reason})}
    end
  end

  defp static(module) do
    if Macaw.Layers.Callback.exported?(module, :stylesheet, 0),
      do: [module.stylesheet()],
      else: []
  end

  defp put_all(live, sheets) do
    Enum.reduce_while(sheets, {:ok, []}, fn css, {:ok, paths} ->
      case put_stylesheet(live, css) do
        {:ok, path} -> {:cont, {:ok, [path | paths]}}
        {:error, faults} -> {:halt, {:error, faults}}
      end
    end)
    |> case do
      {:ok, paths} -> {:ok, Enum.reverse(paths)}
      error -> error
    end
  end

  @doc false
  # The supervisor's store, `{module, arg}`, its argument the one its callbacks take.
  @spec store(atom()) :: {module(), term()}
  def store(live) do
    case Registry.meta(Macaw.Live.Supervisor.child(live, :registry), :assets) do
      {:ok, store} -> store
      :error -> {Macaw.Live.Assets.Store.Memory, name: Macaw.Live.Supervisor.child(live, :assets)}
    end
  end

  defp put(live, key, value) do
    {module, arg} = store(live)
    module.put(arg, key, value)
  end

  defp fetch(live, key) do
    {module, arg} = store(live)
    module.fetch(arg, key)
  end

  defp running(live) do
    if Macaw.Live.Supervisor.running?(live), do: [], else: [{[:live], {:not_running, live}}]
  end

  defp hex(css), do: :crypto.hash(:sha256, css) |> Base.encode16(case: :lower)
end
