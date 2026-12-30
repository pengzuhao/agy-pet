package mcp

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestStageVideoEmbedsIntoRenderedPanelHTML(t *testing.T) {
	repo := createTestRepo(t)
	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: DefaultDaemonURL,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	readResp := decodeRPC(t, srv.HandleRaw(
		context.Background(),
		[]byte(`{"jsonrpc":"2.0","id":101,"method":"resources/read","params":{"uri":"ui://agy-pet/panel.html"}}`),
	))
	contents := readResp["result"].(map[string]any)["contents"].([]any)
	if len(contents) != 1 {
		t.Fatalf("expected 1 resource content, got %d", len(contents))
	}
	html := contents[0].(map[string]any)["text"].(string)

	if strings.Contains(html, stageVideoPlaceholder) {
		t.Fatalf("rendered panel.html still contains unexpanded placeholder %q", stageVideoPlaceholder)
	}
	if strings.Contains(html, "<script src=") {
		t.Fatalf("rendered panel.html must remain 100%% self-contained without external script src")
	}
	if strings.Contains(html, "class StackedAlphaStage") {
		t.Fatalf("rendered panel.html still contains legacy duplicated StackedAlphaStage class")
	}
	if len(html) == 0 || len(html) >= 200*1024 {
		t.Fatalf("unexpected rendered panel.html size: %d bytes", len(html))
	}

	requiredTokens := []string{
		"AgyPetStageVideo",
		"StackedAlphaRenderer",
		"requestVideoFrameCallback",
		"clipAlign",
		"flipX",
		"sampleStackedAligned",
		"visibilitychange",
		"document.hidden",
		"setSleeping",
		"createPetStageController",
	}
	for _, tok := range requiredTokens {
		if !strings.Contains(html, tok) {
			t.Fatalf("rendered panel.html missing expected stage-video token %q", tok)
		}
	}

	// Verify UIHash matches rendered HTML (including injected stage-video.js).
	if got, want := srv.currentRuntimeInfo().UIHash, ComputeHTMLHash(html); got != want {
		t.Fatalf("UIHash mismatch: got %q, want %q", got, want)
	}
}

func TestStageVideoNodeCheckAndParityMath(t *testing.T) {
	if strings.TrimSpace(stageVideoJS) == "" {
		t.Fatal("embedded stageVideoJS is empty")
	}
	for _, tok := range []string{
		"requestVideoFrameCallback",
		"currentTime",
		"clipAlign",
		"flipX",
		"document.hidden",
		"setSleeping",
	} {
		if !strings.Contains(stageVideoJS, tok) {
			t.Fatalf("stage-video.js missing required token %q", tok)
		}
	}

	nodePath, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not found in PATH; skipping node --check validation")
	}

	stagePath := filepath.Join(".", "stage-video.js")
	checkCmd := exec.Command(nodePath, "--check", stagePath)
	if out, err := checkCmd.CombinedOutput(); err != nil {
		t.Fatalf("node --check stage-video.js failed: %v\n%s", err, string(out))
	}

	// Verify module exports and clipAlign interpolation math in Node.
	evalScript := `
const mod = require('./stage-video.js');
if (typeof mod.StackedAlphaRenderer !== 'function') throw new Error('missing StackedAlphaRenderer');
if (typeof mod.createPetStageController !== 'function') throw new Error('missing createPetStageController');
if (typeof mod.computeAlignVector !== 'function') throw new Error('missing computeAlignVector');

const align = {
  refFootY: 0.935,
  clips: {
    happy_bounce: [1.0, 0.5, 0.9, 1.2, 0.6, 0.94]
  }
};
const vecMid = mod.computeAlignVector(
  { hasFrame: true, clip: 'happy_bounce', video: { currentTime: 2.0, duration: 4.0 } },
  align,
  0.935
);
const eps = 1e-6;
if (Math.abs(vecMid[0] - 1.1) > eps || Math.abs(vecMid[1] - 0.55) > eps || Math.abs(vecMid[2] - 0.92) > eps || vecMid[3] !== 1.0) {
  throw new Error('unexpected interpolated align vector: ' + JSON.stringify(vecMid));
}
const vecEmpty = mod.computeAlignVector({ hasFrame: false, clip: 'happy_bounce' }, align, 0.935);
if (vecEmpty[3] !== 0.0) {
  throw new Error('expected hasFrame=0 vector: ' + JSON.stringify(vecEmpty));
}
`
	evalCmd := exec.Command(nodePath, "-e", evalScript)
	if out, err := evalCmd.CombinedOutput(); err != nil {
		t.Fatalf("node stage-video.js contract test failed: %v\n%s", err, string(out))
	}
}

