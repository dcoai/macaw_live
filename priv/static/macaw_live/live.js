// macaw_live's live module (spec/05 §1): the MacawSurface hook, the DOM callbacks a host
// passes to its LiveSocket, and the page's client bus and announcer, provided at load. One
// ES module from 'self', served at /macaw_live/live.js, with no build step and no
// third-party code. It imports only macaw_component's client module, so the bus's and
// the announcer's rules are that module's, and this module is their first caller.
//
// A host imports it through the generated hooks module (spec/05 §2) and changes nothing
// else:
//
//     import { hooks as macaw, dom } from "/macaw/hooks.js";
//     const liveSocket = new LiveSocket("/live", Socket, { hooks: { ...macaw, ...myHooks }, dom, params });

import { announce, bus, findAnnouncer } from "/macaw_component/client.js";

// The runtime's event names (spec/05 §7): what the client sends, then what the server pushes.
export const names = Object.freeze({
  event: "mw-event",
  size: "mw-size",
  shortcut: "mw-shortcut",
  request: "mw-request",
  announce: "mw:announce",
  focus: "mw:focus",
  answer: "mw:answer"
});

// The runtime's own announcing element (spec/05 §1, §4): the runtime's announcements are
// dispatched on it, so they pass the same declared-name check as a component's.
const LIVE_ID = "mw-live";
const LIVE_ANNOUNCES = '["page","error"]';

function liveElement() {
  const found = document.getElementById(LIVE_ID);
  if (found !== null) return found;
  const el = document.createElement("div");
  el.id = LIVE_ID;
  el.hidden = true;
  el.setAttribute("data-mw-announces", LIVE_ANNOUNCES);
  document.body.append(el);
  return el;
}

// At load, before any hook mounts (spec/05 §1): the bus (window.MacawBus), the announcer's
// two regions at the end of the body with this module's one queue, and the runtime's
// announcing element. Each is found when already there, never made twice.
bus();
findAnnouncer();
liveElement();
watchNavigation();

// The element of a mounted instance: the nearest to its component's root, the one
// carrying its data-mw-instance, else its cell's wrapper, whose id is the instance.
function instanceElement(root, instance) {
  for (const el of root.querySelectorAll("[data-mw-instance]")) {
    if (el.getAttribute("data-mw-instance") === instance) return el;
  }
  const cell = document.getElementById(instance);
  return cell !== null && root.contains(cell) ? cell : null;
}

// The mounted surfaces' hooks, in the order they mounted. LiveView hands a pushed event to
// every hook handling it, so a push about one instance is taken by the surface holding
// it, and a push about the page (the runtime's own element, a focus move) by the first.
const surfaces = [];

function first(hook) {
  return surfaces[0] === hook;
}

// A server announcement (spec/05 §4), dispatched as the announce event on the instance's
// element, so the client module checks the declaration again at the nearest
// data-mw-announces and queues it.
function announced(hook, pushed) {
  if (pushed === null || typeof pushed !== "object" || typeof pushed.instance !== "string") return;
  const request = { name: pushed.name, text: pushed.text, politeness: pushed.politeness };
  if (pushed.instance === LIVE_ID) {
    if (first(hook)) announce(liveElement(), request);
    return;
  }
  const el = instanceElement(hook.el, pushed.instance);
  if (el !== null) announce(el, request);
}

// A server focus move (spec/05 §5): the element of the id, when there is one.
function focused(hook, pushed) {
  if (!first(hook) || pushed === null || typeof pushed !== "object") return;
  const el = typeof pushed.id === "string" ? document.getElementById(pushed.id) : null;
  if (el !== null) el.focus();
}

// The hook on each mounted surface's wrapper (spec/01 §3.1): it measures the surface's
// cells (spec/05 §7) and takes the server's announcements and focus moves (§4, §5).
const MacawSurface = {
  mounted() {
    surfaces.push(this);
    this.handleEvent(names.announce, (pushed) => announced(this, pushed));
    this.handleEvent(names.focus, (pushed) => focused(this, pushed));
  },

  destroyed() {
    const at = surfaces.indexOf(this);
    if (at >= 0) surfaces.splice(at, 1);
  }
};

export const hooks = Object.freeze({ MacawSurface });

// Focus across patches (spec/05 §5): ids are stable, so LiveView patches a focused element
// in place and it keeps focus. Where a patch replaces it, focus falls to the body: the id
// recorded before the patch is focused again after it. A focus that moved elsewhere on
// purpose is never taken back.
let focusedId = null;

function onPatchStart() {
  const active = document.activeElement;
  focusedId = active && active !== document.body && active.id ? active.id : null;
}

function onPatchEnd() {
  const id = focusedId;
  focusedId = null;
  const active = document.activeElement;
  if (id === null || (active && active !== document.body)) return;
  const el = document.getElementById(id);
  if (el !== null) el.focus();
}

// The callbacks a host passes as its LiveSocket's dom: option (spec/05 §5).
export const dom = Object.freeze({ onPatchStart, onPatchEnd });

// Live navigation (spec/05 §5): when a navigation's page has loaded, focus moves to its
// <h1> (made focusable when it isn't), unless focus is inside a persistent region, where
// it stays; the page's title is announced, polite, on the runtime's own element.
const PERSISTENT = "[data-mw-persistent]";

function navigated(event) {
  const detail = event && event.detail;
  if (!detail || detail.kind !== "redirect") return;
  const active = document.activeElement;
  const kept = active && active.closest && active.closest(PERSISTENT) !== null;
  if (!kept) {
    const heading = document.querySelector("h1");
    if (heading !== null) {
      if (!heading.hasAttribute("tabindex")) heading.setAttribute("tabindex", "-1");
      heading.focus();
    }
  }
  if (document.title) announce(liveElement(), { name: "page", text: document.title, politeness: "polite" });
}

function watchNavigation() {
  window.addEventListener("phx:page-loading-stop", navigated);
}
