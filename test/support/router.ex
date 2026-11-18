defmodule Macaw.Live.Test.Router do
  @moduledoc false
  # One route, the host LiveView, so a visit runs its handle_params as a routed page does.
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:fetch_session)
  end

  scope "/" do
    pipe_through(:browser)
    live("/host", Macaw.Live.Test.HostLive)
    live("/visit", Macaw.Live.Test.VisitLive)
    live("/regions", Macaw.Live.Test.RegionsLive)
    live("/page", Macaw.Live.Test.PageLive)
  end
end
