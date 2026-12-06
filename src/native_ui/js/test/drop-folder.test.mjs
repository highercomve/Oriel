// node --expose-gc test/drop-folder.test.mjs: a dropped folder is a File
// flagged as a directory (a trailing 1 in the drop's item): in `files` and
// `items` as in browsers, size 0 and no type, and reading it never reaches
// the host; webkitGetAsEntry gives a directory entry (a file's gives a file
// entry, a string's null, nothing while the drag is only passing over);
// readEntries fails with NotSupportedError; oriel.drop.path takes the File
// or the entry and sends only the handle. Files dropped with it work as
// before, and a page's own File has no handle for a path to come from.
import fs from "node:fs";
import vm from "node:vm";
import assert from "node:assert/strict";
import { withEngine } from "./engine-host.mjs";

const page = `<html><body><div id="zone" style="width:100px;height:100px">zone</div><script>
globalThis.over = null;
globalThis.dropped = null;
const zone = document.getElementById("zone");
zone.addEventListener("dragover", (e) => {
  e.preventDefault();
  globalThis.over = { types: [...e.dataTransfer.types], entries: [...e.dataTransfer.items].map((i) => i.webkitGetAsEntry()), files: e.dataTransfer.files.length };
});
zone.addEventListener("drop", (e) => {
  e.preventDefault();
  const items = [...e.dataTransfer.items];
  globalThis.entries = items.map((i) => i.webkitGetAsEntry());
  globalThis.dropped = { files: [...e.dataTransfer.files], kinds: items.map((i) => i.kind + ":" + i.type), list: e.dataTransfer.items, again: items[0].webkitGetAsEntry() === entries[0], types: [...e.dataTransfer.types] };
});
</script></body></html>`;
const reads = [];
const released = [];
const invoked = [];
let zoneId;
let ctx;
const host = {
  log: (lvl, msg) => { if (lvl >= 2) console.log(msg); },
  asset: (p) => (p === "index.html" ? page : undefined),
  invoke: (id, cmd, args) => {
    invoked.push([cmd, JSON.parse(args)]);
    // The engine's answer: handle 12 is /home/me/Footage, anything else gone.
    const path = cmd === "drop:path" && JSON.parse(args).handle === 12 ? "/home/me/Footage" : null;
    setTimeout(() => ctx.__oriel.resolve(id, true, JSON.stringify(path)), 0);
  },
  timer: () => {}, frame: () => undefined,
  focus: () => {}, scrollIntoView: () => {}, scrollTo: () => {},
  ops: (json) => {
    for (const [k, id, x] of JSON.parse(json)) if (k === "p" && x.runs && x.runs.map((r) => r.t).join("").trim() === "zone") zoneId = id;
  },
  fileRead: (reqId, handle, offset, length) => {
    reads.push([handle, offset, length]);
    setTimeout(() => ctx.__oriel.fileData(reqId, new Uint8Array(length).fill(0x61).buffer, ""), 0);
  },
  fileRelease: (handle) => released.push(handle),
  platform: JSON.stringify({ os: "linux", arch: "x86_64" }), label: "main", url: "index.html",
};
ctx = vm.createContext({ __host: withEngine(host) });
host.evalScript = (name, code) => vm.runInContext(code, ctx, { filename: name });
vm.runInContext(fs.readFileSync(new URL("./runtime-linkedom.js", import.meta.url), "utf8"), ctx, { filename: "runtime.js" });
ctx.__oriel.boot(400, 600, false, false);
ctx.__oriel.render();
assert.ok(zoneId !== undefined, "found the zone");
invoked.length = 0; // (boot's own commands)
const run = (code) => vm.runInContext(code, ctx);
const later = (code) => run(`(async () => { ${code} })()`);

