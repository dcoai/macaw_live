defmodule Macaw.Live.Page.Theme do
  @moduledoc false
  # The page's theme follows the viewer's (spec/06 §2.4, macaw spec/03 §1.7.3): macaw
  # applies the `theme` preference in render (`Macaw.Surface.theme/2`), each cell's
  # context and the surface's `mw-theme-<name>` class carrying it, and gives the theme's
  # sheet at its content address. A change of `theme` renders every cell again (a
  # preference reaches every cell's context), and here the page relinks its theme sheet,
  # registered in the asset store first, and puts the surface's chrome at its class, both
  # in `@macaw`, so the theme takes effect with no reload. Unset, both are what the mount
  # made, and `@macaw` is not assigned again. A name the registry doesn't hold falls back
  # to the default theme and no class, macaw's fault and fallback.

  alias Macaw.Live.{Assets, Page}

  @doc false
  # The surface's theme sheet and chrome after its `theme` changed: `@macaw` assigned again
  # only when either moved. A theme or a sheet refused leaves the links as they were, its
  # faults kept in the page's `themes` for `Macaw.Live.info/1`'s `theme`, as is macaw's
  # fault for a name the registry doesn't hold, whose fallback is linked.
  @spec changed(Phoenix.LiveView.Socket.t(), String.t(), DateTime.t()) ::
          Phoenix.LiveView.Socket.t()
  def changed(socket, surface, now) do
    held = Map.fetch!(Page.get(socket).surfaces, surface)
    env = Page.render_env(held.env, held.state, now)

    with {:ok, %{stylesheet: {_path, css}, faults: fell_back}} <-
           Macaw.Surface.theme(held.validated, env),
         {:ok, path} <- Assets.put_stylesheet(Keyword.fetch!(held.env, :live), css),
         {:ok, chrome} <- Macaw.Surface.chrome(held.validated, env) do
      socket |> reported(surface, fell_back) |> relinked(surface, path, chrome)
    else
      {:error, faults} -> reported(socket, surface, faults)
    end
  end

  defp relinked(socket, surface, path, chrome) do
    case socket.assigns[:macaw] do
      %Macaw.Live.Mounted{} = mounted ->
        sheets =
          for {name, sheets} <- mounted.sheets do
            if name == surface, do: {name, %{sheets | theme: path}}, else: {name, sheets}
          end

        surfaces =
          case Map.fetch(mounted.surfaces, surface) do
            {:ok, entry} -> Map.put(mounted.surfaces, surface, %{entry | chrome: chrome})
            :error -> mounted.surfaces
          end

        moved = %{mounted | sheets: sheets, surfaces: surfaces}

        if moved == mounted,
          do: socket,
          else: Phoenix.Component.assign(socket, :macaw, moved)

      nil ->
        socket
    end
  end

  # The theme's faults, kept by surface for `info/1` until a relink applies a theme whole.
  defp reported(socket, surface, faults) do
    page = Page.get(socket)

    themes =
      if faults == [],
        do: Map.delete(page.themes, surface),
        else: Map.put(page.themes, surface, faults)

    if themes == page.themes, do: socket, else: Page.put(socket, %{page | themes: themes})
  end
end
