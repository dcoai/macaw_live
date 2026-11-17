defmodule Macaw.Live.Test.Endpoint do
  @moduledoc false
  # The endpoint Phoenix.LiveViewTest drives the host LiveView through, copied from macaw's
  # test endpoint. It is started once, in test_helper.exs, with every setting given to
  # start_link/1: nothing is written to the application environment. A named process whose
  # config Phoenix keeps in :persistent_term, read-only after it starts: shared
  # infrastructure, like a compiled module, not shared mutable state.
  use Phoenix.Endpoint, otp_app: :macaw_live

  socket("/live", Macaw.Live.Test.Socket)

  plug(Plug.Parsers, parsers: [:urlencoded], pass: ["*/*"])
  plug(Plug.Session, store: :cookie, key: "_macaw_live", signing_salt: "macaw-live-session")
  plug(Macaw.Live.Test.Router)

  @doc false
  def settings do
    [
      secret_key_base: String.duplicate("macaw-live-test-endpoint-", 4),
      live_view: [signing_salt: "macaw-live-lv"],
      server: false,
      pubsub_server: Macaw.Live.Test.PubSub,
      render_errors: [formats: [html: Macaw.Live.Test.ErrorHTML], layout: false]
    ]
  end
end
