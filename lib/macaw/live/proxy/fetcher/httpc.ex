defmodule Macaw.Live.Proxy.Fetcher.Httpc do
  @moduledoc """
  The default `Macaw.Live.Proxy.Fetcher` (spec/06 §1.6): OTP's `:httpc`, copied from
  visualize's `Visualize.TileProxy.Fetcher.Httpc` and bounded.

    * it verifies the peer's certificate against the system's trusted roots
      (`:public_key.cacerts_get/0`) with hostname checking, or against `cacerts:` when its
      argument gives them (a test's own authority);
    * it follows no redirect: a redirect would leave the enabled origin, so a `3xx` is
      answered as it came and the proxy refuses it;
    * it streams the body and stops reading at `max_bytes:`, canceling the request,
      `{:error, :too_large}`, so an oversized body is never held whole;
    * it answers within `timeout:` milliseconds, `{:error, :timeout}`;
    * it sends exactly the headers it is given, and keeps no cookie.

  Its argument is a keyword list, `[]` by default; `cacerts:` replaces the system's roots.
  """

  @behaviour Macaw.Live.Proxy.Fetcher

  @impl Macaw.Live.Proxy.Fetcher
  def fetch(arg, url, headers, opts) when is_binary(url) and is_list(headers) do
    max = Keyword.fetch!(opts, :max_bytes)
    timeout = Keyword.fetch!(opts, :timeout)
    cacerts = Keyword.get(arg || [], :cacerts) || :public_key.cacerts_get()

    request =
      {String.to_charlist(url),
       for({name, value} <- headers, do: {String.to_charlist(name), String.to_charlist(value)})}

    http = [
      timeout: timeout,
      connect_timeout: min(timeout, 5_000),
      autoredirect: false,
      ssl: [
        verify: :verify_peer,
        cacerts: cacerts,
        server_name_indication: String.to_charlist(URI.parse(url).host || ""),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]

    case :httpc.request(:get, request, http, sync: false, stream: :self, body_format: :binary) do
      {:ok, ref} -> receive_answer(ref, max, System.monotonic_time(:millisecond) + timeout)
      {:error, reason} -> {:error, reason}
    end
  end

  defp receive_answer(ref, max, deadline) do
    receive do
      {:http, {^ref, :stream_start, headers}} ->
        stream(ref, max, deadline, strings(headers), [], 0)

      {:http, {^ref, {{_version, status, _reason}, headers, body}}} ->
        if byte_size(body) > max,
          do: {:error, :too_large},
          else: {:ok, %{status: status, headers: strings(headers), body: body}}

      {:http, {^ref, {:error, reason}}} ->
        {:error, reason}
    after
      left(deadline) -> cancel(ref, :timeout)
    end
  end

  defp stream(ref, max, deadline, headers, chunks, size) do
    receive do
      {:http, {^ref, :stream, chunk}} ->
        size = size + byte_size(chunk)

        if size > max,
          do: cancel(ref, :too_large),
          else: stream(ref, max, deadline, headers, [chunk | chunks], size)

      {:http, {^ref, :stream_end, _trailers}} ->
        body = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        {:ok, %{status: 200, headers: headers, body: body}}

      {:http, {^ref, {:error, reason}}} ->
        {:error, reason}
    after
      left(deadline) -> cancel(ref, :timeout)
    end
  end

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp cancel(ref, reason) do
    :ok = :httpc.cancel_request(ref)
    flush(ref)
    {:error, reason}
  end

  # What the canceled request had already sent, dropped from the caller's mailbox.
  defp flush(ref) do
    receive do
      {:http, {^ref, _message}} -> flush(ref)
      {:http, {^ref, _message, _more}} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp strings(headers),
    do: for({name, value} <- headers, do: {to_string(name), to_string(value)})
end