// clip.mp4, the folder "My Footage" (handle 12) and notes.txt: a mixed drop.
const MIXED = [
  ["file", "video/mp4", "clip.mp4", 5, 1700000000000, 11],
  ["file", "", "My Footage", 0, 1700000001000, 12, 1],
  ["file", "text/plain", "notes.txt", 3, 1700000002000, 13],
  ["string", "text/plain", "label"],
];
let session = 0;
function drop(items) {
  session++;
  const kinds = items.map((i) => [i[0], i[1]]);
  assert.equal(ctx.__oriel.event(zoneId, "drag", ["enter", 5, 5, 1, 1, 0, session, kinds]), 1);
  assert.equal(ctx.__oriel.event(zoneId, "drag", ["over", 6, 6, 1, 1, 0, session]), 1);
  return ctx.__oriel.event(zoneId, "drag", ["drop", 5, 5, 1, 1, 0, session, items]);
}

assert.equal(drop(MIXED), 1);

// While passing over: no files, no entries (protected), as in browsers.
assert.deepEqual(JSON.parse(run(`JSON.stringify(over)`)), { types: ["text/plain", "Files"], entries: [null, null, null, null], files: 0 });

// `files` and `items` list the folder among the files, in order.
assert.equal(run(`dropped.files.map((f) => f.name + ":" + f.size + ":" + f.type).join("|")`), "clip.mp4:5:video/mp4|My Footage:0:|notes.txt:3:text/plain");
assert.equal(run(`dropped.kinds.join("|")`), "file:video/mp4|file:|file:text/plain|string:text/plain");
assert.equal(run(`dropped.types.join()`), "text/plain,Files");
assert.equal(run(`dropped.files[1].lastModified`), 1700000001000);
assert.equal(run(`dropped.files.map((f) => f.handle).join()`), "11,12,13");

// Entries: a file entry, a directory entry, a file entry, null for the string.
assert.equal(run(`entries.map((e) => e && [e.isFile, e.isDirectory, e.name, e.fullPath, e.handle].join(":")).join("|")`),
  "true:false:clip.mp4:/clip.mp4:11|false:true:My Footage:/My Footage:12|true:false:notes.txt:/notes.txt:13|");
assert.equal(run(`entries[3]`), null, "a string item is no entry");
assert.equal(run(`dropped.again`), true, "the same entry again");
assert.equal(run(`entries[1] instanceof FileSystemDirectoryEntry && entries[1] instanceof FileSystemEntry && !(entries[1] instanceof FileSystemFileEntry)`), true);
assert.equal(run(`entries[0] instanceof FileSystemFileEntry && typeof entries[0].createReader`), "undefined");
assert.equal(run(`Object.prototype.toString.call(entries[1])`), "[object FileSystemDirectoryEntry]");
assert.equal(run(`try { new FileSystemEntry(); "built"; } catch (e) { e instanceof TypeError; }`), true, "not constructible");

// A file entry hands over its File (later, as a microtask).
assert.equal(await later(`
  let sync = true, early = false;
  const f = await new Promise((ok) => { entries[0].file((file) => { early = sync; ok(file); }); sync = false; });
  return [f === dropped.files[0], early].join();
`), "true,false");
// A folder's readEntries can't list it here: its error callback gets
// NotSupportedError; the reader isn't shared.
assert.equal(await later(`
  const reader = entries[1].createReader();
  const err = await new Promise((ok, no) => reader.readEntries(() => no(new Error("listed")), ok));
  return [err.name, err instanceof Error, reader === entries[1].createReader(), reader.readEntries.length].join();
`), "NotSupportedError,true,false,2");

// Reading a folder as a file rejects and never asks the host.
const failure = (code) => later(`try { await ${code}; return "read"; } catch (e) { return e.name; }`);
assert.equal(await failure(`dropped.files[1].text()`), "NotReadableError");
assert.equal(await failure(`dropped.files[1].arrayBuffer()`), "NotReadableError");
assert.equal(await failure(`new Promise((ok, no) => { const r = new FileReader(); r.onload = ok; r.onerror = () => no(r.error); r.readAsText(dropped.files[1]); })`), "NotReadableError");
assert.deepEqual(reads, [], "the host was never asked for a folder's bytes");
// ... and the files beside it read as ever.
assert.equal(await later(`return dropped.files[2].text()`), "aaa");
assert.deepEqual(reads.splice(0), [[13, 0, 3]]);

