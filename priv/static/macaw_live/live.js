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

// A live table's range (spec/05 §10): macaw's table draws a range of its rows in :live,
// the rows not drawn counted by an empty <tbody class="mw-gap" data-mw-gap="N"> before
// and after them, with no inline style. The surface sizes each gap to N rows through the
// CSSOM, so the scrollbar spans every row, and moves the range with the table's own range
// event once the visible rows leave the inner half of the rows drawn.
const GAP = "tbody.mw-gap[data-mw-gap]";
const RANGE = "range";
const SETTLE_MS = 100;

// The rows a gap stands for.
function gapRows(gap) {
  const n = parseInt(gap.getAttribute("data-mw-gap"), 10);
  return Number.isInteger(n) && n > 0 ? n : 0;
}

// The live tables of a surface: each table with its two gaps, the rows' <tbody> between
// them, and its cell's instance.
function liveTables(root) {
  const found = [];
  for (const table of root.querySelectorAll("table")) {
    const gaps = table.querySelectorAll(GAP);
    const cell = table.closest(".mw-cell[id]");
    if (gaps.length !== 2 || cell === null) continue;
    found.push({ before: gaps[0], rows: gaps[0].nextElementSibling, after: gaps[1], instance: cell.id });
  }
  return found;
}

// A row's height: the first drawn row's, else 2rem.
function rowHeight(live) {
  const tr = live.rows === null ? null : live.rows.querySelector("tr");
  const h = tr === null ? 0 : tr.offsetHeight;
  return h > 0 ? h : 2 * (rootFont() || 16);
}

// Each gap sized to its rows. A row group of no rows has no height of its own, so the gap
// is a block, which the table wraps in an anonymous row of its own.
function sizeGaps(live, height) {
  for (const gap of [live.before, live.after]) {
    const px = `${gapRows(gap) * height}px`;
    if (gap.style.height === px) continue;
    gap.style.display = "block";
    gap.style.height = px;
  }
}

// The first row at the top of the viewport, `offset` the pixels of rows above it.
function firstVisible(offset, height, total) {
  return Math.min(Math.max(0, Math.floor(offset / height)), Math.max(0, total - 1));
}

// Whether the visible rows have left the inner half of the rows drawn, toward rows not drawn.
function leftInner(first, visible, from, count, total) {
  const quarter = Math.floor(count / 4);
  return (from > 0 && first < from + quarter) || (from + count < total && first + visible > from + count - quarter);
}

// The viewport a table scrolls in: its nearest ancestor that scrolls, else the page's.
function viewport(el) {
  for (let p = el.parentElement; p !== null; p = p.parentElement) {
    const y = window.getComputedStyle(p).overflowY;
    if ((y === "auto" || y === "scroll") && p.scrollHeight > p.clientHeight) {
      return { top: p.getBoundingClientRect().top, height: p.clientHeight };
    }
  }
  return { top: 0, height: window.innerHeight };
}

// The binary stream (spec/05 §9): a contained value's drawing segments, their bytes carried
// by binary frames on the page's channel or as base64 in markup, and their keys and tokens
// always in markup. A drawing is handed to its component's hook, as macaw:stream on the
// instance's element, only once every segment its markup names has its bytes; a drawing
// superseded before that is never handed over; a segment whose frame hasn't come is asked
// for again by key, through mw-request, under the runtime's own name.
const STREAM_EVENT = "macaw:stream";
const FRAME_EVENT = "s";
const SEGMENTS = "mw:segments";
const ASK_MS = 250;

// The page's channel by topic, joined once however many surfaces name it, and the hooks
// holding it.
const channels = new Map();
// Per instance: each key's bytes by token, {seq, bytes}, the token last handed over, the
// token last asked about, and the timer of an ask waiting.
const held = new Map();

function heldFor(instance) {
  let h = held.get(instance);
  if (h === undefined) {
    h = { keys: new Map(), drawn: null, asked: null, timer: null };
    held.set(instance, h);
  }
  return h;
}

// A frame read from its ArrayBuffer (spec/05 §9.2): the instance, token and key, each a
// length byte and UTF-8, then the sequence and the length, unsigned 32-bit big-endian,
// then the raw bytes. A frame of any other shape is null, and dropped.
const utf8 = typeof TextDecoder === "function" ? new TextDecoder() : null;

