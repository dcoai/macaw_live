defmodule Macaw.Live.Proxy.Fetcher.Httpc.Transport.Inets do
  @moduledoc """
  The default `Macaw.Live.Proxy.Fetcher.Httpc.Transport`: OTP's `:httpc` on its default
  profile, whose cookies are disabled unless a host enables them. Its argument is unused.
  """

  @behaviour Macaw.Live.Proxy.Fetcher.Httpc.Transport

  @impl true
  def request(_arg, request, http_options, options),
    do: :httpc.request(:get, request, http_options, options)

  @impl true
  def cancel(_arg, ref), do: :httpc.cancel_request(ref)
end
