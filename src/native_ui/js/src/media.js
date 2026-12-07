// <video> in the native renderer (docs/native-ui-reference.md, "Video"):
// the HTMLMediaElement subset a player page needs, over a platform player
// the backend hosts at the element's box (GTK's GtkMediaFile, Media
// Foundation's IMFMediaEngine, AVPlayer).
//
// The page's calls become host.media(id, op, value) (engine_js.zig
// oriel_nui_media → Backend.media); the backend samples its player and
// sends what changed as __oriel.event(id, "media", [[name, time, ...], ...])
// (src/native_ui/media.zig, Tracker), which `event` here turns into the
// element's state and its DOM events. State the page sets before the
// element has a node (not rendered yet, display: none) is kept here and
// sent when the node is made (`afterRender`).
//
// Backends without a player (Android, iOS) don't list "video" in their
// platform JSON's controls: the element is a box there, play() rejects.

const HAVE_NOTHING = 0, HAVE_METADATA = 1, HAVE_ENOUGH_DATA = 4;
const NETWORK_EMPTY = 0, NETWORK_IDLE = 1, NETWORK_LOADING = 2, NETWORK_NO_SOURCE = 3;
const ERR = { 1: "MEDIA_ERR_ABORTED", 2: "MEDIA_ERR_NETWORK", 3: "MEDIA_ERR_DECODE", 4: "MEDIA_ERR_SRC_NOT_SUPPORTED" };
const PLAYABLE = /^(https?|file):\/\/./i;

const domError = (name, msg) => (typeof DOMException === "function" ? new DOMException(msg, name) : Object.assign(new Error(msg), { name }));

class MediaError {
  constructor(code, message) { this.code = code; this.message = message || ""; }
}
for (const [code, name] of Object.entries(ERR)) MediaError[name] = MediaError.prototype[name] = +code;

// TimeRanges with zero or one range.
function ranges(start, end) {
  const has = Number.isFinite(start) && Number.isFinite(end) && end > start;
  const check = (i) => { if (!has || i !== 0) throw domError("IndexSizeError", "no such range"); };
  return { length: has ? 1 : 0, start(i) { check(i); return start; }, end(i) { check(i); return end; } };
}

const fresh = () => ({
  src: "", paused: true, ended: false, seeking: false, time: 0, at: 0, advancing: false,
  duration: NaN, ready: HAVE_NOTHING, network: NETWORK_EMPTY, error: null,
  muted: null, volume: 1, rate: 1, defaultRate: 1, vw: 0, vh: 0, plays: [], seekWanted: false,
});

