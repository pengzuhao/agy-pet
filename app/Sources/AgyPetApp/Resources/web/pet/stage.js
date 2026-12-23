(function() {
  const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.agyPet;
  function postNative(payload) {
    if (bridge) {
      try { bridge.postMessage(payload); } catch (e) {}
    }
  }

  const stage = document.getElementById('stage');
  const charStage = document.getElementById('character-stage');
  const live2dLayer = document.getElementById('live2d-layer');
  const live2dCanvas = document.getElementById('live2d-canvas');
  const vrmLayer = document.getElementById('vrm-layer');
  const vrmCanvas = document.getElementById('vrm-canvas');
  const spriteLayer = document.getElementById('sprite-layer');
  const shimejiCanvas = document.getElementById('shimeji-canvas');
  const spriteVideo = document.getElementById('sprite-video');
  const contactShadow = document.getElementById('contact-shadow');
  const loadingBadge = document.getElementById('loading-badge');
  const sysPillWrap = document.getElementById('sys-pill-wrap');
  const sysPill = document.getElementById('sys-pill');
  const engineChip = document.getElementById('engine-chip');
  const taskBadgeWrap = document.getElementById('task-badge-wrap');
  const taskBadge = document.getElementById('task-badge');
  const taskPopover = document.getElementById('task-popover');
  const micBtn = document.getElementById('mic-btn');
  const stopSpeechBtn = document.getElementById('stop-speech-btn');
  const quotaBtn = document.getElementById('quota-btn');
  const moreBtn = document.getElementById('more-btn');

  // Default fallback autonomous idle thoughts (used if pack.json lacks idleThoughts)
  const DEFAULT_IDLE_THOUGHTS = [
    { icon: '🍜', text: '写累了记得补充能量，热拉面最治愈✨', prop: 'ramen' },
    { icon: '🧋', text: '三分糖去冰奶茶，续命快乐水到位~', prop: 'boba' },
    { icon: '🎧', text: '♪ 配着 Lo-fi 写代码最舒服啦', prop: 'music' },
    { icon: '✨', text: '许个愿：今天代码一遍过零告警✨', prop: 'stars' },
    { icon: '☕', text: '先喝口热咖啡，活动一下肩膀吧', prop: 'coffee' },
    { icon: '📖', text: '在琢磨一个超优雅的架构灵感…', prop: 'book' },
    { icon: '🍚', text: '锅里热气腾腾的，等会儿一起干饭~', prop: 'steam' },
    { icon: '🌙', text: '有点犯困的话，眯三分钟也好哦', prop: 'zzz' }
  ];

  // --- Shared Runtime State ---
  let currentBaseUrl = 'http://127.0.0.1:17388';
  let currentPack = null;
  let packMetaSelfName = '';
  let packMetaIdleThoughts = [];
  let activeEngine = 'none'; // live2d | vrm | sprite
  let currentState = 'idle';
  let currentEmotion = 'neutral';
  let currentBehavior = 'none'; // none | patrol | dragged | falling | landed | peek_left | peek_right
  let currentFacing = 1;        // 1 = right, -1 = left
  let isShowcase = false;
  let sceneBackgroundEnabled = false;
  let autonomousLifeEnabled = true;
  let chatterLevel = 'normal';  // quiet | normal | lively
  let speechActive = false;
  let chatModePhase = 'off';
  let systemMonitorEnabled = true;
  let topPillMode = 'abnormal'; // abnormal | hover | hidden
  let manualMood = '';          // '' (auto) | off | 14 mood ids
  let fxLevel = 'minimal';      // minimal | ambient | off
  let systemMood = 'normal';
  let systemMetrics = null;
  let activeTasksList = [];
  let completedTasksList = [];
  let pendingApprovalsCount = 0;
  let tasksStateHydrated = false;
  let seenCompletedTaskIds = new Set();
  let taskDoneFadeTimer = null;
  let peripheralsState = { headphones: false, externalDisplay: false };

  let lastThoughtText = '';
  let autonomousLifeTimer = null;

  let currentAmp = 0;
  let smoothAmp = 0;
  let lastLiveAmpAt = 0;
  let isHovering = false;
  let isDragging = false;
  let pointerNX = 0, pointerNY = 0;
  let lastPointerAt = 0;
  let smoothLookX = 0, smoothLookY = 0;
  let autoGazeX = 0, autoGazeY = 0, nextAutoGazeAt = 2.0;
  let dragVelX = 0, dragVelY = 0;
  let rawDragVx = 0;
  let loadSeq = 0;

  function setLoading(show, text) {
    if (text) loadingBadge.textContent = text;
    loadingBadge.classList.toggle('show', !!show);
  }

  function flashEngineChip(text) {
    engineChip.textContent = text;
    document.body.classList.add('badge-flash');
    clearTimeout(flashEngineChip._t);
    flashEngineChip._t = setTimeout(() => document.body.classList.remove('badge-flash'), 2800);
  }

  function switchEngineLayer(engineName) {
    activeEngine = engineName;
    document.body.setAttribute('data-engine', engineName);
    live2dLayer.classList.toggle('active', engineName === 'live2d');
    vrmLayer.classList.toggle('active', engineName === 'vrm');
    spriteLayer.classList.toggle('active', engineName === 'sprite');
  }

  // =========================================================================
  // TOP LIGHTWEIGHT MOOD & COMPUTER STATUS PILL (Single Clean Micro-Pill)
  // =========================================================================
  const MOOD_PILL_CATALOG = {
    coding:     { label: '💻 写代码中',     cls: 'good' },
    focus:      { label: '🔥 深度心流',     cls: 'good' },
    debug:      { label: '🐛 Debug 救火',  cls: 'warn' },
    ai_sprint:  { label: '⚡ AI 狂飙中',    cls: 'good' },
    dnd:        { label: '🤫 开会勿扰',     cls: 'meeting' },
    meeting:    { label: '🤫 开会静音中',   cls: 'meeting' },
    eating:     { label: '🍚 干饭时间',     cls: 'chill' },
    coffee:     { label: '☕ 咖啡续命',     cls: 'chill' },
    music:      { label: '🎧 听歌放松',     cls: 'chill' },
    boba:       { label: '🧋 奶茶续命',     cls: 'chill' },
    late_night: { label: '🌙 深夜修仙',     cls: 'meeting' },
    happy:      { label: '✨ 心情超好',     cls: 'emotion' },
    need_pet:   { label: '🥺 求摸摸头',     cls: 'emotion' },
    busy_grump: { label: '💢 勿cue',       cls: 'warn' },
    sleepy:     { label: '💤 犯困充电',     cls: 'chill' }
  };

  function updateSystemPill() {
    if (topPillMode === 'hidden' || manualMood === 'off' || systemMood === 'off') {
      sysPillWrap.classList.remove('visible');
      document.body.classList.remove('sys-pill-shown');
      return;
    }
    const m = systemMetrics || {};
    const hasManualMood = !!manualMood && manualMood !== 'off' && !!MOOD_PILL_CATALOG[manualMood];
    if (!hasManualMood && (!systemMonitorEnabled || !systemMetrics)) {
      sysPillWrap.classList.remove('visible');
      document.body.classList.remove('sys-pill-shown');
      return;
    }

    const mood = hasManualMood ? manualMood : (systemMood || 'normal');
    const isAbnormalOrManual = hasManualMood || (mood !== 'normal' && mood !== 'off');
    const allowedByMode = topPillMode === 'hover' ? (isHovering || isAbnormalOrManual) : isAbnormalOrManual;
    const shouldShow = allowedByMode && !isDragging && currentBehavior !== 'peek_left' && currentBehavior !== 'peek_right';

    let label = `💻 ${m.cpuPercent || 0}% · 内存 ${m.memoryPercent || 0}%`;
    let cls = '';
    if (MOOD_PILL_CATALOG[mood]) {
      label = MOOD_PILL_CATALOG[mood].label;
      cls = MOOD_PILL_CATALOG[mood].cls;
    } else if (mood === 'overheat') {
      label = `🔥 CPU ${m.cpuPercent || 0}% · ${m.thermalLabel || '发烫'}`;
      cls = 'warn';
    } else if (mood === 'mem_stress') {
      label = `🧠 内存 ${m.memoryPercent || 0}% 偏高`;
      cls = 'warn';
    } else if (mood === 'low_battery') {
      label = `🪫 电量 ${m.batteryPercent || 0}%`;
      cls = 'warn';
    } else if (mood === 'charging') {
      label = `⚡ 充电中 ${m.batteryPercent || 0}%`;
      cls = 'good';
    } else if (mood === 'offline') {
      label = '📡 网络已断开';
      cls = 'warn';
    } else if (mood === 'wellness') {
      label = `☕ 已专注 ${m.activeMinutes || 90}m`;
      cls = 'chill';
    }

    sysPill.textContent = label;
    sysPill.className = cls;
    sysPillWrap.classList.toggle('visible', shouldShow);
    document.body.classList.toggle('sys-pill-shown', shouldShow);
  }

  function escapeTaskHtml(str) {
    return String(str || '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  }

  function updateTaskBadge() {
    if (!taskBadgeWrap || !taskBadge || !taskPopover) return;
    clearTimeout(taskDoneFadeTimer);
    taskDoneFadeTimer = null;

    const allActive = Array.isArray(activeTasksList) ? activeTasksList : [];
    const running = allActive.filter((s) => s.status !== 'approval');
    const approvals = allActive.filter((s) => s.status === 'approval');
    const approvalCount = Math.max(approvals.length, Number(pendingApprovalsCount) || 0);
    const done = Array.isArray(completedTasksList) ? completedTasksList : [];

    if (running.length === 0 && approvalCount === 0 && done.length === 0) {
      if (currentState === 'thinking') {
        taskBadge.className = 'thinking-only';
        taskBadge.innerHTML = '…';
        taskPopover.innerHTML = '<div class="tp-head"><span>思考中</span></div><div class="tp-row"><span class="tp-dot">💭</span><span class="tp-text">正在组织回复…</span></div>';
        taskBadgeWrap.classList.add('visible');
      } else {
        taskBadgeWrap.classList.remove('visible');
      }
      return;
    }

    if (running.length === 0 && approvalCount === 0) {
      taskBadge.className = 'done-all';
      taskBadge.innerHTML = done.length > 1 ? `✓ ${done.length}项完成` : '✓ 全部完成';
      taskDoneFadeTimer = setTimeout(() => {
        if (activeTasksList.length === 0 && (Number(pendingApprovalsCount) || 0) === 0) {
          taskBadgeWrap.classList.remove('visible');
          postNative({ type: 'ackTasks' });
        }
      }, 10000);
    } else if (running.length === 0 && done.length === 0) {
      taskBadge.className = 'running';
      taskBadge.style.background = 'rgba(146, 64, 14, 0.92)';
      taskBadge.innerHTML = `🛡️ ${approvalCount}项待审批`;
    } else {
      taskBadge.className = 'running';
      taskBadge.style.background = approvalCount > 0 ? 'rgba(146, 64, 14, 0.92)' : '';
      const parts = [];
      if (running.length > 0) parts.push(`⚡${running.length}`);
      if (approvalCount > 0) parts.push(`🛡️${approvalCount}`);
      if (done.length > 0) parts.push(`<span class="tb-done-num">✓${done.length}</span>`);
      taskBadge.innerHTML = parts.join(' · ');
    }

    const rows = [];
    for (const s of running.slice(0, 4)) {
      const title = s.lastUserInput || s.lastTool || '处理中任务';
      const sub = s.lastTool ? `工具：${s.lastTool}` : (s.status || 'working');
      rows.push(`<div class="tp-row"><span class="tp-dot">⚡</span><span class="tp-text">${escapeTaskHtml(title)}<span class="tp-sub">${escapeTaskHtml(sub)}</span></span></div>`);
    }
    for (const s of approvals.slice(0, 4)) {
      const title = s.approvalSummary || s.lastTool || '等待审批确认';
      const sub = s.lastTool ? `待审批：${s.lastTool}` : '审批中';
      rows.push(`<div class="tp-row"><span class="tp-dot">🛡️</span><span class="tp-text">${escapeTaskHtml(title)}<span class="tp-sub">${escapeTaskHtml(sub)}</span></span></div>`);
    }
    for (const d of done.slice(-4).reverse()) {
      const icon = d.status === 'error' ? '⚠️' : '✓';
      const dur = d.durationSec ? `用时 ${d.durationSec}s` : '刚完成';
      rows.push(`<div class="tp-row"><span class="tp-dot">${icon}</span><span class="tp-text">${escapeTaskHtml(d.summary || '已完成任务')}<span class="tp-sub">${escapeTaskHtml(dur)}</span></span></div>`);
    }
    const headParts = [];
    if (running.length > 0) headParts.push(`进行中 ${running.length}`);
    if (approvalCount > 0) headParts.push(`审批中 ${approvalCount}`);
    if (done.length > 0) headParts.push(`已完成 ${done.length}`);
    const headLabel = headParts.join(' · ') || '任务状态';
    taskPopover.innerHTML = `<div class="tp-head"><span>${headLabel}</span>${done.length ? '<button class="tp-ack" id="tp-ack-btn">已读</button>' : ''}</div>${rows.join('')}`;
    const ackBtn = document.getElementById('tp-ack-btn');
    if (ackBtn) {
      ackBtn.addEventListener('click', (ev) => {
        ev.stopPropagation();
        completedTasksList = [];
        updateTaskBadge();
        postNative({ type: 'ackTasks' });
      });
    }
    taskBadgeWrap.classList.add('visible');
  }

  // =========================================================================
  // AUTONOMOUS LIFE DIRECTOR (Real Dynamic Timer + Pure-Transparent Props)
  // =========================================================================
  function getIdleThoughtPool() {
    const fromManifest = currentPack && Array.isArray(currentPack.idleThoughts)
      ? currentPack.idleThoughts.filter((t) => t && t.text)
      : [];
    if (fromManifest.length > 0) return fromManifest;
    if (Array.isArray(packMetaIdleThoughts) && packMetaIdleThoughts.length > 0) {
      return packMetaIdleThoughts.filter((t) => t && t.text);
    }
    return DEFAULT_IDLE_THOUGHTS;
  }

  function chatterIntervalRangeMs(isInitial = false) {
    if (chatterLevel === 'quiet') {
      return isInitial ? [24000, 38000] : [55000, 80000];
    }
    if (chatterLevel === 'lively') {
      return isInitial ? [5500, 10000] : [12000, 22000];
    }
    return isInitial ? [10000, 16000] : [22000, 38000];
  }

  function scheduleAutonomousLife(isInitial = false) {
    clearTimeout(autonomousLifeTimer);
    autonomousLifeTimer = null;
    if (!autonomousLifeEnabled) return;
    const [minMs, maxMs] = chatterIntervalRangeMs(isInitial);
    const delay = minMs + Math.random() * (maxMs - minMs);
    autonomousLifeTimer = setTimeout(() => {
      runAutonomousLifeTick();
    }, delay);
  }

  function canRunAutonomousLifeNow() {
    return autonomousLifeEnabled
      && activeEngine !== 'none'
      && currentState === 'idle'
      && currentBehavior === 'none'
      && !isDragging
      && !speechActive
      && !isShowcase
      && chatModePhase === 'off'
      && systemMood !== 'meeting';
  }

  function triggerAutonomousThought(isManual = false) {
    const pool = getIdleThoughtPool();
    if (!pool.length) return;
    let candidates = pool.filter((item) => item.text !== lastThoughtText);
    if (!candidates.length) candidates = pool;
    const chosen = candidates[Math.floor(Math.random() * candidates.length)];
    lastThoughtText = chosen.text;

    const durationMs = isManual ? 5200 : 5400;
    // Route autonomous thoughts cleanly to the unified side BubblePanel (zero head overlap!)
    if (bridge) {
      postNative({
        type: 'autonomousThought',
        icon: chosen.icon || '💭',
        text: chosen.text,
        durationMs
      });
    }
    if (isManual) spawnBurst('sparkle');
  }

  function runAutonomousLifeTick() {
    if (canRunAutonomousLifeNow()) {
      triggerAutonomousThought(false);
    }
    scheduleAutonomousLife(false);
  }

  function nextThoughtManual() {
    if (!autonomousLifeEnabled) autonomousLifeEnabled = true;
    triggerAutonomousThought(true);
    scheduleAutonomousLife(false);
  }

  function syncShadowVisibility() {
    const airborne = (
      currentBehavior === 'dragged' ||
      currentBehavior === 'falling' ||
      currentBehavior === 'peek_left' ||
      currentBehavior === 'peek_right' ||
      isDragging
    );
    contactShadow.classList.toggle('airborne', airborne);
  }

  // --- Dynamic Script Loader (from local Go Daemon /packs/_vendor) ---
  const loadedScripts = new Map();
  function loadScriptOnce(url) {
    if (loadedScripts.has(url)) return loadedScripts.get(url);
    const p = new Promise((resolve, reject) => {
      const s = document.createElement('script');
      s.src = url;
      s.async = false;
      s.onload = () => resolve();
      s.onerror = () => reject(new Error('Failed to load ' + url));
      document.head.appendChild(s);
    });
    loadedScripts.set(url, p);
    return p;
  }

  // =========================================================================
  // ENGINE 1: REAL LIVE2D CUBISM 4/5 (ParamMouthOpenY + Full State Mapping)
  // =========================================================================
  const live2d = {
    libsReady: false,
    app: null,
    model: null,
    framing: { scale: 1.0, offsetY: 0.0 },
    expressionNames: [],
    expIdx: 0,
    targetMouthOpen: 0,
    targetEyeOpen: 1,
    targetAngleZ: 0,

    async ensureLibs() {
      if (this.libsReady) return;
      const v = `${currentBaseUrl}/packs/_vendor`;
      await loadScriptOnce(`${v}/pixi.min.js`);
      window.PIXI = window.PIXI || PIXI;
      if (PIXI.utils && PIXI.utils.skipHello) PIXI.utils.skipHello();
      await loadScriptOnce(`${v}/live2dcubismcore.min.js`);
      await loadScriptOnce(`${v}/pixi-live2d-cubism4.min.js`);
      this.libsReady = true;
    },

    ensureApp() {
      if (this.app) return;
      const dpr = Math.min(window.devicePixelRatio || 1, 2.5);
      this.app = new PIXI.Application({
        view: live2dCanvas,
        width: Math.max(100, live2dCanvas.clientWidth || window.innerWidth),
        height: Math.max(100, live2dCanvas.clientHeight || window.innerHeight),
        backgroundAlpha: 0,
        antialias: true,
        autoDensity: true,
        resolution: dpr
      });
    },

    unload() {
      if (this.model && this.app) {
        this.app.stage.removeChild(this.model);
        this.model.destroy({ children: true, texture: true, baseTexture: true });
        this.model = null;
      }
      this.expressionNames = [];
    },

    fitModel() {
      if (!this.model || !this.app) return;
      const w = this.app.renderer.width / this.app.renderer.resolution;
      const h = this.app.renderer.height / this.app.renderer.resolution;
      const rawW = this.model.internalModel.width || 1000;
      const rawH = this.model.internalModel.height || 1000;
      const baseScale = Math.min(w / rawW, h / rawH) * (this.framing.scale || 1.02);
      this.model.scale.set(baseScale);
      this.model.anchor.set(0.5, 0.5);
      this.model.x = w * 0.5;
      this.model.y = h * (0.5 + (this.framing.offsetY || 0));
    },

    async load(modelUrl, framing) {
      await this.ensureLibs();
      this.ensureApp();
      this.unload();
      this.framing = framing || { scale: 1.02, offsetY: 0.03 };
      const model = await PIXI.live2d.Live2DModel.from(modelUrl, { autoInteract: false, autoUpdate: true });
      this.model = model;
      this.app.stage.addChild(model);
      this.fitModel();
      try {
        const defs = model.internalModel.motionManager.expressionManager?.definitions || [];
        this.expressionNames = defs.map((d) => d.Name || d.name).filter(Boolean);
      } catch (e) {
        this.expressionNames = [];
      }
      this.playMotion('Idle');
    },

    playMotion(group) {
      if (!this.model) return;
      try { this.model.motion(group); } catch (e) {}
    },

    setExpressionByHints(hints) {
      if (!this.model || !this.expressionNames.length) return false;
      for (const h of hints) {
        const found = this.expressionNames.find((n) => n.toLowerCase().includes(h));
        if (found) {
          try { this.model.expression(found); return true; } catch (e) {}
        }
      }
      return false;
    },

    nextExpression() {
      if (!this.model || this.expressionNames.length === 0) return;
      this.expIdx = (this.expIdx + 1) % this.expressionNames.length;
      try { this.model.expression(this.expressionNames[this.expIdx]); } catch (e) {}
    },

    setCoreParam(paramId, value) {
      const core = this.model?.internalModel?.coreModel;
      if (!core) return;
      try {
        if (typeof core.setParameterValueById === 'function') {
          core.setParameterValueById(paramId, value);
        }
      } catch (e) {}
    },

    onStateChanged(st) {
      if (!this.model) return;
      this.targetEyeOpen = (st === 'sleeping') ? 0.0 : 1.0;
      this.targetAngleZ = 0;
      switch (st) {
        case 'happy':
          this.playMotion('TapBody');
          if (!this.setExpressionByHints(['happy', 'smile', 'joy'])) this.nextExpression();
          break;
        case 'jealous':
          this.playMotion('TapBody');
          this.targetAngleZ = -8;
          if (!this.setExpressionByHints(['angry', 'jealous', 'pout', 'tsun'])) this.nextExpression();
          break;
        case 'error':
          this.targetAngleZ = -10;
          if (!this.setExpressionByHints(['sad', 'cry', 'worried', 'trouble'])) this.nextExpression();
          break;
        case 'approval':
          this.playMotion('TapBody');
          if (!this.setExpressionByHints(['surprise', 'shock', 'alert'])) this.nextExpression();
          break;
        case 'thinking':
          this.targetAngleZ = 9;
          this.setExpressionByHints(['think', 'question', 'normal']);
          break;
        case 'working':
          this.playMotion('Idle');
          this.setExpressionByHints(['focus', 'serious', 'normal']);
          break;
        case 'sleeping':
          this.targetAngleZ = 6;
          this.setExpressionByHints(['sleep', 'tired', 'close']);
          break;
        case 'speaking':
          this.setExpressionByHints(['happy', 'normal', 'smile']);
          break;
        default:
          this.playMotion('Idle');
          this.setExpressionByHints(['normal', 'default', 'idle']);
          break;
      }
    },

    onInteract(action) {
      if (!this.model) return;
      this.playMotion('TapBody');
      if (action === 'poke') {
        if (!this.setExpressionByHints(['angry', 'surprise', 'shy'])) this.nextExpression();
      } else {
        if (!this.setExpressionByHints(['happy', 'shy', 'smile'])) this.nextExpression();
      }
    },

    update(dt, tSec) {
      if (!this.model || activeEngine !== 'live2d') return;
      const w = this.app.renderer.width / this.app.renderer.resolution;
      const h = this.app.renderer.height / this.app.renderer.resolution;
      try { this.model.focus(w * (0.5 + smoothLookX * 0.45), h * (0.45 + smoothLookY * 0.40)); } catch (e) {}

      // Lip-sync ParamMouthOpenY + state parameter modulation
      const isSpeaking = (currentState === 'speaking' || speechActive);
      const desiredMouth = isSpeaking
        ? Math.max(0.08, Math.min(1.0, smoothAmp * 1.45 + (smoothAmp < 0.05 ? Math.abs(Math.sin(tSec * 9.5)) * 0.25 : 0)))
        : 0.0;
      this.targetMouthOpen += (desiredMouth - this.targetMouthOpen) * Math.min(1, dt * 18);
      this.setCoreParam('ParamMouthOpenY', this.targetMouthOpen);

      if (currentState === 'sleeping') {
        this.setCoreParam('ParamEyeLOpen', 0.0);
        this.setCoreParam('ParamEyeROpen', 0.0);
      }
      if (Math.abs(this.targetAngleZ) > 0.1) {
        this.setCoreParam('ParamAngleZ', this.targetAngleZ + Math.sin(tSec * 1.6) * 2.5);
      }
    },

    resize() {
      if (!this.app) return;
      const w = Math.max(100, live2dCanvas.clientWidth || window.innerWidth);
      const h = Math.max(100, live2dCanvas.clientHeight || window.innerHeight);
      this.app.renderer.resize(w, h);
      this.fitModel();
    }
  };


  // =========================================================================
  // ENGINE 2: 3D VRM / GLB / FBX ENGINE (loaded from ./pet/legacy-3d.js)
  // =========================================================================
  const vrmEngine = window.createAgyPetLegacy3DEngine({
    vrmCanvas,
    contactShadow,
    flashEngineChip,
    resolvePackArchetype: (...args) => resolvePackArchetype(...args),
    spawnBurst: (...args) => spawnBurst(...args),
    syncShadowVisibility: (...args) => syncShadowVisibility(...args),
    get activeEngine() { return activeEngine; },
    get autonomousLifeEnabled() { return autonomousLifeEnabled; },
    get chatterLevel() { return chatterLevel; },
    get currentBaseUrl() { return currentBaseUrl; },
    get currentBehavior() { return currentBehavior; },
    get currentFacing() { return currentFacing; },
    get currentState() { return currentState; },
    get dragVelX() { return dragVelX; },
    get dragVelY() { return dragVelY; },
    get isDragging() { return isDragging; },
    get lastLiveAmpAt() { return lastLiveAmpAt; },
    get patrolSpeedRatio() { return patrolSpeedRatio; },
    get peripheralsState() { return peripheralsState; },
    get rawDragVx() { return rawDragVx; },
    get smoothAmp() { return smoothAmp; },
    get smoothLookX() { return smoothLookX; },
    get smoothLookY() { return smoothLookY; },
    get speechActive() { return speechActive; },
    get systemMonitorEnabled() { return systemMonitorEnabled; },
    get systemMood() { return systemMood; }
  });

  // =========================================================================
  // ENGINE 3: CRISP GHOST-FREE SPRING-PHYSICS SHIMEJI ANIMATOR
  // - ZERO `lighter` double-exposure ghosting (100% solid source-over!)
  // - ZERO `scaleY` rubber/accordion stretching!
  // - 30Hz smoothLookX/Y gaze micro-tilt (±2.5°), COG shift (±4px), & natural turnaround
  // - 3 unmistakably distinct archetype organic idle motions (ojou / moe / genki)
  // =========================================================================
  const shimejiCtx = shimejiCanvas.getContext('2d');

  function smootherstep(t) {
    const x = Math.max(0, Math.min(1, t));
    return x * x * x * (x * (x * 6 - 15) + 10);
  }

  class Spring {
    constructor(val = 0, stiffness = 180, damping = 16) {
      this.val = val;
      this.target = val;
      this.vel = 0;
      this.stiffness = stiffness;
      this.damping = damping;
    }
    setParams(stiffness, damping) {
      this.stiffness = stiffness;
      this.damping = damping;
    }
    impulse(dv) {
      this.vel += dv;
    }
    snap(v) {
      this.val = v;
      this.target = v;
      this.vel = 0;
    }
    update(dt) {
      const maxStep = 1 / 120;
      let remaining = Math.min(0.05, Math.max(0, dt));
      while (remaining > 0.0001) {
        const h = Math.min(remaining, maxStep);
        const f = -this.stiffness * (this.val - this.target) - this.damping * this.vel;
        this.vel += f * h;
        this.val += this.vel * h;
        remaining -= h;
      }
      return this.val;
    }
  }

  const ARCHETYPE_PROFILES = {
    ojou: {
      // 👑 御姐 (doujie-heisi, claude-ojou, gpt-dragon): poised graceful sway, subtle nod, unhurried catwalk
      stiffness: 165, damping: 18.5,
      blinkMin: 2.8, blinkSpan: 2.4,
      microMin: 2.6, microSpan: 2.2,
      idleSwayDeg: 1.35, idleSwayFreq: 0.92, idleShiftX: 1.6, idleBobPx: 0.5,
      gazeTiltMax: 1.9, gazeShiftMax: 3.4,
      walkLiftPx: 3.0, walkLeanDeg: 1.6, walkWaddleDeg: 0.7,
      workTapPx: 1.2,
      speakHopPx: 0.9, speakNodDeg: 1.6,
      happyHopVel: -130
    },
    moe: {
      // 🍡 极致萌 (dafeiyu, gemini-chan): soft gentle left-right rock, Q-bouncy tiptoe & double head-tilt
      stiffness: 195, damping: 13.8,
      blinkMin: 2.3, blinkSpan: 2.1,
      microMin: 2.0, microSpan: 1.8,
      idleSwayDeg: 2.25, idleSwayFreq: 1.55, idleShiftX: 2.5, idleBobPx: 1.4,
      gazeTiltMax: 2.4, gazeShiftMax: 4.0,
      walkLiftPx: 8.0, walkLeanDeg: 1.3, walkWaddleDeg: 5.2,
      workTapPx: 2.8,
      speakHopPx: 3.2, speakNodDeg: 2.3,
      happyHopVel: -220
    },
    genki: {
      // ⚡ 活力满满 (doubao-hanpi): upbeat playful double-tilt, peppy double-hop & bouncy skip gait
      stiffness: 245, damping: 12.2,
      blinkMin: 2.0, blinkSpan: 1.9,
      microMin: 1.7, microSpan: 1.6,
      idleSwayDeg: 1.95, idleSwayFreq: 2.15, idleShiftX: 2.1, idleBobPx: 2.0,
      gazeTiltMax: 2.5, gazeShiftMax: 4.0,
      walkLiftPx: 11.2, walkLeanDeg: 4.4, walkWaddleDeg: 2.6,
      workTapPx: 4.2,
      speakHopPx: 4.6, speakNodDeg: 3.1,
      happyHopVel: -285
    }
  };

  function resolvePackArchetype(manifest, packId) {
    const declared = manifest && typeof manifest.archetype === 'string' ? manifest.archetype.toLowerCase() : '';
    if (declared === 'ojou' || declared === 'moe' || declared === 'genki') return declared;
    const id = (packId || (manifest && manifest.id) || '').toLowerCase();
    if (id === 'dafeiyu' || id === 'gemini-chan') return 'moe';
    if (id === 'doubao-hanpi') return 'genki';
    return 'ojou';
  }

  let patrolSpeedRatio = 1.0;

  const shimejiEngine = {
    imageCache: new Map(),
    texGen: 0,
    packId: null,
    manifest: null,
    archetype: 'moe',
    steamFx: false,
    starlightFx: false,
    isVideoMode: false,

    // Crisp single-frame active buffer + spring-anticipation swap queue (ZERO lighter ghosting!)
    currImg: null,
    currFlipX: false,
    currUrl: '',
    currAnimKey: '',
    pendingSwap: null, // { img, flipX, url, animKey, swapAtMs }

    // Cached canvas size
    lastCssW: 0,
    lastCssH: 0,
    lastDpr: 0,

    // Frame animation clock & smooth patrol blend
    frameClock: 0,
    stateEnteredAtSec: 0,
    nextApprovalPulseAt: 0,
    walkPhase: 0,
    walkBlend: 0,
    smoothWalkArcY: 0,
    smoothWalkTiltDeg: 0,
    lastFacing: 1,
    lastWalkStepIdx: -1,
    lastWorkFrameIdx: -1,

    // Gaze-driven natural idle turnaround
    idleFacing: 1,
    oppositeGazeHoldSec: 0,
    lastIdleTurnAtSec: -10,

    // Smooth contact shadow interpolation
    shadowScale: 1.0,
    shadowOpacity: 1.0,

    // Second-order damped springs (rigid-body kinematics ONLY: X, Y, Rotation — ZERO scaleY stretch!)
    springX: new Spring(0, 140, 16),
    springY: new Spring(0, 195, 13.8),
    springRot: new Spring(0, 190, 14.5),

    // Natural eye-blink state (with occasional double blink)
    isBlinking: false,
    nextBlinkAt: 2.8,
    blinkEndAt: 0,
    doubleBlinkPending: false,

    // Organic idle micro-act director
    nextMicroAt: 2.6,
    microAct: null, // { kind, startSec, endSec, dir, deg, tempState, secondHopDone }

    // Lip-sync state with dual-threshold hysteresis
    lipIndex: 0,
    lipPendingIndex: 0,
    lipPendingSince: 0,
    lastSpeakPeakAt: 0,

    // Physical drag pendulum swing (anchored near collar 50% 18%, ±14deg)
    pendulumAngle: 0,
    pendulumVel: 0,

    profile() {
      return ARCHETYPE_PROFILES[this.archetype] || ARCHETYPE_PROFILES.moe;
    },

    resize(force = false) {
      const dpr = Math.min(window.devicePixelRatio || 1, 2.5);
      const cssW = Math.max(100, shimejiCanvas.clientWidth || window.innerWidth);
      const cssH = Math.max(100, shimejiCanvas.clientHeight || window.innerHeight);
      if (!force && cssW === this.lastCssW && cssH === this.lastCssH && dpr === this.lastDpr) {
        return;
      }
      this.lastCssW = cssW;
      this.lastCssH = cssH;
      this.lastDpr = dpr;
      const pw = Math.floor(cssW * dpr);
      const ph = Math.floor(cssH * dpr);
      if (shimejiCanvas.width !== pw || shimejiCanvas.height !== ph) {
        shimejiCanvas.width = pw;
        shimejiCanvas.height = ph;
      }
      shimejiCtx.setTransform(dpr, 0, 0, dpr, 0, 0);
      shimejiCtx.imageSmoothingEnabled = true;
      shimejiCtx.imageSmoothingQuality = 'high';
    },

    inferType(path) {
      return /\.(mov|webm|mp4)$/i.test(path || '') ? 'video' : 'image';
    },

    fullUrl(relPath) {
      if (!relPath || !this.packId) return '';
      if (/^https?:\/\//i.test(relPath)) return relPath;
      return `${currentBaseUrl}/packs/${encodeURIComponent(this.packId)}/${encodeURI(relPath)}`;
    },

    preloadImage(url) {
      if (!url) return null;
      if (this.imageCache.has(url)) return this.imageCache.get(url);
      const rec = { img: new Image(), ready: false, failed: false, url };
      rec.img.crossOrigin = 'anonymous';
      rec.img.onload = () => { rec.ready = true; };
      rec.img.onerror = () => { rec.failed = true; };
      rec.img.src = url;
      this.imageCache.set(url, rec);
      return rec;
    },

    normalizeStateEntry(raw) {
      if (!raw) return null;
      if (typeof raw === 'string') {
        return { file: raw, frames: [raw], fps: 6, blink: '', mode: '', type: this.inferType(raw) };
      }
      const frames = Array.isArray(raw.frames) && raw.frames.length > 0
        ? raw.frames.filter(Boolean)
        : ((raw.file || raw.asset) ? [raw.file || raw.asset] : []);
      const primary = raw.file || raw.asset || frames[0] || '';
      if (!primary && frames.length === 0) return null;
      return {
        file: primary,
        frames: frames.length > 0 ? frames : [primary],
        fps: (typeof raw.fps === 'number' && raw.fps > 0) ? raw.fps : 6,
        blink: raw.blink || '',
        mode: raw.mode || '',
        type: raw.type || this.inferType(primary)
      };
    },

    getStateEntry(key) {
      if (!this.manifest || !this.manifest.states) return null;
      return this.normalizeStateEntry(this.manifest.states[key]);
    },

    loadPack(manifest, effectivePackId) {
      this.texGen++;
      this.manifest = manifest;
      this.packId = effectivePackId || manifest.id;
      this.archetype = resolvePackArchetype(manifest, this.packId);
      this.steamFx = !!(manifest?.steamFx || this.packId === 'dafeiyu');
      this.starlightFx = (this.packId === 'gemini-chan');
      document.body.setAttribute('data-archetype', this.archetype);

      const p = this.profile();
      this.springX.setParams(135, 16.5);
      this.springY.setParams(p.stiffness, p.damping);
      this.springRot.setParams(p.stiffness * 0.92, p.damping * 1.04);
      this.springX.snap(0);
      this.springY.snap(0);
      this.springRot.snap(0);

      this.currImg = null;
      this.currFlipX = false;
      this.currUrl = '';
      this.currAnimKey = '';
      this.pendingSwap = null;
      this.frameClock = 0;
      this.walkPhase = 0;
      this.walkBlend = 0;
      this.smoothWalkArcY = 0;
      this.smoothWalkTiltDeg = 0;
      this.lastFacing = currentFacing;
      this.idleFacing = 1;
      this.oppositeGazeHoldSec = 0;
      this.lastWalkStepIdx = -1;
      this.lastWorkFrameIdx = -1;
      this.isBlinking = false;
      this.doubleBlinkPending = false;
      this.microAct = null;
      this.pendulumAngle = 0;
      this.pendulumVel = 0;
      this.lipIndex = 0;
      this.lipPendingIndex = 0;
      this.shadowScale = 1.0;
      this.shadowOpacity = 1.0;

      const nowSec = performance.now() * 0.001;
      this.stateEnteredAtSec = nowSec;
      this.nextApprovalPulseAt = nowSec + 2.4;
      this.nextBlinkAt = nowSec + p.blinkMin + Math.random() * p.blinkSpan;
      this.nextMicroAt = nowSec + 1.6 + Math.random() * p.microSpan;

      if (manifest && manifest.states) {
        for (const raw of Object.values(manifest.states)) {
          const entry = this.normalizeStateEntry(raw);
          if (!entry || entry.type === 'video') continue;
          if (entry.file) this.preloadImage(this.fullUrl(entry.file));
          if (entry.blink) this.preloadImage(this.fullUrl(entry.blink));
          for (const f of entry.frames) this.preloadImage(this.fullUrl(f));
        }
      }
      this.resize(true);
      this.syncVideoIfNeeded();
    },

    syncVideoIfNeeded() {
      const entry = this.getStateEntry(currentState) || this.getStateEntry('idle');
      if (entry && entry.type === 'video' && currentBehavior === 'none') {
        const url = this.fullUrl(entry.file);
        this.isVideoMode = true;
        shimejiCanvas.classList.add('hidden');
        if (spriteVideo.getAttribute('data-src') !== url) {
          spriteVideo.setAttribute('data-src', url);
          spriteVideo.src = url;
          spriteVideo.load();
        }
        spriteVideo.classList.add('visible');
        spriteVideo.play().catch(() => {});
      } else if (this.isVideoMode) {
        this.isVideoMode = false;
        spriteVideo.classList.remove('visible');
        try { spriteVideo.pause(); } catch (e) {}
        shimejiCanvas.classList.remove('hidden');
      }
    },

    triggerArchetypeHop(intensity = 1.0) {
      const p = this.profile();
      this.springY.impulse(p.happyHopVel * intensity);
      if (this.archetype === 'genki') {
        this.springRot.impulse((Math.random() < 0.5 ? 1 : -1) * 34 * intensity);
      } else if (this.archetype === 'moe') {
        this.springRot.impulse((Math.random() < 0.5 ? 1 : -1) * 24 * intensity);
      } else {
        this.springRot.impulse((Math.random() < 0.5 ? 1 : -1) * 12 * intensity);
      }
    },

    onAutonomousThought(propKind) {
      if (propKind === 'music') {
        this.springRot.impulse(22);
      } else if (propKind === 'ramen' || propKind === 'steam' || propKind === 'boba') {
        this.springY.impulse(this.archetype === 'ojou' ? -65 : -120);
      } else {
        this.springRot.impulse((Math.random() < 0.5 ? 1 : -1) * 16);
      }
    },

    onStateChanged(nextState, prevState) {
      const nowSec = performance.now() * 0.001;
      this.frameClock = 0;
      this.stateEnteredAtSec = nowSec;
      this.nextApprovalPulseAt = nowSec + 2.4;
      this.lastWorkFrameIdx = -1;
      this.isBlinking = false;
      this.doubleBlinkPending = false;
      this.microAct = null;
      this.springRot.target = 0;
      this.springY.target = 0;

      if (prevState === 'sleeping' && nextState !== 'sleeping') {
        this.springY.impulse(this.archetype === 'ojou' ? -70 : -115);
      } else if (nextState === 'happy') {
        this.triggerArchetypeHop(1.0);
      } else if (nextState === 'approval') {
        this.triggerArchetypeHop(0.65);
      } else if (nextState === 'jealous') {
        this.springRot.impulse(-38);
      } else if (nextState === 'error') {
        this.springRot.impulse(-20);
      } else if (nextState === 'thinking') {
        this.springRot.impulse(15);
      }
      this.syncVideoIfNeeded();
    },

    onBehaviorChanged(prevBehavior, nextBehavior) {
      if (nextBehavior !== prevBehavior) {
        this.frameClock = 0;
        this.lastWalkStepIdx = -1;
        this.microAct = null;
        this.springRot.target = 0;
        if (nextBehavior === 'patrol' && this.walkBlend < 0.05) {
          this.walkPhase = 0;
        }
        if (nextBehavior === 'none' && prevBehavior === 'patrol') {
          this.idleFacing = currentFacing;
        }
      }
      if (nextBehavior === 'landed') {
        this.pendulumAngle = 0;
        this.pendulumVel = 0;
        this.springY.val = 0;
        this.springY.vel = 0;
        // Soft rigid-body bounce settle on touchdown (no rubbery scaleY stretch)
        this.springY.impulse(this.archetype === 'genki' ? -115 : (this.archetype === 'moe' ? -80 : -45));
        this.springRot.impulse((Math.random() < 0.5 ? 1 : -1) * (this.archetype === 'ojou' ? 10 : 18));
      } else if (nextBehavior !== 'dragged' && nextBehavior !== 'falling') {
        this.pendulumVel *= 0.25;
      }
      this.syncVideoIfNeeded();
      syncShadowVisibility();
    },

    onInteract(action) {
      this.microAct = null;
      if (action === 'poke') {
        this.triggerArchetypeHop(1.05);
        this.springRot.impulse((Math.random() < 0.5 ? 1 : -1) * 44);
      } else {
        this.triggerArchetypeHop(0.82);
      }
    },

    updateIdleMicroAct(tSec, dt, pointerRecentlyActive) {
      const p = this.profile();

      // 1. Natural gaze-driven turnaround when cursor lingers on opposite side
      if (pointerRecentlyActive && !isDragging && !isShowcase && Math.abs(smoothLookX) > 0.42) {
        const desiredFace = smoothLookX >= 0 ? 1 : -1;
        if (desiredFace !== this.idleFacing) {
          this.oppositeGazeHoldSec += dt;
          if (this.oppositeGazeHoldSec >= 0.52 && (tSec - this.lastIdleTurnAtSec) >= 1.15) {
            this.idleFacing = desiredFace;
            this.oppositeGazeHoldSec = 0;
            this.lastIdleTurnAtSec = tSec;
            this.springRot.impulse(desiredFace * (this.archetype === 'ojou' ? 14 : 22));
            this.springY.impulse(this.archetype === 'ojou' ? -28 : -52);
          }
        } else {
          this.oppositeGazeHoldSec = Math.max(0, this.oppositeGazeHoldSec - dt * 2.5);
        }
      } else {
        this.oppositeGazeHoldSec = Math.max(0, this.oppositeGazeHoldSec - dt * 2.0);
      }

      // 2. Archetype-distinct organic idle micro-acts (never freezes for 4-8s!)
      if (this.microAct && tSec >= this.microAct.endSec) {
        this.microAct = null;
        this.nextMicroAt = tSec + p.microMin + Math.random() * p.microSpan;
      }

      if (!this.microAct && tSec >= this.nextMicroAt && !isShowcase) {
        const r = Math.random();
        const dir = Math.random() < 0.5 ? 1 : -1;

        if (this.archetype === 'ojou') {
          // 👑 ojou: poised slow head-nod, graceful tilt glance, or calm poise
          if (r < 0.42) {
            this.microAct = { kind: 'nod', startSec: tSec, endSec: tSec + 1.15, dir: 1, deg: 2.3 };
          } else if (r < 0.78) {
            this.microAct = { kind: 'tilt', startSec: tSec, endSec: tSec + 1.7, dir, deg: 2.7 };
          } else {
            const st = Math.random() < 0.65 ? 'thinking' : 'approval';
            this.microAct = { kind: 'pose', startSec: tSec, endSec: tSec + 1.85, dir, tempState: st };
          }
        } else if (this.archetype === 'moe') {
          // 🍡 moe: Q-bouncy double tiptoe, cute double head-tilt, or soft happy hop
          if (r < 0.36) {
            this.microAct = { kind: 'tiptoe', startSec: tSec, endSec: tSec + 1.05, dir, deg: 2.8 };
          } else if (r < 0.70) {
            this.microAct = { kind: 'double_tilt', startSec: tSec, endSec: tSec + 1.45, dir, deg: 5.0 };
            this.springRot.impulse(dir * 26);
          } else if (r < 0.88) {
            this.microAct = { kind: 'hop', startSec: tSec, endSec: tSec + 0.85, dir };
            this.springY.impulse(-165);
          } else {
            const st = Math.random() < 0.6 ? 'happy' : 'thinking';
            this.microAct = { kind: 'pose', startSec: tSec, endSec: tSec + 1.65, dir, tempState: st };
            this.springY.impulse(-95);
          }
        } else {
          // ⚡ genki: playful snappy double head-tilt, energetic double-hop, or lively pose
          if (r < 0.42) {
            this.microAct = { kind: 'doubletake', startSec: tSec, endSec: tSec + 1.18, dir, deg: 6.4 };
            this.springRot.impulse(dir * 42);
          } else if (r < 0.78) {
            this.microAct = { kind: 'double_hop', startSec: tSec, endSec: tSec + 0.95, dir, secondHopDone: false };
            this.springY.impulse(-225);
            this.springRot.impulse(dir * 24);
          } else {
            const st = Math.random() < 0.55 ? 'happy' : 'approval';
            this.microAct = { kind: 'pose', startSec: tSec, endSec: tSec + 1.55, dir, tempState: st };
            this.springY.impulse(-150);
          }
        }
      }

      // 3. Combine continuous organic sway + micro-act + 30Hz gaze micro-tilt & COG shift
      const musicBoost = (systemMonitorEnabled && systemMood === 'music') ? 1.55 : 1.0;
      const swayFreq = p.idleSwayFreq * (musicBoost > 1 ? 1.35 : 1.0);
      const baseSwayDeg = (Math.sin(tSec * swayFreq) * p.idleSwayDeg + Math.sin(tSec * swayFreq * 0.48) * (p.idleSwayDeg * 0.28)) * musicBoost;
      const baseShiftX = Math.sin(tSec * swayFreq - 0.55) * p.idleShiftX * musicBoost;
      const baseBobY = -Math.abs(Math.sin(tSec * swayFreq)) * p.idleBobPx * musicBoost;

      const gazeWeight = pointerRecentlyActive ? 1.0 : 0.45;
      const gazeTiltDeg = Math.max(-2.5, Math.min(2.5, smoothLookX * p.gazeTiltMax * gazeWeight));
      const gazeShiftX = Math.max(-4.0, Math.min(4.0, smoothLookX * p.gazeShiftMax * gazeWeight));
      const gazeShiftY = Math.max(-1.6, Math.min(1.6, smoothLookY * 1.4 * gazeWeight));

      let microRot = 0;
      let microY = 0;
      if (this.microAct) {
        const dur = Math.max(0.1, this.microAct.endSec - this.microAct.startSec);
        const elapsed = tSec - this.microAct.startSec;
        const prog = Math.max(0, Math.min(1, elapsed / dur));

        if (this.microAct.kind === 'nod') {
          const wave = Math.sin(prog * Math.PI);
          microRot = this.microAct.deg * wave;
          microY = -2.2 * Math.sin(prog * Math.PI * 2) * (1 - prog * 0.4);
        } else if (this.microAct.kind === 'tilt') {
          const env = prog < 0.25 ? smootherstep(prog / 0.25) : (prog > 0.72 ? smootherstep((1 - prog) / 0.28) : 1);
          microRot = this.microAct.dir * this.microAct.deg * env;
        } else if (this.microAct.kind === 'tiptoe') {
          // Two cute little tiptoe lifts!
          const twoBeats = Math.abs(Math.sin(prog * Math.PI * 2));
          microY = -5.5 * twoBeats;
          microRot = this.microAct.dir * this.microAct.deg * Math.sin(prog * Math.PI * 2);
        } else if (this.microAct.kind === 'double_tilt' || this.microAct.kind === 'doubletake') {
          let norm = 0;
          if (prog < 0.22) norm = smootherstep(prog / 0.22);
          else if (prog < 0.36) norm = 1;
          else if (prog < 0.56) norm = 1 - 1.72 * smootherstep((prog - 0.36) / 0.20);
          else if (prog < 0.70) norm = -0.72;
          else norm = -0.72 * (1 - smootherstep((prog - 0.70) / 0.30));
          microRot = this.microAct.dir * this.microAct.deg * norm;
        } else if (this.microAct.kind === 'double_hop') {
          if (!this.microAct.secondHopDone && prog >= 0.46) {
            this.microAct.secondHopDone = true;
            this.springY.impulse(-170);
            this.springRot.impulse(-this.microAct.dir * 22);
          }
        }
      }

      this.springRot.target = baseSwayDeg + microRot + gazeTiltDeg;
      this.springX.target = baseShiftX + gazeShiftX;
      this.springY.target = Math.min(0, baseBobY + microY + Math.min(0, gazeShiftY));
    },

    updateStateMotion(tSec, stKey, pointerRecentlyActive) {
      const age = Math.max(0, tSec - this.stateEnteredAtSec);
      const p = this.profile();
      const isOjou = this.archetype === 'ojou';
      const isGenki = this.archetype === 'genki';
      const gazeTilt = pointerRecentlyActive ? Math.max(-2.0, Math.min(2.0, smoothLookX * 1.8)) : 0;
      const gazeShiftX = pointerRecentlyActive ? Math.max(-3.5, Math.min(3.5, smoothLookX * 3.0)) : 0;

      this.springY.target = 0;
      this.springX.target = gazeShiftX * 0.75;

      if (currentBehavior === 'peek_left' || currentBehavior === 'peek_right') {
        const peekDir = currentBehavior === 'peek_left' ? 1 : -1;
        this.springRot.target = peekDir * (1.8 + Math.sin(tSec * 1.45) * 1.4);
        this.springX.target = 0;
        return;
      }

      if (stKey === 'thinking') {
        const base = isOjou ? 2.0 : 3.2;
        const amp = isOjou ? 1.0 : 1.5;
        const env = smootherstep(Math.min(1, age / 0.35));
        this.springRot.target = (base + Math.sin(tSec * 1.6) * amp) * env + gazeTilt * 0.6;
      } else if (stKey === 'working') {
        const swayAmp = isOjou ? 0.9 : (isGenki ? 2.2 : 1.6);
        this.springRot.target = Math.sin(tSec * (isGenki ? 5.2 : 3.6)) * swayAmp;
      } else if (stKey === 'happy') {
        const swayAmp = isOjou ? 1.6 : (isGenki ? 3.2 : 2.5);
        this.springRot.target = Math.sin(tSec * (isGenki ? 4.8 : 3.8)) * swayAmp;
      } else if (stKey === 'approval') {
        const env = smootherstep(Math.min(1, age / 0.25));
        this.springRot.target = Math.sin(tSec * 2.8) * (isOjou ? 1.2 : 2.0) * env;
        if (tSec >= this.nextApprovalPulseAt) {
          this.nextApprovalPulseAt = tSec + 2.6;
          this.springY.impulse(isOjou ? -55 : -90);
        }
      } else if (stKey === 'jealous') {
        const burst = Math.sin(age * 16.0) * Math.exp(-age * 2.4) * 3.8;
        const pout = -2.2 + Math.sin(tSec * 2.8) * 1.3;
        this.springRot.target = burst + pout;
      } else if (stKey === 'error') {
        const env = smootherstep(Math.min(1, age / 0.4));
        this.springRot.target = (-3.0 + Math.sin(tSec * 1.7) * 1.1) * env;
      } else if (stKey === 'sleeping') {
        const env = smootherstep(Math.min(1, age / 0.45));
        this.springRot.target = Math.sin(tSec * 0.95) * 1.35 * env;
        this.springX.target = 0;
        // Subtle vertical slow breathing rise/fall ONLY via Y-translate (ZERO scaleY stretch)
        this.springY.target = -Math.sin(tSec * 1.45) * 0.9 * env;
      } else if (stKey === 'speaking') {
        this.springRot.target = Math.sin(tSec * 2.4) * (isOjou ? 1.0 : 1.7) + gazeTilt * 0.7;
        this.springX.target = gazeShiftX * 0.85;
      }
    },

    shouldUseAnticipationSwap(prevAnimKey, nextAnimKey, isSameFlip) {
      if (!prevAnimKey || !this.currImg) return false;
      // Isomorphic switches (blink & speaking lip-sync) MUST be 0ms clean direct cut!
      if ((prevAnimKey === 'idle' && nextAnimKey === 'idle_blink') ||
          (prevAnimKey === 'idle_blink' && nextAnimKey === 'idle')) {
        return false;
      }
      if (prevAnimKey === 'speaking' && nextAnimKey === 'speaking') return false;
      if ((prevAnimKey === 'idle' && nextAnimKey === 'speaking') ||
          (prevAnimKey === 'speaking' && nextAnimKey === 'idle')) {
        return false;
      }
      // Same-loop cel animation frames (patrol walk / working / dragged) cut crisply at 0ms
      if (prevAnimKey === nextAnimKey && isSameFlip) return false;
      // Major state / posture changes use a snappy 42ms spring anticipation dip + clean cut!
      return prevAnimKey !== nextAnimKey;
    },

    selectActiveFrameUrl(nowMs, tSec, dt, pointerRecentlyActive) {
      if (!this.manifest || !this.manifest.states) return { url: '', flipX: false, animKey: 'empty' };

      const idleEntry = this.getStateEntry('idle') || this.normalizeStateEntry(Object.values(this.manifest.states)[0]);
      const idleBlinkUrl = (idleEntry && idleEntry.blink)
        ? this.fullUrl(idleEntry.blink)
        : (this.getStateEntry('idle_blink') ? this.fullUrl(this.getStateEntry('idle_blink').file) : '');
      const p = this.profile();

      // 1. Pick-up dangling / Falling
      if (currentBehavior === 'dragged' || currentBehavior === 'falling') {
        const dragEntry = this.getStateEntry('dragged') || this.getStateEntry('error') || idleEntry;
        const frames = dragEntry.frames;
        const fps = dragEntry.fps || 6;
        const idx = Math.floor(this.frameClock * fps) % frames.length;
        return { url: this.fullUrl(frames[idx]), flipX: currentFacing < 0, animKey: 'dragged' };
      }

      // 2. Screen-edge Peeking
      if (currentBehavior === 'peek_left' || currentBehavior === 'peek_right') {
        const peekEntry = this.getStateEntry('peek') || idleEntry;
        const flipX = (currentBehavior === 'peek_right');
        return { url: this.fullUrl(peekEntry.file), flipX, animKey: currentBehavior };
      }

      // 3. Autonomous Bottom-Edge Patrol Walking
      if (currentBehavior === 'patrol') {
        const walkEntry = this.getStateEntry('walk') || idleEntry;
        const frames = walkEntry.frames;
        const idx = Math.floor(this.walkPhase) % frames.length;
        return { url: this.fullUrl(frames[idx]), flipX: currentFacing < 0, animKey: 'patrol' };
      }

      // 4. Normal Daemon States
      const stKey = (speechActive && currentState === 'idle') ? 'speaking' : currentState;
      const stEntry = this.getStateEntry(stKey) || idleEntry;
      if (!stEntry) return { url: '', flipX: false, animKey: 'none' };
      const flipIdle = (this.idleFacing < 0);

      // 4a. Speaking with RMS lip-sync (0ms crisp isomorphic cut!)
      if (stKey === 'speaking') {
        const frames = stEntry.frames;
        if (frames.length >= 2) {
          let desiredIdx = 0;
          const liveAmpFresh = (nowMs - lastLiveAmpAt) < 280;
          if (liveAmpFresh) {
            if (frames.length === 2) {
              if (this.lipIndex === 0) desiredIdx = smoothAmp > 0.10 ? 1 : 0;
              else desiredIdx = smoothAmp < 0.055 ? 0 : 1;
            } else {
              if (smoothAmp < 0.055) desiredIdx = 0;
              else if (smoothAmp < 0.24) desiredIdx = Math.min(1, frames.length - 1);
              else desiredIdx = frames.length - 1;
            }
          } else {
            const openCount = Math.max(1, frames.length - 1);
            desiredIdx = Math.floor(this.frameClock * 4.8) % (openCount + 1);
          }

          if (desiredIdx > this.lipIndex) {
            this.lipIndex = desiredIdx;
            this.lipPendingIndex = desiredIdx;
            this.lipPendingSince = nowMs;
            if (nowMs - this.lastSpeakPeakAt > 210) {
              this.lastSpeakPeakAt = nowMs;
              const energy = liveAmpFresh ? Math.max(0.4, Math.min(0.95, smoothAmp)) : 0.60;
              this.springY.impulse(-p.speakHopPx * 18.0 * energy);
              this.springRot.impulse((Math.random() < 0.5 ? 1 : -1) * p.speakNodDeg * 5.8 * energy);
            }
          } else if (desiredIdx !== this.lipIndex) {
            if (desiredIdx !== this.lipPendingIndex) {
              this.lipPendingIndex = desiredIdx;
              this.lipPendingSince = nowMs;
            } else if (nowMs - this.lipPendingSince >= 80) {
              this.lipIndex = desiredIdx;
            }
          }
          const clampedIdx = Math.max(0, Math.min(frames.length - 1, this.lipIndex));
          return { url: this.fullUrl(frames[clampedIdx]), flipX: flipIdle, animKey: 'speaking' };
        }
        return { url: this.fullUrl(stEntry.file), flipX: flipIdle, animKey: 'speaking' };
      }

      // 4b. Crisp Idle with natural 0ms blink + 3-archetype organic micro-acts + gaze follow
      if (stKey === 'idle') {
        this.updateIdleMicroAct(tSec, dt, pointerRecentlyActive);

        if (this.microAct && this.microAct.kind === 'pose' && this.microAct.tempState) {
          const tempEntry = this.getStateEntry(this.microAct.tempState);
          if (tempEntry && tempEntry.file) {
            return { url: this.fullUrl(tempEntry.file), flipX: flipIdle, animKey: 'micro_pose' };
          }
        }

        if (idleBlinkUrl) {
          if (!this.isBlinking && tSec >= this.nextBlinkAt) {
            this.isBlinking = true;
            this.blinkEndAt = tSec + 0.12;
          } else if (this.isBlinking && tSec >= this.blinkEndAt) {
            this.isBlinking = false;
            if (!this.doubleBlinkPending && Math.random() < 0.20) {
              this.doubleBlinkPending = true;
              this.nextBlinkAt = tSec + 0.14;
            } else {
              this.doubleBlinkPending = false;
              this.nextBlinkAt = tSec + p.blinkMin + Math.random() * p.blinkSpan;
            }
          }
          if (this.isBlinking) {
            return { url: idleBlinkUrl, flipX: flipIdle, animKey: 'idle_blink' };
          }
        }
        return { url: this.fullUrl(stEntry.file), flipX: flipIdle, animKey: 'idle' };
      }

      // 4c. Working typing cadence
      if (stKey === 'working' && stEntry.frames.length >= 2) {
        const fps = stEntry.fps || (this.archetype === 'genki' ? 6 : (this.archetype === 'ojou' ? 4 : 5));
        const idx = Math.floor(this.frameClock * fps) % stEntry.frames.length;
        if (idx !== this.lastWorkFrameIdx) {
          this.lastWorkFrameIdx = idx;
          this.springY.impulse(-p.workTapPx * 17.0);
        }
        return { url: this.fullUrl(stEntry.frames[idx]), flipX: false, animKey: 'working' };
      }

      // 4d. Multi-frame looping states or crisp single-frame emotes
      if (stEntry.frames.length >= 2) {
        const fps = stEntry.fps || 6;
        const idx = Math.floor(this.frameClock * fps) % stEntry.frames.length;
        return { url: this.fullUrl(stEntry.frames[idx]), flipX: false, animKey: stKey };
      }

      return { url: this.fullUrl(stEntry.file), flipX: false, animKey: stKey };
    },

    update(dt, tSec, nowMs, pointerRecentlyActive) {
      if (activeEngine !== 'sprite' || this.isVideoMode) return;
      this.resize();
      this.frameClock += dt;

      const p = this.profile();

      // Smoothly ramp patrol stride weight in/out
      let walkArcY = 0;
      if (currentBehavior === 'patrol') {
        this.walkBlend = Math.min(1, this.walkBlend + dt / 0.16);
        const w = smootherstep(this.walkBlend);
        const walkEntry = this.getStateEntry('walk');
        const baseFps = (walkEntry && walkEntry.fps) ? walkEntry.fps : 7;
        const rawSpeed = Math.max(0.0, Math.min(1.5, patrolSpeedRatio));
        const frameSpeed = Math.max(0.28, rawSpeed);
        const arcSpeed = Math.max(0.06, rawSpeed) * w;
        this.walkPhase += dt * baseFps * frameSpeed;

        if (currentFacing !== this.lastFacing) {
          this.lastFacing = currentFacing;
          this.springRot.impulse(currentFacing * 18);
        }

        const stepPhase = this.walkPhase * Math.PI * 0.5;
        if (this.archetype === 'ojou') {
          this.smoothWalkArcY = -(0.5 - 0.5 * Math.cos(stepPhase * 2.0)) * p.walkLiftPx * arcSpeed;
          this.smoothWalkTiltDeg = currentFacing * p.walkLeanDeg * arcSpeed + Math.sin(stepPhase) * p.walkWaddleDeg * arcSpeed;
        } else {
          this.smoothWalkArcY = -Math.abs(Math.sin(stepPhase)) * p.walkLiftPx * arcSpeed;
          this.smoothWalkTiltDeg = (currentFacing * p.walkLeanDeg + Math.sin(stepPhase) * p.walkWaddleDeg) * arcSpeed;
        }
        walkArcY = this.smoothWalkArcY;
        this.springRot.target = this.smoothWalkTiltDeg;
        this.springX.target = 0;
        this.springY.target = 0;
      } else {
        this.lastFacing = currentFacing;
        if (this.walkBlend > 0.001) {
          this.walkBlend = Math.max(0, this.walkBlend - dt / 0.22);
          const w = smootherstep(this.walkBlend);
          walkArcY = this.smoothWalkArcY * w;
          if (this.walkBlend <= 0.005) {
            this.walkBlend = 0;
            this.walkPhase = 0;
            this.smoothWalkArcY = 0;
            this.smoothWalkTiltDeg = 0;
          }
        }
      }

      // Select active frame & apply ghost-free crisp swap or spring-anticipation swap
      const { url, flipX, animKey } = this.selectActiveFrameUrl(nowMs, tSec, dt, pointerRecentlyActive);
      const stKey = (speechActive && currentState === 'idle') ? 'speaking' : currentState;
      if (currentBehavior !== 'patrol' && currentBehavior !== 'dragged' && currentBehavior !== 'falling' && stKey !== 'idle') {
        this.updateStateMotion(tSec, stKey, pointerRecentlyActive);
      } else if (currentBehavior === 'peek_left' || currentBehavior === 'peek_right') {
        this.updateStateMotion(tSec, stKey, pointerRecentlyActive);
      }

      if (url && (url !== this.currUrl || flipX !== this.currFlipX)) {
        const rec = this.preloadImage(url);
        if (rec && rec.ready && !rec.failed && rec.img.naturalWidth > 0) {
          const useAnticipation = this.shouldUseAnticipationSwap(this.currAnimKey, animKey, flipX === this.currFlipX);
          if (!useAnticipation) {
            this.pendingSwap = null;
            this.currImg = rec.img;
            this.currFlipX = flipX;
            this.currUrl = url;
            this.currAnimKey = animKey;
          } else {
            // Queue peak-velocity clean cut (42ms spring anticipation dip -> 100% solid frame cut -> rebound!)
            if (!this.pendingSwap || this.pendingSwap.url !== url || this.pendingSwap.flipX !== flipX) {
              this.springY.impulse(this.archetype === 'ojou' ? -40 : -72);
              this.pendingSwap = { img: rec.img, flipX, url, animKey, swapAtMs: nowMs + 42 };
            }
          }
        }
      } else if (url && !this.currImg) {
        const rec = this.preloadImage(url);
        if (rec && rec.ready && !rec.failed && rec.img.naturalWidth > 0) {
          this.currImg = rec.img;
          this.currFlipX = flipX;
          this.currUrl = url;
          this.currAnimKey = animKey;
        }
      }

      if (this.pendingSwap && nowMs >= this.pendingSwap.swapAtMs) {
        this.currImg = this.pendingSwap.img;
        this.currFlipX = this.pendingSwap.flipX;
        this.currUrl = this.pendingSwap.url;
        this.currAnimKey = this.pendingSwap.animKey;
        this.pendingSwap = null;
      }

      // Tick sub-stepped second-order springs (X, Y, Rotation ONLY — zero scaleY stretch!)
      this.springX.update(dt);
      this.springY.update(dt);
      if (this.springY.val > 0) {
        this.springY.val = 0;
        this.springY.vel = this.springY.vel > 140 ? -this.springY.vel * 0.14 : 0;
      }
      this.springRot.update(dt);

      const cssW = Math.max(100, shimejiCanvas.clientWidth || window.innerWidth);
      const cssH = Math.max(100, shimejiCanvas.clientHeight || window.innerHeight);
      shimejiCtx.clearRect(0, 0, cssW, cssH);
      if (!this.currImg || !this.currImg.naturalWidth) return;

      // Damped pendulum physics while lifted/falling (anchored near collar 50% 18%, ±14deg)
      let pendulumRad = 0;
      if (currentBehavior === 'dragged' || currentBehavior === 'falling') {
        const maxRad = (14.0 * Math.PI) / 180.0;
        const targetFromVx = Math.max(-maxRad, Math.min(maxRad, (-rawDragVx / 950.0) * maxRad));
        const subtleDangle = Math.sin(tSec * 5.2) * (currentBehavior === 'dragged' ? 0.045 : 0.025);
        const target = Math.max(-maxRad, Math.min(maxRad, targetFromVx + subtleDangle));
        this.pendulumVel += (-120.0 * (this.pendulumAngle - target) - 9.5 * this.pendulumVel) * dt;
        this.pendulumAngle += this.pendulumVel * dt;
        this.pendulumAngle = Math.max(-maxRad * 1.15, Math.min(maxRad * 1.15, this.pendulumAngle));
        pendulumRad = this.pendulumAngle;
      } else {
        this.pendulumAngle *= Math.pow(0.01, dt);
        this.pendulumVel = 0;
      }

      const totalOffsetX = (currentBehavior === 'dragged' || currentBehavior === 'falling' || currentBehavior === 'peek_left' || currentBehavior === 'peek_right')
        ? 0
        : Math.max(-6, Math.min(6, this.springX.val));
      const totalOffsetY = Math.max(-24, Math.min(0, this.springY.val + walkArcY));
      const bodyTiltRad = (currentBehavior === 'dragged' || currentBehavior === 'falling')
        ? 0
        : (Math.max(-10, Math.min(10, this.springRot.val)) * Math.PI) / 180.0;

      // Dynamic contact shadow
      const airborne = (
        currentBehavior === 'dragged' ||
        currentBehavior === 'falling' ||
        currentBehavior === 'peek_left' ||
        currentBehavior === 'peek_right' ||
        isDragging
      );
      const liftPx = Math.max(0, -totalOffsetY);
      const targetShadowScale = airborne ? 0.55 : Math.max(0.72, 1.0 - liftPx / 44.0);
      const targetShadowOpacity = airborne ? 0.0 : Math.max(0.35, 1.0 - liftPx / 38.0);
      const shLerp = 1.0 - Math.exp(-dt * 15.0);
      this.shadowScale += (targetShadowScale - this.shadowScale) * shLerp;
      this.shadowOpacity += (targetShadowOpacity - this.shadowOpacity) * shLerp;
      contactShadow.style.transform = `translateX(${totalOffsetX.toFixed(1)}px) scale(${this.shadowScale.toFixed(3)})`;
      contactShadow.style.opacity = this.shadowOpacity.toFixed(3);

      // Clean 100% solid single-frame draw (strictly source-over, scaleY === 1.0)
      const padTop = cssH * 0.08;
      const padBottom = cssH * 0.05;
      const padSide = cssW * 0.06;
      const availW = cssW - padSide * 2;
      const availH = cssH - padTop - padBottom;

      const img = this.currImg;
      const imgAspect = img.naturalWidth / Math.max(1, img.naturalHeight);
      let drawH = availH;
      let drawW = drawH * imgAspect;
      if (drawW > availW) {
        drawW = availW;
        drawH = drawW / imgAspect;
      }
      const footX = cssW * 0.5 + totalOffsetX;
      const footY = cssH - padBottom;
      const drawX = footX - drawW * 0.5;
      const drawY = footY - drawH + totalOffsetY;

      shimejiCtx.save();
      shimejiCtx.globalCompositeOperation = 'source-over';
      shimejiCtx.globalAlpha = 1.0;

      if (Math.abs(pendulumRad) > 0.001) {
        const collarX = footX;
        const collarY = drawY + drawH * 0.18;
        shimejiCtx.translate(collarX, collarY);
        shimejiCtx.rotate(pendulumRad);
        shimejiCtx.translate(-collarX, -collarY);
      }

      shimejiCtx.translate(footX, footY + totalOffsetY);
      if (Math.abs(bodyTiltRad) > 0.0005) shimejiCtx.rotate(bodyTiltRad);
      if (this.currFlipX) shimejiCtx.scale(-1, 1);
      shimejiCtx.translate(-footX, -(footY + totalOffsetY));

      shimejiCtx.drawImage(img, drawX, drawY, drawW, drawH);
      shimejiCtx.restore();
    }
  };

  // =========================================================================
  // PACK LOADER
  // =========================================================================
  async function fetchPackManifest(requestedPackId, baseUrl) {
    const cleanBase = (baseUrl || currentBaseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const fallbacks = [requestedPackId || 'dafeiyu', 'dafeiyu', 'doujie-heisi', 'claude-ojou', 'gpt-dragon', 'doubao-hanpi', 'gemini-chan', 'gemini-violet', 'qwen-chan', 'grok-chan'];
    const tried = new Set();
    let resp = null;
    let targetPackId = fallbacks[0];
    for (const candidate of fallbacks) {
      if (!candidate || tried.has(candidate)) continue;
      tried.add(candidate);
      targetPackId = candidate;
      const url = `${cleanBase}/packs/${encodeURIComponent(candidate)}/pack.json`;
      resp = await fetch(url, { cache: 'no-store' });
      if (resp.ok) break;
    }
    if (!resp || !resp.ok) throw new Error('pack fetch failed');
    const manifest = await resp.json();
    return { manifest, targetPackId, baseUrl: cleanBase };
  }

  async function loadPack({
    packId,
    id,
    baseUrl,
    prefetched = null,
    silentLoading = false,
    initialClipCandidates = null,
    onInitialClipFinished = null
  } = {}) {
    const seq = ++loadSeq;
    const requestedPackId = packId || id;
    currentBaseUrl = (baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');

    try {
      const fetched = prefetched || await fetchPackManifest(requestedPackId, currentBaseUrl);
      if (seq !== loadSeq) return { ok: false, cancelled: true };
      const { manifest, targetPackId } = fetched;
      currentPack = manifest;
      const effectivePackId = manifest.id || targetPackId;

      if (Array.isArray(manifest.accent) && manifest.accent.length >= 2) {
        document.documentElement.style.setProperty('--glow-a', manifest.accent[0] + '33');
        document.documentElement.style.setProperty('--glow-b', manifest.accent[1] + '22');
      }

      const resolvedArchetype = resolvePackArchetype(manifest, effectivePackId);
      const engine = (manifest.engine || 'sprite').toLowerCase();
      const modelPath = manifest.modelUrl || manifest.model;
      const is3DModel = (engine === 'vrm' || engine === 'glb' || engine === 'fbx' || engine === '3d' || /\.(vrm|glb|fbx)$/i.test(modelPath || ''));

      let enterClipActive = false;
      if (engine === 'live2d' && modelPath) {
        vrmEngine.unload();
        switchEngineLayer('live2d');
        if (!silentLoading) setLoading(true, '✨ 加载 Live2D 模型…');
        const fullModelUrl = `${currentBaseUrl}/packs/${encodeURIComponent(effectivePackId)}/${encodeURI(modelPath)}`;
        await live2d.load(fullModelUrl, manifest.framing);
        if (seq !== loadSeq) return { ok: false, cancelled: true };
        setLoading(false);
        flashEngineChip(`Live2D · ${manifest.selfName || manifest.name}`);
      } else if (is3DModel && modelPath) {
        live2d.unload();
        switchEngineLayer('vrm');
        if (!silentLoading) setLoading(true, '🌟 加载 3D 模型…');
        const fullModelUrl = /^https?:\/\//i.test(modelPath)
          ? modelPath
          : `${currentBaseUrl}/packs/${encodeURIComponent(effectivePackId)}/${encodeURI(modelPath)}`;
        try {
          const vrmLoaded = await vrmEngine.load(fullModelUrl, manifest, effectivePackId, {
            initialClipCandidates,
            onInitialClipFinished
          });
          if (seq !== loadSeq) return { ok: false, cancelled: true };
          setLoading(false);
          enterClipActive = !!vrmLoaded?.enterClipActive;
          const tag = vrmEngine.isFbxModel ? '3D FBX' : (vrmEngine.isGenericGlb ? '3D GLB' : '3D VRM');
          flashEngineChip(`${tag} · ${manifest.selfName || manifest.name}`);
        } catch (err3d) {
          console.error('3D model load failed, checking sprite backup:', err3d);
          if (seq !== loadSeq) return { ok: false, cancelled: true };
          if (manifest.states && manifest.states.idle) {
            vrmEngine.unload();
            switchEngineLayer('sprite');
            setLoading(false);
            shimejiEngine.loadPack(manifest, effectivePackId);
            flashEngineChip(`${manifest.emoji || '✨'} ${manifest.selfName || manifest.name}`);
          } else {
            throw err3d;
          }
        }
      } else {
        live2d.unload();
        vrmEngine.unload();
        switchEngineLayer('sprite');
        setLoading(false);
        shimejiEngine.loadPack(manifest, effectivePackId);
        flashEngineChip(`${manifest.emoji || '✨'} ${manifest.selfName || manifest.name}`);
      }

      postNative({
        type: 'packLoaded',
        packId: effectivePackId,
        engine: activeEngine,
        archetype: resolvedArchetype,
        bubbleOffsetY: (manifest.anchor && typeof manifest.anchor.bubbleOffsetY === 'number') ? manifest.anchor.bubbleOffsetY : 12
      });
      scheduleAutonomousLife(true);
      return { ok: true, packId: effectivePackId, engine: activeEngine, enterClipActive };
    } catch (e) {
      console.error('loadPack error:', e);
      setLoading(true, '⚠️ 模型加载失败，请重试');
      setTimeout(() => setLoading(false), 3000);
      return { ok: false, error: e };
    }
  }

  function setState({ state, emotion }) {
    const next = state || 'idle';
    const prev = currentState;
    currentState = next;
    if (emotion) currentEmotion = emotion;
    document.body.setAttribute('data-state', next);

    updateTaskBadge();
    if (next === prev) return;

    if (activeEngine === 'live2d') live2d.onStateChanged(next, prev);
    else if (activeEngine === 'vrm') vrmEngine.onStateChanged(next, prev);
    else if (activeEngine === 'sprite') shimejiEngine.onStateChanged(next, prev);

    if (next === 'happy') spawnBurst('happy');
    else if (next === 'jealous') spawnBurst('jealous');
    else if (next === 'error') spawnBurst('error');
    else if (next === 'thinking' || next === 'approval') spawnBurst('sparkle');
  }

  function setAmplitude(amp) {
    lastLiveAmpAt = performance.now();
    currentAmp = Math.max(0, Math.min(1, Number(amp) || 0));
    document.documentElement.style.setProperty('--amp', currentAmp.toFixed(3));
    if ((currentState === 'speaking' || speechActive) && currentAmp > 0.28 && Math.random() < 0.18) {
      spawnMusicNote();
    }
  }

  // =========================================================================
  // PURE-TRANSPARENT FLOATING MICRO-PROPS & COMPLETE PARTICLE FX SYSTEM
  // (100% transparent Canvas vectors — ZERO opaque box/disc backdrops!)
  // =========================================================================
  const fxCanvas = document.getElementById('fx-canvas');
  const fxCtx = fxCanvas.getContext('2d');
  const particles = [];

  function resizeFX() {
    const dpr = Math.min(window.devicePixelRatio || 1, 2.5);
    fxCanvas.width = Math.max(1, Math.floor(window.innerWidth * dpr));
    fxCanvas.height = Math.max(1, Math.floor(window.innerHeight * dpr));
    fxCtx.setTransform(dpr, 0, 0, dpr, 0, 0);
  }

  function spawnParticle(opts) {
    particles.push({
      x: opts.x,
      y: opts.y,
      vx: opts.vx || 0,
      vy: opts.vy || -0.5,
      size: opts.size || 9,
      life: 0,
      maxLife: opts.maxLife || 60,
      kind: opts.kind || 'star',
      color: opts.color || '#F5D0FE',
      rot: Math.random() * Math.PI * 2,
      vrot: (Math.random() - 0.5) * 0.06,
      glyph: opts.glyph || '',
      swayAmp: opts.swayAmp || 0,
      swayFreq: opts.swayFreq || 0.06,
      maxAlpha: opts.maxAlpha || 0.85
    });
  }

  // =========================================================================
  // CINEMA-GRADE RESTRAINED BOKEH & RIPPLE FX ENGINE
  // Levels: 'minimal' (default: zero idle clutter, subtle 0.75s tactile glints)
  //         'ambient' (minimal + <= 4 slow outer-halo bokeh motes)
  //         'off'     (100% pure character animation, zero particles/rings)
  // =========================================================================
  function getCharacterFxPalette() {
    const pid = (currentPack && currentPack.id) ? String(currentPack.id) : '';
    switch (pid) {
      case 'dafeiyu':
        return ['rgba(186, 230, 253, 0.85)', 'rgba(224, 242, 254, 0.80)', 'rgba(125, 211, 252, 0.72)'];
      case 'qwen-chan':
        return ['rgba(147, 197, 253, 0.82)', 'rgba(253, 230, 138, 0.78)', 'rgba(224, 242, 254, 0.76)'];
      case 'gemini-violet':
      case 'gemini-chan':
        return ['rgba(216, 180, 254, 0.85)', 'rgba(249, 168, 212, 0.75)', 'rgba(253, 230, 138, 0.72)'];
      case 'grok-chan':
        return ['rgba(251, 191, 36, 0.80)', 'rgba(244, 63, 94, 0.72)', 'rgba(254, 243, 199, 0.76)'];
      case 'claude-ojou':
      case 'gpt-dragon':
        return ['rgba(253, 230, 138, 0.85)', 'rgba(254, 249, 195, 0.78)', 'rgba(245, 208, 254, 0.68)'];
      case 'doujie-heisi':
        return ['rgba(251, 113, 133, 0.78)', 'rgba(253, 230, 138, 0.78)', 'rgba(254, 226, 226, 0.72)'];
      default:
        return ['rgba(253, 230, 138, 0.82)', 'rgba(216, 180, 254, 0.78)', 'rgba(249, 168, 212, 0.74)'];
    }
  }

  function spawnBurst(kind, originX, originY) {
    if (fxLevel === 'off') return;
    const w = window.innerWidth;
    const h = window.innerHeight;
    const cx = originX ?? w * 0.5;
    const cy = originY ?? h * 0.36;
    const palette = getCharacterFxPalette();

    // Tactile tap ripple on poke / jealous / error
    if (kind === 'poke' || kind === 'jealous' || kind === 'error') {
      spawnParticle({
        x: cx,
        y: cy,
        vx: 0,
        vy: 0,
        size: 28,
        maxLife: 32,
        kind: 'ripple',
        color: kind === 'error' ? 'rgba(147, 197, 253, 0.75)' : 'rgba(251, 113, 133, 0.72)',
        maxAlpha: 0.62
      });
      for (let i = 0; i < 3; i++) {
        const a = (Math.PI * 2 * i) / 3 + Math.random() * 0.6;
        spawnParticle({
          x: cx + Math.cos(a) * 8,
          y: cy + Math.sin(a) * 8,
          vx: Math.cos(a) * 0.75,
          vy: Math.sin(a) * 0.65 - 0.15,
          size: 3.2 + Math.random() * 1.6,
          maxLife: 28,
          kind: 'bokeh',
          color: palette[i % palette.length],
          maxAlpha: 0.65
        });
      }
      return;
    }

    // Soft outer-halo bokeh + slender 4-point light glints for pet / happy / sparkle / charging
    const count = (kind === 'pet' || kind === 'happy') ? 5 : 4;
    const colors = kind === 'charging'
      ? ['rgba(110, 231, 183, 0.82)', 'rgba(253, 230, 138, 0.78)', 'rgba(167, 243, 208, 0.75)']
      : palette;

    // Gentle expanding halo ring on pet
    if (kind === 'pet' || kind === 'happy') {
      spawnParticle({
        x: cx,
        y: cy,
        vx: 0,
        vy: 0,
        size: 34,
        maxLife: 38,
        kind: 'ripple',
        color: colors[0],
        maxAlpha: 0.42
      });
    }

    for (let i = 0; i < count; i++) {
      // Spread along an upward fan around the perimeter so particles never clutter the face
      const side = (i % 2 === 0 ? -1 : 1);
      const offsetX = side * (16 + Math.random() * 24);
      const offsetY = (Math.random() - 0.5) * 18;
      spawnParticle({
        x: cx + offsetX,
        y: cy + offsetY,
        vx: side * (0.18 + Math.random() * 0.28),
        vy: -0.42 - Math.random() * 0.34,
        size: i % 2 === 0 ? (4.5 + Math.random() * 2.5) : (5.5 + Math.random() * 2.5),
        maxLife: 38 + Math.random() * 14,
        kind: i % 2 === 0 ? 'bokeh' : 'star',
        color: colors[i % colors.length],
        swayAmp: 0.14,
        swayFreq: 0.08,
        maxAlpha: 0.72
      });
    }
  }

  function spawnAmbientHaloMote() {
    if (fxLevel !== 'ambient') return;
    if (currentBehavior !== 'none' || isDragging) return;
    if (particles.length >= 4) return;
    const w = window.innerWidth;
    const h = window.innerHeight;
    const palette = getCharacterFxPalette();
    // Strictly spawn in the outer left/right margin (never across face or center torso)
    const onRight = Math.random() < 0.5;
    const x = onRight ? w * (0.76 + Math.random() * 0.14) : w * (0.10 + Math.random() * 0.14);
    const y = h * (0.30 + Math.random() * 0.44);
    spawnParticle({
      x,
      y,
      vx: (Math.random() - 0.5) * 0.08,
      vy: -0.18 - Math.random() * 0.16,
      size: 3.2 + Math.random() * 2.6,
      maxLife: 88 + Math.random() * 34,
      kind: Math.random() < 0.35 ? 'star' : 'bokeh',
      color: palette[Math.floor(Math.random() * palette.length)],
      swayAmp: 0.12,
      swayFreq: 0.05,
      maxAlpha: 0.46
    });
  }

  function drawStar(c, x, y, r, rot) {
    c.save();
    c.translate(x, y);
    c.rotate(rot);
    c.beginPath();
    for (let i = 0; i < 4; i++) {
      const a = (i * Math.PI) / 2;
      c.lineTo(Math.cos(a) * r, Math.sin(a) * r);
      c.lineTo(Math.cos(a + Math.PI / 4) * (r * 0.16), Math.sin(a + Math.PI / 4) * (r * 0.16));
    }
    c.closePath();
    c.fill();
    c.restore();
  }

  let fxTick = 0;
  let fxCanvasDirty = false;
  function renderFX(nowMs, tSec) {
    fxTick++;

    if (fxLevel === 'off') {
      if (particles.length) particles.length = 0;
      if (fxCanvasDirty) {
        fxCtx.clearRect(0, 0, window.innerWidth, window.innerHeight);
        fxCanvasDirty = false;
      }
      return;
    }

    if (fxLevel === 'ambient' && fxTick % 50 === 0) {
      spawnAmbientHaloMote();
    }

    // Zero GPU 2D-layer recomposite when there are no active particles
    if (particles.length === 0) {
      if (fxCanvasDirty) {
        fxCtx.clearRect(0, 0, window.innerWidth, window.innerHeight);
        fxCanvasDirty = false;
      }
      return;
    }

    fxCtx.clearRect(0, 0, window.innerWidth, window.innerHeight);
    fxCanvasDirty = true;

    // Render subtle bokeh orbs, slender light glints, and hairline ripples
    for (let i = particles.length - 1; i >= 0; i--) {
      const p = particles[i];
      p.life++;
      if (p.life >= p.maxLife) {
        particles.splice(i, 1);
        continue;
      }
      p.x += p.vx + (p.swayAmp ? Math.sin(p.life * p.swayFreq) * p.swayAmp : 0);
      p.y += p.vy;
      p.rot += p.vrot;

      const prog = p.life / p.maxLife;
      const easeOut = 1 - Math.pow(1 - prog, 2.2);
      const alpha = (prog < 0.18 ? (prog / 0.18) : (1 - (prog - 0.18) / 0.82)) * (p.maxAlpha || 0.72);

      fxCtx.save();
      fxCtx.globalAlpha = Math.max(0, Math.min(1, alpha));
      if (p.kind === 'ripple') {
        const rad = 6 + p.size * easeOut;
        fxCtx.strokeStyle = p.color;
        fxCtx.lineWidth = Math.max(0.6, 1.5 * (1 - prog));
        fxCtx.beginPath();
        fxCtx.arc(p.x, p.y, rad, 0, Math.PI * 2);
        fxCtx.stroke();
      } else if (p.kind === 'bokeh') {
        const rad = p.size * (0.85 + Math.sin(prog * Math.PI) * 0.25);
        const g = fxCtx.createRadialGradient(p.x, p.y, 0, p.x, p.y, rad * 2.1);
        g.addColorStop(0, p.color);
        g.addColorStop(0.45, p.color.replace(/[\d.]+\)$/, '0.32)'));
        g.addColorStop(1, 'rgba(255, 255, 255, 0)');
        fxCtx.fillStyle = g;
        fxCtx.beginPath();
        fxCtx.arc(p.x, p.y, rad * 2.1, 0, Math.PI * 2);
        fxCtx.fill();
      } else {
        fxCtx.fillStyle = p.color;
        drawStar(fxCtx, p.x, p.y, p.size * 0.68, p.rot);
      }
      fxCtx.restore();
    }
  }

  function drawTaperedGlassRibbon(c, pts, widths, alpha, dir) {
    if (pts.length < 2 || alpha <= 0.01) return;
    const left = [];
    const right = [];
    for (let i = 0; i < pts.length; i++) {
      const p = pts[i];
      const prev = pts[Math.max(0, i - 1)];
      const next = pts[Math.min(pts.length - 1, i + 1)];
      let tx = next.x - prev.x;
      let ty = next.y - prev.y;
      const len = Math.hypot(tx, ty) || 1;
      tx /= len;
      ty /= len;
      const nx = -ty;
      const ny = tx;
      const hw = widths[i];
      left.push({ x: p.x + nx * hw, y: p.y + ny * hw });
      right.push({ x: p.x - nx * hw, y: p.y - ny * hw });
    }

    // 1. Soft translucent glass body (no harsh saturated blue stroke!)
    const first = pts[0];
    const last = pts[pts.length - 1];
    const grad = c.createLinearGradient(first.x, first.y, last.x, last.y);
    grad.addColorStop(0.0, `rgba(242, 250, 255, ${0.72 * alpha})`);
    grad.addColorStop(0.35, `rgba(222, 242, 252, ${0.52 * alpha})`);
    grad.addColorStop(0.75, `rgba(204, 232, 248, ${0.42 * alpha})`);
    grad.addColorStop(1.0, `rgba(228, 246, 255, ${0.56 * alpha})`);
    c.fillStyle = grad;
    c.beginPath();
    c.moveTo(left[0].x, left[0].y);
    for (let i = 1; i < left.length; i++) {
      const xc = (left[i - 1].x + left[i].x) * 0.5;
      const yc = (left[i - 1].y + left[i].y) * 0.5;
      c.quadraticCurveTo(left[i - 1].x, left[i - 1].y, xc, yc);
    }
    c.lineTo(left[left.length - 1].x, left[left.length - 1].y);
    c.lineTo(right[right.length - 1].x, right[right.length - 1].y);
    for (let i = right.length - 2; i >= 0; i--) {
      const xc = (right[i + 1].x + right[i].x) * 0.5;
      const yc = (right[i + 1].y + right[i].y) * 0.5;
      c.quadraticCurveTo(right[i + 1].x, right[i + 1].y, xc, yc);
    }
    c.closePath();
    c.fill();

    // 2. Whisper-soft refractive highlight edge
    c.strokeStyle = `rgba(176, 214, 236, ${0.26 * alpha})`;
    c.lineWidth = 0.65;
    c.stroke();

    // 3. Silky specular white glint hugging one side of the liquid filament
    c.strokeStyle = `rgba(255, 255, 255, ${0.78 * alpha})`;
    c.lineWidth = 0.75;
    c.lineCap = 'round';
    c.beginPath();
    for (let i = 0; i < pts.length; i++) {
      const gx = pts[i].x - widths[i] * 0.34 * dir;
      const gy = pts[i].y;
      if (i === 0) c.moveTo(gx, gy);
      else c.lineTo(gx, gy);
    }
    c.stroke();
  }

  function drawGlassTeardrop(c, x, y, rx, ry, alpha, dir) {
    if (alpha <= 0.01 || rx <= 0.2) return;
    c.save();
    c.translate(x, y);
    c.beginPath();
    c.moveTo(0, -ry * 1.18);
    c.bezierCurveTo(rx * 0.58, -ry * 0.45, rx * 1.08, ry * 0.25, 0, ry);
    c.bezierCurveTo(-rx * 1.08, ry * 0.25, -rx * 0.58, -ry * 0.45, 0, -ry * 1.18);
    c.closePath();

    const g = c.createRadialGradient(-rx * 0.28 * dir, ry * 0.15, 0, 0, ry * 0.15, Math.max(rx, ry) * 1.15);
    g.addColorStop(0.0, `rgba(255, 255, 255, ${0.76 * alpha})`);
    g.addColorStop(0.45, `rgba(214, 238, 252, ${0.56 * alpha})`);
    g.addColorStop(0.85, `rgba(168, 212, 238, ${0.42 * alpha})`);
    g.addColorStop(1.0, `rgba(130, 186, 222, ${0.26 * alpha})`);
    c.fillStyle = g;
    c.fill();

    // Subtle specular pearl glint inside teardrop
    c.fillStyle = `rgba(255, 255, 255, ${0.90 * alpha})`;
    c.beginPath();
    c.ellipse(-rx * 0.30 * dir, ry * 0.12, Math.max(0.45, rx * 0.24), Math.max(0.65, ry * 0.32), -0.25 * dir, 0, Math.PI * 2);
    c.fill();
    c.restore();
  }

  function drawLivingFaceOverlay(tSec, dt) {
    // Video packs (including doubao-hanpi) already carry baked-in expression & drool animations.
    if (activeEngine === 'video') {
      return;
    }
    if (activeEngine !== 'vrm' || !vrmEngine || !vrmEngine.isGenericGlb) return;
    const head = vrmEngine.getHeadScreenPos();
    if (!head) return;
    const c = fxCtx;
    const s = head.scale;
    const clip = vrmEngine.previewClipName || '';
    const st = (speechActive && currentState === 'idle') ? 'speaking' : currentState;
    const pid = vrmEngine.packId || '';

    c.save();
    // 1. Warm rosy cheek blush on happy / pet / shy / blow_kiss / hair_flip / wing_shield / ojou_laugh
    const wantsBlush = st === 'happy' || currentEmotion === 'shy' || /pet|squish|shy|kiss|hair_flip|wing_shield|ojou_laugh|hug|cat_wave/.test(clip);
    if (wantsBlush) {
      const pulse = 0.55 + 0.20 * Math.sin(tSec * 4.2);
      for (const side of [-1, 1]) {
        const bx = head.x + side * 14 * s;
        const by = head.y + 5 * s;
        const g = c.createRadialGradient(bx, by, 0, bx, by, 9 * s);
        g.addColorStop(0, `rgba(255, 118, 168, ${0.42 * pulse})`);
        g.addColorStop(1, 'rgba(255, 118, 168, 0)');
        c.fillStyle = g;
        c.beginPath();
        c.arc(bx, by, 9 * s, 0, Math.PI * 2);
        c.fill();
      }
    }

    // 2. Speaking audio RMS lively glow ring near mouth / chin
    if ((st === 'speaking' || speechActive) && smoothAmp > 0.06) {
      const a = Math.min(0.75, smoothAmp * 1.15);
      const r = (2.5 + smoothAmp * 5.2) * s;
      c.strokeStyle = `rgba(244, 114, 182, ${a * 0.7})`;
      c.lineWidth = 1.6;
      c.beginPath();
      c.arc(head.x, head.y + 13 * s, r, 0.15 * Math.PI, 0.85 * Math.PI);
      c.stroke();
    }

    // 3. Signature character micro-gags (silky drool on doubao-hanpi strictly in calm upright idle/freeze/sleep)
    if (pid === 'doubao-hanpi' && currentBehavior === 'none' && !isDragging && (st === 'idle' || st === 'sleeping' || /brain_freeze/.test(clip))) {
      const sway = Math.sin(tSec * 1.8) * 1.4 * s;
      const mouthX = head.x + 3.5 * s;
      const mouthY = head.y + 9 * s;
      const chestY = head.y + 32 * s;
      const floorY = head.y + 68 * s;
      const pts = [
        { x: mouthX, y: mouthY },
        { x: mouthX + sway * 0.6, y: (mouthY + chestY) * 0.5 },
        { x: mouthX + sway * 0.8, y: chestY }
      ];
      drawTaperedGlassRibbon(c, pts, [1.5 * s, 0.8 * s, 0.9 * s], 0.84, 1);
      const cyc = (tSec * 0.55) % 1.0;
      const dropY = chestY + (floorY - chestY) * (cyc * cyc);
      drawGlassTeardrop(c, mouthX + sway * 0.8, dropY, 1.6 * s, 2.3 * s, 0.88, 1);
      c.fillStyle = 'rgba(182, 224, 244, 0.45)';
      c.beginPath();
      c.ellipse(mouthX + sway * 0.5, floorY, 11 * s, 2.8 * s, 0, 0, Math.PI * 2);
      c.fill();
      c.fillStyle = 'rgba(255, 255, 255, 0.65)';
      c.beginPath();
      c.ellipse(mouthX + sway * 0.5 - 3.2 * s, floorY - 0.7 * s, 3.2 * s, 0.8 * s, 0, 0, Math.PI * 2);
      c.fill();
    }

    if (/dizzy_spin|brain_freeze/.test(clip)) {
      for (let i = 0; i < 3; i++) {
        const ang = tSec * 4.5 + (i * Math.PI * 2) / 3;
        const sx = head.x + Math.cos(ang) * 20 * s;
        const sy = head.y - 24 * s + Math.sin(ang) * 5 * s;
        c.fillStyle = '#FDE047';
        drawStar(c, sx, sy, 3.6 * s, ang);
      }
    } else if (st === 'jealous' || /ban_threat|tsundere|tsun_turn|jealous_glare|jealous_stare|deny_nerf/.test(clip)) {
      const p = 0.88 + 0.16 * Math.sin(tSec * 8.0);
      c.font = `700 ${Math.round(13 * s * p)}px -apple-system, sans-serif`;
      c.textAlign = 'center';
      c.fillText('💢', head.x + 20 * s, head.y - 16 * s);
    } else if (st === 'error' || /server_busy|stumble/.test(clip)) {
      const drop = (tSec * 14) % 10;
      c.font = `600 ${Math.round(12 * s)}px -apple-system, sans-serif`;
      c.textAlign = 'center';
      c.globalAlpha = Math.max(0.25, 1 - drop / 12);
      c.fillText('💧', head.x + 19 * s, head.y - 14 * s + drop);
    }
    c.restore();
  }

  // =========================================================================
  // ADAPTIVE POWER-SAVING ANIMATION LOOP (Matches 24fps Video Cadence!)
  // =========================================================================
  let lastMs = performance.now();
  let ecoFrameTimer = null;
  let rafScheduled = false;
  let isRenderPaused = false;
  function computeTargetFrameDelayMs() {
    if (document.hidden || isRenderPaused) return 250;
    const pointerIdleMs = performance.now() - lastPointerAt;
    const isCalmEco = (
      !isHovering &&
      !isDragging &&
      !speechActive &&
      !isShowcase &&
      particles.length === 0 &&
      currentBehavior === 'none' &&
      (currentState === 'idle' || currentState === 'sleeping') &&
      pointerIdleMs > 12000
    );
    return isCalmEco ? 41 : 0;
  }
  function scheduleNextFrame() {
    if (isRenderPaused) return;
    const delayMs = computeTargetFrameDelayMs();
    if (delayMs > 0) {
      if (ecoFrameTimer || rafScheduled) return;
      ecoFrameTimer = setTimeout(() => {
        ecoFrameTimer = null;
        if (!rafScheduled) {
          rafScheduled = true;
          requestAnimationFrame(mainLoop);
        }
      }, delayMs);
    } else if (!rafScheduled) {
      rafScheduled = true;
      requestAnimationFrame(mainLoop);
    }
  }
  function wakeLoop() {
    if (isRenderPaused) return;
    if (ecoFrameTimer) {
      clearTimeout(ecoFrameTimer);
      ecoFrameTimer = null;
      if (!rafScheduled) {
        rafScheduled = true;
        requestAnimationFrame(mainLoop);
      }
    }
  }
  function mainLoop(now) {
    rafScheduled = false;
    if (isRenderPaused) {
      lastMs = now;
      return;
    }
    if (document.hidden) {
      lastMs = now;
      scheduleNextFrame();
      return;
    }

    const pointerIdleMs = now - lastPointerAt;
    const dt = Math.min(0.08, Math.max(0.001, (now - lastMs) / 1000));
    lastMs = now;
    const tSec = now * 0.001;

    const pointerRecentlyActive = pointerIdleMs < 4200;
    let targetLookX = pointerNX;
    let targetLookY = pointerNY;
    if (!isHovering && !pointerRecentlyActive) {
      if (tSec >= nextAutoGazeAt) {
        nextAutoGazeAt = tSec + 2.4 + Math.random() * 3.0;
        autoGazeX = (Math.random() - 0.5) * 0.72;
        autoGazeY = (Math.random() - 0.5) * 0.35;
      }
      targetLookX = autoGazeX;
      targetLookY = autoGazeY;
    }

    const lookLerp = Math.min(1, dt * 7.4);
    smoothLookX += (targetLookX - smoothLookX) * lookLerp;
    smoothLookY += (targetLookY - smoothLookY) * lookLerp;
    dragVelX *= Math.pow(0.05, dt);
    dragVelY *= Math.pow(0.05, dt);
    if (!isDragging && currentBehavior !== 'dragged') {
      rawDragVx *= Math.pow(0.04, dt);
    }

    if (isShowcase && currentState === 'speaking' && now - lastLiveAmpAt > 250) {
      currentAmp = 0.20 + Math.abs(Math.sin(tSec * 8.5)) * 0.50;
    } else if (now - lastLiveAmpAt > 350 && !speechActive && currentState !== 'speaking') {
      currentAmp = 0;
    }
    const ampRate = currentAmp > smoothAmp ? 24.0 : 11.0;
    smoothAmp += (currentAmp - smoothAmp) * Math.min(1, dt * ampRate);

    if (activeEngine === 'live2d') live2d.update(dt, tSec);
    else if (activeEngine === 'vrm') vrmEngine.update(dt, tSec, pointerRecentlyActive);
    else if (activeEngine === 'sprite') shimejiEngine.update(dt, tSec, now, pointerRecentlyActive);

    renderFX(now, tSec);
    drawLivingFaceOverlay(tSec, dt);
    scheduleNextFrame();
  }

  window.addEventListener('resize', () => {
    resizeFX();
    live2d.resize();
    vrmEngine.resize();
    shimejiEngine.resize(true);
    wakeLoop();
  });
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) {
      wakeLoop();
    }
  });
  resizeFX();
  shimejiEngine.resize(true);
  scheduleAutonomousLife(true);
  rafScheduled = true;
  requestAnimationFrame(mainLoop);

  // =========================================================================
  // ZONE-BASED CLICK + 220ms SINGLE/DOUBLE CLICK SEPARATION & DOCK CONTROLS
  // =========================================================================
  window.addEventListener('pointermove', (ev) => {
    lastPointerAt = performance.now();
    pointerNX = Math.max(-1, Math.min(1, (ev.clientX / Math.max(1, window.innerWidth)) * 2 - 1));
    pointerNY = Math.max(-1, Math.min(1, (ev.clientY / Math.max(1, window.innerHeight)) * 2 - 1));
    wakeLoop();
  });

  let singleClickTimer = null;
  stage.addEventListener('click', (ev) => {
    if (ev.target.closest('#hover-dock') || ev.target.closest('#sys-pill-wrap') || ev.target.closest('#task-badge-wrap')) return;
    if (ev.detail >= 2) {
      clearTimeout(singleClickTimer);
      singleClickTimer = null;
      return;
    }

    const rect = stage.getBoundingClientRect();
    const relY = (ev.clientY - rect.top) / Math.max(1, rect.height);
    // Upper body (y < 45%) -> 'pet' (摸头); lower body -> 'poke' (戳身体, always count: 1)
    const action = relY < 0.45 ? 'pet' : 'poke';
    const clickX = ev.clientX;
    const clickY = ev.clientY;

    clearTimeout(singleClickTimer);
    singleClickTimer = setTimeout(() => {
      singleClickTimer = null;
      spawnBurst(action === 'poke' ? 'jealous' : 'pet', clickX, clickY);
      if (activeEngine === 'live2d') live2d.onInteract(action);
      else if (activeEngine === 'vrm') vrmEngine.onInteract(action);
      else if (activeEngine === 'sprite') shimejiEngine.onInteract(action);
      postNative({ type: 'interact', action, count: 1 });
    }, 220);
  });

  stage.addEventListener('dblclick', (ev) => {
    if (ev.target.closest('#hover-dock') || ev.target.closest('#sys-pill-wrap') || ev.target.closest('#task-badge-wrap')) return;
    clearTimeout(singleClickTimer);
    singleClickTimer = null;
    spawnBurst('happy', ev.clientX, ev.clientY);
    if (activeEngine === 'live2d') live2d.onInteract('pet');
    else if (activeEngine === 'vrm') vrmEngine.onInteract('double_click');
    else if (activeEngine === 'sprite') shimejiEngine.onInteract('pet');
    postNative({ type: 'interact', action: 'double_click', count: 2 });
  });

  sysPill.addEventListener('click', (ev) => { ev.stopPropagation(); postNative({ type: 'openSystemMonitor' }); });

  // Push-to-talk mic button (drag-blocked in Swift + pointer capture so micHeld never sticks!)
  let micHeld = false;
  let micHeldMode = 'auto';
  function beginMicHold(ev) {
    ev.stopPropagation();
    if (micHeld) return;
    micHeld = true;
    micHeldMode = ev.shiftKey ? 'dispatch' : 'auto';
    micBtn.classList.add('recording');
    try { if (ev.pointerId != null && micBtn.setPointerCapture) micBtn.setPointerCapture(ev.pointerId); } catch (e) {}
    postNative({ type: 'voiceDown', mode: micHeldMode });
  }
  function endMicHold() {
    if (!micHeld) return;
    micHeld = false;
    micBtn.classList.remove('recording');
    postNative({ type: 'voiceUp', mode: micHeldMode });
  }
  micBtn.addEventListener('pointerdown', beginMicHold);
  micBtn.addEventListener('pointerup', endMicHold);
  micBtn.addEventListener('pointercancel', endMicHold);
  window.addEventListener('mouseup', endMicHold);
  window.addEventListener('blur', endMicHold);

  if (stopSpeechBtn) stopSpeechBtn.addEventListener('click', (ev) => { ev.stopPropagation(); postNative({ type: 'stopSpeech' }); });
  if (quotaBtn) {
    quotaBtn.addEventListener('mouseenter', () => postNative({ type: 'quotaHover', hovering: true }));
    quotaBtn.addEventListener('mouseleave', () => postNative({ type: 'quotaHover', hovering: false }));
    quotaBtn.addEventListener('click', (ev) => { ev.stopPropagation(); postNative({ type: 'quickQuota' }); });
  }
  if (moreBtn) {
    moreBtn.addEventListener('click', (ev) => { ev.stopPropagation(); postNative({ type: 'openMoreMenu' }); });
  }
  if (taskBadge) {
    taskBadge.addEventListener('click', (ev) => {
      ev.stopPropagation();
      if (activeTasksList.length === 0 && completedTasksList.length > 0) {
        completedTasksList = [];
        updateTaskBadge();
        postNative({ type: 'ackTasks' });
      }
    });
  }
  window.addEventListener('contextmenu', (ev) => ev.preventDefault());

  window.agyPet = {
    loadPack,
    setState,
    setBehavior(behavior, facing) {
      const prev = currentBehavior;
      currentBehavior = behavior || 'none';
      if (typeof facing === 'number' && facing !== 0) {
        currentFacing = facing > 0 ? 1 : -1;
      }
      document.body.setAttribute('data-behavior', currentBehavior);
      wakeLoop();
      if (activeEngine === 'sprite') {
        shimejiEngine.onBehaviorChanged(prev, currentBehavior);
      } else if (activeEngine === 'vrm') {
        vrmEngine.onBehaviorChanged(prev, currentBehavior);
      } else {
        syncShadowVisibility();
      }
      updateSystemPill();
    },
    setDragVelocity(vx) {
      rawDragVx = Math.max(-2400, Math.min(2400, Number(vx) || 0));
    },
    setPatrolSpeed(ratio) {
      patrolSpeedRatio = Math.max(0.0, Math.min(1.5, Number(ratio) || 0));
    },
    setAmplitude,
    setScale(scale) {
      document.documentElement.style.setProperty('--pet-scale', String(scale || 1));
    },
    setHover(hovering) {
      isHovering = !!hovering;
      document.body.classList.toggle('hovering', isHovering);
      wakeLoop();
      updateSystemPill();
    },
    setPointer(nx, ny) {
      lastPointerAt = performance.now();
      pointerNX = Math.max(-1, Math.min(1, Number(nx) || 0));
      pointerNY = Math.max(-1, Math.min(1, Number(ny) || 0));
      wakeLoop();
    },
    setDragging(dragging) {
      isDragging = !!dragging;
      stage.classList.toggle('dragging', isDragging);
      wakeLoop();
      syncShadowVisibility();
      updateSystemPill();
    },
    onDragDelta(dx, dy) {
      dragVelX = Math.max(-1.8, Math.min(1.8, (Number(dx) || 0) * 0.08));
      dragVelY = Math.max(-1.8, Math.min(1.8, (Number(dy) || 0) * 0.08));
    },
    setPeekSide(side) {
      stage.classList.remove('peek-left', 'peek-right');
      if (side === 'left') stage.classList.add('peek-left');
      if (side === 'right') stage.classList.add('peek-right');
    },
    setPeeking(peeking) {
      stage.classList.toggle('peeking', !!peeking);
    },
    triggerEffect({ kind }) {
      spawnBurst(kind || 'pet');
    },
    setQuotaActive(active) {
      if (quotaBtn) quotaBtn.classList.toggle('active', !!active);
    },
    setSpeechActive(active) {
      speechActive = !!active;
      document.body.classList.toggle('speech-active', speechActive);
      wakeLoop();
      if (!speechActive) {
        currentAmp = 0;
      }
    },
    setPeripherals({ headphones, externalDisplay } = {}) {
      const prevHp = peripheralsState.headphones;
      const prevDisp = peripheralsState.externalDisplay;
      if (typeof headphones === 'boolean') peripheralsState.headphones = headphones;
      if (typeof externalDisplay === 'boolean') peripheralsState.externalDisplay = externalDisplay;
      if (!prevHp && peripheralsState.headphones) {
        spawnBurst('music');
      }
      if (!prevDisp && peripheralsState.externalDisplay) {
        spawnBurst('sparkle');
      }
    },
    setSystemState(payload) {
      if (!payload || typeof payload !== 'object') return;
      systemMonitorEnabled = payload.enabled !== false;
      if (typeof payload.topPillMode === 'string' && payload.topPillMode) {
        topPillMode = payload.topPillMode;
      }
      if (typeof payload.manualMood === 'string') {
        manualMood = payload.manualMood.trim().toLowerCase();
      }
      systemMetrics = payload.metrics || payload;
      systemMood = (systemMetrics && systemMetrics.mood) ? String(systemMetrics.mood) : 'normal';
      if (systemMetrics && typeof systemMetrics.headphonesConnected === 'boolean') {
        const wasHp = peripheralsState.headphones;
        peripheralsState.headphones = systemMetrics.headphonesConnected;
        if (!wasHp && peripheralsState.headphones) spawnBurst('sparkle');
      }
      if (systemMetrics && typeof systemMetrics.externalDisplayConnected === 'boolean') {
        peripheralsState.externalDisplay = systemMetrics.externalDisplayConnected;
      }
      document.body.setAttribute('data-system-mood', (systemMonitorEnabled && manualMood !== 'off') ? systemMood : 'normal');
      updateSystemPill();
    },
    setFxLevel(payload) {
      const raw = (typeof payload === 'string') ? payload : (payload && payload.fxLevel);
      const next = (raw === 'ambient' || raw === 'off') ? raw : 'minimal';
      fxLevel = next;
      document.body.setAttribute('data-fx-level', fxLevel);
      if (fxLevel === 'off') {
        particles.length = 0;
        fxCtx.clearRect(0, 0, window.innerWidth, window.innerHeight);
      }
    },
    setTasksState(payload) {
      if (!payload || typeof payload !== 'object') return;
      const nextActive = Array.isArray(payload.active) ? payload.active : [];
      const nextCompleted = Array.isArray(payload.completed) ? payload.completed : [];

      for (const item of nextCompleted) {
        const key = (item && item.conversationId)
          ? `${item.conversationId}:${item.completedAt || ''}`
          : JSON.stringify(item || {});
        seenCompletedTaskIds.add(key);
      }
      if (nextCompleted.length === 0) {
        seenCompletedTaskIds.clear();
      }
      tasksStateHydrated = true;

      activeTasksList = nextActive;
      completedTasksList = nextCompleted;
      pendingApprovalsCount = Number(payload && payload.pendingApprovals) || 0;
      updateTaskBadge();
    },
    playMotionClip(payload) {
      const clipName = (payload && payload.clip) ? String(payload.clip) : '';
      const label = (payload && payload.label) ? String(payload.label) : clipName;
      if (!clipName) return;
      if (activeEngine === 'vrm' && vrmEngine && typeof vrmEngine.playNamedClipPreview === 'function') {
        vrmEngine.playNamedClipPreview(clipName, label);
      }
    },
    setShowcase(active) {
      isShowcase = !!active;
      document.body.setAttribute('data-showcase', isShowcase ? 'true' : 'false');
    },
    setSceneOptions({ sceneBackground, autonomousLife }) {
      if (typeof sceneBackground === 'boolean') {
        sceneBackgroundEnabled = sceneBackground;
        document.body.classList.toggle('soft-glow-on', sceneBackgroundEnabled);
      }
      if (typeof autonomousLife === 'boolean') {
        autonomousLifeEnabled = autonomousLife;
        if (!autonomousLifeEnabled) {
          clearTimeout(autonomousLifeTimer);
          autonomousLifeTimer = null;
        } else {
          scheduleAutonomousLife(true);
        }
      }
    },
    setChatterLevel({ chatterLevel: level } = {}) {
      const next = (level === 'quiet' || level === 'lively') ? level : 'normal';
      if (chatterLevel !== next) {
        chatterLevel = next;
        scheduleAutonomousLife(false);
      }
    },
    setPackMeta({ selfName, idleThoughts } = {}) {
      if (typeof selfName === 'string' && selfName.trim()) {
        packMetaSelfName = selfName.trim();
      }
      if (Array.isArray(idleThoughts) && idleThoughts.length > 0) {
        packMetaIdleThoughts = idleThoughts;
      }
    },
    nextScene() {
      nextThoughtManual();
    },
    setChatMode({ active, phase }) {
      chatModePhase = active ? (phase || 'listening') : 'off';
      document.body.setAttribute('data-chat-mode', chatModePhase);
      if (micBtn) {
        micBtn.classList.toggle('chat-active', !!active);
      }
    },
    setRenderPaused(paused) {
      const next = !!paused;
      if (isRenderPaused === next) return;
      isRenderPaused = next;
      if (isRenderPaused) {
        if (ecoFrameTimer) {
          clearTimeout(ecoFrameTimer);
          ecoFrameTimer = null;
        }
        if (autonomousLifeTimer) {
          clearTimeout(autonomousLifeTimer);
          autonomousLifeTimer = null;
        }
        try { if (spriteVideo) spriteVideo.pause(); } catch (e) {}
      } else {
        lastMs = performance.now();
        try {
          if (spriteVideo && !spriteVideo.classList.contains('hidden')) {
            spriteVideo.play().catch(() => {});
          }
        } catch (e) {}
        if (autonomousLifeEnabled) {
          scheduleAutonomousLife(false);
        }
        if (!rafScheduled) {
          rafScheduled = true;
          requestAnimationFrame(mainLoop);
        }
      }
    }
  };
})();