function readFrame(buffer) {
  if (!(buffer instanceof ArrayBuffer) || utf8 === null) return null;
  const view = new DataView(buffer);
  let at = 0;
  const text = () => {
    if (at + 1 > view.byteLength) return null;
    const n = view.getUint8(at);
    if (n === 0 || at + 1 + n > view.byteLength) return null;
    const s = utf8.decode(new Uint8Array(buffer, at + 1, n));
    at += 1 + n;
    return s;
  };
  const instance = text();
  const token = text();
  const key = text();
  if (instance === null || token === null || key === null || at + 8 > view.byteLength) return null;
  const seq = view.getUint32(at);
  const length = view.getUint32(at + 4);
  at += 8;
  if (at + length !== view.byteLength) return null;
  return { instance, token, key, seq, bytes: new Uint8Array(buffer, at, length) };
}

// A frame arrived: kept under its key and token unless a later frame of that key is
// already held, then its instance settled.
function frameArrived(payload) {
  const frame = readFrame(payload);
  if (frame === null) return;
  const h = heldFor(frame.instance);
  let tokens = h.keys.get(frame.key);
  if (tokens === undefined) {
    tokens = new Map();
    h.keys.set(frame.key, tokens);
  }
  for (const kept of tokens.values()) if (kept.seq > frame.seq) return;
  tokens.set(frame.token, { seq: frame.seq, bytes: frame.bytes });
  for (const hook of surfaces) {
    for (const el of streamsIn(hook.el)) {
      if (el.getAttribute("data-mw-stream") === frame.instance) settle(hook, el);
    }
  }
}

function streamsIn(root) {
  return root.querySelectorAll("[data-mw-stream]");
}

// A segment's base64, as markup carries it.
function decoded(text) {
  const raw = atob(text);
  const bytes = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
  return bytes;
}

// One stream element settled: its token handed over once every entry's bytes are held,
// an entry's from its data-c or else from the frame of its key and token; a token handed
// over before is not handed over again; bytes of a key under a token its entry no longer
// names, and no newer, are dropped; a token missing bytes is asked about once, after
// ASK_MS, for the keys still missing then.
function settle(hook, el) {
  const instance = el.getAttribute("data-mw-stream");
  const token = el.getAttribute("data-mw-token");
  if (instance === null || token === null) return;
  const h = heldFor(instance);
  const segments = [];
  const missing = [];
  for (const entry of el.querySelectorAll("i[data-k]")) {
    const key = entry.getAttribute("data-k");
    const t = entry.getAttribute("data-t");
    const c = entry.getAttribute("data-c");
    let tokens = h.keys.get(key);
    if (tokens === undefined) {
      tokens = new Map();
      h.keys.set(key, tokens);
    }
    if (c !== null && !tokens.has(t)) tokens.set(t, { seq: -1, bytes: decoded(c) });
    const kept = tokens.get(t);
    const floor = kept === undefined ? -1 : kept.seq;
    for (const [other, k] of tokens) if (other !== t && k.seq <= floor) tokens.delete(other);
    if (kept === undefined) missing.push(key);
    else segments.push({ key, bytes: kept.bytes });
  }
  if (missing.length > 0) {
    ask(hook, el, instance, token);
    return;
  }
  if (h.drawn === token) return;
  h.drawn = token;
  let length = 0;
  for (const s of segments) length += s.bytes.length;
  const bytes = new Uint8Array(length);
  let at = 0;
  for (const s of segments) {
    bytes.set(s.bytes, at);
    at += s.bytes.length;
  }
  const target = instanceElement(hook.el, instance);
  if (target === null) return;
  target.dispatchEvent(new CustomEvent(STREAM_EVENT, { detail: { instance, token, segments, bytes } }));
}

// The keys of `token` still missing after ASK_MS, asked for once by key (spec/05 §9.4).
function ask(hook, el, instance, token) {
  const h = heldFor(instance);
  if (h.asked === token) return;
  h.asked = token;
  if (h.timer !== null) clearTimeout(h.timer);
  h.timer = setTimeout(() => {
    h.timer = null;
    if (el.getAttribute("data-mw-token") !== token) return;
    const keys = [];
    for (const entry of el.querySelectorAll("i[data-k]")) {
      const tokens = h.keys.get(entry.getAttribute("data-k"));
      if (tokens === undefined || !tokens.has(entry.getAttribute("data-t"))) keys.push(entry.getAttribute("data-k"));
    }
    if (keys.length > 0) hook.pushEvent(names.request, { instance, name: SEGMENTS, payload: { token, keys } });
  }, ASK_MS);
}

