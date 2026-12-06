// node test/agent-runtime.test.mjs: the dev agent's page half
// (src/core/agent_runtime.js) on the native renderer's runtime, as
// `oriel agent` drives it with -Dnative_ui (docs/agent.md): the outline and
// its refs, the four ways to name a target, a ref that went stale, what the
// native plans (click, hover, type, press) say to the engine, filling a
// field, the page's console, and the expression `eval` runs. The engine's
// input itself (src/native_ui/gtk.zig `agentInput`) needs a display and is
// checked on one (docs/internal/contributing.md, "Testing the dev agent").
import fs from "node:fs";
import vm from "node:vm";
import assert from "node:assert/strict";
import { withEngine } from "./engine-host.mjs";

const page = `<html><head><title>Notes app</title></head><body>
<main>
  <h1>Notes</h1>
  <label for="title">Title</label>
  <input id="title" type="text" value="">
  <label><input id="urgent" type="checkbox"> Urgent</label>
  <select id="kind" aria-label="Kind"><option value="a">Alpha</option><option value="b">Beta</option></select>
  <div class="row"><button id="save">Save</button><button id="clear" disabled>Clear</button><a id="about" href="#about">About</a></div>
  <p hidden>Hidden text</p>
  <div style="display: none"><button>Nope</button></div>
  <p id="status">Idle</p>
</main>
</body></html>`;

// The page's calls to Zig: the agent's replies, by the id they carry.
const replies = new Map();
// A clock the test moves: the page's timers fire when the test waits.
let clock = 0;
const scheduled = [];
const host = {
  log: () => {},
  asset: (p) => (p === "index.html" ? page : undefined),
  invoke: (callId, cmd, json) => {
    if (cmd !== "oriel:agent:reply") return;
    const r = JSON.parse(json);
    replies.set(r.id, r);
    ctx.__oriel.resolve(callId, true, "null");
  },
  now: () => clock,
  timer: (id, ms) => scheduled.push({ id, ms }),
  // Every element has a box: x, y, width, height, then the scroll sizes.
  frame: () => [20, 40, 100, 30, 30, 0, 0, 0, 100],
  focus: () => {}, scrollIntoView: () => {}, scrollTo: () => {}, ops: () => {},
  platform: JSON.stringify({ os: "linux", arch: "x86_64" }), label: "main", url: "index.html",
};
// The native DOM's node index of an element (`__nuiDom.index`): the order
// the test meets them.
const indexes = new WeakMap();
let indexed = 0;
const nuiDom = { index: (el) => { if (!indexes.has(el)) indexes.set(el, ++indexed); return indexes.get(el); } };
const ctx = vm.createContext({ __host: withEngine(host), __nuiDom: nuiDom });
host.evalScript = (name, code) => vm.runInContext(code, ctx, { filename: name });
vm.runInContext(fs.readFileSync(new URL("./runtime-linkedom.js", import.meta.url), "utf8"), ctx, { filename: "runtime.js" });
ctx.__oriel.boot(400, 600, false, false);
ctx.__oriel.render();
vm.runInContext(fs.readFileSync(new URL("../../../core/agent_runtime.js", import.meta.url), "utf8"), ctx, { filename: "agent_runtime.js" });

let nextId = 1;
const tick = () => new Promise((r) => setImmediate(r)).then(() => {
  // Time passes while the test waits: due timers fire.
  while (scheduled.length) {
    const t = scheduled.shift();
    clock += t.ms;
    ctx.__oriel.timer(t.id);
  }
});
// A call as agent.zig makes it: the answer's `ok` and `value`.
async function call(method, params = {}) {
  const id = nextId++;
  vm.runInContext(`window.__oriel_agent.run(${id}, ${JSON.stringify(method)}, ${JSON.stringify(params)})`, ctx);
  for (let i = 0; i < 50 && !replies.has(id); i++) await tick();
  assert.ok(replies.has(id), `${method}: no answer`);
  const { ok, value } = replies.get(id);
  return { ok, value };
}
const okValue = async (method, params) => {
  const r = await call(method, params);
  assert.equal(r.ok, true, `${method}: ${r.value}`);
  return r.value;
};
const run = (code) => vm.runInContext(code, ctx);

