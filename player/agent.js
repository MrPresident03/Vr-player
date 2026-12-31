// Runs in every page the player's browser opens (see webview.swift).
//
// macOS shows a page's video in a layer that belongs to another process: the
// player can draw everything of a page except that. So while the page is seen in
// the headset, the picture of each playing video is also painted into a canvas
// inside the page: in the video's own place, or, for "Watch in VR", over the
// whole page at the video's own size. Nothing leaves the page: no addresses are
// read, nothing is saved, and a copy-protected video stays black.
(() => {
  'use strict';
  const port = window.webkit?.messageHandlers?.vrplayer;
  if (!port || window.__vrplayer) return;

  const isTop = window === window.top;
  const frame = Math.random().toString(36).slice(2);
  const send = (type, data = {}) => {
    try { port.postMessage({ type, frame, top: isTop, ...data }); } catch { /* the page is going away */ }
  };

  let inHeadset = false;
  let watching = null; // the Mirror over the whole page

  // MARK: Finding the videos

  // Players that draw a sphere themselves often never put the <video> into the
  // page: those are noticed when they start playing
  const known = new Set();        // WeakRef
  const ids = new WeakMap();
  let lastId = 0;
  const note = (video) => {
    if (ids.has(video)) return;
    ids.set(video, ++lastId);
    known.add(new WeakRef(video));
  };
  const originalPlay = HTMLMediaElement.prototype.play;
  HTMLMediaElement.prototype.play = function play() {
    if (this instanceof HTMLVideoElement) note(this);
    return originalPlay.apply(this, arguments);
  };

  function videos() {
    document.querySelectorAll('video').forEach(note);
    const out = [];
    for (const ref of known) {
      const video = ref.deref();
      if (video) out.push(video); else known.delete(ref);
    }
    return out;
  }

  const byId = (id) => videos().find((v) => ids.get(v) === id);

  // The one meant by "the video": large, playing, and longer than a preview
  function best() {
    let top = null, topScore = 0;
    for (const v of videos()) {
      const long = !(v.duration < 20);
      const score = v.videoWidth * v.videoHeight * (v.paused ? 0.1 : 1) * (v.ended ? 0.1 : 1) * (long ? 1 : 0.2);
      if (score > topScore) { top = v; topScore = score; }
    }
    return top;
  }

  // What YouTube's own player says about the picture's shape, and whether an ad
  // is on. Only the shape is read
  const onYouTube = /(^|\.)youtube(-nocookie)?\.com$/.test(location.hostname);
  function youtube() {
    if (!onYouTube) return {};
    const player = document.getElementById('movie_player');
    if (!player) return {};
    const out = { ad: player.classList.contains('ad-showing') };
    try {
      const about = player.getPlayerResponse?.();
      const formats = about?.streamingData?.adaptiveFormats ?? [];
      const all = (key) => [...new Set(formats.map((f) => f[key]).filter(Boolean))].join(' ');
      out.shape = all('projectionType');
      out.eyes = all('stereoLayout');
      out.half = !!about?.playerConfig?.vrConfig?.partialSpherical;
    } catch { /* not ready yet */ }
    return out;
  }

  let lastReport = '';
  function report() {
    const v = watching?.video ?? best();
    const data = v ? {
      id: ids.get(v), width: v.videoWidth, height: v.videoHeight, time: v.currentTime,
      length: Number.isFinite(v.duration) ? v.duration : 0, paused: v.paused, ended: v.ended,
      volume: v.volume, muted: v.muted, waiting: !v.paused && !v.ended && v.readyState < 3, locked: !!v.mediaKeys, inPage: v.isConnected, ...youtube(),
    } : { id: 0 };
    const text = JSON.stringify(data);
    if (text === lastReport) return;
    lastReport = text;
    send('video', data);
  }

  // MARK: Painting

  function webglPainter(canvas) {
    const gl = canvas.getContext('webgl2', { alpha: false, antialias: false, depth: false, stencil: false });
    if (!gl) return null;
    const shader = (kind, source) => {
      const s = gl.createShader(kind);
      gl.shaderSource(s, source);
      gl.compileShader(s);
      return s;
    };
    const program = gl.createProgram();
    gl.attachShader(program, shader(gl.VERTEX_SHADER, `#version 300 es
      out vec2 uv;
      void main() {
        vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
        uv = vec2(p.x, 1.0 - p.y);
        gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
      }`));
    gl.attachShader(program, shader(gl.FRAGMENT_SHADER, `#version 300 es
      precision highp float;
      in vec2 uv;
      uniform sampler2D picture;
      out vec4 color;
      void main() { color = vec4(texture(picture, uv).rgb, 1.0); }`));
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return null;
    gl.useProgram(program);
    gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
    for (const side of [gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T]) gl.texParameteri(gl.TEXTURE_2D, side, gl.CLAMP_TO_EDGE);
    for (const side of [gl.TEXTURE_MIN_FILTER, gl.TEXTURE_MAG_FILTER]) gl.texParameteri(gl.TEXTURE_2D, side, gl.LINEAR);
    return {
      name: 'webgl',
      paint(video) {
        if (gl.isContextLost()) throw new Error('lost');
        gl.viewport(0, 0, gl.drawingBufferWidth, gl.drawingBufferHeight);
        // Throws for a video of another site that doesn't allow reading it
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, video);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
      },
      close() { gl.getExtension('WEBGL_lose_context')?.loseContext(); },
    };
  }

  // Slower with large pictures, but shows any video the page itself can show
  function plainPainter(canvas) {
    const context = canvas.getContext('2d', { alpha: false });
    return context && {
      name: '2d',
      paint(video) { context.drawImage(video, 0, 0, canvas.width, canvas.height); },
      close() {},
    };
  }

  const important = (element, styles) => {
    for (const [name, value] of Object.entries(styles)) element.style.setProperty(name, value, 'important');
  };

  class Mirror {
    constructor(video, whole, maxSide) {
      this.video = video;
      this.whole = whole;
      this.maxSide = maxSide;
      this.painted = 0;
      this.plain = false;
      this.alive = true;
      this.setUp();
      this.step = () => {
        if (!this.alive) return;
        this.paint();
        this.wait();
      };
      if (video.readyState >= 2) this.paint();
      this.wait();
    }

    wait() {
      if (this.video.requestVideoFrameCallback) {
        this.handle = this.video.requestVideoFrameCallback(this.step);
      } else {
        this.handle = requestAnimationFrame(this.step);
      }
    }

    again() {
      if (this.video.cancelVideoFrameCallback) this.video.cancelVideoFrameCallback(this.handle);
      this.step();
    }

    setUp() {
      this.canvas = document.createElement('canvas');
      this.canvas.setAttribute('aria-hidden', 'true');
      if (this.whole) {
        important(this.canvas, {
          position: 'fixed', left: '0', top: '0', width: '100vw', height: '100vh', 'max-width': 'none',
          'max-height': 'none', margin: '0', padding: '0', border: '0', transform: 'none', opacity: '1',
          display: 'block', visibility: 'visible', 'object-fit': 'fill', background: '#000',
          'z-index': '2147483647', 'pointer-events': 'none',
        });
        document.documentElement.append(this.canvas);
      } else {
        // Behind the video, whose own picture the player can't see: a video's
        // built-in controls stay visible that way
        const style = getComputedStyle(this.video);
        this.before = { position: this.video.style.position, background: this.video.style.background };
        if (style.position === 'static') this.video.style.position = 'relative';
        this.video.style.background = 'transparent';
        important(this.canvas, {
          position: 'absolute', margin: '0', padding: '0', border: '0', 'pointer-events': 'none',
          'max-width': 'none', 'max-height': 'none',
          'object-fit': style.objectFit, 'object-position': style.objectPosition,
          transform: style.transform, 'z-index': style.zIndex,
        });
        this.video.before(this.canvas);
      }
      this.fit();
      this.painter = (this.plain ? null : webglPainter(this.canvas)) ?? plainPainter(this.canvas);
    }

    // The canvas follows the video's size, and its place in the page
    fit() {
      const v = this.video, c = this.canvas;
      let width = v.videoWidth, height = v.videoHeight;
      if (!width || !height) return false;
      let limit = this.maxSide / Math.max(width, height);
      if (!this.whole) {
        const boxWidth = v.offsetWidth, boxHeight = v.offsetHeight;
        limit = Math.min(limit, 2 * Math.max(boxWidth / width, boxHeight / height));
        const place = [v.offsetLeft, v.offsetTop, boxWidth, boxHeight].join();
        if (place !== this.place) {
          this.place = place;
          important(c, { left: v.offsetLeft + 'px', top: v.offsetTop + 'px',
                         width: boxWidth + 'px', height: boxHeight + 'px' });
        }
      }
      if (limit < 1) {
        width = Math.max(2, Math.round(width * limit));
        height = Math.max(2, Math.round(height * limit));
      }
      if (c.width !== width || c.height !== height) {
        c.width = width;
        c.height = height;
        this.announced = false;
      }
      return true;
    }

    paint() {
      if (!this.fit()) return;
      try {
        this.painter.paint(this.video);
      } catch (error) {
        if (this.plain) {
          if (this.whole && !this.failed) { this.failed = true; send('failed', { why: String(error) }); }
          return;
        }
        // A canvas keeps the kind it started with: begin again with a plain one
        this.plain = true;
        this.painter.close();
        this.canvas.remove();
        this.restore();
        this.place = null;
        this.setUp();
        this.paint();
        return;
      }
      this.painted += 1;
      if (this.whole && !this.announced) {
        this.announced = true;
        send('watching', { id: ids.get(this.video), width: this.canvas.width, height: this.canvas.height,
                           kind: this.painter.name });
      }
    }

    restore() {
      if (!this.before) return;
      this.video.style.position = this.before.position;
      this.video.style.background = this.before.background;
    }

    close() {
      this.alive = false;
      if (this.video.cancelVideoFrameCallback) this.video.cancelVideoFrameCallback(this.handle);
      else cancelAnimationFrame(this.handle);
      this.painter?.close();
      this.canvas.remove();
      this.restore();
    }
  }

  // MARK: Videos in their own place

  const inPlace = new Map(); // video -> Mirror

  function shows(v) {
    if (!v.isConnected || !v.videoWidth || v.readyState < 2) return false;
    const box = v.getBoundingClientRect();
    if (box.width < 60 || box.height < 34 || box.bottom < 0 || box.right < 0
        || box.top > innerHeight || box.left > innerWidth) return false;
    const style = getComputedStyle(v);
    return style.visibility !== 'hidden' && Number(style.opacity) > 0.01;
  }

  function updateInPlace() {
    // The largest few: a page of moving previews would use up the WebGL contexts
    const wanted = new Set(inHeadset && !watching ? videos().filter(shows)
      .sort((a, b) => b.offsetWidth * b.offsetHeight - a.offsetWidth * a.offsetHeight).slice(0, 4) : []);
    for (const [video, mirror] of inPlace) {
      // A page that rebuilds its player may have thrown the canvas away
      if (!wanted.has(video) || !mirror.canvas.isConnected) {
        mirror.close();
        inPlace.delete(video);
      }
    }
    for (const video of wanted) {
      if (inPlace.has(video)) inPlace.get(video).fit();
      else inPlace.set(video, new Mirror(video, false, 2560));
    }
  }

  // MARK: A video inside a frame of the page

  // The frame has to cover the page for its video to. Pages above it do that
  // when asked, but only right after the player announced it (arm)
  let armedUntil = 0, grown = null;
  function shrink() {
    if (!grown) return;
    grown.element.style.cssText = grown.style;
    grown = null;
  }
  addEventListener('message', (event) => {
    const wish = event.data?.__vrplayer;
    if (wish !== 'grow' && wish !== 'shrink') return;
    event.stopImmediatePropagation();
    const element = [...document.querySelectorAll('iframe')].find((f) => f.contentWindow === event.source);
    if (!element) return;
    if (wish === 'shrink') {
      if (grown?.element === element) { shrink(); if (!isTop) parent.postMessage({ __vrplayer: 'shrink' }, '*'); }
      return;
    }
    if (performance.now() > armedUntil) return;
    shrink();
    grown = { element, style: element.style.cssText };
    important(element, {
      position: 'fixed', left: '0', top: '0', width: '100vw', height: '100vh', 'max-width': 'none',
      'max-height': 'none', margin: '0', padding: '0', border: '0', transform: 'none',
      'z-index': '2147483647', background: '#000',
    });
    if (!isTop) parent.postMessage({ __vrplayer: 'grow' }, '*');
  }, true);

  // MARK: The site's own full-screen button

  // In the headset it means "Watch in VR"
  for (const [proto, names] of [
    [Element.prototype, ['requestFullscreen', 'webkitRequestFullscreen', 'webkitRequestFullScreen']],
    [HTMLVideoElement.prototype, ['webkitEnterFullscreen', 'webkitEnterFullScreen']],
  ]) {
    for (const name of names) {
      const original = proto[name];
      if (typeof original !== 'function') continue;
      proto[name] = function () {
        if (!inHeadset) return original.apply(this, arguments);
        send('fullscreen');
        return Promise.resolve();
      };
    }
  }

  // Dragging a link or picture would start a Mac drag that nobody can see
  addEventListener('dragstart', (event) => { if (inHeadset) event.preventDefault(); }, true);

  // YouTube keeps a volume of its own and would put it back over ours
  function setVolume(v, value) {
    const player = onYouTube && document.getElementById('movie_player');
    if (player?.setVolume && player.contains(v)) {
      try {
        player.unMute?.();
        player.setVolume(Math.round(value * 100));
        return;
      } catch { /* do it by hand */ }
    }
    v.muted = false;
    v.volume = value;
  }

  // MARK: Text fields

  // Whether the page is being typed into: the headset has a keyboard for that
  const plain = ['button', 'checkbox', 'color', 'file', 'hidden', 'image', 'radio', 'range', 'reset', 'submit'];
  function field() {
    let e = document.activeElement;
    while (e?.shadowRoot?.activeElement) e = e.shadowRoot.activeElement;
    if (!e || e.readOnly || e.disabled) return null;
    const typed = e instanceof HTMLTextAreaElement || e.isContentEditable
      || (e instanceof HTMLInputElement && !plain.includes(e.type));
    return typed ? e : null;
  }
  let typing = false;
  const noteTyping = (again) => setTimeout(() => {
    const now = !!field();
    if (now !== typing || (now && again)) send('typing', { on: now });
    typing = now;
  }, 60);
  addEventListener('focusin', () => noteTyping(false), true);
  addEventListener('focusout', () => noteTyping(false), true);
  // Clicked again after the keyboard was put away
  addEventListener('click', () => noteTyping(true), true);

  // MARK: What the player asks for

  let lent = null; // the body's own bottom padding while the keyboard is up
  const api = {
    mode(headset) {
      inHeadset = headset;
      if (!headset) api.unwatch();
      updateInPlace();
      lastReport = '';
      report();
    },
    arm() { armedUntil = performance.now() + 3000; },
    watch(id, maxSide) {
      const video = byId(id);
      if (!video || !video.videoWidth) return false;
      api.unwatch();
      if (!isTop) parent.postMessage({ __vrplayer: 'grow' }, '*');
      watching = new Mirror(video, true, maxSide);
      updateInPlace();
      return true;
    },
    unwatch() {
      if (!watching) return;
      watching.close();
      watching = null;
      if (!isTop) parent.postMessage({ __vrplayer: 'shrink' }, '*');
      updateInPlace();
    },
    // The keyboard covers the page below this line: bring the field above it
    reveal(free) {
      const e = field();
      if (!e) return;
      const below = () => e.getBoundingClientRect().bottom - (free - 12);
      if (below() <= 0) return;
      // Room to scroll up even at the end of the page
      if (document.body && lent === null) {
        lent = document.body.style.paddingBottom;
        document.body.style.paddingBottom = innerHeight - free + 'px';
      }
      scrollBy({ top: below() + free / 3, behavior: 'instant' });
      if (below() > 0) e.scrollIntoView({ block: 'start', behavior: 'instant' });
    },
    settle() {
      if (lent === null) return;
      document.body.style.paddingBottom = lent;
      lent = null;
    },
    control(id, what, value) {
      const v = byId(id);
      if (!v) return;
      if (what === 'play') v.play().catch(() => {});
      else if (what === 'pause') v.pause();
      else if (what === 'seek') v.currentTime = Math.max(0, Math.min(value, Number.isFinite(v.duration) ? v.duration - 0.2 : value));
      else if (what === 'volume') setVolume(v, Math.max(0, Math.min(1, value)));
      else if (what === 'rate') v.playbackRate = value;
      report();
    },
  };
  Object.defineProperty(window, '__vrplayer', { value: Object.freeze(api) });

  // A video that plays on while its picture stands still: the page (or macOS)
  // dropped our place in the queue for its frames. Line up again
  let seen = { painted: -1, time: 0, since: 0 };
  function unstick() {
    const v = watching?.video;
    if (!v || v.paused || v.readyState < 3) { seen.painted = -1; return; }
    const now = performance.now();
    if (watching.painted !== seen.painted) { seen = { painted: watching.painted, time: v.currentTime, since: now }; return; }
    if (now - seen.since > 1000 && v.currentTime > seen.time + 0.3) {
      seen.since = now;
      send('stuck');
      watching.again();
    }
  }

  setInterval(() => { updateInPlace(); unstick(); report(); }, 250);
  let counted = 0;
  setInterval(() => {
    if (!watching) { counted = 0; return; }
    send('rate', { pictures: (watching.painted - counted) / 5, kind: watching.painter?.name ?? '' });
    counted = watching.painted;
  }, 5000);
  send('hello');
})();