// oriel.drop.path: the folder's File and its entry (and its bare handle)
// ask for the handle, and only the handle; the answer is the engine's.
assert.equal(await later(`return oriel.drop.path(dropped.files[1])`), "/home/me/Footage");
assert.equal(await later(`return oriel.drop.path(entries[1])`), "/home/me/Footage");
assert.equal(await later(`return oriel.drop.path(12)`), "/home/me/Footage");
assert.deepEqual(invoked.splice(0), [["drop:path", { handle: 12 }], ["drop:path", { handle: 12 }], ["drop:path", { handle: 12 }]]);
assert.equal(await later(`return oriel.drop.path(dropped.files[0])`), null, "another handle: what the engine says");
invoked.length = 0;

// Nothing a page makes carries a handle, so it can't ask for any path: its
// own File, its own DataTransfer's entries, an object that only says it is
// a folder.
assert.equal(await later(`
  const dt = new DataTransfer();
  dt.items.add(new File(["x"], "mine", { type: "text/plain" }));
  const entry = dt.items[0].webkitGetAsEntry();
  return [await oriel.drop.path(new File(["x"], "mine")), await oriel.drop.path(entry), entry.isFile, entry.handle,
    await oriel.drop.path({ isDirectory: true, fullPath: "/etc", name: "etc" }), await oriel.drop.path("/etc"), await oriel.drop.path(null)].join();
`), ",,true,,,,", "null answers, no host call");
assert.deepEqual(invoked, [], "no command for a File the page made");
assert.equal(run(`typeof File.prototype.handle + typeof Blob.prototype.handle`), "undefinedundefined");
assert.equal(run(`new File([], "x").hasOwnProperty("handle")`), false);

// A drop from a backend without folders (no trailing flag) or with one that
// isn't 1 is all files, as before; a folder's size and type are ignored.
assert.equal(drop([["file", "text/plain", "a.txt", 3, 0, 21], ["file", "text/plain", "b.txt", 4, 0, 22, 0], ["file", "image/png", "Dir", 9, 0, 23, "1"]]), 1);
assert.equal(run(`entries.map((e) => e.isDirectory).join()`), "false,false,false");
assert.equal(run(`dropped.files.map((f) => f.size).join()`), "3,4,9");
assert.equal(drop([["file", "image/png", "Dir", 9, 0, 24, true]]), 1);
assert.equal(run(`dropped.files[0].size + dropped.files[0].type + entries[0].isDirectory`), "0true");
// A folder alone: types is ["Files"].
assert.equal(drop([["file", "", "Alone", 0, 0, 25, 1]]), 1);
assert.equal(run(`dropped.types.join() + ":" + dropped.kinds.length + ":" + entries[0].isDirectory`), "Files:1:true");

// Once the drop's event is over its DataTransfer reads nothing: no entry.
assert.equal(run(`globalThis.late = dropped.list; late.length`), 0, "disabled: no items");
assert.equal(run(`late[0]`), undefined);
assert.equal(run(`entries[0].isDirectory`), true, "an entry kept from the event still answers");

// Release: the folder's handle goes back once its File and entry do.
if (typeof globalThis.gc === "function") {
  const settle = async () => { for (let i = 0; i < 6; i++) { globalThis.gc(); await new Promise((r) => setTimeout(r, 0)); } };
  assert.equal(drop([["file", "", "Held", 0, 0, 31, 1]]), 1);
  run(`globalThis.heldEntry = entries[0]; dropped = null; entries = null;`);
  await settle();
  assert.ok(!released.includes(31), "the entry keeps the folder's handle");
  run(`globalThis.heldEntry = null;`);
  await settle();
  assert.ok(released.includes(31), "released once the entry and File are gone");
} else console.log("drop folder: no gc (run with --expose-gc), release not checked");
console.log("drop folder: ok");
