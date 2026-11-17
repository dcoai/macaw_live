defmodule Macaw.Live.Test.Pages do
  @moduledoc false
  # The host LiveView's renders as a test reads them: the static HTML of the HTTP request,
  # byte for byte, and the surface's markup inside it with the listed additions removed
  # (spec/00 §2): LiveView's data-phx-* attributes and the runtime's wrapper.

  alias Macaw.Live.Test.Endpoint

  @doc false
  # The first render of the HTTP request, before any socket connects: its raw bytes.
  def static(session, path \\ "/host") do
    session
    |> conn()
    |> Phoenix.ConnTest.dispatch(Endpoint, :get, path)
    |> Map.fetch!(:resp_body)
  end

  @doc false
  # A conn carrying the host's session, for `Phoenix.LiveViewTest.live/2`.
  def conn(session), do: Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(session)

  @doc false
  # The markup of surface `name` in `html`, the wrapper and LiveView's attributes removed.
  def surface(html, name) do
    open = ~s(<div id="mw-live-#{name}" phx-hook="MacawSurface" data-mw-live>)
    [_before, rest] = String.split(html, open, parts: 2)
    inner = take_balanced(rest)
    Regex.replace(~r/ data-phx-[a-z-]+="[^"]*"/, inner, "")
  end

  @doc false
  # Whether `html` holds surface `name`'s wrapper as the runtime writes it.
  def wrapped?(html, name),
    do:
      html =~
        ~r/<div id="mw-live-#{name}" phx-hook="MacawSurface" data-mw-live(="")?( data-mw-channel="[^"]*" data-mw-channel-token="[^"]*")?>/

  # The text up to the `</div>` that closes the element just opened.
  defp take_balanced(rest), do: take_balanced(rest, 1, [])

  defp take_balanced("</div>" <> _rest, 1, acc),
    do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp take_balanced("</div>" <> rest, depth, acc),
    do: take_balanced(rest, depth - 1, ["</div>" | acc])

  defp take_balanced("<div" <> rest, depth, acc),
    do: take_balanced(rest, depth + 1, ["<div" | acc])

  defp take_balanced(<<c::utf8, rest::binary>>, depth, acc),
    do: take_balanced(rest, depth, [<<c::utf8>> | acc])
end