// --- The outline ------------------------------------------------------
const snap = await okValue("snapshot");
assert.equal(snap.title, "Notes app");
assert.equal(snap.snapshot, [
  "- main [ref=e1]",
  "  - heading \"Notes\" [level=1] [ref=e2]",
  "  - label \"Title\" [ref=e3]",
  "  - textbox \"Title\" [ref=e4] value=\"\"",
  "  - label \"Urgent\" [ref=e5]",
  "    - checkbox \"Urgent\" [unchecked] [ref=e6]",
  "  - combobox \"Kind\" [ref=e7] value=\"a\"",
  "    - option \"Alpha\" [ref=e8]",
  "    - option \"Beta\" [ref=e9]",
  "  - button \"Save\" [ref=e10]",
  "  - button \"Clear\" [disabled] [ref=e11]",
  "  - link \"About\" [ref=e12] href=\"#about\"",
  "  - text: \"Idle\"",
].join("\n"), "roles, names, states and values; hidden elements left out");
assert.ok(!snap.snapshot.includes("Nope") && !snap.snapshot.includes("Hidden text"));

// Only what can be acted on (a ref belongs to its element for good: the
// full outline's numbers).
const inter = await okValue("snapshot", { interactive: true });
assert.equal(inter.snapshot, [
  "- textbox \"Title\" [ref=e4] value=\"\"",
  "- checkbox \"Urgent\" [unchecked] [ref=e6]",
  "- combobox \"Kind\" [ref=e7] value=\"a\"",
  "  - option \"Alpha\" [ref=e8]",
  "  - option \"Beta\" [ref=e9]",
  "- button \"Save\" [ref=e10]",
  "- button \"Clear\" [disabled] [ref=e11]",
  "- link \"About\" [ref=e12] href=\"#about\"",
].join("\n"));
// A ref belongs to its element for good: the same one in the next outline.
const again = await okValue("snapshot", { interactive: true });
assert.equal(again.snapshot, inter.snapshot);
// Narrowed to a selector.
assert.equal((await okValue("snapshot", { selector: ".row", interactive: true })).snapshot.split("\n").length, 3);
assert.equal((await call("snapshot", { selector: "#nope" })).value, "no element matches #nope");

// --- Targets ----------------------------------------------------------
const plan = (target, extra = {}) => okValue("native_click", { target, ...extra });
const saveId = 2 ** 30 + nuiDom.index(run(`document.getElementById("save")`));
for (const target of ["e10", "text=Save", "role=button[name=Save]", "#save", "role=button[name=sav]"]) {
  const p = await plan(target);
  assert.equal(p.id, saveId, `${target} finds the Save button`);
  assert.equal(p.target, "button \"Save\"");
  // The middle of its box, in the window's coordinates.
  assert.deepEqual([p.x, p.y], [70, 55]);
}
assert.equal((await call("native_click", { target: "role=button[name=Nothing]" })).value, "no visible element matches role=button[name=Nothing]");
assert.equal((await call("native_click", { target: "#gone" })).value, "no element matches \"#gone\"");
assert.equal((await call("native_click", { target: "e99" })).value, "ref e99 is stale: take a new snapshot");
assert.match((await call("native_click", { target: "" })).value, /missing target/);

// A ref whose element left the page is stale, not another element.
run(`document.getElementById("about").remove()`);
ctx.__oriel.render();
assert.equal((await call("native_click", { target: "e12" })).value, "ref e12 is stale: take a new snapshot");

// A disabled button can't be clicked, but can be hovered.
assert.equal((await call("native_click", { target: "#clear" })).value, "button \"Clear\" is disabled");
assert.equal((await okValue("native_hover", { target: "#clear" })).target, "button \"Clear\"");

