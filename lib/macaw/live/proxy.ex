defmodule Macaw.Live.Proxy do
  @moduledoc """
  The one same-origin asset proxy (spec/06 §1): media a component needs from another
  origin, map tiles first, fetched by the host's server so a page under `img-src 'self'`
  holds same-origin paths only. Copied from visualize's `Visualize.TileProxy` (D-298) and
  made generic: routes are components' declared `proxy_routes` by component, name and
  digest, the enabled origins are the host's configuration value, never application
  config, and every step is a value.

      proxy = Macaw.Live.Proxy.config!(
        live: MyApp.Macaw,
        origins: %{"https://tile.openstreetmap.org" => []}
      )

      plug Macaw.Live.Proxy.Plug, proxy

  **Closed by default:** with no `origins:` every request is refused. An origin is listed
  exactly, `<scheme>://<host>[:<port>]`, `https` only, no wildcard; a template whose host
  is a placeholder has each filled host listed one by one. **Credentials come from
  configuration, never from a document:** only an origin's `headers:` add any.

  This module holds the configuration (`config/1`), the steps of a request (`request/4`,
  each refusal a status), the upstream answer checked (`answer/4`) and the upstream's
  freshness (`freshness/1`). `Macaw.Live.Proxy.Plug` runs them.
  """

  alias Macaw.Base.Fault

  @defaults [origins: %{}, at: "/macaw/proxy", max_bytes: 1_048_576, timeout: 10_000]
  @keys [:live, :origins, :at, :max_bytes, :timeout, :fetcher, :clock]
  @default_ports %{"https" => 443, "http" => 80}
  @max_value 256
  @user_agent "macaw-live-proxy"
  @policy "default-src 'none'; sandbox"

  defstruct [
    :live,
    :fetcher,
    clock: {Macaw.Data.Clock.System, nil},
    origins: %{},
    at: "/macaw/proxy",
    max_bytes: 1_048_576,
    timeout: 10_000
  ]

  @typedoc "The proxy's configuration, built once at boot by `config/1`."
  @type t :: %__MODULE__{
          live: atom(),
          origins: %{String.t() => %{headers: [{String.t(), String.t()}]}},
          at: String.t(),
          max_bytes: pos_integer(),
          timeout: pos_integer(),
          fetcher: {module(), term()},
          clock: Macaw.Data.Clock.t()
        }

  @typedoc "A request the steps admitted: the filled upstream URL, its route and headers."
  @type upstream :: %{
          url: String.t(),
          origin: String.t(),
          route: Macaw.Component.Proxy.route(),
          headers: [{String.t(), String.t()}],
          method: String.t()
        }

  @doc """
  The proxy's configuration (spec/06 §1.1): `{:ok, %Macaw.Live.Proxy{}}`, or every fault
  at once. Options: `live:` (required, the supervisor whose asset store holds the routes),
  `origins:` (`%{}`, each enabled origin to its options, `headers:` a list of `{name,
  value}` strings), `at:` (`"/macaw/proxy"`), `max_bytes:` (1,048,576), `timeout:`
  (10,000 ms), `fetcher:` (`{Macaw.Live.Proxy.Fetcher.Httpc, []}`) and `clock:`
  (`{Macaw.Data.Clock.System, nil}`, the wall time the cache's freshness is read on, a
  `Macaw.Data.Clock.Manual` in a test).

  Each origin is lower-cased, its scheme's default port dropped. Faults:
  `{[:live], :required}`, `{[:live], {:type, :atom}}`; `{[:origins], {:type, :map}}`;
  `{[:origins, entry], :origin}` for an entry that isn't an `https` origin (a path, a
  query, a userinfo, a wildcard or placeholder host, another scheme);
  `{[:origins, origin], {:type, :keyword}}` and `{[:origins, origin, key], :unknown_key}`
  for its options; `{[:origins, origin, :headers, i], {:type, :header}}`; `{[:at], {:type,
  :path}}`; `{[key], {:type, :pos_integer}}` for `max_bytes:` or `timeout:`; `{[:fetcher],
  {:type, :fetcher}}`; `{[:clock], {:type, :clock}}`; `{[key], :unknown_key}`; `{[], {:type, :keyword}}` for options that
  aren't a keyword list.

      iex> {:ok, proxy} = Macaw.Live.Proxy.config(live: MyApp.Macaw, origins: %{"HTTPS://Tiles.Example:443" => []})
      iex> proxy.origins
      %{"https://tiles.example" => %{headers: []}}
  """
  @spec config(term()) :: {:ok, t()} | {:error, [Fault.t(), ...]}
  def config(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      opts = Keyword.merge(@defaults, opts)
      {origins, origin_faults} = origins(opts[:origins])

      faults =
        for({key, _value} <- opts, key not in @keys, do: {[key], :unknown_key}) ++
          live(Keyword.fetch(opts, :live)) ++
          origin_faults ++
          at(opts[:at]) ++
          pos_integer(:max_bytes, opts[:max_bytes]) ++
          pos_integer(:timeout, opts[:timeout]) ++
          fetcher(Keyword.get(opts, :fetcher, default_fetcher())) ++
          if(Macaw.Data.Clock.clock?(Keyword.get(opts, :clock, {Macaw.Data.Clock.System, nil})),
            do: [],
            else: [{[:clock], {:type, :clock}}]
          )

      case Fault.sort(faults) do
        [] ->
          {:ok,
           %__MODULE__{
             live: opts[:live],
             origins: origins,
             at: "/" <> String.trim(opts[:at], "/"),
             max_bytes: opts[:max_bytes],
             timeout: opts[:timeout],
             fetcher: Keyword.get(opts, :fetcher, default_fetcher()),
             clock: Keyword.get(opts, :clock, {Macaw.Data.Clock.System, nil})
           }}

        faults ->
          {:error, faults}
      end
    else
      {:error, [{[], {:type, :keyword}}]}
    end
  end

  @doc "`config/1`, raising its faults as an `ArgumentError` for a host at boot."
  @spec config!(term()) :: t()
  def config!(opts) do
    case config(opts) do
      {:ok, config} ->
        config

      {:error, faults} ->
        raise ArgumentError,
              "Macaw.Live.Proxy.config!/1: " <>
                Enum.map_join(faults, "; ", fn fault ->
                  Fault.format(fault, root: "options", words: &Macaw.Layers.Words.words/1)
                end)
    end
  end

  defp default_fetcher, do: {Macaw.Live.Proxy.Fetcher.Httpc, []}

  defp live({:ok, live}) when is_atom(live) and live not in [nil, true, false], do: []
  defp live({:ok, _other}), do: [{[:live], {:type, :atom}}]
  defp live(:error), do: [{[:live], :required}]

  defp at("/" <> _ = at) when is_binary(at), do: []
  defp at(_other), do: [{[:at], {:type, :path}}]

  defp pos_integer(_key, value) when is_integer(value) and value > 0, do: []
  defp pos_integer(key, _value), do: [{[key], {:type, :pos_integer}}]

  defp fetcher({module, _arg}) when is_atom(module) do
    if Code.ensure_loaded?(module) and Macaw.Base.Callback.exported?(module, :fetch, 4),
      do: [],
      else: [{[:fetcher], {:type, :fetcher}}]
  end

  defp fetcher(_other), do: [{[:fetcher], {:type, :fetcher}}]

  defp origins(origins) when is_map(origins) and not is_struct(origins) do
    Enum.reduce(origins, {%{}, []}, fn {entry, options}, {held, faults} ->
      case listed(entry) do
        {:ok, origin} ->
          case origin_options(origin, options) do
            {:ok, options} -> {Map.put(held, origin, options), faults}
            {:error, own} -> {held, faults ++ own}
          end

        :error ->
          {held, faults ++ [{[:origins, entry], :origin}]}
      end
    end)
  end

  defp origins(_other), do: {%{}, [{[:origins], {:type, :map}}]}

  defp origin_options(origin, options) do
    if is_list(options) and Keyword.keyword?(options) do
      unknown =
        for {key, _value} <- options, key != :headers, do: {[:origins, origin, key], :unknown_key}

      headers = Keyword.get(options, :headers, [])

      bad =
        if is_list(headers) do
          for {header, i} <- Enum.with_index(headers),
              not header?(header),
              do: {[:origins, origin, :headers, i], {:type, :header}}
        else
          [{[:origins, origin, :headers], {:type, :header}}]
        end

      case unknown ++ bad do
        [] -> {:ok, %{headers: Enum.map(headers, fn {n, v} -> {String.downcase(n), v} end)}}
        faults -> {:error, faults}
      end
    else
      {:error, [{[:origins, origin], {:type, :keyword}}]}
    end
  end

  defp header?({name, value}), do: is_binary(name) and name != "" and is_binary(value)
  defp header?(_other), do: false

  # An enabled origin as the host lists it: exactly `https://<host>[:<port>]`.
  defp listed(entry) when is_binary(entry) do
    case split(entry) do
      {:ok, "https://" <> _ = origin, rest, false} when rest in ["", "/"] -> {:ok, origin}
      _other -> :error
    end
  end

  defp listed(_entry), do: :error

  @doc """
  The URL's origin, `<scheme>://<host>[:<port>]` lower-cased, the port only when it isn't
  the scheme's default; `nil` for a URL with no `//` authority, a host that isn't one, or
  a userinfo, which no origin the proxy reaches carries.

      iex> Macaw.Live.Proxy.origin("HTTPS://Tiles.Example:8443/0/0/0.png")
      "https://tiles.example:8443"
      iex> Macaw.Live.Proxy.origin("https://user@tiles.example/0.png")
      nil
  """
  @spec origin(term()) :: String.t() | nil
  def origin(url) when is_binary(url) do
    case split(url) do
      {:ok, origin, _rest, false} -> origin
      _other -> nil
    end
  end

  def origin(_url), do: nil

  @doc """
  The steps of one request below `at` (spec/06 §1.3), in order, each a value:
  `{:ok, upstream}` to fetch, `{:error, status}` refused, or `:pass` for a path not below
  `at`, which the plug passes on.

    * a method other than `GET` or `HEAD`: `405`;
    * a path not of a component, a route and a digest below `at`: `404`;
    * a route the supervisor's asset store doesn't hold (`Macaw.Live.Assets.route/4`):
      `404`;
    * query names other than exactly the template's placeholders, a value empty, longer
      than 256 bytes or repeated, or a query that isn't one: `400`;
    * the template filled, each value percent-encoded whole so no value adds a `/`, a `?`
      or an `@`, its origin not `https` or not enabled: `403`.

  The upstream headers are built fresh: `user-agent: macaw-live-proxy` and the enabled
  origin's configured `headers:`, nothing of the viewer's.
  """
  @spec request(t(), term(), term(), term()) :: {:ok, upstream()} | {:error, 400..405} | :pass
  def request(%__MODULE__{} = config, method, path_info, query)
      when is_list(path_info) and is_binary(query) do
    at = String.split(config.at, "/", trim: true)

    case Enum.split(path_info, length(at)) do
      {^at, rest} -> below(config, method, rest, query)
      _other -> :pass
    end
  end

  def request(_config, _method, _path_info, _query), do: :pass

  defp below(_config, method, _rest, _query) when method not in ["GET", "HEAD"],
    do: {:error, 405}

  defp below(config, method, [component, name, digest], query)
       when component != "" and name != "" and digest != "" do
    with {:ok, route} <- route(config.live, component, name, digest),
         {:ok, values} <- values(route, query),
         {:ok, url, origin} <- filled(config, route, values) do
      headers = [{"user-agent", @user_agent} | config.origins[origin].headers]
      {:ok, %{url: url, origin: origin, route: route, headers: headers, method: method}}
    end
  end

  defp below(_config, _method, _rest, _query), do: {:error, 404}

  defp route(live, component, name, digest) do
    case Macaw.Live.Assets.route(live, component, name, digest) do
      {:ok, route} -> {:ok, route}
      :error -> {:error, 404}
    end
  end

  # The query's values, exactly the template's placeholders, each once, non-empty and at
  # most 256 bytes.
  defp values(route, query) do
    placeholders = Macaw.Component.Proxy.placeholders(route)

    with {:ok, pairs} <- decode(query),
         names = Enum.map(pairs, &elem(&1, 0)),
         true <- Enum.sort(names) == Enum.sort(placeholders),
         true <- Enum.all?(pairs, fn {_n, v} -> v != "" and byte_size(v) <= @max_value end) do
      {:ok, Map.new(pairs)}
    else
      _bad -> {:error, 400}
    end
  end

  # A query string's pairs in order, or :error for one that isn't well formed: a pair
  # without `=`, or a percent sign not followed by two hex digits.
  defp decode(""), do: {:ok, []}

  defp decode(query) do
    query
    |> String.split("&")
    |> Enum.reduce_while({:ok, []}, fn pair, {:ok, pairs} ->
      with [name, value] <- String.split(pair, "=", parts: 2),
           {:ok, name} <- unescape(name),
           {:ok, value} <- unescape(value) do
        {:cont, {:ok, [{name, value} | pairs]}}
      else
        _bad -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      :error -> :error
    end
  end

  defp unescape(text) do
    if Regex.match?(~r/\A(?:[^%]|%[0-9A-Fa-f]{2})*\z/, text),
      do: {:ok, URI.decode_www_form(text)},
      else: :error
  end

  # The template filled, each value percent-encoded as one segment or query value, and its
  # origin enabled.
  defp filled(config, %{url: template}, values) do
    url =
      Regex.replace(~r/\{([a-z_][a-z0-9_]*)\}/, template, fn _all, name ->
        URI.encode(Map.fetch!(values, name), &URI.char_unreserved?/1)
      end)

    case origin(url) do
      "https://" <> _ = origin when is_map_key(config.origins, origin) -> {:ok, url, origin}
      _other -> {:error, 403}
    end
  end

  @doc """
  The upstream's answer checked (spec/06 §1.4): `{status, headers, body}`. An upstream
  `200` whose `content-type`, its parameters dropped and lower-cased, is among the
  route's declared `types`, with a body of at most `max_bytes`, is `200` with the checked
  type, `cache-control` (`public, max-age=<fresh>` from `fresh`, the seconds left, or
  `no-store` when `nil`), `x-content-type-options: nosniff` and `content-security-policy:
  default-src 'none'; sandbox`. Anything else, another status (a redirect among them),
  another type, a body over the cap, or a fetch error or timeout, is `{502, [], ""}`. No
  upstream header passes but the checked type.
  """
  @spec answer(t(), Macaw.Component.Proxy.route(), term(), non_neg_integer() | nil) ::
          {pos_integer(), [{String.t(), String.t()}], binary()}
  def answer(config, route, fetched, fresh \\ nil)

  def answer(
        %__MODULE__{max_bytes: max},
        %{types: types},
        {:ok, %{status: 200} = upstream},
        fresh
      )
      when is_binary(upstream.body) and byte_size(upstream.body) <= max do
    with {:ok, type} <- content_type(upstream.headers),
         true <- type in types do
      {200,
       [
         {"content-type", type},
         {"cache-control", cache(fresh)},
         {"x-content-type-options", "nosniff"},
         {"content-security-policy", @policy}
       ], upstream.body}
    else
      _bad -> {502, [], ""}
    end
  end

  def answer(_config, _route, _fetched, _fresh), do: {502, [], ""}

  defp cache(fresh) when is_integer(fresh) and fresh > 0, do: "public, max-age=#{fresh}"
  defp cache(_none), do: "no-store"

  defp content_type(headers) when is_list(headers) do
    case header(headers, "content-type") do
      nil -> :error
      value -> {:ok, value |> String.split(";") |> hd() |> String.trim() |> String.downcase()}
    end
  end

  defp content_type(_headers), do: :error

  @doc """
  An upstream response's freshness in seconds (spec/06 §1.5), as a shared cache reads it:
  `s-maxage`, else `max-age`, else `Expires` less `Date`; `nil` for `no-store`, `private`
  or `no-cache`, or with none of these, since the proxy guesses no freshness.

      iex> Macaw.Live.Proxy.freshness([{"cache-control", "public, max-age=60, s-maxage=30"}])
      30
      iex> Macaw.Live.Proxy.freshness([{"cache-control", "private, max-age=60"}])
      nil
  """
  @spec freshness(term()) :: non_neg_integer() | nil
  def freshness(headers) when is_list(headers) do
    directives =
      (header(headers, "cache-control") || "")
      |> String.downcase()
      |> String.split(",", trim: true)
      |> Map.new(fn directive ->
        case String.split(String.trim(directive), "=", parts: 2) do
          [name, value] -> {name, String.trim(value, "\"")}
          [name] -> {name, true}
        end
      end)

    cond do
      Enum.any?(~w(no-store private no-cache), &Map.has_key?(directives, &1)) -> nil
      seconds = seconds(directives["s-maxage"]) -> seconds
      seconds = seconds(directives["max-age"]) -> seconds
      true -> expires(header(headers, "expires"), header(headers, "date"))
    end
  end

  def freshness(_headers), do: nil

  defp seconds(value) when is_binary(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> seconds
      _other -> nil
    end
  end

  defp seconds(_value), do: nil

  defp expires(expires, date) when is_binary(expires) and is_binary(date) do
    with {:ok, expires} <- http_date(expires),
         {:ok, date} <- http_date(date) do
      max(DateTime.diff(expires, date), 0)
    else
      _bad -> nil
    end
  end

  defp expires(_expires, _date), do: nil

  # An IMF-fixdate (RFC 9110 §5.6.7), `Sun, 06 Nov 1994 08:49:37 GMT`.
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  defp http_date(text) do
    with [_, day, month, year, h, m, s] <-
           Regex.run(~r/\A\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT\z/, text),
         month when is_integer(month) <- Enum.find_index(@months, &(&1 == month)),
         {:ok, date} <-
           Date.new(String.to_integer(year), month + 1, String.to_integer(day)),
         {:ok, time} <-
           Time.new(String.to_integer(h), String.to_integer(m), String.to_integer(s)) do
      DateTime.new(date, time)
    else
      _bad -> :error
    end
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        if String.downcase(key) == name, do: value

      _other ->
        nil
    end)
  end

  @doc false
  # The upstream fetched through the configured fetcher.
  @spec fetch(t(), upstream()) :: term()
  def fetch(%__MODULE__{fetcher: {module, arg}} = config, upstream),
    do:
      module.fetch(arg, upstream.url, upstream.headers,
        max_bytes: config.max_bytes,
        timeout: config.timeout
      )

  # A URL's origin, what follows its authority, and whether it carries a userinfo; :error
  # for a URL with no scheme and `//` authority or a host that isn't one.
  defp split(url) do
    with [_, scheme, rest] <- Regex.run(~r{\A([A-Za-z][A-Za-z0-9+.\-]*)://(.*)\z}s, url),
         {authority, rest} <- authority(rest),
         scheme = String.downcase(scheme),
         userinfo? = String.contains?(authority, "@"),
         {:ok, host_port} <- host_port(scheme, String.downcase(authority)) do
      {:ok, scheme <> "://" <> host_port, rest, userinfo?}
    else
      _other -> :error
    end
  end

  defp authority(rest) do
    case :binary.match(rest, ["/", "?", "#"]) do
      {at, _} -> {binary_part(rest, 0, at), binary_part(rest, at, byte_size(rest) - at)}
      :nomatch -> {rest, ""}
    end
  end

  defp host_port(scheme, authority) do
    host_port = authority |> String.split("@") |> List.last()

    case Regex.run(~r/\A([a-z0-9](?:[a-z0-9.\-]*[a-z0-9])?)(?::(\d{1,5}))?\z/, host_port) do
      [_, host] ->
        {:ok, host}

      [_, host, port] ->
        if String.to_integer(port) == Map.get(@default_ports, scheme),
          do: {:ok, host},
          else: {:ok, host <> ":" <> port}

      nil ->
        :error
    end
  end
end
