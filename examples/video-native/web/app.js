// Plays each URL main.zig gives (an MP4, an HLS stream), logs the media
// events, seeks, waits for the end, and reports what came: CI's check that
// native <video> plays on Linux, Windows and macOS.
const { invoke } = window.oriel;
const $ = (id) => document.getElementById(id);
const say = (...a) => {
  console.log("video:", ...a);
  $("log").textContent += a.join(" ") + "\n";
};
const EVENTS = ["loadstart", "durationchange", "loadedmetadata", "loadeddata", "canplay", "play", "playing", "waiting", "timeupdate", "pause", "seeking", "seeked", "ended", "error", "resize"];
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function until(test, ms) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    const poll = () => (test() ? resolve(true) : Date.now() - t0 > ms ? resolve(false) : setTimeout(poll, 50));
    poll();
  });
}

async function check(name, url) {
  const fig = document.createElement("figure");
  const v = document.createElement("video");
  v.muted = true;
  const cap = document.createElement("figcaption");
  cap.textContent = name;
  fig.append(v, cap);
  $("stage").append(fig);
  const count = {};
  let ticks = 0;
  for (const type of EVENTS) {
    v.addEventListener(type, () => {
      count[type] = (count[type] || 0) + 1;
      if (type === "timeupdate") {
        // Every one would flood the log: the first few.
        if (++ticks <= 3) say(name, type, v.currentTime.toFixed(2));
      } else say(name, type, `t=${v.currentTime.toFixed(2)}`, type === "loadedmetadata" ? `duration=${v.duration} ${v.videoWidth}x${v.videoHeight}` : type === "error" ? `${v.error?.code} ${v.error?.message}` : "");
      cap.textContent = `${name} ${v.currentTime.toFixed(2)}/${Number(v.duration).toFixed(2)}`;
    });
  }
  v.src = url;
  v.play().catch((e) => say(name, "play() rejected:", e.name, e.message));
  const playing = await until(() => count.error || (count.loadedmetadata && (count.timeupdate || 0) >= 2), 30000);
  let seeked = false, ended = false;
  if (playing && !count.error) {
    v.currentTime = 1;
    seeked = await until(() => count.seeked, 10000);
    ended = await until(() => count.ended, 15000);
  }
  const r = { name, url, events: count, duration: v.duration, size: [v.videoWidth, v.videoHeight], seeked, ended, error: v.error ? `${v.error.code} ${v.error.message}` : null };
  r.ok = !!(count.loadedmetadata && count.timeupdate && !count.error);
  say(name, r.ok ? "OK" : "FAILED", JSON.stringify(r));
  return { r, v };
}

(async () => {
  const urls = await invoke("urls");
  const results = [];
  let first = null;
  for (const [name, url] of [["mp4", urls.mp4], ["hls", urls.hls]]) {
    if (!url) { say(name, "skipped: no URL"); continue; }
    const { r, v } = await check(name, url);
    results.push(r);
    first ??= v;
  }
  const ok = results.length > 0 && results.every((r) => r.ok);
  // For a screenshot: the result first, then the first one keeps playing
  // for a while.
  if (urls.hold_ms > 0 && first) {
    await invoke("report", { ok, text: JSON.stringify(results), exit: false });
    first.loop = true;
    first.play().catch(() => {});
    await sleep(urls.hold_ms);
    await invoke("quit");
  }
  await invoke("report", { ok, text: JSON.stringify(results) });
})().catch((e) => {
  say("error:", e?.message || e);
  invoke("report", { ok: false, text: JSON.stringify({ error: String(e?.message || e) }) });
});
