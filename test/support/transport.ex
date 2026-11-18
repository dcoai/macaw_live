defmodule Macaw.Live.Test.Transport do
  @moduledoc false
  # A transport of the test's own for the default fetcher (spec/06 §1.6,
  # `Macaw.Live.Proxy.Fetcher.Httpc.Transport`): it opens no socket. Its argument is the
  # test's pid, sent `{:transport, :request, ref, request, http_options, options}` for each
  # request and `{:transport, :cancel, ref}` for each cancel. It answers the caller as
  # `:httpc` does with `stream: :self`, by the URL's path: a 200 streamed, any other status
  # whole, an error as `{:error, reason}`, and `/hang` never.
  @behaviour Macaw.Live.Proxy.Fetcher.Httpc.Transport

  @impl true
  def request(pid, {url, _headers} = request, http_options, options) do
    ref = make_ref()
    send(pid, {:transport, :request, ref, request, http_options, options})

    Enum.each(
      answer(url |> to_string() |> URI.parse() |> Map.fetch!(:path)),
      &send(self(), {:http, &1.(ref)})
    )

    {:ok, ref}
  end

  @impl true
  def cancel(pid, ref) do
    send(pid, {:transport, :cancel, ref})
    :ok
  end

  defp answer("/ok.png") do
    headers = [
      {~c"content-type", ~c"image/png"},
      {~c"cache-control", ~c"max-age=60"},
      {~c"set-cookie", ~c"a=b"}
    ]

    [
      &{&1, :stream_start, headers},
      &{&1, :stream, "PN"},
      &{&1, :stream, "G"},
      &{&1, :stream_end, []}
    ]
  end

  defp answer("/redirect"),
    do: [&{&1, {{~c"HTTP/1.1", 302, ~c"Found"}, [{~c"location", ~c"/ok.png"}], ""}}]

  # A megabyte, streamed in chunks of 10,000 bytes.
  defp answer("/big.png") do
    chunk = :binary.copy("x", 10_000)
    start = &{&1, :stream_start, [{~c"content-type", ~c"image/png"}]}
    [start | List.duplicate(&{&1, :stream, chunk}, 100)] ++ [&{&1, :stream_end, []}]
  end

  # What `:httpc` answers when the peer's certificate fails verification.
  defp answer("/unverified"),
    do: [&{&1, {:error, {:failed_connect, [{:to_address, {~c"tiles.example", 443}}]}}}]

  defp answer("/hang"), do: []
end

defmodule Macaw.Live.Test.Sockets do
  @moduledoc false
  # The calls that would open a connection, traced in the caller and every process it
  # spawns while `fun` runs: `:httpc`'s, `:ssl.connect` and `:gen_tcp.connect`. A trace
  # session of its own, so it neither sees nor ends another test's trace.
  @patterns [{:httpc, :_, :_}, {:ssl, :connect, :_}, {:gen_tcp, :connect, :_}]

  def traced(fun) do
    session = :trace.session_create(__MODULE__, self(), [])

    for {module, _function, _arity} = pattern <- @patterns do
      Code.ensure_loaded!(module)
      true = :trace.function(session, pattern, true, [:global]) > 0
    end

    1 = :trace.process(session, self(), true, [:call, :set_on_spawn])
    result = fun.()
    ref = :trace.delivered(session, :all)
    receive do: ({:trace_delivered, :all, ^ref} -> :ok)
    true = :trace.session_destroy(session)
    {result, calls([])}
  end

  defp calls(acc) do
    receive do
      {:trace, _pid, :call, mfa} -> calls([mfa | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