// The page's channel joined once, by the first surface naming it: its topic and token from
// the wrapper, joined on the LiveSocket's own socket. A refused or failed join is left,
// and the page stays base64; the server never counts on it.
function joinStream(hook) {
  const topic = hook.el.getAttribute("data-mw-channel");
  const token = hook.el.getAttribute("data-mw-channel-token");
  const live = hook.liveSocket;
  if (!topic || !token || !live || typeof live.getSocket !== "function") return;
  let joined = channels.get(topic);
  if (joined === undefined) {
    const channel = live.getSocket().channel(topic, { token });
    channel.on(FRAME_EVENT, frameArrived);
    channel.join().receive("error", () => channel.leave());
    joined = { channel, hooks: new Set() };
    channels.set(topic, joined);
  }
  joined.hooks.add(hook);
  hook.streamTopic = topic;
}

function leaveStream(hook) {
  const joined = channels.get(hook.streamTopic);
  if (joined === undefined) return;
  joined.hooks.delete(hook);
  if (joined.hooks.size > 0) return;
  joined.channel.leave();
  channels.delete(hook.streamTopic);
}

// A patch to a stream element settles it: what changed is read from the DOM, never from
// the patch.
function watchStreams(hook) {
  if (typeof MutationObserver !== "function") return null;
  const observer = new MutationObserver((records) => {
    const touched = new Set();
    for (const record of records) {
      const node = record.target.nodeType === 1 ? record.target : record.target.parentElement;
      const el = node === null ? null : node.closest("[data-mw-stream]");
      if (el !== null) touched.add(el);
    }
    for (const el of touched) settle(hook, el);
  });
  observer.observe(hook.el, { subtree: true, childList: true, attributes: true, attributeFilter: ["data-mw-token", "data-t", "data-c", "data-k"] });
  return observer;
}

// The hook on each mounted surface's wrapper (spec/01 §3.1): it measures the surface's
// cells (spec/05 §7), takes the server's announcements and focus moves (§4, §5), and
// receives the page's binary stream (§9).
const MacawSurface = {
  mounted() {
    surfaces.push(this);
    joinStream(this);
    this.streams = watchStreams(this);
    // After this patch's hooks have mounted, so a component's hook hears its first drawing.
    Promise.resolve().then(() => {
      for (const el of streamsIn(this.el)) settle(this, el);
    });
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

    // A live table's range (spec/05 §10): every scroll on the page, read once a frame and
    // once more when it settles.
    this.asked = new Map();
    this.frame = null;
    this.settle = null;
    this.onScroll = () => this.scrolled();
    document.addEventListener("scroll", this.onScroll, { capture: true, passive: true });
    this.ranged();
  },

  // A patch may add cells: each new one is observed. A moved range is sized again in the
  // patch's own frame, so the rows on screen stay put.
  updated() {
    this.observe();
    this.ranged();
  },

  scrolled() {
    if (this.frame === null) {
      this.frame = requestAnimationFrame(() => {
        this.frame = null;
        this.ranged();
      });
    }
    if (this.settle !== null) clearTimeout(this.settle);
    this.settle = setTimeout(() => {
      this.settle = null;
      this.ranged();
    }, SETTLE_MS);
  },

  // Each live table's gaps sized, and its range moved where the visible rows have left the
  // drawn rows' inner half: the table's range event, value {first}, once per first asked.
  ranged() {
    for (const live of liveTables(this.el)) {
      const height = rowHeight(live);
      sizeGaps(live, height);
      const from = gapRows(live.before);
      const count = live.rows === null ? 0 : live.rows.children.length;
      const total = from + count + gapRows(live.after);
      const view = viewport(live.before);
      const first = firstVisible(view.top - live.before.getBoundingClientRect().top, height, total);
      const visible = Math.ceil(view.height / height);
      if (!leftInner(first, visible, from, count, total) || this.asked.get(live.instance) === first) continue;
      this.asked.set(live.instance, first);
      const mw = JSON.stringify({ instance: live.instance, name: RANGE, value: { first } });
      this.pushEvent(names.event, { mw });
    }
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
    document.removeEventListener("scroll", this.onScroll, { capture: true });
    if (this.frame !== null) cancelAnimationFrame(this.frame);
    if (this.settle !== null) clearTimeout(this.settle);
    if (this.streams !== null) this.streams.disconnect();
    leaveStream(this);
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
