// Render a built bearings board's shipped inline script under a minimal DOM
// shim and print what the renderer actually produced, so board behavior is
// asserted through the real template rather than by reading its source.
//
// Usage: node board-render-harness.mjs <built-board.html>
// Prints one JSON document:
//   { stats:[{n,label}], captains_call:[text],
//     underway:[{title,sub,badges,lines}], landed:[{title,sub,pr}],
//     charted:[{title,sub,badges,pickable}], empty, more, queued, error }
// Usage with a choice label: node board-render-harness.mjs <board> <label>
// picks that option on the first card and queues the answer.
import { readFileSync } from "node:fs";

const html = readFileSync(process.argv[2], "utf8");

class Node {
  constructor(tag) {
    this.tagName = tag;
    this.className = "";
    this.children = [];
    this.attributes = {};
    this._text = "";
    this.hidden = false;
    this.disabled = false;
    this.innerHTML = "";
    this.parentNode = null;
    this.type = "";
    this.value = "";
    this.checked = false;
    this.listeners = {};
    this.classList = {
      add: (c) => { this.className = (this.className + " " + c).trim(); },
      remove: (c) => { this.className = this.className.split(/\s+/).filter((x) => x !== c).join(" "); },
      contains: (c) => this.className.split(/\s+/).includes(c),
      toggle: (c, force) => {
        const classes = new Set(this.className.split(/\s+/).filter(Boolean));
        const enabled = force ?? !classes.has(c);
        if (enabled) classes.add(c); else classes.delete(c);
        this.className = [...classes].join(" ");
        return enabled;
      },
    };
  }
  get textContent() {
    return this.children.length
      ? this.children.map((c) => c.textContent).join("")
      : this._text;
  }
  set textContent(v) { this._text = String(v); this.children = []; }
  appendChild(n) { n.parentNode = this; this.children.push(n); return n; }
  setAttribute(k, v) { this.attributes[k] = v; }
  addEventListener(type, callback) { this.listeners[type] = callback; }
  querySelectorAll(sel) {
    const want = sel.replace(/^\./, "").replace(/:checked$/, "");
    const checkedOnly = sel.endsWith(":checked");
    const out = [];
    const walk = (n) => {
      for (const c of n.children) {
        if (c.className.split(/\s+/).includes(want) && (!checkedOnly || c.checked)) out.push(c);
        walk(c);
      }
    };
    walk(this);
    return out;
  }
}

const byId = new Map();
const dataNode = new Node("script");
dataNode.textContent = html
  .split('<script id="bearings-data" type="application/json">')[1]
  .split("</script>")[0];
byId.set("bearings-data", dataNode);
// Render at capture time so checks for elapsed time and overdue promises are reproducible.
const capturedAt = JSON.parse(dataNode.textContent).inflight?.generated;
if (capturedAt) Date.now = () => Date.parse(capturedAt);

globalThis.document = {
  createElement: (tag) => new Node(tag),
  // Lazily mint any element the page asks for: the shim tracks whatever ids
  // the shipped template actually uses instead of pinning a fixed list.
  getElementById: (id) => {
    if (!byId.has(id)) {
      const n = new Node("div");
      new Node("div").appendChild(n);
      byId.set(id, n);
    }
    return byId.get(id);
  },
  querySelector: (sel) => {
    const id = "sel:" + sel;
    if (!byId.has(id)) byId.set(id, new Node("div"));
    return byId.get(id);
  },
};
const queued = [];
globalThis.window = { lavish: { queuePrompt: (prompt, {tag, text, data}) => queued.push({prompt, tag, text, data}) } };
globalThis.TextEncoder = TextEncoder;

const script = html.slice(html.indexOf("<script>") + "<script>".length, html.lastIndexOf("</script>"));
new Function(script)();

const hasClass = (n, c) => n.className.split(/\s+/).includes(c);
const find = (n, pred) => {
  for (const c of n.children) {
    if (pred(c)) return c;
    const hit = find(c, pred);
    if (hit) return hit;
  }
  return null;
};
const all = (n, pred, out = []) => {
  for (const c of n.children) {
    if (pred(c)) out.push(c);
    else all(c, pred, out);
  }
  return out;
};

const deck = byId.get("bb-call") || new Node("div");
const cardsOf = () => deck.children.filter((n) => hasClass(n, "bb-decision"));
if (process.argv[3]) {
  const card = cardsOf().find((c) => !c.hidden);
  if (!card) throw new Error("No open card to answer");
  const option = all(card, (n) => hasClass(n, "bb-opt"))
    .find((n) => find(n, (c) => hasClass(c, "bb-opt__label"))?.textContent === process.argv[3]);
  if (!option) throw new Error("Missing card choice: " + process.argv[3]);
  option.children.find((c) => c.tagName === "input").checked = true;
  find(card, (n) => n.tagName === "form").listeners.submit({ preventDefault() {} });
}

const badgesOf = (row) =>
  row.children
    .filter((c) => c.className.includes("fm-badge"))
    .map((c) => ({ tone: c.className.replace(/.*fm-badge--/, "").trim(), text: c.textContent }));

const strip = byId.get("bb-stats") || new Node("div");
const stats = strip.children.map((t) => ({
  n: Number(t.children.find((c) => c.className.includes("bb-stat__num"))?.textContent),
  label: t.children.find((c) => c.className.includes("bb-stat__label"))?.textContent,
}));

// Rows may sit inside an "N more" fold or open to recorded lines.
const rowsOf = (container) =>
  all(container, (n) => hasClass(n, "bb-row") && n.children.some((c) => hasClass(c, "bb-row__main")))
    .map((row) => {
      const main = row.children.find((c) => hasClass(c, "bb-row__main"));
      const box = row.parentNode && hasClass(row.parentNode, "bb-rowd") ? row.parentNode : null;
      return {
        title: main.children.find((c) => hasClass(c, "bb-row__title"))?.textContent ?? "",
        sub: main.children.find((c) => c.className.includes("bb-row__sub"))?.textContent ?? "",
        badges: badgesOf(row),
        pickable: row.children.some((c) => hasClass(c, "bb-pick")),
        pr: row.children.find((c) => hasClass(c, "bb-row__pr"))?.href,
        lines: box?.children.find((c) => hasClass(c, "bb-lines"))?.textContent,
      };
    });

const ch = byId.get("bb-charted") || new Node("div");
// A fail-closed render replaces the page body instead of the board sections, so
// surface it rather than reporting an empty board as a successful render.
const errorText = [...byId.entries()]
  .filter(([k]) => k.startsWith("sel:"))
  .flatMap(([, n]) => n.children.map((c) => c.textContent))
  .join(" ");

process.stdout.write(
  JSON.stringify({
    stats,
    captains_call: cardsOf().map((n) => n.textContent),
    underway: rowsOf(byId.get("bb-underway") || new Node("div")),
    landed: rowsOf(byId.get("bb-landed") || new Node("div")),
    charted: rowsOf(ch),
    empty: all(ch, (c) => hasClass(c, "bb-empty")).map((c) => c.textContent),
    more: all(ch, (c) => hasClass(c, "bb-morechip")).map((c) => c.textContent),
    queued,
    error: errorText,
  }) + "\n");
