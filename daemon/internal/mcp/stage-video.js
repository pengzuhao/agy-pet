(function (globalScope) {
  'use strict';

  const DEFAULT_REF_FOOT_Y = 0.935;

  const VS_WEBGL2 = `#version 300 es
const vec2 POS[4] = vec2[](
  vec2(-1.0, -1.0),
  vec2( 1.0, -1.0),
  vec2(-1.0,  1.0),
  vec2( 1.0,  1.0)
);
const vec2 UV[4] = vec2[](
  vec2(0.0, 1.0),
  vec2(1.0, 1.0),
  vec2(0.0, 0.0),
  vec2(1.0, 0.0)
);
out vec2 vUv;
void main() {
  gl_Position = vec4(POS[gl_VertexID], 0.0, 1.0);
  vUv = UV[gl_VertexID];
}`;

  const FS_WEBGL2 = `#version 300 es
precision mediump float;
in vec2 vUv;
uniform sampler2D uTexA;
uniform sampler2D uTexB;
uniform vec4 uAlignA;
uniform vec4 uAlignB;
uniform vec4 uParams;
out vec4 outColor;

vec4 sampleStackedAligned(sampler2D t, vec2 uv, vec4 al, float refFootY) {
  if (al.w < 0.5) return vec4(0.0);
  float sc = max(0.25, al.x);
  vec2 suv = vec2((uv.x - 0.5) / sc + al.y, (uv.y - refFootY) / sc + al.z);
  if (suv.x < 0.002 || suv.x > 0.998 || suv.y < 0.002 || suv.y > 0.998) {
    return vec4(0.0);
  }
  vec3 rgb = texture(t, vec2(suv.x, suv.y * 0.5)).rgb;
  float a = smoothstep(0.02, 0.98, clamp(texture(t, vec2(suv.x, 0.5 + suv.y * 0.5)).r, 0.0, 1.0));
  return vec4(rgb * a, a);
}

void main() {
  vec2 uv = vec2(uParams.y > 0.5 ? (1.0 - vUv.x) : vUv.x, vUv.y);
  float refFootY = uParams.z;
  vec4 ca = sampleStackedAligned(uTexA, uv, uAlignA, refFootY);
  vec4 cb = sampleStackedAligned(uTexB, uv, uAlignB, refFootY);
  outColor = mix(ca, cb, clamp(uParams.x, 0.0, 1.0));
}`;

  const VS_WEBGL1 = `
attribute vec2 aPos;
varying vec2 vUv;
void main() {
  vUv = vec2(aPos.x * 0.5 + 0.5, 0.5 - aPos.y * 0.5);
  gl_Position = vec4(aPos, 0.0, 1.0);
}`;

  const FS_WEBGL1 = `
precision mediump float;
varying vec2 vUv;
uniform sampler2D uTexA;
uniform sampler2D uTexB;
uniform vec4 uAlignA;
uniform vec4 uAlignB;
uniform vec4 uParams;

vec4 sampleStackedAligned(sampler2D t, vec2 uv, vec4 al, float refFootY) {
  if (al.w < 0.5) return vec4(0.0);
  float sc = max(0.25, al.x);
  vec2 suv = vec2((uv.x - 0.5) / sc + al.y, (uv.y - refFootY) / sc + al.z);
  if (suv.x < 0.002 || suv.x > 0.998 || suv.y < 0.002 || suv.y > 0.998) {
    return vec4(0.0);
  }
  vec3 rgb = texture2D(t, vec2(suv.x, suv.y * 0.5)).rgb;
  float a = smoothstep(0.02, 0.98, clamp(texture2D(t, vec2(suv.x, 0.5 + suv.y * 0.5)).r, 0.0, 1.0));
  return vec4(rgb * a, a);
}

void main() {
  vec2 uv = vec2(uParams.y > 0.5 ? (1.0 - vUv.x) : vUv.x, vUv.y);
  float refFootY = uParams.z;
  vec4 ca = sampleStackedAligned(uTexA, uv, uAlignA, refFootY);
  vec4 cb = sampleStackedAligned(uTexB, uv, uAlignB, refFootY);
  gl_FragColor = mix(ca, cb, clamp(uParams.x, 0.0, 1.0));
}`;

  function computeAlignVector(slot, clipAlign, refFootY) {
    const fallbackFootY = Number.isFinite(refFootY) ? refFootY : DEFAULT_REF_FOOT_Y;
    const has = slot && slot.hasFrame ? 1.0 : 0.0;
    if (!has) return [1.0, 0.5, fallbackFootY, 0.0];

    const clips = clipAlign && clipAlign.clips;
    const entry = clips && slot.clip ? clips[slot.clip] : null;
    if (!Array.isArray(entry) || entry.length < 6) {
      return [1.0, 0.5, fallbackFootY, 1.0];
    }

    const v = slot.video;
    const dur = v && Number.isFinite(v.duration) && v.duration > 0.1 ? v.duration : 0;
    const cur = v && Number.isFinite(v.currentTime) ? v.currentTime : 0;
    const p = dur > 0 ? Math.max(0.0, Math.min(1.0, cur / dur)) : 0.0;
    const sc = Number(entry[0]) + (Number(entry[3]) - Number(entry[0])) * p;
    const cx = Number(entry[1]) + (Number(entry[4]) - Number(entry[1])) * p;
    const fy = Number(entry[2]) + (Number(entry[5]) - Number(entry[2])) * p;
    if (!Number.isFinite(sc) || !Number.isFinite(cx) || !Number.isFinite(fy)) {
      return [1.0, 0.5, fallbackFootY, 1.0];
    }
    return [sc, cx, fy, 1.0];
  }

  /**
   * Dual-slot WebGL2 (with WebGL1 fallback) stacked-alpha video renderer.
   *
   * Energy & GPU optimizations:
   * - Dirty-frame GPU upload gating via video.requestVideoFrameCallback (currentTime fallback)
   * - Active-slot-only gl.texImage2D upload when not crossfading
   * - Redundant draw skip when no new frame, mix, flipX, align, or canvas resize occurred
   * - Automatic pause on document.hidden and low-FPS / keyframe pause during sleeping state
   * - Exact macOS NativeMetalPetView.swift parity for clipAlign and flipX
   */
  class StackedAlphaRenderer {
    constructor(canvas, options) {
      const opts = options || {};
      this.canvas = canvas;
      this.fadeDurationMs = Math.max(50, Number(opts.fadeDurationMs) || 240);
      this.maxDpr = Math.max(1, Number(opts.maxDpr) || 2);
      this.minSize = Math.max(1, Number(opts.minSize) || 1);
      this.maxSize = Math.max(0, Number(opts.maxSize) || 0);
      this.sleepFps = Math.max(1, Number(opts.sleepFps) || 2);
      this.defaultRefFootY = Number.isFinite(opts.defaultRefFootY) ? opts.defaultRefFootY : DEFAULT_REF_FOOT_Y;

      this.gl = null;
      this.isWebGL2 = false;
      this.prog = null;
      this.vao = null;
      this.quadBuf = null;
      this.aPos = -1;
      this.uniforms = {};
      this.slots = [];

      this.activeSlot = 0;
      this.fadeTargetSlot = -1;
      this.fading = false;
      this.fadeWaitingForFrame = false;
      this.fadeStart = 0;
      this.fadeWaitStart = 0;
      this.playToken = 0;

      this.active = false;
      this.rafId = 0;
      this.flipX = false;
      this.clipAlign = null;
      this.refFootY = this.defaultRefFootY;

      this.sleeping = false;
      this.canSleepPause = true;
      this.sleepTargetClip = '';
      this._sleepPaused = false;
      this._sleepIntervalMs = Math.round(1000 / this.sleepFps);
      this._lastSleepTickMs = 0;
      this._hiddenPaused = typeof document !== 'undefined' ? !!document.hidden : false;

      this._lastMix = -1;
      this._lastFlip = null;
      this._lastAlignKey = '';
      this._lastDrawnSlot = -1;
      this._forceDraw = false;

      this.onEnded = null;
      this.onError = null;
      this.onPlaying = null;

      this._boundTick = (now) => this._tick(now);
      this._boundVisChange = () => this._handleVisibilityChange();
      this._boundResize = () => this.requestRedraw();
      if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
        document.addEventListener('visibilitychange', this._boundVisChange);
      }
      if (typeof window !== 'undefined' && typeof window.addEventListener === 'function') {
        window.addEventListener('resize', this._boundResize);
      }
    }

    init() {
      if (this.gl) return true;
      if (!this.canvas) return false;

      let gl = this.canvas.getContext('webgl2', {
        alpha: true,
        premultipliedAlpha: true,
        antialias: true,
        powerPreference: 'low-power'
      });
      if (gl) {
        this.isWebGL2 = true;
      } else {
        gl = this.canvas.getContext('webgl', {
          alpha: true,
          premultipliedAlpha: true,
          antialias: true,
          powerPreference: 'low-power'
        });
        this.isWebGL2 = false;
      }
      if (!gl) return false;
      this.gl = gl;

      const compile = (type, src) => {
        const sh = gl.createShader(type);
        gl.shaderSource(sh, src);
        gl.compileShader(sh);
        return sh;
      };
      const prog = gl.createProgram();
      gl.attachShader(prog, compile(gl.VERTEX_SHADER, this.isWebGL2 ? VS_WEBGL2 : VS_WEBGL1));
      gl.attachShader(prog, compile(gl.FRAGMENT_SHADER, this.isWebGL2 ? FS_WEBGL2 : FS_WEBGL1));
      gl.linkProgram(prog);
      this.prog = prog;

      if (this.isWebGL2) {
        this.vao = gl.createVertexArray();
      } else {
        this.aPos = gl.getAttribLocation(prog, 'aPos');
        const buf = gl.createBuffer();
        gl.bindBuffer(gl.ARRAY_BUFFER, buf);
        gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
        this.quadBuf = buf;
      }

      this.uniforms = {
        uTexA: gl.getUniformLocation(prog, 'uTexA'),
        uTexB: gl.getUniformLocation(prog, 'uTexB'),
        uAlignA: gl.getUniformLocation(prog, 'uAlignA'),
        uAlignB: gl.getUniformLocation(prog, 'uAlignB'),
        uParams: gl.getUniformLocation(prog, 'uParams')
      };

      // Output is already premultiplied (rgb * a, a) over a cleared transparent buffer.
      gl.disable(gl.BLEND);
      this.slots = [this._createSlot(0), this._createSlot(1)];
      return true;
    }

    _createSlot(index) {
      const gl = this.gl;
      const video = document.createElement('video');
      video.muted = true;
      video.loop = true;
      video.playsInline = true;
      video.crossOrigin = 'anonymous';
      video.preload = 'auto';

      const tex = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, tex);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0, 0, 0, 0]));

      const slot = {
        index,
        video,
        tex,
        clip: '',
        url: '',
        token: 0,
        rate: 1.0,
        ready: false,
        hasFrame: false,
        dirty: false,
        lastUploadedTime: -1,
        rvfcHandle: 0,
        endedFired: false,
        onEnded: null,
        onError: null,
        onPlaying: null
      };

      video.addEventListener('loadeddata', () => {
        if (slot.token !== this.playToken && slot.index !== this.activeSlot) return;
        if (video.readyState >= 2) {
          slot.dirty = true;
        }
      });

      video.addEventListener('seeked', () => {
        if (video.readyState >= 2) {
          slot.dirty = true;
        }
      });

      video.addEventListener('playing', () => {
        if (slot.token !== this.playToken && slot.index !== this.activeSlot) return;
        if (video.readyState >= 2) {
          slot.dirty = true;
        }
        this._armRVFC(slot);
        if (typeof slot.onPlaying === 'function') slot.onPlaying(slot);
        if (typeof this.onPlaying === 'function') this.onPlaying(slot);
      });

      video.addEventListener('ended', () => {
        if (slot.token !== this.playToken || slot.endedFired) return;
        slot.endedFired = true;
        const cb = slot.onEnded;
        slot.onEnded = null;
        if (typeof cb === 'function') {
          cb();
        } else if (typeof this.onEnded === 'function') {
          this.onEnded(slot);
        }
      });

      video.addEventListener('error', () => {
        if (!slot.url) return;
        if (slot.token !== this.playToken && slot.index !== this.activeSlot) return;
        const cb = slot.onError;
        if (typeof cb === 'function') {
          cb();
        } else if (typeof this.onError === 'function') {
          this.onError(slot);
        }
      });

      return slot;
    }

    _cancelRVFC(slot) {
      if (!slot || !slot.rvfcHandle) return;
      if (slot.video && typeof slot.video.cancelVideoFrameCallback === 'function') {
        try {
          slot.video.cancelVideoFrameCallback(slot.rvfcHandle);
        } catch (_e) {}
      }
      slot.rvfcHandle = 0;
    }

    _armRVFC(slot) {
      if (!slot || !slot.video) return;
      if (typeof slot.video.requestVideoFrameCallback !== 'function') return;
      if (slot.rvfcHandle || !this.active || this._hiddenPaused || this._sleepPaused) return;
      const expectedToken = slot.token;
      slot.rvfcHandle = slot.video.requestVideoFrameCallback(() => {
        slot.rvfcHandle = 0;
        if (!this.active || this._hiddenPaused) return;
        if (slot.token !== expectedToken) return;
        slot.dirty = true;
        if (!this._sleepPaused && !slot.video.paused) {
          this._armRVFC(slot);
        }
      });
    }

    _deactivateSlot(slot) {
      if (!slot) return;
      this._cancelRVFC(slot);
      try {
        slot.video.pause();
      } catch (_e) {}
      slot.ready = false;
      slot.hasFrame = false;
      slot.dirty = false;
      slot.lastUploadedTime = -1;
      slot.onEnded = null;
      slot.onError = null;
      slot.onPlaying = null;
    }

    setClipAlign(clipAlign) {
      this.clipAlign = clipAlign && typeof clipAlign === 'object' ? clipAlign : null;
      const refY = this.clipAlign && Number(this.clipAlign.refFootY);
      this.refFootY = Number.isFinite(refY) && refY > 0 && refY <= 1.2 ? refY : this.defaultRefFootY;
      this.requestRedraw();
    }

    setFlipX(flip) {
      const next = !!flip;
      if (this.flipX !== next) {
        this.flipX = next;
        this.requestRedraw();
      }
    }

    requestRedraw() {
      this._forceDraw = true;
      if (this.active && !this._hiddenPaused) {
        this._startLoop();
      }
    }

    setPlaybackRate(rate) {
      const clamped = Math.max(0.5, Math.min(2.5, Number(rate) || 1.0));
      const active = this.slots[this.activeSlot];
      if (active && active.video) {
        active.rate = clamped;
        active.video.playbackRate = clamped;
      }
      if (this.fadeTargetSlot === 0 || this.fadeTargetSlot === 1) {
        const target = this.slots[this.fadeTargetSlot];
        if (target && target.video) {
          target.rate = clamped;
          target.video.playbackRate = clamped;
        }
      }
    }

    setSleeping(sleeping, options) {
      const next = !!sleeping;
      const opts = (options && typeof options === 'object') ? options : null;
      const nextCanPause = next
        ? (opts && typeof opts.canPause === 'boolean' ? opts.canPause : true)
        : true;
      const nextTargetClip = next
        ? (opts && typeof opts.targetClip === 'string' ? opts.targetClip : '')
        : '';

      const stateChanged = this.sleeping !== next;
      const gateChanged = this.canSleepPause !== nextCanPause || this.sleepTargetClip !== nextTargetClip;
      this.sleeping = next;
      this.canSleepPause = nextCanPause;
      this.sleepTargetClip = nextTargetClip;

      if (!next) {
        if (stateChanged || this._sleepPaused) {
          this._wakeFromSleep();
        }
        return;
      }

      if (!nextCanPause && this._sleepPaused) {
        // Outgoing transition or clip playback requires decode to remain running.
        this._wakeFromSleep();
        return;
      }

      if (stateChanged || gateChanged) {
        this._lastSleepTickMs = 0;
        if (this.active && !this._hiddenPaused && !this._sleepPaused) {
          this._startLoop();
        }
      }
    }

    _wakeFromSleep() {
      const wasPaused = this._sleepPaused;
      this._sleepPaused = false;
      this._lastSleepTickMs = 0;
      if (!this.active || this._hiddenPaused) return;
      const cur = this.slots[this.activeSlot];
      if (wasPaused && cur && cur.video && cur.ready && !cur.endedFired) {
        cur.video.playbackRate = cur.rate || 1.0;
        cur.video.play().catch(() => {});
        cur.dirty = true;
        this._armRVFC(cur);
      }
      this._forceDraw = true;
      this._startLoop();
    }

    _engageSleepPause() {
      if (this._sleepPaused || !this.sleeping || !this.canSleepPause) return;
      this._sleepPaused = true;
      if (this.rafId) {
        cancelAnimationFrame(this.rafId);
        this.rafId = 0;
      }
      for (let i = 0; i < this.slots.length; i++) {
        this._cancelRVFC(this.slots[i]);
        try {
          this.slots[i].video.pause();
        } catch (_e) {}
      }
    }

    _canEngageSleepPauseNow() {
      if (!this.sleeping || !this.canSleepPause || this._sleepPaused || this.fading || this.fadeWaitingForFrame) {
        return false;
      }
      const cur = this.slots[this.activeSlot];
      if (!cur || !cur.hasFrame || !cur.ready) return false;
      if (this.sleepTargetClip && cur.clip !== this.sleepTargetClip) return false;
      return true;
    }

    getActiveOrPendingSlot() {
      if ((this.fadeWaitingForFrame || this.fading) && (this.fadeTargetSlot === 0 || this.fadeTargetSlot === 1)) {
        return this.slots[this.fadeTargetSlot];
      }
      return this.slots[this.activeSlot] || null;
    }

    play(url, optsOrLoop) {
      if (!url) {
        this.stop();
        return false;
      }
      if (!this.init()) return false;

      const opts = typeof optsOrLoop === 'boolean'
        ? { loop: optsOrLoop }
        : (optsOrLoop || {});
      const clip = opts.clip || '';
      const loop = opts.loop !== false;
      const forceReplay = !!opts.forceReplay;
      const immediate = !!opts.immediate;
      const rate = Math.max(0.5, Math.min(2.5, Number(opts.rate) || 1.0));
      const onEnded = typeof opts.onEnded === 'function' ? opts.onEnded : null;
      const onError = typeof opts.onError === 'function' ? opts.onError : null;
      const onPlaying = typeof opts.onPlaying === 'function' ? opts.onPlaying : null;

      // Wake sleep pause whenever a new clip is explicitly played so it decodes & renders cleanly.
      this._sleepPaused = false;

      const cur = this.slots[this.activeSlot];
      if (!forceReplay && !this.fading && !this.fadeWaitingForFrame &&
          cur && cur.ready && cur.url === url && cur.token === this.playToken) {
        cur.clip = clip || cur.clip;
        cur.rate = rate;
        cur.video.loop = loop;
        cur.video.playbackRate = rate;
        cur.onEnded = onEnded;
        cur.onError = onError;
        cur.onPlaying = onPlaying;
        cur.endedFired = false;
        this.active = true;
        if (!this._hiddenPaused) {
          if (cur.video.paused) cur.video.play().catch(() => {});
          this._armRVFC(cur);
          this._startLoop();
        }
        return true;
      }

      // If we were mid-crossfade past halfway with a visible target frame, promote it cleanly.
      if (!immediate && this.fading && (this.fadeTargetSlot === 0 || this.fadeTargetSlot === 1)) {
        const target = this.slots[this.fadeTargetSlot];
        const elapsed = performance.now() - this.fadeStart;
        if (target && target.hasFrame && elapsed >= this.fadeDurationMs * 0.5) {
          const prev = this.slots[this.activeSlot];
          this.activeSlot = this.fadeTargetSlot;
          this._deactivateSlot(prev);
        }
      }

      this.playToken += 1;
      const token = this.playToken;

      const useImmediate = immediate || !cur || !cur.hasFrame;
      const targetIdx = useImmediate ? this.activeSlot : (1 - this.activeSlot);
      const slot = this.slots[targetIdx];

      this._cancelRVFC(slot);
      slot.clip = clip;
      slot.url = url;
      slot.token = token;
      slot.rate = rate;
      slot.ready = false;
      slot.hasFrame = false;
      slot.dirty = false;
      slot.lastUploadedTime = -1;
      slot.endedFired = false;
      slot.onEnded = onEnded;
      slot.onError = onError;
      slot.onPlaying = onPlaying;

      if (useImmediate) {
        this.fading = false;
        this.fadeWaitingForFrame = false;
        this.fadeTargetSlot = -1;
        this._deactivateSlot(this.slots[1 - targetIdx]);
      } else {
        this.fading = false;
        this.fadeWaitingForFrame = true;
        this.fadeTargetSlot = targetIdx;
        this.fadeWaitStart = performance.now();
      }

      const v = slot.video;
      v.loop = loop;
      v.playbackRate = rate;
      v.oncanplay = () => {
        if (slot.token !== this.playToken || slot.ready) return;
        slot.ready = true;
        slot.dirty = true;
        v.playbackRate = slot.rate;
        if (!this._hiddenPaused) {
          v.play().catch(() => {});
          this._armRVFC(slot);
        }
      };

      v.src = url;
      v.load();

      this.active = true;
      this._forceDraw = true;
      if (!this._hiddenPaused) {
        this._startLoop();
      }
      return true;
    }

    stop() {
      this.active = false;
      this.fading = false;
      this.fadeWaitingForFrame = false;
      this.fadeTargetSlot = -1;
      this._sleepPaused = false;
      if (this.rafId) {
        cancelAnimationFrame(this.rafId);
        this.rafId = 0;
      }
      for (let i = 0; i < this.slots.length; i++) {
        const s = this.slots[i];
        this._deactivateSlot(s);
        s.url = '';
        s.clip = '';
        try {
          s.video.removeAttribute('src');
          s.video.load();
        } catch (_e) {}
      }
      if (this.gl) {
        this.gl.clearColor(0, 0, 0, 0);
        this.gl.clear(this.gl.COLOR_BUFFER_BIT);
      }
      this._lastMix = -1;
      this._lastDrawnSlot = -1;
    }

    destroy() {
      this.stop();
      if (typeof document !== 'undefined' && typeof document.removeEventListener === 'function') {
        document.removeEventListener('visibilitychange', this._boundVisChange);
      }
      if (typeof window !== 'undefined' && typeof window.removeEventListener === 'function') {
        window.removeEventListener('resize', this._boundResize);
      }
      if (this.gl) {
        for (let i = 0; i < this.slots.length; i++) {
          if (this.slots[i].tex) this.gl.deleteTexture(this.slots[i].tex);
        }
        if (this.prog) this.gl.deleteProgram(this.prog);
        if (this.vao && this.isWebGL2) this.gl.deleteVertexArray(this.vao);
        if (this.quadBuf) this.gl.deleteBuffer(this.quadBuf);
      }
      this.slots = [];
      this.gl = null;
    }

    _handleVisibilityChange() {
      const hidden = typeof document !== 'undefined' && !!document.hidden;
      if (hidden === this._hiddenPaused) return;
      this._hiddenPaused = hidden;
      if (hidden) {
        if (this.rafId) {
          cancelAnimationFrame(this.rafId);
          this.rafId = 0;
        }
        for (let i = 0; i < this.slots.length; i++) {
          this._cancelRVFC(this.slots[i]);
          try {
            this.slots[i].video.pause();
          } catch (_e) {}
        }
      } else if (this.active) {
        const active = this.slots[this.activeSlot];
        if (!this._sleepPaused && active && active.ready && !active.endedFired) {
          active.video.play().catch(() => {});
          active.dirty = true;
          this._armRVFC(active);
        }
        if ((this.fading || this.fadeWaitingForFrame) && (this.fadeTargetSlot === 0 || this.fadeTargetSlot === 1)) {
          const target = this.slots[this.fadeTargetSlot];
          if (target && target.ready && !target.endedFired) {
            target.video.play().catch(() => {});
            target.dirty = true;
            this._armRVFC(target);
          }
        }
        this._forceDraw = true;
        this._startLoop();
      }
    }

    _startLoop() {
      if (this.rafId || !this.active || this._hiddenPaused) return;
      if (this._sleepPaused && !this._forceDraw) return;
      this.rafId = requestAnimationFrame(this._boundTick);
    }

    _uploadSlotIfDirty(slot) {
      if (!slot || !slot.video || !slot.ready) return false;
      const v = slot.video;
      if (v.readyState < 2 || v.videoWidth <= 0) return false;

      const hasRVFC = typeof v.requestVideoFrameCallback === 'function';
      const timeChanged = v.currentTime !== slot.lastUploadedTime;
      if (!slot.dirty) {
        if (hasRVFC) {
          // With requestVideoFrameCallback, only upload on first frame or when rvfc marks dirty.
          if (slot.hasFrame) return false;
        } else if (!timeChanged && slot.hasFrame) {
          return false;
        }
      }

      try {
        this.gl.bindTexture(this.gl.TEXTURE_2D, slot.tex);
        this.gl.texImage2D(this.gl.TEXTURE_2D, 0, this.gl.RGBA, this.gl.RGBA, this.gl.UNSIGNED_BYTE, v);
      } catch (_e) {
        return false;
      }
      slot.dirty = false;
      slot.hasFrame = true;
      slot.lastUploadedTime = v.currentTime;
      return true;
    }

    _tick(now) {
      this.rafId = 0;
      if (!this.active || this._hiddenPaused) {
        return;
      }

      // When paused in steady-state sleep, only run on explicit redraw requests (resize / _forceDraw).
      if (this._sleepPaused && !this._forceDraw) {
        return;
      }

      this._render(now);

      if (this.active && !this._hiddenPaused && (!this._sleepPaused || this._forceDraw)) {
        this.rafId = requestAnimationFrame(this._boundTick);
      }
    }

    _render(now) {
      const gl = this.gl;
      const canvas = this.canvas;
      if (!gl || !this.prog || !canvas || this.slots.length < 2) return;

      const slot0 = this.slots[0];
      const slot1 = this.slots[1];
      const need0 = (this.activeSlot === 0) ||
        ((this.fading || this.fadeWaitingForFrame) && this.fadeTargetSlot === 0);
      const need1 = (this.activeSlot === 1) ||
        ((this.fading || this.fadeWaitingForFrame) && this.fadeTargetSlot === 1);

      // Active-slot-only upload when not crossfading; both slots only during active crossfade/handoff
      const uploaded0 = need0 ? this._uploadSlotIfDirty(slot0) : false;
      const uploaded1 = need1 ? this._uploadSlotIfDirty(slot1) : false;

      const has0 = need0 && slot0.hasFrame;
      const has1 = need1 && slot1.hasFrame;
      if (!has0 && !has1) return;

      // Transition from waiting-for-first-frame -> crossfade
      if (this.fadeWaitingForFrame) {
        const targetReady = (this.fadeTargetSlot === 0) ? has0 : has1;
        if (targetReady) {
          this.fadeWaitingForFrame = false;
          this.fading = true;
          this.fadeStart = now;
        } else if (now - this.fadeWaitStart > 1200) {
          // Never stall indefinitely on slow decode; switch cleanly if target is ready.
          const tIdx = this.fadeTargetSlot;
          this.fadeWaitingForFrame = false;
          this.fadeTargetSlot = -1;
          if ((tIdx === 0 || tIdx === 1) && this.slots[tIdx].ready) {
            const old = this.slots[this.activeSlot];
            this.activeSlot = tIdx;
            this._deactivateSlot(old);
            this._forceDraw = true;
          }
        }
      }

      // Advance crossfade & deactivate old slot once complete (mixVal reaches 0 or 1)
      let rawT = 0;
      if (this.fading) {
        const targetReady = (this.fadeTargetSlot === 0) ? has0 : has1;
        if (targetReady) {
          rawT = Math.min(1.0, Math.max(0.0, (now - this.fadeStart) / this.fadeDurationMs));
          if (rawT >= 1.0) {
            const old = this.slots[this.activeSlot];
            this.activeSlot = this.fadeTargetSlot;
            this.fadeTargetSlot = -1;
            this.fading = false;
            this._deactivateSlot(old);
            this._forceDraw = true;
          }
        }
      }

      const easedT = rawT * rawT * (3.0 - 2.0 * rawT);
      const mixVal = (this.activeSlot === 0)
        ? (this.fading ? easedT : 0.0)
        : (this.fading ? (1.0 - easedT) : 1.0);

      const dpr = Math.min(window.devicePixelRatio || 1, this.maxDpr);
      const rect = canvas.getBoundingClientRect();
      const rawW = Math.floor((rect.width || canvas.clientWidth || 220) * dpr);
      const rawH = Math.floor((rect.height || canvas.clientHeight || 220) * dpr);
      const clampedW = this.maxSize > 0 ? Math.min(this.maxSize, rawW) : rawW;
      const clampedH = this.maxSize > 0 ? Math.min(this.maxSize, rawH) : rawH;
      const targetW = Math.max(this.minSize, clampedW);
      const targetH = Math.max(this.minSize, clampedH);
      let resized = false;
      if (canvas.width !== targetW || canvas.height !== targetH) {
        canvas.width = targetW;
        canvas.height = targetH;
        resized = true;
      }

      const alignA = computeAlignVector(need0 ? slot0 : null, this.clipAlign, this.refFootY);
      const alignB = computeAlignVector(need1 ? slot1 : null, this.clipAlign, this.refFootY);
      const alignKey = `${alignA[0].toFixed(4)},${alignA[1].toFixed(4)},${alignA[2].toFixed(4)},${alignA[3]}|${alignB[0].toFixed(4)},${alignB[1].toFixed(4)},${alignB[2].toFixed(4)},${alignB[3]}`;

      if (!uploaded0 && !uploaded1 && !this.fading && !resized && !this._forceDraw &&
          mixVal === this._lastMix && this.flipX === this._lastFlip && alignKey === this._lastAlignKey) {
        if (this._canEngageSleepPauseNow()) {
          this._engageSleepPause();
        }
        return;
      }

      this._lastMix = mixVal;
      this._lastFlip = this.flipX;
      this._lastAlignKey = alignKey;
      this._lastDrawnSlot = this.activeSlot;
      this._forceDraw = false;

      gl.viewport(0, 0, canvas.width, canvas.height);
      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);

      gl.useProgram(this.prog);
      if (this.isWebGL2) {
        gl.bindVertexArray(this.vao);
      } else {
        gl.bindBuffer(gl.ARRAY_BUFFER, this.quadBuf);
        gl.enableVertexAttribArray(this.aPos);
        gl.vertexAttribPointer(this.aPos, 2, gl.FLOAT, false, 0, 0);
      }

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, slot0.tex);
      gl.uniform1i(this.uniforms.uTexA, 0);

      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, slot1.tex);
      gl.uniform1i(this.uniforms.uTexB, 1);

      gl.uniform4f(this.uniforms.uAlignA, alignA[0], alignA[1], alignA[2], alignA[3]);
      gl.uniform4f(this.uniforms.uAlignB, alignB[0], alignB[1], alignB[2], alignB[3]);
      gl.uniform4f(this.uniforms.uParams, mixVal, this.flipX ? 1.0 : 0.0, this.refFootY, 0.0);

      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);

      // Once sleeping state settles on a clean steady-state rendered frame, pause decode & stop rAF cleanly.
      if (this._canEngageSleepPauseNow()) {
        this._engageSleepPause();
      }
    }
  }

  /**
   * High-level video pet choreography controller shared across web pet stages.
   * Handles clip alignment manifest hydration, playback speeds, shuffle-bag idle rotation,
   * work/busy phase looping, smooth end-of-cycle state transitions, flipX, and sleeping energy throttling.
   */
  class PetStageController {
    constructor(options) {
      const opts = options || {};
      this.baseUrl = (opts.baseUrl || 'http://127.0.0.1:17388').replace(/\/+$/, '');
      this.ensureCanvas = typeof opts.ensureCanvas === 'function' ? opts.ensureCanvas : null;
      this.onFallbackPreview = typeof opts.onFallbackPreview === 'function' ? opts.onFallbackPreview : null;
      this.onVideoModeChange = typeof opts.onVideoModeChange === 'function' ? opts.onVideoModeChange : null;
      this.onNonVideoPack = typeof opts.onNonVideoPack === 'function' ? opts.onNonVideoPack : null;
      this.rendererOptions = opts.rendererOptions || {};

      this.renderer = null;
      this.canvas = null;
      this.currentPack = null;
      this.currentConfig = {};
      this.currentState = 'idle';
      this.showcaseActive = false;
      this.activeTaskCount = 0;
      this.videoModeActive = false;

      this.idleTimer = null;
      this.idleBag = [];
      this._lastIdleClip = '';
      this.workPhase = '';
      this.workPhaseIdx = 0;
      this._phaseBags = {};
      this._phaseLastClip = {};
      this.pendingStateTransition = false;
      this._clipAlignCache = new Map();
    }

    _ensureRenderer() {
      if (this.renderer) return true;
      const canvas = this.ensureCanvas ? this.ensureCanvas() : this.canvas;
      if (!canvas) return false;
      this.canvas = canvas;
      this.renderer = new StackedAlphaRenderer(canvas, this.rendererOptions);
      return true;
    }

    _resolveClipUrl(rel) {
      if (!rel || !this.currentPack) return '';
      if (/^https?:\/\//i.test(rel)) return rel;
      return `${this.baseUrl}/packs/${encodeURIComponent(this.currentPack.id)}/${String(rel).replace(/^\/+/, '')}`;
    }

    _hydrateClipAlign(pack) {
      if (!pack || !pack.id || !this.renderer) return;
      if (pack.clipAlign && typeof pack.clipAlign === 'object') {
        this._clipAlignCache.set(pack.id, pack.clipAlign);
        this.renderer.setClipAlign(pack.clipAlign);
        return;
      }
      if (this._clipAlignCache.has(pack.id)) {
        this.renderer.setClipAlign(this._clipAlignCache.get(pack.id));
        return;
      }
      this.renderer.setClipAlign(null);
      if (typeof fetch !== 'function' || !this.baseUrl) return;
      const expectedId = pack.id;
      const manifestUrl = `${this.baseUrl}/packs/${encodeURIComponent(expectedId)}/pack.json`;
      fetch(manifestUrl)
        .then((r) => (r.ok ? r.json() : null))
        .then((manifest) => {
          const align = manifest && manifest.clipAlign && typeof manifest.clipAlign === 'object'
            ? manifest.clipAlign
            : null;
          this._clipAlignCache.set(expectedId, align);
          if (this.currentPack && this.currentPack.id === expectedId && this.renderer) {
            this.renderer.setClipAlign(align);
          }
        })
        .catch(() => {});
    }

    _speedMultiplier() {
      const m = (this.currentConfig && this.currentConfig.motionSpeed) || 'lively';
      return m === 'calm' ? 0.85 : (m === 'fast' ? 1.18 : 1.0);
    }

    _clipRate(clip) {
      const pack = this.currentPack;
      const cfg = this.currentConfig;
      const custom = cfg && cfg.packClipSpeeds && pack && cfg.packClipSpeeds[pack.id];
      const cVal = custom && Number(custom[clip]);
      const defVal = (pack && pack.clipSpeeds && Number(pack.clipSpeeds[clip])) || 1.0;
      return Math.max(0.5, Math.min(2.5, (Number.isFinite(cVal) && cVal > 0 ? cVal : defVal) * this._speedMultiplier()));
    }

    _customPhaseClips(configField) {
      if (!this.currentPack) return [];
      const videos = this.currentPack.videos || {};
      const map = this.currentConfig && this.currentConfig[configField];
      const list = map && Array.isArray(map[this.currentPack.id]) ? map[this.currentPack.id] : [];
      const seen = new Set();
      return list.filter((c) => {
        if (!c || seen.has(c) || !videos[c]) return false;
        seen.add(c);
        return true;
      });
    }

    _resolveWorkPhase(st) {
      if (st === 'working' || st === 'thinking') {
        return this.activeTaskCount >= 2 ? 'busy' : 'working';
      }
      if (st === 'error') return st;
      return '';
    }

    _getMotionPolicy() {
      const raw = (this.currentConfig && this.currentConfig.packMotionPolicies && this.currentPack)
        ? this.currentConfig.packMotionPolicies[this.currentPack.id]
        : null;
      const normOrd = (v, fb) => (v === 'seq' || v === 'srswor' || v === 'srswr') ? v : fb;
      return {
        idleOrder: normOrd(raw && raw.idleOrder, 'srswor'),
        idlePace: (raw && raw.idlePace === 'relaxed') ? 'relaxed' : 'once',
        workOrder: normOrd(raw && raw.workOrder, 'srswor'),
        workPace: (raw && raw.workPace === 'relaxed') ? 'relaxed' : 'once',
        busyOrder: normOrd(raw && raw.busyOrder, 'srswor'),
        busyPace: (raw && raw.busyPace === 'relaxed') ? 'relaxed' : 'once',
        busyFollowWork: !!(raw && raw.busyFollowWork)
      };
    }

    _getPhasePool(phase) {
      if (!this.currentPack) return [];
      if (phase === 'working') {
        const custom = this._customPhaseClips('packWorkMotions');
        if (custom.length > 0) return custom;
      } else if (phase === 'busy') {
        if (this._getMotionPolicy().busyFollowWork) {
          return this._getPhasePool('working');
        }
        const custom = this._customPhaseClips('packBusyMotions');
        if (custom.length > 0) return custom;
      }
      const videos = this.currentPack.videos || {};
      const anims = this.currentPack.animations || {};
      let raw = Array.isArray(anims[phase]) ? anims[phase] : [];
      if (raw.length === 0 && phase === 'busy' && Array.isArray(anims.working)) raw = anims.working;
      const seen = new Set();
      const out = raw.filter((c) => {
        if (!c || seen.has(c) || !videos[c]) return false;
        seen.add(c);
        return true;
      });
      if (out.length > 0) return out;
      const fb = videos[phase] ? phase : (phase === 'busy' && videos.working ? 'working' : 'idle');
      return videos[fb] ? [fb] : [];
    }

    _pickStateClip(st) {
      if (!this.currentPack) return 'idle';
      const anims = this.currentPack.animations || {};
      const arr = anims[st];
      if (Array.isArray(arr) && arr.length > 0) return arr[0];
      const videos = this.currentPack.videos || {};
      if (videos[st]) return st;
      return 'idle';
    }

    _drawFromShuffleBag(bagKey, pool, avoidFirst) {
      const unique = [];
      const seen = new Set();
      for (const c of pool) {
        if (c && !seen.has(c)) {
          seen.add(c);
          unique.push(c);
        }
      }
      if (unique.length === 0) return 'idle';
      if (unique.length === 1) return unique[0];
      const sig = unique.slice().sort().join('|');
      let bag = this._phaseBags[bagKey];
      if (!bag || bag.sig !== sig) {
        bag = { sig, queue: [], last: avoidFirst || '' };
        this._phaseBags[bagKey] = bag;
      }
      if (bag.queue.length === 0) {
        const arr = unique.slice();
        for (let i = arr.length - 1; i > 0; i--) {
          const j = Math.floor(Math.random() * (i + 1));
          const tmp = arr[i];
          arr[i] = arr[j];
          arr[j] = tmp;
        }
        const avoid = avoidFirst || bag.last || '';
        if (avoid && arr.length > 1 && arr[0] === avoid) {
          const swapIdx = 1 + Math.floor(Math.random() * (arr.length - 1));
          const tmp = arr[0];
          arr[0] = arr[swapIdx];
          arr[swapIdx] = tmp;
        }
        bag.queue = arr;
      }
      const picked = bag.queue.shift();
      bag.last = picked;
      return picked;
    }

    _pickNextIdleClip() {
      if (!this.currentPack) return 'idle';
      const videos = this.currentPack.videos || {};
      const all = Object.keys(videos);
      if (all.length === 0) return 'idle';
      const idleCfg = (this.currentConfig.packIdleMotions && this.currentConfig.packIdleMotions[this.currentPack.id]) || { mode: 'default' };
      if (idleCfg.mode === 'pinned' && idleCfg.pin && videos[idleCfg.pin]) return idleCfg.pin;

      let pool = all;
      if (idleCfg.mode === 'carousel' && Array.isArray(idleCfg.clips) && idleCfg.clips.length > 0) {
        const f = idleCfg.clips.filter((c) => videos[c]);
        if (f.length > 0) pool = f;
      } else {
        const customSigs = this.currentConfig.packSignatureClips && this.currentConfig.packSignatureClips[this.currentPack.id];
        const sigSrc = (Array.isArray(customSigs) && customSigs.length > 0)
          ? customSigs
          : this.currentPack.dailyIdlePool;
        if (Array.isArray(sigSrc) && sigSrc.length > 0) {
          const f = sigSrc.filter((c) => videos[c]);
          if (f.length > 0) pool = Array.from(new Set(f));
        } else if (Array.isArray(this.currentPack.motionCatalog) && this.currentPack.motionCatalog.length > 0) {
          const f = this.currentPack.motionCatalog.map((m) => m && m.id).filter((c) => c && videos[c]);
          if (f.length > 0) pool = Array.from(new Set(f));
        }
      }

      const order = this._getMotionPolicy().idleOrder;
      let picked = 'idle';
      if (order === 'seq') {
        const idx = (this._idleSeqIdx || 0) % pool.length;
        this._idleSeqIdx = (idx + 1) % pool.length;
        picked = pool[idx] || 'idle';
      } else if (order === 'srswr') {
        picked = pool[Math.floor(Math.random() * pool.length)] || 'idle';
      } else {
        picked = this._drawFromShuffleBag(`${this.currentPack.id}:idle`, pool, this._lastIdleClip);
      }
      this._lastIdleClip = picked;
      return picked;
    }

    _resolveStateTargetClip(st) {
      if (!this.currentPack) return '';
      const videos = this.currentPack.videos || {};
      const picked = this._pickStateClip(st);
      return videos[picked] ? picked : (videos.idle ? 'idle' : (Object.keys(videos)[0] || ''));
    }

    _syncSleepState() {
      if (!this.renderer) return;
      const shouldSleep = this.videoModeActive && this.currentState === 'sleeping' && !this.showcaseActive;
      if (!shouldSleep) {
        this.renderer.setSleeping(false);
        return;
      }
      this.renderer.setSleeping(true, {
        canPause: !this.pendingStateTransition,
        targetClip: this._resolveStateTargetClip('sleeping')
      });
    }

    _playClip(clip, opts) {
      if (!this.currentPack || !this._ensureRenderer()) return;
      const videos = this.currentPack.videos || {};
      const target = videos[clip] ? clip : (videos.idle ? 'idle' : Object.keys(videos)[0]);
      if (!target || !this.renderer.init()) {
        if (this.onFallbackPreview && this.currentPack.previewUrl) {
          const preview = /^https?:\/\//i.test(this.currentPack.previewUrl)
            ? this.currentPack.previewUrl
            : `${this.baseUrl}${this.currentPack.previewUrl}`;
          this.onFallbackPreview(preview);
        }
        return;
      }
      if (this.onFallbackPreview) this.onFallbackPreview('');

      const playOpts = opts || {};
      const url = this._resolveClipUrl(videos[target]);
      const rate = this._clipRate(target);
      const userOnEnded = typeof playOpts.onEnded === 'function' ? playOpts.onEnded : null;
      this.renderer.play(url, {
        clip: target,
        loop: playOpts.loop !== false,
        forceReplay: !!playOpts.forceReplay,
        immediate: !!playOpts.immediate,
        rate,
        onEnded: () => {
          if (userOnEnded) userOnEnded();
          else this._resumeFromCurrentState();
        }
      });
    }

    _playWorkPhaseLoop(phase) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
      const list = this._getPhasePool(phase);
      if (list.length === 0) {
        this._playClip('idle', { loop: true });
        return;
      }
      const curSlot = this.renderer && this.renderer.getActiveOrPendingSlot();
      const curClip = (curSlot && curSlot.clip) || '';
      if (this.workPhase !== phase) {
        this.workPhase = phase;
        this.workPhaseIdx = (list.length > 1 && list[0] === curClip) ? 1 : 0;
      }
      if (list.length === 1) {
        this._playClip(list[0], { loop: true });
        return;
      }
      const pol = this._getMotionPolicy();
      const order = phase === 'busy'
        ? (pol.busyFollowWork ? pol.workOrder : pol.busyOrder)
        : (phase === 'working' ? pol.workOrder : 'seq');
      let clip = list[0];
      let nextSeqIdx = this.workPhaseIdx;
      if (order === 'seq') {
        const idx = this.workPhaseIdx % list.length;
        clip = list[idx];
        nextSeqIdx = (idx + 1) % list.length;
      } else if (order === 'srswr') {
        clip = list[Math.floor(Math.random() * list.length)] || list[0];
      } else {
        const bagKey = `${this.currentPack ? this.currentPack.id : ''}:phase_${phase}`;
        const avoid = this._phaseLastClip[bagKey] || curClip;
        clip = this._drawFromShuffleBag(bagKey, list, avoid);
        this._phaseLastClip[bagKey] = clip;
      }
      this._playClip(clip, {
        loop: false,
        forceReplay: true,
        onEnded: () => {
          if (!this.videoModeActive) return;
          this.pendingStateTransition = false;
          const activePhase = this._resolveWorkPhase(this.currentState);
          if (!activePhase) {
            this._resumeFromCurrentState();
            return;
          }
          if (activePhase !== phase) {
            this.workPhase = activePhase;
            const nextList = this._getPhasePool(activePhase);
            this.workPhaseIdx = (nextList.length > 1 && nextList[0] === clip) ? 1 : 0;
            this._playWorkPhaseLoop(activePhase);
            return;
          }
          const latest = this._getPhasePool(phase);
          if (latest.length === 0) {
            this._resumeFromCurrentState();
            return;
          }
          this.workPhaseIdx = nextSeqIdx % latest.length;
          this._playWorkPhaseLoop(phase);
        }
      });
    }

    _resumeFromCurrentState() {
      this.pendingStateTransition = false;
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
      if (!this.videoModeActive || !this.currentPack) return;
      this._syncSleepState();

      if (this.currentState === 'idle') {
        this.workPhase = '';
        const idleCfg = (this.currentConfig.packIdleMotions && this.currentConfig.packIdleMotions[this.currentPack.id]) || { mode: 'default' };
        const nextClip = this._pickNextIdleClip();
        const isPinned = idleCfg.mode === 'pinned' ||
          (idleCfg.mode === 'carousel' && Array.isArray(idleCfg.clips) && idleCfg.clips.length === 1);
        if (isPinned) {
          this._playClip(nextClip, { loop: true });
        } else {
          this._playClip(nextClip, {
            loop: false,
            forceReplay: true,
            onEnded: () => this._resumeFromCurrentState()
          });
        }
        return;
      }

      const wp = this._resolveWorkPhase(this.currentState);
      if (wp) {
        this._playWorkPhaseLoop(wp);
        return;
      }

      this.workPhase = '';
      this._playClip(this._pickStateClip(this.currentState), { loop: true });
    }

    _requestSmoothTransition() {
      if (!this.videoModeActive || !this.currentPack || !this.renderer) return;
      const target = this.renderer.getActiveOrPendingSlot();
      if (!target || !target.clip || target.video.ended || target.video.error || target.video.paused) {
        this._resumeFromCurrentState();
        return;
      }
      this.pendingStateTransition = true;
      this._syncSleepState();
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
      if (target.video.loop) {
        target.video.loop = false;
        target.onEnded = () => this._resumeFromCurrentState();
      }
    }

    sync(data) {
      if (!data) return;
      if (data.baseUrl) this.baseUrl = String(data.baseUrl).replace(/\/+$/, '');
      if (data.config) this.currentConfig = data.config;
      if (data.state) this.currentState = data.state;
      if (typeof data.showcaseActive === 'boolean') this.showcaseActive = data.showcaseActive;

      const pack = data.pack;
      const isVideoPack = !!(pack && (
        String(pack.engine || '').toLowerCase() === 'video' ||
        (pack.videos && Object.keys(pack.videos).length > 0)
      ));

      if (isVideoPack) {
        const packChanged = !this.currentPack || this.currentPack.id !== pack.id;
        this.currentPack = pack;
        this.videoModeActive = true;
        if (this._ensureRenderer()) {
          if (this.onVideoModeChange) this.onVideoModeChange(true);
          this._hydrateClipAlign(pack);
          this._syncSleepState();
          const curSlot = this.renderer.getActiveOrPendingSlot();
          if (packChanged || !curSlot || !curSlot.ready) {
            this.idleBag = [];
            this._lastIdleClip = '';
            this._phaseBags = {};
            this._phaseLastClip = {};
            this.workPhase = '';
            this.workPhaseIdx = 0;
            this._resumeFromCurrentState();
          } else {
            if (curSlot.clip) {
              this.renderer.setPlaybackRate(this._clipRate(curSlot.clip));
            }
            if (this.currentState === 'idle') {
              this.idleBag = [];
              this._requestSmoothTransition();
            } else if (this._resolveWorkPhase(this.currentState)) {
              this._requestSmoothTransition();
            }
          }
        }
      } else {
        this.videoModeActive = false;
        clearTimeout(this.idleTimer);
        if (this.renderer) this.renderer.stop();
        if (this.onVideoModeChange) this.onVideoModeChange(false);
        if (this.onNonVideoPack && data.packId) {
          this.onNonVideoPack(data.packId, this.baseUrl);
        }
      }
    }

    setState(payload) {
      const next = (payload && payload.state) || 'idle';
      const prev = this.currentState;
      const changed = next !== prev;
      this.currentState = next;
      if (!this.videoModeActive || !changed) return;

      // Wake up instantaneously when transitioning out of sleeping instead of waiting for a paused clip.
      if (prev === 'sleeping' && next !== 'sleeping') {
        this._syncSleepState();
        this._resumeFromCurrentState();
        return;
      }
      // Request smooth transition before engaging sleep pause so outgoing non-sleeping clips finish cleanly.
      this._requestSmoothTransition();
      this._syncSleepState();
    }

    setShowcase(active) {
      const next = !!active;
      if (this.showcaseActive === next) return;
      this.showcaseActive = next;
      this._syncSleepState();
      if (!next && this.videoModeActive) {
        this._resumeFromCurrentState();
      }
    }

    setTasksState(payload) {
      const nextCount = Array.isArray(payload && payload.active) ? payload.active.length : 0;
      const busyChanged = (this.activeTaskCount >= 2) !== (nextCount >= 2);
      this.activeTaskCount = nextCount;
      if (!this.videoModeActive || !busyChanged) return;
      if (this.currentState === 'working' || this.currentState === 'thinking') {
        this._requestSmoothTransition();
      }
    }

    playMotionClip(payload) {
      const clip = payload && payload.clip;
      if (!this.videoModeActive || !clip) return;
      clearTimeout(this.idleTimer);
      this.pendingStateTransition = false;
      if (this.renderer) this.renderer.setSleeping(false);
      this._playClip(clip, {
        loop: false,
        forceReplay: true,
        onEnded: () => this._resumeFromCurrentState()
      });
    }

    setFlipX(flip) {
      if (this.renderer) this.renderer.setFlipX(!!flip);
    }

    setBehavior(payload) {
      if (!payload || !this.renderer) return;
      if (payload.behavior === 'patrol') {
        this.renderer.setFlipX(Number(payload.facing) < 0);
      } else {
        this.renderer.setFlipX(false);
      }
    }

    setEdgeDock(payload) {
      const edge = payload && payload.edge;
      const swingStyle = payload && payload.swingStyle;
      if (!this.canvas) return;
      this.canvas.style.animation = 'none';
      void this.canvas.offsetWidth;
      if (swingStyle && (edge === 'left' || edge === 'right')) {
        this.canvas.style.animation = `${edge === 'left' ? 'win-pendulum-left' : 'win-pendulum-right'} 0.72s ease-out`;
      }
    }

    destroy() {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
      if (this.renderer) {
        this.renderer.destroy();
        this.renderer = null;
      }
    }
  }

  function createPetStageController(options) {
    return new PetStageController(options);
  }

  const api = {
    StackedAlphaRenderer,
    PetStageController,
    createPetStageController,
    computeAlignVector
  };

  if (globalScope) {
    globalScope.AgyPetStageVideo = api;
  }
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  }
})(typeof window !== 'undefined' ? window : (typeof globalThis !== 'undefined' ? globalThis : this));