func TestPanelPayloadIncludesClipAlignFromPackManifest(t *testing.T) {
	repo := t.TempDir()
	packDir := filepath.Join(repo, "packs", "dafeiyu")
	if err := os.MkdirAll(filepath.Join(packDir, "videos"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(packDir, "videos", "idle.mp4"), []byte("fake"), 0o644); err != nil {
		t.Fatal(err)
	}
	manifest := map[string]any{
		"id":       "dafeiyu",
		"name":     "Dafeiyu",
		"selfName": "大肥鱼",
		"engine":   "video",
		"videos":   map[string]string{"idle": "videos/idle.mp4"},
		"clipAlign": map[string]any{
			"refFootY": 0.935,
			"clips": map[string][]float64{
				"idle": {0.95, 0.50, 0.94, 0.95, 0.50, 0.94},
			},
		},
	}
	raw, _ := json.Marshal(manifest)
	if err := os.WriteFile(filepath.Join(packDir, "pack.json"), raw, 0o644); err != nil {
		t.Fatal(err)
	}

	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: "http://127.0.0.1:1",
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	payload := srv.buildPanelPayload(context.Background(), false)
	if payload.CurrentPack == nil {
		t.Fatal("expected CurrentPack to be populated")
	}
	if len(payload.CurrentPack.ClipAlign) == 0 {
		t.Fatal("expected CurrentPack.ClipAlign to be populated from pack.json")
	}
	if !strings.Contains(string(payload.CurrentPack.ClipAlign), "refFootY") {
		t.Fatalf("unexpected clipAlign JSON: %s", string(payload.CurrentPack.ClipAlign))
	}
}

func TestStageVideoSleepTransitionAndWakeRegression(t *testing.T) {
	nodePath, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not found in PATH; skipping stage-video sleep regression test")
	}

	evalScript := `
const assert = require('assert');

let nowMs = 1000;
global.fetch = undefined;
if (global.performance) {
  global.performance.now = () => nowMs;
} else {
  global.performance = { now: () => nowMs };
}

let nextRafId = 1;
const rafQueue = new Map();
global.requestAnimationFrame = (cb) => {
  const id = nextRafId++;
  rafQueue.set(id, cb);
  return id;
};
global.cancelAnimationFrame = (id) => {
  rafQueue.delete(id);
};

function flushOneRaf(stepMs) {
  nowMs += stepMs;
  const entries = Array.from(rafQueue.entries());
  rafQueue.clear();
  for (const [, cb] of entries) {
    cb(nowMs);
  }
  return entries.length;
}

const docListeners = new Map();
const winListeners = new Map();

function makeVideoElement() {
  const listeners = new Map();
  const v = {
    muted: true,
    loop: true,
    playsInline: true,
    crossOrigin: '',
    preload: '',
    playbackRate: 1.0,
    readyState: 0,
    videoWidth: 0,
    currentTime: 0,
    duration: 4.0,
    paused: true,
    ended: false,
    error: null,
    src: '',
    oncanplay: null,
    addEventListener(ev, fn) {
      if (!listeners.has(ev)) listeners.set(ev, []);
      listeners.get(ev).push(fn);
    },
    emit(ev) {
      const list = listeners.get(ev) || [];
      for (const fn of list.slice()) fn();
    },
    load() {
      this.paused = true;
      this.ended = false;
      this.readyState = 4;
      this.videoWidth = 512;
      this.currentTime = 0.01;
      if (typeof this.oncanplay === 'function') this.oncanplay();
    },
    play() {
      this.paused = false;
      this.ended = false;
      this.emit('playing');
      return Promise.resolve();
    },
    pause() {
      this.paused = true;
    },
    removeAttribute(attr) {
      if (attr === 'src') this.src = '';
    }
  };
  return v;
}

global.document = {
  hidden: false,
  addEventListener(ev, fn) {
    if (!docListeners.has(ev)) docListeners.set(ev, []);
    docListeners.get(ev).push(fn);
  },
  removeEventListener(ev, fn) {
    const list = docListeners.get(ev) || [];
    docListeners.set(ev, list.filter((f) => f !== fn));
  },
  createElement(tag) {
    if (tag === 'video') return makeVideoElement();
    throw new Error('unexpected element: ' + tag);
  }
};

global.window = {
  devicePixelRatio: 1,
  addEventListener(ev, fn) {
    if (!winListeners.has(ev)) winListeners.set(ev, []);
    winListeners.get(ev).push(fn);
  },
  removeEventListener(ev, fn) {
    const list = winListeners.get(ev) || [];
    winListeners.set(ev, list.filter((f) => f !== fn));
  },
  emit(ev) {
    const list = winListeners.get(ev) || [];
    for (const fn of list.slice()) fn();
  }
};

let drawCalls = 0;
function makeMockGL() {
  return {
    VERTEX_SHADER: 1,
    FRAGMENT_SHADER: 2,
    TEXTURE_2D: 3,
    TEXTURE_WRAP_S: 4,
    TEXTURE_WRAP_T: 5,
    TEXTURE_MIN_FILTER: 6,
    TEXTURE_MAG_FILTER: 7,
    CLAMP_TO_EDGE: 8,
    LINEAR: 9,
    RGBA: 10,
    UNSIGNED_BYTE: 11,
    BLEND: 12,
    COLOR_BUFFER_BIT: 13,
    TEXTURE0: 14,
    TEXTURE1: 15,
    TRIANGLE_STRIP: 16,
    createShader: () => ({}),
    shaderSource: () => {},
    compileShader: () => {},
    createProgram: () => ({}),
    attachShader: () => {},
    linkProgram: () => {},
    createVertexArray: () => ({}),
    getUniformLocation: () => ({}),
    disable: () => {},
    createTexture: () => ({}),
    bindTexture: () => {},
    texParameteri: () => {},
    texImage2D: () => {},
    viewport: () => {},
    clearColor: () => {},
    clear: () => {},
    useProgram: () => {},
    bindVertexArray: () => {},
    activeTexture: () => {},
    uniform1i: () => {},
    uniform4f: () => {},
    drawArrays: () => { drawCalls++; },
    deleteTexture: () => {},
    deleteProgram: () => {},
    deleteVertexArray: () => {},
    deleteBuffer: () => {}
  };
}

let canvasRectW = 220;
let canvasRectH = 220;
const canvas = {
  width: 0,
  height: 0,
  clientWidth: 220,
  clientHeight: 220,
  style: {},
  offsetWidth: 220,
  getBoundingClientRect: () => ({ width: canvasRectW, height: canvasRectH }),
  getContext: (kind) => (kind === 'webgl2' ? makeMockGL() : null)
};

const mod = require('./stage-video.js');
const ctrl = mod.createPetStageController({
  baseUrl: 'http://127.0.0.1:17388',
  ensureCanvas: () => canvas,
  rendererOptions: { fadeDurationMs: 200 }
});

const pack = {
  id: 'testpack',
  engine: 'video',
  videos: {
    idle: 'videos/idle.mp4',
    working: 'videos/working.mp4',
    working_alt: 'videos/working_alt.mp4',
    sleeping: 'videos/sleeping.mp4'
  },
  animations: {
    working: ['working', 'working_alt'],
    sleeping: ['sleeping']
  }
};

// 1) Start in idle with pinned idle clip (loop: true)
ctrl.sync({
  pack,
  state: 'idle',
  config: {
    packIdleMotions: { testpack: { mode: 'pinned', pin: 'idle' } }
  }
});

assert.strictEqual(ctrl.videoModeActive, true);
assert.strictEqual(ctrl.renderer.slots[ctrl.renderer.activeSlot].clip, 'idle');
assert.strictEqual(flushOneRaf(16), 1, 'initial idle rAF should run');
assert.strictEqual(rafQueue.size, 1, 'idle should keep scheduling rAF');

// 2) Transition idle -> sleeping: outgoing idle clip must NOT pause before ended!
ctrl.setState({ state: 'sleeping' });
const outgoingIdleSlot = ctrl.renderer.slots[ctrl.renderer.activeSlot];
assert.strictEqual(ctrl.pendingStateTransition, true, 'must be in pendingStateTransition while waiting for idle ended');
assert.strictEqual(outgoingIdleSlot.video.loop, false, 'outgoing looping idle clip should have loop disabled');
assert.strictEqual(outgoingIdleSlot.video.paused, false, 'outgoing idle clip must stay playing');

// Advance several frames while idle is still playing
for (let i = 0; i < 5; i++) {
  outgoingIdleSlot.video.currentTime += 0.2;
  flushOneRaf(16);
  assert.strictEqual(ctrl.renderer._sleepPaused, false, 'must NOT engage sleep pause while outgoing idle plays');
  assert.strictEqual(outgoingIdleSlot.video.paused, false, 'outgoing idle must remain unpaused');
  assert.strictEqual(rafQueue.size, 1, 'rAF must keep running during pending transition');
}

// 3) Outgoing idle clip finishes -> controller transitions to sleeping clip and crossfades
outgoingIdleSlot.video.ended = true;
outgoingIdleSlot.video.emit('ended');

assert.strictEqual(ctrl.pendingStateTransition, false, 'pendingStateTransition should clear once ended fires');
assert.strictEqual(ctrl.renderer.fadeWaitingForFrame, true, 'should crossfade into sleeping clip');
assert.strictEqual(ctrl.renderer.slots[ctrl.renderer.fadeTargetSlot].clip, 'sleeping');

// Frame 1: uploads sleeping first frame, begins crossfade (not yet settled)
flushOneRaf(16);
assert.strictEqual(ctrl.renderer.fading, true, 'should be crossfading to sleeping');
assert.strictEqual(ctrl.renderer._sleepPaused, false, 'must NOT sleep-pause mid-crossfade');
assert.strictEqual(rafQueue.size, 1, 'rAF must stay active during crossfade');

// Frame 2: crossfade completes (250ms > 200ms fadeDurationMs) -> settles on sleeping clip, pauses decode & stops rAF!
flushOneRaf(250);
assert.strictEqual(ctrl.renderer.fading, false, 'crossfade should complete');
assert.strictEqual(ctrl.renderer.slots[ctrl.renderer.activeSlot].clip, 'sleeping', 'active slot must now be sleeping');
assert.strictEqual(ctrl.renderer._sleepPaused, true, 'sleep pause should engage once sleeping settles');
assert.strictEqual(ctrl.renderer.slots[ctrl.renderer.activeSlot].video.paused, true, 'sleeping video must be paused');
assert.strictEqual(rafQueue.size, 0, 'rAF loop MUST stop when _sleepPaused is true');

// 4) Resize while _sleepPaused triggers exactly one redraw rAF, then stops again
const drawsBeforeResize = drawCalls;
canvasRectW = 300;
canvasRectH = 300;
window.emit('resize');
assert.strictEqual(rafQueue.size, 1, 'resize should schedule a single redraw rAF');
flushOneRaf(16);
assert.ok(drawCalls > drawsBeforeResize, 'resize rAF should redraw canvas');
assert.strictEqual(canvas.width, 300, 'canvas width should update on resize');
assert.strictEqual(ctrl.renderer._sleepPaused, true, 'should remain sleep-paused after resize redraw');
assert.strictEqual(rafQueue.size, 0, 'rAF must stop again after resize redraw');

// 5) Wake sleeping -> working: wakes immediately, restarts rAF, transitions to working
ctrl.setState({ state: 'working' });
assert.strictEqual(ctrl.renderer._sleepPaused, false, 'wake must clear _sleepPaused immediately');
assert.strictEqual(ctrl.renderer.sleeping, false, 'wake must clear sleeping flag');
assert.strictEqual(rafQueue.size, 1, 'wake must restart rAF');
flushOneRaf(16);
flushOneRaf(250);
const workingSlot = ctrl.renderer.slots[ctrl.renderer.activeSlot];
assert.ok(workingSlot.clip === 'working' || workingSlot.clip === 'working_alt', 'should be playing a working-phase clip after wake, got ' + workingSlot.clip);
assert.strictEqual(workingSlot.video.paused, false, 'working clip must be playing');
assert.strictEqual(rafQueue.size, 1, 'working state must keep rAF running');

// 5b) Single-task thinking routes to working phase (no hidden split)
assert.strictEqual(ctrl._resolveWorkPhase('thinking'), 'working', 'single-task thinking must route to working phase');
ctrl.activeTaskCount = 2;
assert.strictEqual(ctrl._resolveWorkPhase('thinking'), 'busy', 'multi-task thinking must route to busy phase');
ctrl.activeTaskCount = 0;

// 5c) Shuffle-bag draws every clip without replacement and avoids cross-cycle repeat
const bagSeen = new Set();
let lastBagPick = '';
for (let i = 0; i < 3; i++) {
  const p = ctrl._drawFromShuffleBag('test_bag', ['a', 'b', 'c'], lastBagPick);
  assert.ok(!bagSeen.has(p), 'duplicate within shuffle cycle: ' + p);
  bagSeen.add(p);
  lastBagPick = p;
}
const nextCycleFirst = ctrl._drawFromShuffleBag('test_bag', ['a', 'b', 'c'], lastBagPick);
assert.notStrictEqual(nextCycleFirst, lastBagPick, 'cross-cycle first pick must avoid last pick');

// 6) Transition working -> sleeping (non-looping multi-clip work phase): must NOT deadlock before ended
ctrl.setState({ state: 'sleeping' });
assert.strictEqual(ctrl.pendingStateTransition, true, 'working -> sleeping should set pendingStateTransition');
for (let i = 0; i < 4; i++) {
  workingSlot.video.currentTime += 0.2;
  flushOneRaf(16);
  assert.strictEqual(ctrl.renderer._sleepPaused, false, 'must NOT pause outgoing working clip');
  assert.strictEqual(workingSlot.video.paused, false, 'working clip must stay unpaused until ended');
}

// Working clip finishes -> transitions to sleeping -> settles -> pauses decode & rAF
workingSlot.video.ended = true;
workingSlot.video.emit('ended');
flushOneRaf(16);
flushOneRaf(250);
assert.strictEqual(ctrl.renderer.slots[ctrl.renderer.activeSlot].clip, 'sleeping', 'active slot must be sleeping after working ended');
assert.strictEqual(ctrl.renderer._sleepPaused, true, 'should sleep-pause after working -> sleeping settles');
assert.strictEqual(rafQueue.size, 0, 'rAF must stop once working -> sleeping settles');

ctrl.destroy();
`
	evalCmd := exec.Command(nodePath, "-e", evalScript)
	if out, err := evalCmd.CombinedOutput(); err != nil {
		t.Fatalf("stage-video sleep transition/wake regression failed: %v\n%s", err, string(out))
	}
}

func TestPanelHTMLUsesRealStageControllerContract(t *testing.T) {
	html := renderPanelHTML(panelHTML)

	for _, required := range []string{
		"StackedAlphaRenderer",
		"btn-motion-speed-toggle",
		"motion-speed-bar",
		"motion-strategy-table",
		"motion-thumb-grid",
		"packClipSpeeds",
		"packWorkMotions",
		"packBusyMotions",
		"packMotionPolicies",
		"/thumbs/",
		"倍速微调",
		"state.speedVisibleByPack[targetPack.id] !== false",
		"getSortedPacks",
	} {
		if !strings.Contains(html, required) {
			t.Fatalf("panel.html missing required App-parity token %q", required)
		}
	}

	for _, forbidden := range []string{
		".loadPack(",
		".setPaused(",
		"DEFAULT_VISIBLE_PACKS",
	} {
		if strings.Contains(html, forbidden) {
			t.Fatalf("panel.html must not contain forbidden/regressed token %q", forbidden)
		}
	}
}