// --- Keys -------------------------------------------------------------
assert.equal((await call("native_type", { text: "x" })).value, "nothing is focused: pass a target");
const typing = await okValue("native_type", { target: "#title", text: "Groceries" });
assert.equal(typing.target, "textbox \"Title\"");
assert.equal(run(`document.activeElement.id`), "title", "the target is focused before the engine types into it");
// Now it is the focused element: no target needed.
assert.equal((await okValue("native_type", { text: "x" })).id, typing.id);
assert.equal((await okValue("native_press", { key: "Enter" })).id, typing.id);
// A press with nothing focused goes to the page itself.
run(`document.activeElement.blur()`);
assert.deepEqual(await okValue("native_press", { key: "Escape" }), { id: 0, x: 0, y: 0, target: "page" });

// --- Filling a field --------------------------------------------------
const filled = await okValue("fill", { target: "#title", value: "Milk" });
assert.deepEqual(filled, { filled: "textbox \"Title\"", value: "Milk" });
assert.equal(run(`document.getElementById("title").value`), "Milk");
assert.deepEqual(await okValue("fill", { target: "#urgent", value: "true" }), { filled: "checkbox \"Urgent\"", checked: true });
assert.equal((await okValue("fill", { target: "#kind", value: "Beta" })).value, "b");
assert.equal((await call("fill", { target: "#kind", value: "Gamma" })).value, "combobox \"Kind\" has no option \"Gamma\"");
assert.equal((await call("fill", { target: "#status", value: "x" })).value, "p is not a field");

// --- The page's console and the page --------------------------------------
run(`console.log("hello", { a: 1 }); console.warn("careful"); console.error(new Error("boom").message)`);
const logs = await okValue("logs");
const mine = logs.entries.filter((e) => ["hello {\"a\":1}", "careful", "boom"].includes(e.text));
assert.deepEqual(mine.map((e) => e.level), ["log", "warn", "error"]);
assert.ok(logs.last >= mine[2].seq);
assert.deepEqual((await okValue("logs", { since: logs.last })).entries, [], "only what is new since");

assert.equal((await okValue("text", { target: "#status" })).text, "Idle");
assert.equal((await okValue("info")).title, "Notes app");
assert.equal((await okValue("wait_for", { target: "#status", timeout_ms: 200 })).waited_ms >= 0, true);
assert.match((await call("wait_for", { target: "#ghost", timeout_ms: 100 })).value, /timed out after 100 ms waiting for #ghost to be visible/);
assert.equal((await call("fly")).value, "unknown method fly");

// --- eval, as agent.zig runs it where the page's CSP refuses eval -----------
async function expression(source) {
  const id = nextId++;
  vm.runInContext(`window.__oriel_agent.runExpression(${id}, async () => (\n${source}\n));`, ctx);
  for (let i = 0; i < 50 && !replies.has(id); i++) await tick();
  return replies.get(id);
}
assert.deepEqual(await expression("1 + 1").then((r) => [r.ok, r.value]), [true, 2]);
assert.deepEqual(await expression("document.querySelectorAll('button').length").then((r) => [r.ok, r.value]), [true, 3]);
assert.deepEqual(await expression("await Promise.resolve({ ok: [1, 2] })").then((r) => [r.ok, r.value]), [true, { ok: [1, 2] }]);
assert.deepEqual(await expression("document.getElementById('save')").then((r) => [r.ok, r.value]), [true, "button \"Save\""], "an element as role and name");
assert.deepEqual(await expression("document.querySelectorAll('button')").then((r) => [r.ok, r.value]), [true, ["button \"Save\"", "button \"Clear\"", "button \"Nope\""]]);
assert.deepEqual(await expression("undefined").then((r) => [r.ok, r.value]), [true, null]);
assert.deepEqual(await expression("nothing.here").then((r) => [r.ok, r.value]), [false, "nothing is not defined"]);
assert.deepEqual(await expression("(() => { throw new Error('boom'); })()").then((r) => [r.ok, r.value]), [false, "boom"]);

console.log("agent-runtime: ok");
