defmodule Macaw.Live.ShortcutsTest do
  # The page-shortcut registry and its dialog (spec/05 §6), and the live module's key
  # dispatch read as text (spec/05 §1's gap).
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Macaw.Live.Test.Host

  alias Macaw.Live.Shortcuts
  alias Macaw.Live.Test.{JsText, Total}

  setup :start_live

  # live-client-shortcuts-rule
  @tag verifies: ["spec/05-client.md#live-client-shortcuts-rule"]
  test "build/1 lists every mounted cell's shortcuts and refuses two on one key across two surfaces naming both; the dialog lists each active shortcut with its key and description; the viewer's preference turns a single-character shortcut off and remaps another, and a remap onto a used key is refused; a key in an input is not taken; a match dispatches macaw:shortcut on the instance's element",
       context do
    shortcuts(context)
  end

  defp shortcuts(context) do
    # Two surfaces' cells: every declared shortcut and the help entry, by id.
    {:ok, view, _html} = visit(context, [{:hooked, []}, {{:keys_apart, "k"}, []}])
    registry = page(view).shortcuts.registry

    assert Enum.map(registry.entries, &{&1.id, &1.key}) == [
             {"hooked-cards.next", "n"},
             {"k-keys.down", "j"},
             {"k-keys.first", "Home"},
             {"k-keys.jump", "m"},
             {"mw-live.help", "?"}
           ]

    assert Shortcuts.help() == Enum.find(registry.entries, &(&1.id == "mw-live.help"))

    # Two shortcuts on one key across two surfaces refuse the second mount, naming both.
    {:ok, clash, _html} = visit(context, [{:hooked, []}, {{:keys, "k"}, []}])

    assert ask(clash, & &1.assigns.faults) == [
             {[:shortcuts, "n"], {:duplicate_shortcut, "n", ["hooked-cards.next", "k-keys.jump"]}}
           ]

    assert ask(clash, & &1.assigns.names) == ["hooked"]
    refute Map.has_key?(page(clash).surfaces, "k")

    assert Shortcuts.build([{"a", [%{key: "?", action: "x", description: "X"}]}]) ==
             {:error, [{[:shortcuts, "?"], {:duplicate_shortcut, "?", ["a.x", "mw-live.help"]}}]}

    for bad <- [nil, "x", [:a], [{"a", [%{key: "n"}]}]],
        do:
          assert(
            Total.assert_total(&Shortcuts.build/1, [bad]) ==
              {:error, [{[:shortcuts], {:type, :list}}]}
          )

    # The dialog: each active shortcut, its key and description, as data attributes, no JSON.
    html = render(view)
    assert html =~ ~s(<dialog id="mw-shortcuts" aria-labelledby="mw-shortcuts-title">)
    assert html =~ ~s(<h2 id="mw-shortcuts-title">Keyboard shortcuts</h2>)

    for entry <- registry.entries do
      assert html =~
               ~s(data-mw-shortcut="#{entry.id}" data-mw-key="#{Phoenix.HTML.html_escape(entry.key) |> Phoenix.HTML.safe_to_string()}" data-mw-for="#{entry.instance}" data-mw-action="#{entry.action}")

      assert html =~ "<dd>#{entry.description}"
    end

    assert html =~ "<kbd>n</kbd>"
    dialog = html |> String.split(~s(<dialog id="mw-shortcuts")) |> List.last()
    refute dialog =~ ~r/\{&quot;|application\/json|<script/

    # The viewer's preference: one single-character shortcut off, another remapped; a remap
    # onto a key in use is refused, the preference unchanged; a named key isn't the viewer's.
    {:ok, pref} = Shortcuts.change(registry, %{}, "k-keys.down", nil)
    {:ok, pref} = Shortcuts.change(registry, pref, "hooked-cards.next", "x")
    assert pref == %{"k-keys.down" => nil, "hooked-cards.next" => "x"}

    assert Shortcuts.change(registry, pref, "k-keys.jump", "x") ==
             {:error, [{[:shortcuts, "k-keys.jump"], {:key_in_use, "x", "hooked-cards.next"}}]}

    assert Shortcuts.change(registry, pref, "k-keys.first", "f") ==
             {:error, [{[:shortcuts, "k-keys.first"], :not_single_character}]}

    assert Shortcuts.change(registry, pref, "nope", "f") ==
             {:error, [{[:shortcuts, "nope"], :unknown}]}

    for bad <- ["", "ab", " ", 7],
        do:
          assert(
            Shortcuts.change(registry, pref, "k-keys.jump", bad) ==
              {:error, [{[:shortcuts, "k-keys.jump"], {:type, :key}}]}
          )

    # The help entry is the viewer's like any: it can be turned off.
    assert {:ok, %{"mw-live.help" => nil}} = Shortcuts.change(registry, %{}, "mw-live.help", nil)

    active = Shortcuts.active(registry, pref)

    assert Enum.map(active, &{&1.id, &1.key}) == [
             {"hooked-cards.next", "x"},
             {"k-keys.first", "Home"},
             {"k-keys.jump", "m"},
             {"mw-live.help", "?"}
           ]

    assert Enum.map(Shortcuts.off(registry, pref), & &1.id) == ["k-keys.down"]

    applied =
      render_component(&Macaw.Live.shortcuts/1,
        macaw: %Macaw.Live.Mounted{
          shortcuts: Macaw.Live.listed(%{registry: registry, preference: pref})
        }
      )

    assert applied =~ ~s(data-mw-shortcut="hooked-cards.next" data-mw-key="x")

    assert applied =~
             ~s(<div data-mw-shortcut="k-keys.down" data-mw-for="k-keys" data-mw-action="down"><dt>off</dt>)

    refute applied =~ ~s(data-mw-key="j")
    # A control per single-character entry to turn it off and one to remap it, each
    # sending mw-shortcut; none for a named key.
    assert applied =~ ~r/phx-submit="mw-shortcut" phx-value-id="hooked-cards.next"/
    refute applied =~ ~s(phx-value-id="k-keys.first")
    assert applied =~ "Turn off x"

    # The live module: a key typed in an editable field, or with a modifier other than
    # Shift, is not taken; a match is dispatched as macaw:shortcut, {action}, bubbling on
    # the instance's element, its default prevented, and ? opens the dialog.
    live = JsText.code(JsText.live())
    assert "watchShortcuts" in JsText.top_calls(live)
    assert live =~ ~s|document.addEventListener("keydown", pressed);|
    assert live =~ ~s|target.closest("input, textarea, select, [contenteditable]") !== null|
    assert live =~ "if (target.isContentEditable) return true;"

    assert live =~
             ~s{if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey) return;}

    assert live =~
             ~r/if \(editable\(event\.target\)\) return;\s*const entry = entryFor\(event\.key\);\s*if \(entry === null\) return;\s*event\.preventDefault\(\);/

    assert live =~ ~s|dialog.querySelectorAll("[data-mw-shortcut][data-mw-key]")|
    assert live =~ ~s|const SHORTCUT_EVENT = "macaw:shortcut";|

    assert live =~
             ~s|el.dispatchEvent(new CustomEvent(SHORTCUT_EVENT, { detail: { action }, bubbles: true }));|

    assert live =~ ~s|const el = instanceElement(document, entry.getAttribute("data-mw-for"));|
    assert live =~ "if (!dialog.open) dialog.showModal();"
    refute live =~ "JSON.parse"
  end
end
