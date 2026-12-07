// node test/video-media.test.mjs: <video> over a backend's player
// (media.js): a video node sized as a replaced element, its URL and state
// sent through host.media once the node exists, play()/pause()/currentTime/
// muted/volume/playbackRate, and the backend's sampled events
// (__oriel.event(id, "media", [[name, time, ...]])) turned into the
// element's state and its DOM events. Without "video" in the platform's
// controls: a plain box, and play() rejects.
import fs from "node:fs";
import vm from "node:vm";
import assert from "node:assert/strict";
import { withEngine } from "./engine-host.mjs";

const page = `<html><body style="margin:0">
<video id="v" width="320" height="180" src="https://example.com/a/playback.m3u8"></video>
<video id="w" style="width: 200px"><source src="clip.webm" type="video/webm"><source src="file:///tmp/clip.mp4" type="video/mp4"></video>
<video id="x"></video>
<script>
globalThis.seen = [];
for (const v of document.querySelectorAll("video")) {
  for (const t of ["loadstart", "loadedmetadata", "durationchange", "loadeddata", "canplay", "play", "playing", "pause", "timeupdate", "waiting", "seeking", "seeked", "ended", "error", "volumechange", "ratechange", "resize"]) {
    v.addEventListener(t, () => seen.push(v.id + " " + t));
  }
}
</script></body></html>`;

function boot(controls) {
  const nodes = new Map();
  const calls = [];
  const host = {
    log: (lvl, msg) => { if (lvl >= 2) console.log(msg); },
    asset: (p) => (p === "index.html" ? page : undefined),
    invoke: () => {}, timer: () => {}, frame: () => undefined, now: () => 1000,
    focus: () => {}, scrollIntoView: () => {}, scrollTo: () => {},
    ops: (json) => {
      for (const [k, id, x] of JSON.parse(json)) {
        if (k === "c") nodes.set(id, { kind: x, props: {} });
        else if (k === "p" && nodes.has(id)) nodes.get(id).props = x;
        else if (k === "d") nodes.delete(id);
      }
    },
    platform: JSON.stringify({ os: "linux", arch: "x86_64", controls }),
    label: "main", url: "index.html",
  };
  const players = new Map(); // id → src
  host.media = (id, op, value) => {
    if (!nodes.has(id) || nodes.get(id).kind !== "video") return undefined;
    calls.push([id, op, value]);
    if (op === "src") { const fresh = players.get(id) !== value; players.set(id, value); return fresh ? 1 : 0; }
    if (op === "time") return 2.5;
    return 0;
  };
  const ctx = vm.createContext({ __host: withEngine(host) });
  host.evalScript = (name, code) => vm.runInContext(code, ctx, { filename: name });
  vm.runInContext(fs.readFileSync(new URL("./runtime-linkedom.js", import.meta.url), "utf8"), ctx, { filename: "runtime.js" });
  ctx.__oriel.boot(800, 600, false, false);
  ctx.__oriel.render();
  return { ctx, nodes, calls, run: (code) => vm.runInContext(code, ctx) };
}
const tick = () => new Promise((r) => setTimeout(r, 0));

