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
watchShortcuts();

// The element of a mounted instance: the nearest to its component's root, the one
// carrying its data-mw-instance, else its cell's wrapper, whose id is the instance.
function instanceElement(root, instance) {
  for (const el of root.querySelectorAll("[data-mw-instance]")) {
    if (el.getAttribute("data-mw-instance") === instance) return el;
  }
  const cell = document.getElementById(instance);
  return cell !== null && (root === document || root.contains(cell)) ? cell : null;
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

// Measured sizes (spec/05 §7): a size pushed once it has held this long (visualize's
// BoardHook debounce), and a component hook's own report of its instance's size.
const HOLD_MS = 150;
const SIZE_EVENT = "macaw:size";

// The root font size in CSS pixels, or null when the page doesn't say.
function rootFont() {
  const px = parseFloat(window.getComputedStyle(document.documentElement).fontSize);
  return Number.isFinite(px) && px > 0 ? px : null;
}

// Whether two entries, [width, height] or [width, height, ratio], differ by at least a
// pixel or in their ratio.
function moved(last, entry) {
  if (last === undefined) return true;
  return Math.abs(last[0] - entry[0]) >= 1 || Math.abs(last[1] - entry[1]) >= 1 || last[2] !== entry[2];
}

// The hook on each mounted surface's wrapper (spec/01 §3.1): it measures the surface's
// cells (spec/05 §7) and takes the server's announcements and focus moves (§4, §5).
const MacawSurface = {
  mounted() {
    surfaces.push(this);
    this.handleEvent(names.announce, (pushed) => announced(this, pushed));
    this.handleEvent(names.focus, (pushed) => focused(this, pushed));

    // Every cell of the surface, each .mw-cell child with an id, measured by one
    // ResizeObserver; an instance a component's hook reports for is measured by that hook.
    this.sent = new Map();
    this.pending = new Map();
    this.reported = new Set();
    this.watched = new Set();
    this.font = null;
    this.timer = null;
    this.observer = typeof ResizeObserver === "function" ? new ResizeObserver((entries) => this.observed(entries)) : null;
    this.onSize = (event) => this.report(event);
    this.el.addEventListener(SIZE_EVENT, this.onSize);
    this.observe();
  },

  // A patch may add cells: each new one is observed.
  updated() {
    this.observe();
  },

  observe() {
    if (this.observer === null) return;
    for (const cell of this.el.querySelectorAll(".mw-cell[id]")) {
      if (this.watched.has(cell) || this.reported.has(cell.id)) continue;
      this.observer.observe(cell);
      this.watched.add(cell);
    }
  },

  observed(entries) {
    for (const entry of entries) {
      const instance = entry.target.id;
      if (this.reported.has(instance)) continue;
      const box = entry.contentRect;
      this.pending.set(instance, [Math.round(box.width), Math.round(box.height)]);
    }
    this.hold();
  },

  // A component hook's macaw:size, {width, height, ratio}, for the instance of the nearest
  // data-mw-instance: sent in the next mw-size, the ratio as the entry's fourth element,
  // and from then on that cell's container is no longer measured here.
  report(event) {
    const detail = event.detail;
    const holder = event.target && event.target.closest ? event.target.closest("[data-mw-instance]") : null;
    if (holder === null || detail === null || typeof detail !== "object") return;
    const instance = holder.getAttribute("data-mw-instance");
    if (!this.reported.has(instance)) {
      this.reported.add(instance);
      for (const cell of this.watched) {
        if (cell.id !== instance) continue;
        if (this.observer !== null) this.observer.unobserve(cell);
        this.watched.delete(cell);
      }
    }
    const entry = [detail.width, detail.height];
    if (typeof detail.ratio === "number") entry.push(detail.ratio);
    this.pending.set(instance, entry);
    this.hold();
  },

  hold() {
    if (this.timer !== null) clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      this.timer = null;
      this.push();
    }, HOLD_MS);
  },

  // The sizes that moved by at least a pixel, and the root font size, as one mw-size.
  push() {
    const sizes = [];
    for (const [instance, entry] of this.pending) {
      if (!(entry[0] >= 1 && entry[1] >= 1) || !moved(this.sent.get(instance), entry)) continue;
      this.sent.set(instance, entry);
      sizes.push([instance, ...entry]);
    }
    this.pending.clear();
    const font = rootFont();
    if (sizes.length === 0 && font === this.font) return;
    this.font = font;
    this.pushEvent(names.size, { font, sizes });
  },

  destroyed() {
    const at = surfaces.indexOf(this);
    if (at >= 0) surfaces.splice(at, 1);
    this.el.removeEventListener(SIZE_EVENT, this.onSize);
    if (this.observer !== null) this.observer.disconnect();
    if (this.timer !== null) clearTimeout(this.timer);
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

// The page-shortcut registry (spec/05 §6): the dialog the host places lists every active
// shortcut as data attributes, which this module reads on each key press; it holds no JSON.
const DIALOG_ID = "mw-shortcuts";
const SHORTCUT_EVENT = "macaw:shortcut";
const HELP = "mw-live.help";

// A key typed into an editable field is the field's, and a modifier other than Shift makes
// it another key.
function editable(target) {
  if (!target || typeof target.closest !== "function") return false;
  if (target.isContentEditable) return true;
  return target.closest("input, textarea, select, [contenteditable]") !== null;
}

function entryFor(key) {
  const dialog = document.getElementById(DIALOG_ID);
  if (dialog === null) return null;
  for (const el of dialog.querySelectorAll("[data-mw-shortcut][data-mw-key]")) {
    if (el.getAttribute("data-mw-key") === key) return el;
  }
  return null;
}

// A match is the help dialog opened, or macaw:shortcut, {action}, dispatched bubbling on
// the instance's element, where the component's hook handles it; the key's default is
// prevented either way.
function pressed(event) {
  if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey) return;
  if (editable(event.target)) return;
  const entry = entryFor(event.key);
  if (entry === null) return;
  event.preventDefault();
  if (entry.getAttribute("data-mw-shortcut") === HELP) {
    const dialog = document.getElementById(DIALOG_ID);
    if (!dialog.open) dialog.showModal();
    return;
  }
  const el = instanceElement(document, entry.getAttribute("data-mw-for"));
  if (el === null) return;
  const action = entry.getAttribute("data-mw-action");
  el.dispatchEvent(new CustomEvent(SHORTCUT_EVENT, { detail: { action }, bubbles: true }));
}

function watchShortcuts() {
  document.addEventListener("keydown", pressed);
}