// Install the API on <video>'s prototype. `renderer()` is the page's
// Renderer (null before boot), `supported` whether the backend has players.
export function installMedia({ document, host, renderer, trusted, internalWeak, Event, supported }) {
  const states = internalWeak(new WeakMap());
  const st = (el) => { let s = states.get(el); if (!s) states.set(el, (s = fresh())); return s; };
  const now = () => (host.now ? host.now() : Date.now());
  // Media events are queued (never inside the call that caused them).
  const fire = (el, ...types) => queueMicrotask(() => { for (const t of types) el.dispatchEvent(trusted(new Event(t))); });

  // The element's node id, after a render that makes it.
  const idOf = (el) => { const r = renderer(); if (!r) return null; r.render(); return r.idOf(el, "el"); };
  // An operation on the element's player; undefined when it has none (yet).
  function op(el, name, value) {
    if (!supported || !host.media) return undefined;
    const id = idOf(el);
    return id === null ? undefined : host.media(id, name, value);
  }

  // The URL to play: src, else the first <source> it can play.
  function srcOf(el) {
    let src = el.getAttribute("src");
    if (!src) {
      for (const c of el.children || []) {
        if (c.localName !== "source" || !c.getAttribute("src")) continue;
        const type = c.getAttribute("type");
        if (type && !canPlay(type)) continue;
        src = c.getAttribute("src");
        break;
      }
    }
    if (!src) return "";
    src = src.trim();
    if (/^[a-z][a-z0-9+.-]*:/i.test(src)) return src;
    try { return new URL(src, globalThis.location?.href).href; } catch { return src; }
  }

  function canPlay(type) {
    const t = String(type).toLowerCase().split(";")[0].trim();
    return /^(video|audio)\/(mp4|quicktime|x-m4v|mpeg)$|^application\/(vnd\.apple\.mpegurl|x-mpegurl)$|^audio\/mpegurl$/.test(t) ? "maybe" : "";
  }

  function settlePlays(s, err) {
    const plays = s.plays.splice(0);
    for (const [ok, fail] of plays) { if (err) fail(err); else ok(); }
  }

  function fail(el, code, message) {
    const s = st(el);
    s.error = new MediaError(code, message);
    s.network = NETWORK_NO_SOURCE;
    s.advancing = false;
    settlePlays(s, domError("NotSupportedError", message || ERR[code]));
    fire(el, "error");
  }

  // The state a fresh player needs: everything but the URL.
  function replay(el, id) {
    const s = st(el);
    const muted = s.muted ?? el.hasAttribute("muted");
    host.media(id, "muted", muted ? 1 : 0);
    host.media(id, "volume", s.volume);
    host.media(id, "rate", s.rate);
    host.media(id, "loop", el.hasAttribute("loop") ? 1 : 0);
    if (s.time > 0 || s.seekWanted) host.media(id, "seek", s.time);
    s.seekWanted = false;
    if (!s.paused) host.media(id, "play", 0);
  }

  // Give the element's player its URL (made the first time); when it loads
  // afresh, the rest of the state follows.
  function attach(el) {
    const s = st(el);
    if (!s.src || s.error || !supported || !host.media) return;
    const r = renderer();
    if (!r) return;
    const id = r.idOf(el, "el");
    if (host.media(id, "src", s.src) === 1) replay(el, id);
  }

  // The resource selection: a new URL (or none) for the element.
  function load(el, url) {
    const s = st(el);
    // A play() still waiting (called right before the URL changed) plays
    // the new one; one that already played stops, as in a browser.
    const playWanted = s.plays.length > 0;
    const keep = { muted: s.muted, volume: s.volume, rate: s.rate, defaultRate: s.defaultRate, plays: s.plays };
    Object.assign(s, fresh(), keep, { src: url, paused: !playWanted });
    if (!url) { if (supported && host.media) op(el, "src", ""); return; }
    s.network = NETWORK_LOADING;
    fire(el, "loadstart");
    if (!supported || !host.media) return fail(el, 4, "this platform has no native video player");
    if (!PLAYABLE.test(url)) return fail(el, 4, `can't play ${url}: an http(s): or file: URL is needed`);
    if (idOf(el) !== null) attach(el);
  }

  const proto = Object.getPrototypeOf(document.createElement("video"));
  const bool = (name) => ({ get() { return this.hasAttribute(name); }, set(v) { if (v) this.setAttribute(name, ""); else this.removeAttribute(name); }, configurable: true });
  const reflect = (name) => ({ get() { return this.getAttribute(name) || ""; }, set(v) { this.setAttribute(name, String(v)); }, configurable: true });
  const readonly = (get) => ({ get, configurable: true });

  for (const [k, v] of Object.entries({ HAVE_NOTHING, HAVE_METADATA, HAVE_CURRENT_DATA: 2, HAVE_FUTURE_DATA: 3, HAVE_ENOUGH_DATA, NETWORK_EMPTY, NETWORK_IDLE, NETWORK_LOADING, NETWORK_NO_SOURCE })) {
    Object.defineProperty(proto, k, { value: v, configurable: true });
  }
  Object.defineProperties(proto, {
    src: {
      get() { const a = this.getAttribute("src"); return a ? srcOf(this) : ""; },
      set(v) { this.setAttribute("src", String(v)); const url = srcOf(this); if (url !== st(this).src) load(this, url); },
      configurable: true,
    },
    currentSrc: readonly(function () { return st(this).src; }),
    poster: reflect("poster"), preload: reflect("preload"), crossOrigin: reflect("crossorigin"),
    autoplay: bool("autoplay"), controls: bool("controls"), playsInline: bool("playsinline"), defaultMuted: bool("muted"),
    loop: {
      get() { return this.hasAttribute("loop"); },
      set(v) { if (v) this.setAttribute("loop", ""); else this.removeAttribute("loop"); op(this, "loop", v ? 1 : 0); },
      configurable: true,
    },
    paused: readonly(function () { return st(this).paused; }),
    ended: readonly(function () { return st(this).ended; }),
    seeking: readonly(function () { return st(this).seeking; }),
    readyState: readonly(function () { return st(this).ready; }),
    networkState: readonly(function () { return st(this).network; }),
    error: readonly(function () { return st(this).error; }),
    duration: readonly(function () { return st(this).duration; }),
    videoWidth: readonly(function () { return st(this).vw; }),
    videoHeight: readonly(function () { return st(this).vh; }),
    currentTime: {
      get() {
        const s = st(this);
        if (s.paused || !s.advancing || s.seeking) return s.time;
        // Between samples: the player's own position, else ours run on.
        const r = renderer();
        const t = r && supported && host.media ? host.media(r.idOf(this, "el"), "time", 0) : undefined;
        if (typeof t === "number" && Number.isFinite(t)) return t;
        const run = s.time + ((now() - s.at) / 1000) * s.rate;
        return Number.isFinite(s.duration) ? Math.min(run, s.duration) : run;
      },
      set(v) {
        const t = +v;
        if (!Number.isFinite(t)) throw new TypeError("currentTime must be a finite number");
        const s = st(this);
        s.time = Math.max(0, Number.isFinite(s.duration) ? Math.min(t, s.duration) : t);
        s.at = now();
        s.ended = false;
        if (s.ready === HAVE_NOTHING) { s.seekWanted = true; return; }
        s.seeking = true;
        s.advancing = false;
        fire(this, "seeking");
        if (op(this, "seek", s.time) === undefined) s.seekWanted = true;
      },
      configurable: true,
    },
    muted: {
      get() { const s = st(this); return s.muted ?? this.hasAttribute("muted"); },
      set(v) {
        const s = st(this), m = !!v;
        if (m === (s.muted ?? this.hasAttribute("muted"))) { s.muted = m; return; }
        s.muted = m;
        op(this, "muted", m ? 1 : 0);
        fire(this, "volumechange");
      },
      configurable: true,
    },
    volume: {
      get() { return st(this).volume; },
      set(v) {
        const x = +v;
        if (!(x >= 0 && x <= 1)) throw domError("IndexSizeError", "volume must be between 0 and 1");
        const s = st(this);
        if (x === s.volume) return;
        s.volume = x;
        op(this, "volume", x);
        fire(this, "volumechange");
      },
      configurable: true,
    },
    playbackRate: {
      get() { return st(this).rate; },
      set(v) {
        const x = +v;
        if (!Number.isFinite(x)) throw new TypeError("playbackRate must be a finite number");
        const s = st(this);
        if (x === s.rate) return;
        // Our run-on position starts again from here at the new rate.
        if (!s.paused && s.advancing) { s.time = this.currentTime; s.at = now(); }
        s.rate = x;
        op(this, "rate", x);
        fire(this, "ratechange");
      },
      configurable: true,
    },
    defaultPlaybackRate: {
      get() { return st(this).defaultRate; },
      set(v) { const x = +v; if (Number.isFinite(x) && x !== st(this).defaultRate) { st(this).defaultRate = x; fire(this, "ratechange"); } },
      configurable: true,
    },
    buffered: readonly(function () { const s = st(this); return ranges(0, s.ready >= HAVE_METADATA ? Math.min(s.time, s.duration) : NaN); }),
    seekable: readonly(function () { const s = st(this); return ranges(0, s.ready >= HAVE_METADATA ? s.duration : NaN); }),
    played: readonly(function () { return ranges(0, st(this).time); }),
  });
  Object.assign(proto, {
    play() {
      const s = st(this);
      if (!supported || !host.media) return Promise.reject(domError("NotSupportedError", "this platform has no native video player"));
      if (s.error) return Promise.reject(domError("NotSupportedError", s.error.message || ERR[s.error.code]));
      if (!s.src) { const url = srcOf(this); if (url) load(this, url); }
      if (s.error) return Promise.reject(domError("NotSupportedError", s.error.message || ERR[s.error.code]));
      // From the start again once it ended (as a browser does).
      if (s.ended) { s.ended = false; this.currentTime = 0; }
      const p = new Promise((ok, no) => s.plays.push([ok, no]));
      if (s.paused) {
        s.paused = false;
        s.at = now();
        fire(this, "play");
      }
      op(this, "play", 0);
      if (s.ready >= 3) settlePlays(s);
      return p;
    },
    pause() {
      const s = st(this);
      if (s.paused) return;
      // Where it stopped, exactly: the player's position now.
      const r = renderer();
      const t = r && supported && host.media ? host.media(r.idOf(this, "el"), "time", 0) : undefined;
      if (typeof t === "number" && Number.isFinite(t) && !s.seeking) s.time = t;
      s.paused = true;
      s.advancing = false;
      settlePlays(s, domError("AbortError", "pause() was called"));
      op(this, "pause", 0);
      fire(this, "timeupdate", "pause");
    },
    load() {
      const url = srcOf(this);
      load(this, "");
      load(this, url);
    },
    canPlayType(type) { return canPlay(type); },
    fastSeek(t) { this.currentTime = t; },
  });

  return {
    // After each render: the video elements it made or made again get
    // their URL (a new one loads) and, on a fresh player, their state.
    afterRender(els) {
      for (const el of els) {
        if (!el.isConnected) continue;
        const s = st(el);
        const url = srcOf(el);
        if (url !== s.src) load(el, url);
        else attach(el);
      }
    },
    // Size for layout: the video's own, once known.
    size(el) { const s = states.get(el); return s && s.vw > 0 && s.vh > 0 ? [s.vw, s.vh] : null; },
    // The backend's events for the element: [[name, time, ...], ...].
    event(el, list) {
      if (!Array.isArray(list)) return;
      const s = st(el);
      const num = (v) => (v === null ? NaN : v === "Infinity" ? Infinity : +v);
      for (const e of list) {
        if (!Array.isArray(e)) continue;
        const [name, time] = e;
        if (Number.isFinite(time) && !(s.seeking && name !== "seeked")) { s.time = time; s.at = now(); }
        switch (name) {
          case "meta": {
            s.duration = num(e[2]);
            const resized = e[3] !== s.vw || e[4] !== s.vh;
            s.vw = e[3] | 0; s.vh = e[4] | 0;
            s.ready = HAVE_ENOUGH_DATA;
            s.network = NETWORK_IDLE;
            fire(el, "durationchange", "loadedmetadata", "loadeddata", "canplay", "canplaythrough");
            if (resized) { fire(el, "resize"); renderer()?.mark(el, 1); }
            if (!s.paused) settlePlays(s);
            else if (el.hasAttribute("autoplay")) el.play().catch(() => {});
            break;
          }
          case "dur": s.duration = num(e[2]); fire(el, "durationchange"); break;
          case "size": s.vw = e[2] | 0; s.vh = e[3] | 0; fire(el, "resize"); renderer()?.mark(el, 1); break;
          case "time": fire(el, "timeupdate"); break;
          case "playing":
            if (s.paused) break;
            s.advancing = true;
            settlePlays(s);
            fire(el, "playing");
            break;
          case "waiting": s.advancing = false; fire(el, "waiting"); break;
          case "seeked": s.seeking = false; fire(el, "timeupdate", "seeked"); break;
          case "ended":
            s.ended = true;
            s.advancing = false;
            if (Number.isFinite(s.duration)) s.time = s.duration;
            if (!s.paused) { s.paused = true; fire(el, "timeupdate", "pause"); }
            fire(el, "ended");
            break;
          case "error": fail(el, e[2] | 0 || 4, String(e[3] ?? "")); break;
        }
      }
    },
  };
}