// --- With a player ---------------------------------------------------------
{
  const { ctx, nodes, calls, run } = boot(["check", "button", "video"]);
  const videos = [...nodes].filter(([, n]) => n.kind === "video").map(([id, n]) => ({ id, ...n }));
  assert.equal(videos.length, 3, "three video nodes");
  const [v, w, x] = videos;
  assert.equal(v.props.w, 320, "width attribute");
  assert.equal(v.props.h, 180, "height attribute");
  assert.equal(v.props.fit, "contain", "object-fit: contain by default");
  assert.equal(w.props.w, 200, "CSS width");
  assert.equal(w.props.ar, 2, "300x150's ratio before the metadata");
  assert.equal(x.props.w, 300, "300x150 with nothing set");
  assert.equal(x.props.h, 150);

  // The URLs went to the players once the nodes existed; <source> picks the
  // first it can play; no src, no player.
  assert.deepEqual(calls.filter((c) => c[1] === "src"), [[v.id, "src", "https://example.com/a/playback.m3u8"], [w.id, "src", "file:///tmp/clip.mp4"]]);
  // A fresh player got the rest of the state.
  assert.deepEqual(calls.filter((c) => c[0] === v.id).map((c) => c[1]), ["src", "muted", "volume", "rate", "loop"]);
  assert.equal(run(`document.getElementById("v").readyState`), 0);
  assert.equal(run(`document.getElementById("v").paused`), true);
  assert.ok(Number.isNaN(run(`document.getElementById("v").duration`)));
  await tick();

  // play() before the metadata: pending until it comes.
  calls.length = 0;
  run(`globalThis.played = false; document.getElementById("v").play().then(() => { played = true; })`);
  assert.deepEqual(calls.at(-1), [v.id, "play", 0]);
  assert.equal(run(`document.getElementById("v").paused`), false);
  await tick();
  assert.equal(run("played"), false, "not before the metadata");
  ctx.__oriel.event(v.id, "media", [["meta", 0, 12.5, 1280, 720]]);
  await tick();
  assert.equal(run("played"), true, "resolved by the metadata");
  assert.equal(run(`document.getElementById("v").duration`), 12.5);
  assert.equal(run(`document.getElementById("v").videoWidth`), 1280);
  assert.equal(run(`document.getElementById("v").readyState`), 4);
  ctx.__oriel.event(v.id, "media", [["playing", 0.1], ["time", 0.25]]);
  await tick();
  // While it plays, currentTime asks the player (host.media "time").
  assert.equal(run(`document.getElementById("v").currentTime`), 2.5);
  // The metadata's size lays the element out again (w and h attributes
  // still win; the CSS-width one takes the new ratio).
  ctx.__oriel.event(w.id, "media", [["meta", 0, 3, 640, 480]]);
  await tick();
  ctx.__oriel.render();
  assert.equal(nodes.get(w.id).props.ar, 640 / 480, "the video's own ratio");

  // Seek: seeking now, seeked from the backend.
  calls.length = 0;
  run(`document.getElementById("v").currentTime = 7`);
  assert.deepEqual(calls.at(-1), [v.id, "seek", 7]);
  assert.equal(run(`document.getElementById("v").seeking`), true);
  assert.equal(run(`document.getElementById("v").currentTime`), 7, "the target while seeking");
  ctx.__oriel.event(v.id, "media", [["time", 0.5]]); // a stale sample: ignored
  ctx.__oriel.event(v.id, "media", [["seeked", 7.02]]);
  await tick();
  assert.equal(run(`document.getElementById("v").seeking`), false);

  // pause(): the player's position, exactly.
  run(`document.getElementById("v").pause()`);
  assert.deepEqual(calls.at(-1), [v.id, "pause", 0]);
  assert.equal(run(`document.getElementById("v").currentTime`), 2.5);
  assert.equal(run(`document.getElementById("v").paused`), true);

  // muted, volume, playbackRate, loop reach the player.
  run(`const e = document.getElementById("v"); e.muted = true; e.volume = 0.5; e.playbackRate = 1.5; e.loop = true;`);
  // (A render on the way sends the URL again: unchanged, nothing more.)
  assert.deepEqual(calls.filter((c) => c[1] !== "src").slice(-4), [[v.id, "muted", 1], [v.id, "volume", 0.5], [v.id, "rate", 1.5], [v.id, "loop", 1]]);
  assert.throws(() => run(`document.getElementById("v").volume = 2`), /volume/);

  // Ended: paused, pause and ended events.
  run(`document.getElementById("v").play()`);
  ctx.__oriel.event(v.id, "media", [["playing", 11], ["ended", 12.5]]);
  await tick();
  assert.equal(run(`document.getElementById("v").ended`), true);
  assert.equal(run(`document.getElementById("v").paused`), true);
  assert.equal(run(`document.getElementById("v").currentTime`), 12.5);
  // play() after the end starts again from 0.
  calls.length = 0;
  run(`document.getElementById("v").play()`);
  assert.deepEqual(calls.map((c) => c[1]), ["seek", "play"]);

  // An error rejects play and says why.
  ctx.__oriel.event(w.id, "media", [["error", 0, 4, "no decoder for video/x-foo"]]);
  await tick();
  assert.equal(run(`document.getElementById("w").error.code`), 4);
  assert.equal(run(`document.getElementById("w").error.message`), "no decoder for video/x-foo");
  run(`globalThis.why = ""; document.getElementById("w").play().catch((e) => { why = e.name; })`);
  await tick();
  assert.equal(run("why"), "NotSupportedError");

  // A new src: the state starts over and the player loads it.
  calls.length = 0;
  run(`document.getElementById("v").src = "https://example.com/b.mp4"`);
  assert.deepEqual(calls[0], [v.id, "src", "https://example.com/b.mp4"]);
  assert.equal(run(`document.getElementById("v").readyState`), 0);
  assert.equal(run(`document.getElementById("v").currentSrc`), "https://example.com/b.mp4");
  // A URL no player opens: an error, not a call.
  calls.length = 0;
  run(`document.getElementById("x").src = "javascript:alert(1)"`);
  await tick();
  assert.equal(calls.length, 0);
  assert.equal(run(`document.getElementById("x").error.code`), 4);

  const seen = [...ctx.seen];
  for (const e of ["v loadedmetadata", "v durationchange", "v canplay", "v play", "v playing", "v timeupdate", "v seeking", "v seeked", "v pause", "v volumechange", "v ratechange", "v ended", "w resize", "w error", "x error"]) {
    assert.ok(seen.includes(e), `fired ${e}`);
  }
  // pause, then ended (as a browser).
  const end = seen.lastIndexOf("v ended");
  assert.ok(seen.lastIndexOf("v pause", end) > seen.lastIndexOf("v playing", end), "pause before ended");
}

// --- Without one -----------------------------------------------------------
{
  const { nodes, calls, run } = boot(["check", "button"]);
  assert.equal([...nodes.values()].filter((n) => n.kind === "video").length, 0, "no video nodes");
  run(`globalThis.why = ""; document.getElementById("v").play().catch((e) => { why = e.name; })`);
  await tick();
  assert.equal(run("why"), "NotSupportedError");
  assert.equal(calls.length, 0);
}
console.log("video media: ok");
