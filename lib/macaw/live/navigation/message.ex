defmodule Macaw.Live.Navigation.Message do
  @moduledoc """
  The default navigation behavior (spec/01 §9): each step sent to the page process as
  `{:macaw_live, :navigate, target, params}`, which the runtime's `:handle_info` hook passes
  on to the host's own `handle_info/2`. Sent after the event's renders, it reaches the host
  after them. Its argument is unused.
  """

  @behaviour Macaw.Live.Navigation

  @impl true
  def navigate(_arg, socket, target, params) do
    send(self(), {:macaw_live, :navigate, target, params})
    {:ok, socket}
  end
end
