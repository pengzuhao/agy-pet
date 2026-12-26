(function() {
  const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.agyPet;
  const isWindowsPlatform = window.__AGY_PET_PLATFORM__ === 'windows';
  const defaultDaemonOrigin = (window.location && window.location.protocol === 'agypet:')
    ? 'agypet://app'
    : ((window.location && window.location.hostname === 'agypet.local')
      ? `${window.location.origin}/daemon-proxy`
      : 'http://127.0.0.1:17388');
  const initialDaemonUrl = (typeof window.__AGY_PET_DAEMON_URL__ === 'string' && window.__AGY_PET_DAEMON_URL__.trim())
    ? window.__AGY_PET_DAEMON_URL__.trim().replace(/\/+$/, '')
    : defaultDaemonOrigin;

  function postNative(payload) {
    if (bridge) {
      try { bridge.postMessage(payload); } catch (e) {}
    }
  }

  function getDaemonBaseUrl() {
    const injected = (typeof window.__AGY_PET_DAEMON_URL__ === 'string' && window.__AGY_PET_DAEMON_URL__.trim())
      ? window.__AGY_PET_DAEMON_URL__.trim()
      : '';
    return (injected || state.baseUrl || initialDaemonUrl || defaultDaemonOrigin).replace(/\/+$/, '');
  }

  const DEFAULT_COMPANION_MODELS = [
    { id: '', label: '自动最快（推荐 · Gemini Helium Low）', recommended: true },
    { id: 'gemini-helium-low', label: 'Gemini Helium (Low)', recommended: false }
  ];

  const state = {
    config: {
      packId: 'dafeiyu',
      runtimeMode: 'super',
      preferredAgent: 'auto',
      scale: 1.0,
      bubbleScale: 1.0,
      bubbleScaleLinked: true,
      bubbleScaleRatio: 1.0,
      personaId: 'genki_helper',
      voiceId: 'mochi_moe',
      userNickname: '',
      chatterLevel: 'normal',
      voiceVerbosity: 'auto',
      autoMatchPackPersona: true,
      petWindowEnabled: true,
      ttsEnabled: true,
      sttEnabled: true,
      companionEnabled: true,
      companionModel: '',
      companionKnowledgeReadEnabled: true,
      companionIdeContextEnabled: true,
      companionProfileEnabled: true,
      sttBackend: 'qwen3_asr',
      sttHotwords: ['Antigravity', 'AGY-Pet', '大肥鱼', 'DeepSeek', 'Grok', 'Grok 娘', 'Claude', 'Claude 大小姐', 'Gemini', 'Gemini 娘', 'GPT', 'GPT 大小姐', 'G姐', '千问娘', 'Qwen', 'Qwen3', '美女豆姐', '豆姐', '憨批豆包', '豆包', 'Kubernetes', 'K8s', 'Docker', 'GitHub', 'PR', 'API', 'CPU', 'RAM', 'MLX', 'Daemon', 'Cursor', 'Bug', 'Commit', 'Deploy', 'Swift', 'Go', 'Python', 'SSE', 'Pod', 'MCP'],
      sttSilenceTimeoutSec: 2.8,
      sttFinalizeTimeoutSec: 1.2,
      speakerLockEnabled: true,
      speakerLockMode: 'balanced',
      speakerGuestBypass: false,
      speakerGuestWakeEnabled: true,
      speakerGuestWakeWords: [],
      speakerOverlapSepEnabled: true,
      neuralVadEnabled: true,
      jealousyEnabled: true,
      antiScreenshare: true,
      approvalEnabled: false,
      sceneBackground: false,
      autonomousLife: true,
      patrolEnabled: true,
      systemMonitorEnabled: true,
      monitorPerfEnabled: true,
      monitorPowerEnabled: true,
      monitorNetworkEnabled: true,
      monitorWellnessEnabled: true,
      monitorSceneEnabled: true,
      monitorSoundEnabled: true
    },
    personas: [],
    voices: [],
    packs: [],
    companionModels: DEFAULT_COMPANION_MODELS.slice(),
    companionEffectiveModel: 'gemini-helium-low',
    companionAutoEffectiveModel: 'gemini-helium-low',
    companionModelsSource: '',
    companionModelsLoading: false,
    companionModelsMessage: '',
    companionModelsError: '',
    companionMemory: null,
    companionMemoryLoading: false,
    companionMemoryMessage: '',
    companionMemoryError: '',
    packCatalog: [],
    hotkeys: [],
    connected: false,
    showcaseActive: false,
    health: null,
    metrics: null,
    voiceRuntime: null,
    voiceProviders: null,
    ownerVoiceprint: null,
    micIsolationMode: 'unknown',
    appPrefs: { showInDock: true, launchAtLogin: false },
    baseUrl: initialDaemonUrl
  };

  const emotionSamples = {
    tsundere: '哼，才不是特意来陪你写代码的呢~',
    happy: '耶！测试全部通过啦，主人超厉害的✨',
    jealous: '喂！你刚刚是不是又偷偷切去用 Cursor 了💢',
    shy: '呜…别、别突然摸头啦，笨蛋主人♥',
    neutral: '主人，随时按住 Option 加空格就可以叫我哦~',
    worried: '这条命令看起来风险有点高，主人确认要执行吗？',
    sleepy: '哈欠…有点困了呢，主人写完这行也早点休息哦…'
  };

  function escapeHtml(str) {
    return String(str || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function normalizeRuntimeMode(raw) {
    const v = String(raw || 'super').trim().toLowerCase();
    if (v === 'eco') return 'eco';
    if (v === 'minimal' || v === 'lite' || v === 'no-voice') return 'minimal';
    if (v === 'super' || v === 'full' || v === 'pro') return 'super';
    if (v === 'custom') return 'custom';
    return 'super';
  }

  function deriveRuntimeMode(cfg) {
    const c = cfg || state.config;
    const pet = c.petWindowEnabled !== false;
    const tts = !!c.ttsEnabled;
    const stt = c.sttEnabled !== false;
    const comp = c.companionEnabled !== false;
    const sys = c.systemMonitorEnabled !== false;
    if (!pet && !tts && !stt && !comp && !sys) return 'eco';
    if (pet && !tts && !stt && !comp && sys) return 'minimal';
    if (pet && tts && stt && comp && sys) return 'super';
    return 'custom';
  }

  function applyRuntimeModePreset(rawMode, targetCfg) {
    const c = targetCfg || state.config;
    const mode = normalizeRuntimeMode(rawMode);
    if (mode === 'eco') {
      c.petWindowEnabled = false;
      c.ttsEnabled = false;
      c.sttEnabled = false;
      c.companionEnabled = false;
      c.systemMonitorEnabled = false;
      c.runtimeMode = 'eco';
    } else if (mode === 'minimal') {
      c.petWindowEnabled = true;
      c.ttsEnabled = false;
      c.sttEnabled = false;
      c.companionEnabled = false;
      c.systemMonitorEnabled = true;
      c.runtimeMode = 'minimal';
    } else if (mode === 'super') {
      c.petWindowEnabled = true;
      c.ttsEnabled = true;
      c.sttEnabled = true;
      c.companionEnabled = true;
      c.systemMonitorEnabled = true;
      c.runtimeMode = 'super';
    } else {
      c.runtimeMode = deriveRuntimeMode(c);
    }
    return c.runtimeMode;
  }

  function sanitizePreviewUrl(raw, base) {
    if (!raw || typeof raw !== 'string') return '';
    const trimmed = raw.trim();
    if (!trimmed) return '';
    let candidate = '';
    if (/^(https?|agypet):\/\//i.test(trimmed)) {
      candidate = trimmed;
    } else if (trimmed.startsWith('/')) {
      candidate = `${base}${trimmed}`;
    } else if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(trimmed)) {
      return '';
    } else {
      candidate = `${base}/${trimmed}`;
    }
    try {
      const parsed = new URL(candidate);
      if (parsed.protocol === 'agypet:') {
        return parsed.hostname === 'app' ? parsed.href : '';
      }
      if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return '';
      return parsed.href;
    } catch {
      return '';
    }
  }

  function openExternalURL(url) {
    const clean = String(url || '').trim();
    if (!clean) return;
    if (bridge) {
      postNative({ type: 'openExternalURL', url: clean });
    } else if (window.chrome && window.chrome.webview && typeof window.chrome.webview.postMessage === 'function') {
      try { window.chrome.webview.postMessage({ type: 'openExternal', url: clean }); } catch (e) {}
    } else {
      try { window.open(clean, '_blank', 'noopener,noreferrer'); } catch (e) {}
    }
  }

  document.addEventListener('click', (ev) => {
    const link = ev.target && ev.target.closest ? ev.target.closest('[data-external-url]') : null;
    if (!link) return;
    ev.preventDefault();
    openExternalURL(link.getAttribute('data-external-url'));
  });

  // Tabs (5 consolidated native macOS tabs + full backwards compatibility for legacy tab aliases)
  const TAB_ALIAS_MAP = {
    size: 'general',
    general: 'general',
    packs: 'packs',
    persona: 'voice',
    voice: 'voice',
    agents: 'agents',
    sysmon: 'security',
    privacy: 'security',
    security: 'security'
  };

  let activeTabName = 'general';
  let tabRenderRafId = 0;
  let prewarmTimerId = 0;
  const navButtons = Array.from(document.querySelectorAll('.nav-btn'));
  const sectionEls = Array.from(document.querySelectorAll('.section'));
  const sectionByTab = new Map(sectionEls.map((el) => [el.id.replace(/^tab-/, ''), el]));
  const modules = {};
  const dirtyTabs = new Set(['general', 'packs', 'voice', 'agents', 'security']);
  let hotkeysDirty = true;

  function cancelIdleTabPrewarm() {
    if (prewarmTimerId) {
      clearTimeout(prewarmTimerId);
      prewarmTimerId = 0;
    }
  }

  function scheduleIdleTabPrewarm() {
    cancelIdleTabPrewarm();
    const order = ['voice', 'security', 'agents', 'packs', 'general'].filter((t) => t !== activeTabName);
    let idx = 0;
    function step() {
      prewarmTimerId = 0;
      while (idx < order.length && !dirtyTabs.has(order[idx])) {
        idx += 1;
      }
      if (idx >= order.length) return;
      const tab = order[idx++];
      if (dirtyTabs.has(tab)) {
        renderTab(tab);
      }
      if (idx < order.length) {
        prewarmTimerId = setTimeout(step, 140);
      }
    }
    prewarmTimerId = setTimeout(step, 180);
  }

  function renderTab(tab) {
    dirtyTabs.delete(tab);
    if (tab === 'general') {
      if (modules.general && modules.general.syncScaleUI) modules.general.syncScaleUI();
      if (modules.general && modules.general.syncSwitches) modules.general.syncSwitches();
      if (modules.general && modules.general.renderCompanionModels) modules.general.renderCompanionModels();
      if (modules.general && modules.general.renderCompanionMemory) modules.general.renderCompanionMemory();
      if (modules.general && modules.general.renderVoiceRuntimeStatus) modules.general.renderVoiceRuntimeStatus(state.voiceRuntime);
      if (modules.general && modules.general.syncShowcaseButtons) modules.general.syncShowcaseButtons();
    } else if (tab === 'packs') {
      if (modules.packs && modules.packs.renderPacks) modules.packs.renderPacks();
      if (modules.general && modules.general.syncShowcaseButtons) modules.general.syncShowcaseButtons();
    } else if (tab === 'voice') {
      if (modules.persona && modules.persona.renderPersonas) modules.persona.renderPersonas();
      if (modules.persona && modules.persona.renderVoices) modules.persona.renderVoices();
      if (modules.persona && modules.persona.syncSwitches) modules.persona.syncSwitches();
      if (modules.persona && modules.persona.syncLocalVoiceBadge) modules.persona.syncLocalVoiceBadge();
      if (modules.persona && modules.persona.renderVoiceProviders) modules.persona.renderVoiceProviders(state.voiceProviders);
      if (modules.persona && modules.persona.renderOwnerVoiceprintStatus) modules.persona.renderOwnerVoiceprintStatus(state.ownerVoiceprint);
      if (modules.persona && modules.persona.renderMicIsolationStatus) modules.persona.renderMicIsolationStatus(state.micIsolationMode);
      if (modules.general && modules.general.syncSwitches) modules.general.syncSwitches();
    } else if (tab === 'agents') {
      if (modules.general && modules.general.syncSwitches) modules.general.syncSwitches();
    } else if (tab === 'security') {
      if (modules.system && modules.system.syncSwitches) modules.system.syncSwitches();
      if (modules.general && modules.general.syncSwitches) modules.general.syncSwitches();
      if (modules.system && modules.system.renderSystemMetrics) modules.system.renderSystemMetrics();
      if (modules.general && modules.general.syncShowcaseButtons) modules.general.syncShowcaseButtons();
      if (hotkeysDirty && modules.general && modules.general.renderHotkeys) {
        hotkeysDirty = false;
        modules.general.renderHotkeys();
      }
    }
  }

  function activateTab(rawTab) {
    const tab = TAB_ALIAS_MAP[rawTab] || 'general';
    activeTabName = tab;
    for (let i = 0; i < navButtons.length; i++) {
      navButtons[i].classList.toggle('active', navButtons[i].getAttribute('data-tab') === tab);
    }
    for (let i = 0; i < sectionEls.length; i++) {
      sectionEls[i].classList.toggle('active', sectionEls[i].id === `tab-${tab}`);
    }
    const targetSec = sectionByTab.get(tab);
    if (targetSec && targetSec.scrollTop !== 0) {
      targetSec.scrollTop = 0;
    }
    postNative({ type: 'tabChanged', tab });
    if (tab !== 'packs' && modules.packs && modules.packs.stopInlineVideoPreview) {
      modules.packs.stopInlineVideoPreview();
    }

    const needsRender = dirtyTabs.has(tab) || (tab === 'security' && hotkeysDirty);
    const needsPostWork = (tab === 'general' && (!state.voiceRuntime || state.voiceRuntime.state === 'error'))
      || tab === 'voice'
      || tab === 'packs'
      || tab === 'security'
      || tab === 'agents';
    if (!needsRender && !needsPostWork) return;

    const runTabWork = () => {
      if (activeTabName !== tab) return;
      if (dirtyTabs.has(tab) || (tab === 'security' && hotkeysDirty)) {
        renderTab(tab);
      }
      if (tab === 'general' && (!state.voiceRuntime || state.voiceRuntime.state === 'error')) {
        fetchVoiceRuntime();
      }
      if (tab === 'voice') {
        fetchVoiceProviders();
        fetchOwnerVoiceprintStatus();
        refreshMicIsolationMode();
      }
      if (tab === 'packs' && modules.packs && modules.packs.fetchPackCatalog) {
        modules.packs.fetchPackCatalog(false);
      }
      if (tab === 'security' && modules.system && modules.system.renderSystemMetrics) {
        modules.system.renderSystemMetrics();
      }
      if (tab === 'agents' && modules.agents && modules.agents.loadAgents) {
        modules.agents.loadAgents(false);
      }
    };

    if (tabRenderRafId) cancelAnimationFrame(tabRenderRafId);
    tabRenderRafId = requestAnimationFrame(() => {
      tabRenderRafId = 0;
      runTabWork();
    });
  }

  document.querySelectorAll('.nav-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const tab = btn.getAttribute('data-tab');
      if (tab === activeTabName) return;
      activateTab(tab);
    });
  });

  function wireCollapsibleToggle(btnId, panelId, closedText, openText) {
    const btn = document.getElementById(btnId);
    const panel = document.getElementById(panelId);
    if (!btn || !panel) return;
    btn.addEventListener('click', () => {
      const isOpen = panel.classList.toggle('open');
      btn.classList.toggle('active', isOpen);
      btn.textContent = isOpen ? openText : closedText;
    });
  }
  wireCollapsibleToggle('btn-toggle-pack-import', 'pack-import-collapse', '+ 导入素材', '收起导入');
  wireCollapsibleToggle('btn-toggle-persona-import', 'persona-import-collapse', '+ 导入性格', '收起导入');
  wireCollapsibleToggle('btn-toggle-voice-import', 'voice-import-collapse', '+ 导入音色', '收起导入');

  function syncAllSwitches() {
    if (modules.general && modules.general.syncSwitches) modules.general.syncSwitches();
    if (modules.persona && modules.persona.syncSwitches) modules.persona.syncSwitches();
    if (modules.system && modules.system.syncSwitches) modules.system.syncSwitches();
  }

  // Cross-Platform Managed Voice Runtime API (macOS WKWebView bridge + Windows WebView2 HTTP/SSE)
  let voiceEventSource = null;
  let voicePollTimer = null;

  function stopVoicePollFallback() {
    if (voicePollTimer) {
      clearInterval(voicePollTimer);
      voicePollTimer = null;
    }
  }

  function startVoicePollFallback() {
    if (bridge || voicePollTimer) return;
    voicePollTimer = setInterval(() => {
      if (!state.voiceRuntime || state.voiceRuntime.state !== 'installing') {
        stopVoicePollFallback();
        return;
      }
      fetchVoiceRuntime();
    }, 1800);
  }

  function ensureVoiceRuntimeSSE() {
    if (bridge || voiceEventSource || typeof EventSource === 'undefined') return;
    const url = `${getDaemonBaseUrl()}/api/events`;
    try {
      const es = new EventSource(url);
      voiceEventSource = es;
      es.addEventListener('voice_setup_progress', (ev) => {
        if (!ev || !ev.data) return;
        try {
          const parsed = JSON.parse(ev.data);
          applyVoiceRuntimeStatus(parsed);
        } catch (e) {}
      });
      es.addEventListener('owner_voiceprint', (ev) => {
        if (!ev || !ev.data) return;
        try {
          const parsed = JSON.parse(ev.data);
          applyOwnerVoiceprintStatus(parsed);
        } catch (e) {}
      });
      es.onerror = () => {
        // Keep EventSource auto-reconnecting; if installing, fallback polling keeps progress moving.
        if (state.voiceRuntime && state.voiceRuntime.state === 'installing') {
          startVoicePollFallback();
        }
      };
    } catch (e) {
      voiceEventSource = null;
    }
  }

  window.addEventListener('beforeunload', () => {
    stopVoicePollFallback();
    if (voiceEventSource) {
      try { voiceEventSource.close(); } catch (e) {}
      voiceEventSource = null;
    }
  });

  let voiceRuntimeEnrichInFlight = false;
  let lastVoiceRuntimeEnrichAt = 0;

  function maybeEnrichVoiceRuntimeMetrics(rawStatus) {
    if (!bridge || !rawStatus || typeof rawStatus !== 'object') return;
    const procSt = String(rawStatus.processStatus || '').toLowerCase();
    if (procSt !== 'running' && procSt !== 'ready') return;
    const hasDetailedMetrics = Object.prototype.hasOwnProperty.call(rawStatus, 'metalActiveMb')
      || Object.prototype.hasOwnProperty.call(rawStatus, 'metalPeakMb')
      || Object.prototype.hasOwnProperty.call(rawStatus, 'processRssMb');
    if (hasDetailedMetrics) return;
    const now = Date.now();
    if (voiceRuntimeEnrichInFlight || (now - lastVoiceRuntimeEnrichAt) < 1500) return;
    voiceRuntimeEnrichInFlight = true;
    lastVoiceRuntimeEnrichAt = now;
    const base = getDaemonBaseUrl();
    fetch(`${base}/api/voice/runtime`, { method: 'GET' })
      .then((resp) => (resp.ok ? resp.json() : null))
      .then((data) => {
        if (!data || typeof data !== 'object') return;
        const cur = state.voiceRuntime;
        if (!cur) return;
        const curProc = String(cur.processStatus || '').toLowerCase();
        if (curProc !== 'running' && curProc !== 'ready') return;
        state.voiceRuntime = Object.assign({}, cur, {
          processMemMB: data.processMemMB != null ? data.processMemMB : cur.processMemMB,
          processRssMb: Number(data.processRssMb) || 0,
          metalActiveMb: Number(data.metalActiveMb) || 0,
          metalPeakMb: Number(data.metalPeakMb) || 0,
          metalCacheMb: Number(data.metalCacheMb) || 0
        });
        if (modules.general && modules.general.renderVoiceRuntimeStatus) {
          modules.general.renderVoiceRuntimeStatus(state.voiceRuntime);
        }
      })
      .catch(() => {})
      .finally(() => {
        voiceRuntimeEnrichInFlight = false;
      });
  }

  function applyVoiceRuntimeStatus(status) {
    if (!status || typeof status !== 'object') return;
    state.voiceRuntime = Object.assign({
      installed: false,
      ready: false,
      state: 'idle',
      step: '',
      progress: 0,
      message: '',
      error: '',
      platformBackend: isWindowsPlatform ? 'onnx' : 'mlx',
      dataDir: '',
      venvPath: '',
      modelsDir: '',
      diskUsageMB: 0,
      usingDevVenv: false,
      processRssMb: 0,
      metalActiveMb: 0,
      metalPeakMb: 0,
      metalCacheMb: 0
    }, status);
    if (state.voiceRuntime.state === 'installing') {
      if (!bridge) ensureVoiceRuntimeSSE();
    } else {
      stopVoicePollFallback();
    }
    if (modules.general && modules.general.renderVoiceRuntimeStatus) {
      modules.general.renderVoiceRuntimeStatus(state.voiceRuntime);
    }
    if (modules.persona && modules.persona.syncLocalVoiceBadge) {
      modules.persona.syncLocalVoiceBadge();
    }
    maybeEnrichVoiceRuntimeMetrics(status);
  }

  window.__applyVoiceRuntimeStatus = applyVoiceRuntimeStatus;

  async function fetchVoiceRuntime() {
    if (bridge) {
      postNative({ type: 'fetchVoiceRuntime' });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/runtime`, { method: 'GET' });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      applyVoiceRuntimeStatus(data);
    } catch (err) {
      applyVoiceRuntimeStatus({
        installed: false,
        ready: false,
        state: 'error',
        progress: 0,
        error: err && err.message ? err.message : '无法连接本地 agy-petd',
        platformBackend: isWindowsPlatform ? 'onnx' : 'mlx'
      });
    }
  }

  async function startVoiceSetup(options) {
    const opts = options || {};
    const downloadModels = typeof opts.downloadModels === 'boolean' ? opts.downloadModels : true;
    const mirror = (typeof opts.mirror === 'string' && opts.mirror.trim()) ? opts.mirror.trim() : 'auto';
    if (bridge) {
      postNative({ type: 'startVoiceSetup', downloadModels, mirror });
      return;
    }
    ensureVoiceRuntimeSSE();
    startVoicePollFallback();
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/setup`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ downloadModels, mirror })
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok && (!data || !data.state)) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      if (data) applyVoiceRuntimeStatus(data);
    } catch (err) {
      stopVoicePollFallback();
      applyVoiceRuntimeStatus(Object.assign({}, state.voiceRuntime || {}, {
        state: 'error',
        error: err && err.message ? err.message : '启动语音运行时安装失败'
      }));
    }
  }

  async function stopVoiceProcess() {
    if (bridge) {
      postNative({ type: 'stopVoiceProcess' });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/stop`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}'
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      applyVoiceRuntimeStatus(data);
    } catch (err) {
      applyVoiceRuntimeStatus(Object.assign({}, state.voiceRuntime || {}, {
        state: 'error',
        error: err && err.message ? err.message : '停止语音进程失败'
      }));
    }
  }

  async function warmupVoiceProcess() {
    if (bridge) {
      postNative({ type: 'warmupVoiceProcess' });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/warmup`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ target: 'both' })
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      fetchVoiceRuntime();
      setTimeout(() => fetchVoiceRuntime(), 1200);
      setTimeout(() => fetchVoiceRuntime(), 3500);
    } catch (err) {
      applyVoiceRuntimeStatus(Object.assign({}, state.voiceRuntime || {}, {
        state: 'error',
        error: err && err.message ? err.message : '预热语音进程失败'
      }));
    }
  }

  async function uninstallVoiceRuntime(options) {
    const opts = options || {};
    const removeModels = typeof opts.removeModels === 'boolean' ? opts.removeModels : true;
    const keepRuntime = !!opts.keepRuntime;
    if (bridge) {
      postNative({ type: 'uninstallVoiceRuntime', removeModels, keepRuntime });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/uninstall`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ removeModels, keepRuntime })
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok && (!data || !data.state)) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      if (data) applyVoiceRuntimeStatus(data);
    } catch (err) {
      applyVoiceRuntimeStatus(Object.assign({}, state.voiceRuntime || {}, {
        state: 'error',
        error: err && err.message ? err.message : (keepRuntime ? '清理模型缓存失败' : '清理语音运行时失败')
      }));
    }
  }

  async function saveConfigPatch(patch, options) {
    const opts = options || {};
    const useDirectHttp = !!opts.directHttp || !bridge;
    if (!useDirectHttp) {
      postNative({ type: 'updateConfig', patch });
      return { ok: true, bridged: true, status: 200 };
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/config`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(patch)
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok) {
        return {
          ok: false,
          status: resp.status,
          error: (data && data.error) || `HTTP ${resp.status}`,
          data
        };
      }
      if (data && typeof data === 'object') {
        state.config = Object.assign({}, state.config, data);
        state.config.runtimeMode = normalizeRuntimeMode(state.config.runtimeMode);
      }
      return { ok: true, status: resp.status, data };
    } catch (err) {
      return {
        ok: false,
        status: 0,
        error: (err && err.message) ? err.message : '无法连接本地 agy-petd'
      };
    }
  }

  async function fetchConfigStandalone() {
    if (bridge) return;
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/config`, { method: 'GET' });
      const data = await resp.json().catch(() => null);
      if (resp.ok && data && typeof data === 'object') {
        state.config = Object.assign({}, state.config, data);
        state.config.runtimeMode = normalizeRuntimeMode(state.config.runtimeMode);
        state.connected = true;
        renderAll();
      }
    } catch (e) {}
  }

  async function fetchVoiceProviders() {
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/providers`, { method: 'GET' });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      state.voiceProviders = data;
      if (modules.persona && modules.persona.renderVoiceProviders) {
        modules.persona.renderVoiceProviders(data);
      }
      return { ok: true, status: resp.status, data };
    } catch (err) {
      const errMsg = (err && err.message) ? err.message : '无法获取云端 Provider 状态';
      if (modules.persona && modules.persona.renderVoiceProviders) {
        modules.persona.renderVoiceProviders(state.voiceProviders, errMsg);
      }
      return { ok: false, status: 0, error: errMsg };
    }
  }

  async function testVoiceProvider(provider, capability) {
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/providers/test`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          provider: String(provider || '').trim(),
          capability: String(capability || 'both').trim()
        })
      });
      const data = await resp.json().catch(() => null);
      const ok = resp.ok && !!(data && data.ok);
      return {
        ok,
        status: resp.status,
        data,
        error: ok ? '' : ((data && data.error) || `HTTP ${resp.status}`)
      };
    } catch (err) {
      return {
        ok: false,
        status: 0,
        data: null,
        error: (err && err.message) ? err.message : '网络请求失败，请确认本地 agy-petd 正在运行'
      };
    }
  }

  function markAllTabsDirty() {
    dirtyTabs.add('general');
    dirtyTabs.add('packs');
    dirtyTabs.add('voice');
    dirtyTabs.add('agents');
    dirtyTabs.add('security');
  }

  function renderAll() {
    markAllTabsDirty();
    hotkeysDirty = true;
    if (modules.system && modules.system.syncDaemonStatus) modules.system.syncDaemonStatus();
    if (modules.general && modules.general.renderBrand) {
      modules.general.renderBrand();
    } else if (modules.general && modules.general.renderBrandAndHotkeys) {
      modules.general.renderBrandAndHotkeys();
    }
    renderTab(activeTabName);
    if (activeTabName === 'agents' && modules.agents && modules.agents.loadAgents) {
      modules.agents.loadAgents();
    }
    if (activeTabName === 'packs' && modules.packs && modules.packs.fetchPackCatalog) {
      modules.packs.fetchPackCatalog(false);
    }
    scheduleIdleTabPrewarm();
  }

  function applyOwnerVoiceprintStatus(status) {
    if (!status || typeof status !== 'object') return;
    state.ownerVoiceprint = Object.assign({
      ok: true,
      enrolled: false,
      available: false,
      dim: 0,
      speechSec: 0,
      sampleCount: 0,
      rmsRef: 0,
      createdAt: '',
      updatedAt: '',
      model: '',
      voxlockAvailable: false,
      voxlockRefReady: false
    }, status);
    if (modules.persona && modules.persona.renderOwnerVoiceprintStatus) {
      modules.persona.renderOwnerVoiceprintStatus(state.ownerVoiceprint);
    }
  }

  async function fetchOwnerVoiceprintStatus() {
    if (bridge) {
      postNative({ type: 'fetchOwnerVoiceprintStatus' });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/speaker/owner/status`, { method: 'GET' });
      const data = await resp.json().catch(() => null);
      if (resp.ok && data) {
        applyOwnerVoiceprintStatus(data);
      }
    } catch (e) {}
  }

  function startOwnerVoiceEnroll() {
    if (bridge) {
      postNative({ type: 'startOwnerVoiceEnroll' });
    }
  }

  function finishOwnerVoiceEnroll() {
    if (bridge) {
      postNative({ type: 'finishOwnerVoiceEnroll' });
    }
  }

  function cancelOwnerVoiceEnroll() {
    if (bridge) {
      postNative({ type: 'cancelOwnerVoiceEnroll' });
    }
  }

  async function deleteOwnerVoiceprint() {
    if (bridge) {
      postNative({ type: 'deleteOwnerVoiceprint' });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/voice/speaker/owner`, { method: 'DELETE' });
      if (resp.ok) {
        applyOwnerVoiceprintStatus({ ok: true, enrolled: false, available: true });
      }
    } catch (e) {}
  }

  function openMicModePicker() {
    if (bridge) {
      postNative({ type: 'openMicModePicker' });
    }
  }

  function refreshMicIsolationMode() {
    if (bridge) {
      postNative({ type: 'refreshMicIsolationMode' });
    }
  }

  let companionModelsFeedbackTimer = null;

  function applyCompanionModels(payload) {
    if (!payload || typeof payload !== 'object') return;
    if (Array.isArray(payload.models) && payload.models.length > 0) {
      state.companionModels = payload.models.map((item) => {
        const id = String((item && item.id) != null ? item.id : '').trim();
        const label = String((item && item.label) || '').trim() || (id || '自动最快（推荐）');
        return { id, label, recommended: !!(item && item.recommended) };
      });
    }
    if (typeof payload.effectiveModel === 'string' && payload.effectiveModel.trim()) {
      const eff = payload.effectiveModel.trim();
      state.companionEffectiveModel = eff;
      const curCfgModel = String((state.config && state.config.companionModel) || '').trim();
      if (!curCfgModel) {
        state.companionAutoEffectiveModel = eff;
      }
    }
    if (typeof payload.source === 'string') {
      state.companionModelsSource = payload.source.trim();
    }
    if (typeof payload.loading === 'boolean') {
      state.companionModelsLoading = payload.loading;
    }
    clearTimeout(companionModelsFeedbackTimer);
    if (typeof payload.error === 'string' && payload.error.trim()) {
      state.companionModelsError = payload.error.trim();
      state.companionModelsMessage = '';
      companionModelsFeedbackTimer = setTimeout(() => {
        state.companionModelsError = '';
        if (modules.general && modules.general.renderCompanionModels) {
          modules.general.renderCompanionModels();
        }
      }, 4500);
    } else if (typeof payload.message === 'string' && payload.message.trim()) {
      state.companionModelsError = '';
      state.companionModelsMessage = payload.message.trim();
      companionModelsFeedbackTimer = setTimeout(() => {
        state.companionModelsMessage = '';
        if (modules.general && modules.general.renderCompanionModels) {
          modules.general.renderCompanionModels();
        }
      }, 3200);
    } else if (!state.companionModelsLoading) {
      state.companionModelsError = '';
      state.companionModelsMessage = '';
    }
    if (modules.general && modules.general.renderCompanionModels) {
      modules.general.renderCompanionModels();
    }
  }

  async function refreshCompanionModels() {
    if (state.companionModelsLoading) return;
    state.companionModelsLoading = true;
    state.companionModelsError = '';
    state.companionModelsMessage = '';
    if (modules.general && modules.general.renderCompanionModels) {
      modules.general.renderCompanionModels();
    }
    if (bridge) {
      postNative({ type: 'refreshCompanionModels' });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/companion/models?refresh=1`, { method: 'GET' });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data || data.ok === false) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      applyCompanionModels({
        models: data.models,
        effectiveModel: data.effectiveModel,
        source: data.source,
        loading: false,
        message: '已刷新模型列表'
      });
    } catch (err) {
      applyCompanionModels({
        loading: false,
        error: '刷新失败，已保留当前列表'
      });
    }
  }

  let companionMemoryFeedbackTimer = null;

  function normalizeCompanionMemoryStatus(raw) {
    if (!raw || typeof raw !== 'object') return null;
    const notes = Array.isArray(raw.profileNotes)
      ? raw.profileNotes
        .filter((item) => item && typeof item === 'object')
        .map((item) => ({
          id: String(item.id || '').trim(),
          text: String(item.text || '').trim(),
          updatedAt: String(item.updatedAt || '').trim()
        }))
        .filter((item) => item.text.length > 0)
      : [];
    const turns = Array.isArray(raw.recentTurns) ? raw.recentTurns : [];
    const turnsCount = Number.isFinite(Number(raw.recentTurnsCount))
      ? Math.max(0, Math.round(Number(raw.recentTurnsCount)))
      : turns.length;
    const avail = !!raw.knowledgeVaultAvailable;
    const activeCount = Math.max(0, Math.round(Number(raw.knowledgeActiveCount) || 0));
    return {
      ok: raw.ok !== false,
      recentTurnsCount: turnsCount,
      recentTurns: turns,
      profileNotes: notes,
      knowledgeVaultAvailable: avail,
      knowledgeVaultSource: String(raw.knowledgeVaultSource || (avail ? 'memloom_readonly' : 'none')).trim(),
      knowledgeActiveCount: activeCount,
      lastKnowledgeRecallCount: Math.max(0, Math.round(Number(raw.lastKnowledgeRecallCount) || 0)),
      lastIdeContextWorkspace: String(raw.lastIdeContextWorkspace || '').trim()
    };
  }

  function applyCompanionMemory(payload) {
    if (!payload || typeof payload !== 'object') return;
    const hasEnvelope = Object.prototype.hasOwnProperty.call(payload, 'status')
      || Object.prototype.hasOwnProperty.call(payload, 'loading')
      || Object.prototype.hasOwnProperty.call(payload, 'message')
      || Object.prototype.hasOwnProperty.call(payload, 'error');
    const rawStatus = hasEnvelope ? payload.status : payload;
    if (rawStatus && typeof rawStatus === 'object') {
      state.companionMemory = normalizeCompanionMemoryStatus(rawStatus);
    }
    if (typeof payload.loading === 'boolean') {
      state.companionMemoryLoading = payload.loading;
    }
    clearTimeout(companionMemoryFeedbackTimer);
    if (typeof payload.error === 'string' && payload.error.trim()) {
      state.companionMemoryError = payload.error.trim();
      state.companionMemoryMessage = '';
      companionMemoryFeedbackTimer = setTimeout(() => {
        state.companionMemoryError = '';
        if (modules.general && modules.general.renderCompanionMemory) {
          modules.general.renderCompanionMemory();
        }
      }, 4500);
    } else if (typeof payload.message === 'string' && payload.message.trim()) {
      state.companionMemoryError = '';
      state.companionMemoryMessage = payload.message.trim();
      companionMemoryFeedbackTimer = setTimeout(() => {
        state.companionMemoryMessage = '';
        if (modules.general && modules.general.renderCompanionMemory) {
          modules.general.renderCompanionMemory();
        }
      }, 3200);
    } else if (!state.companionMemoryLoading) {
      state.companionMemoryError = '';
      state.companionMemoryMessage = '';
    }
    if (modules.general && modules.general.renderCompanionMemory) {
      modules.general.renderCompanionMemory();
    }
  }

  async function refreshCompanionMemory(options) {
    const opts = options || {};
    const silent = !!opts.silent;
    if (state.companionMemoryLoading) return;
    state.companionMemoryLoading = true;
    state.companionMemoryError = '';
    state.companionMemoryMessage = '';
    if (modules.general && modules.general.renderCompanionMemory) {
      modules.general.renderCompanionMemory();
    }
    if (bridge) {
      postNative({ type: 'refreshCompanionMemory' });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/companion/memory`, { method: 'GET' });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data || data.ok === false) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      applyCompanionMemory({
        status: data,
        loading: false,
        message: silent ? '' : '已刷新小本本与知识库状态'
      });
    } catch (err) {
      applyCompanionMemory({
        loading: false,
        error: silent ? '' : '刷新失败，请确认本地 agy-petd 正在运行'
      });
    }
  }

  async function addCompanionProfileNote(text) {
    const trimmed = String(text || '').trim();
    if (!trimmed) return;
    const clipped = Array.from(trimmed).slice(0, 80).join('');
    state.companionMemoryLoading = true;
    state.companionMemoryError = '';
    state.companionMemoryMessage = '';
    if (modules.general && modules.general.renderCompanionMemory) {
      modules.general.renderCompanionMemory();
    }
    if (bridge) {
      postNative({ type: 'addCompanionProfileNote', text: clipped });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/companion/profile/note`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ text: clipped })
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data || data.ok === false) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      applyCompanionMemory({ status: data, loading: false, message: '已记入宠物小本本' });
    } catch (err) {
      applyCompanionMemory({ loading: false, error: '保存失败，请确认本地 agy-petd 正在运行' });
    }
  }

  async function deleteCompanionProfileNote(id) {
    const cleanId = String(id || '').trim();
    if (!cleanId) return;
    state.companionMemoryLoading = true;
    state.companionMemoryError = '';
    state.companionMemoryMessage = '';
    if (modules.general && modules.general.renderCompanionMemory) {
      modules.general.renderCompanionMemory();
    }
    if (bridge) {
      postNative({ type: 'deleteCompanionProfileNote', id: cleanId });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/companion/profile/note/${encodeURIComponent(cleanId)}`, {
        method: 'DELETE'
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data || data.ok === false) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      applyCompanionMemory({ status: data, loading: false, message: '已删除该条记录' });
    } catch (err) {
      applyCompanionMemory({ loading: false, error: '删除失败，请刷新后重试' });
    }
  }

  async function clearCompanionMemory(scope) {
    const norm = String(scope || 'profile').trim().toLowerCase();
    const resolvedScope = (norm === 'recent' || norm === 'all') ? norm : 'profile';
    state.companionMemoryLoading = true;
    state.companionMemoryError = '';
    state.companionMemoryMessage = '';
    if (modules.general && modules.general.renderCompanionMemory) {
      modules.general.renderCompanionMemory();
    }
    if (bridge) {
      postNative({ type: 'clearCompanionMemory', scope: resolvedScope });
      return;
    }
    const base = getDaemonBaseUrl();
    try {
      const resp = await fetch(`${base}/api/companion/profile/clear`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ scope: resolvedScope })
      });
      const data = await resp.json().catch(() => null);
      if (!resp.ok || !data || data.ok === false) {
        throw new Error((data && data.error) || `HTTP ${resp.status}`);
      }
      const msg = resolvedScope === 'recent'
        ? '已清空近聊记录'
        : (resolvedScope === 'all' ? '已清空小本本与近聊记录' : '已清空宠物小本本');
      applyCompanionMemory({ status: data, loading: false, message: msg });
    } catch (err) {
      applyCompanionMemory({ loading: false, error: '清空失败，请确认本地 agy-petd 正在运行' });
    }
  }

  window.__agySettings = {
    bridge,
    isWindowsPlatform,
    postNative,
    getDaemonBaseUrl,
    DEFAULT_COMPANION_MODELS,
    applyCompanionModels,
    refreshCompanionModels,
    applyCompanionMemory,
    refreshCompanionMemory,
    addCompanionProfileNote,
    deleteCompanionProfileNote,
    clearCompanionMemory,
    fetchVoiceRuntime,
    startVoiceSetup,
    stopVoiceProcess,
    warmupVoiceProcess,
    uninstallVoiceRuntime,
    applyVoiceRuntimeStatus,
    fetchOwnerVoiceprintStatus,
    startOwnerVoiceEnroll,
    finishOwnerVoiceEnroll,
    cancelOwnerVoiceEnroll,
    deleteOwnerVoiceprint,
    applyOwnerVoiceprintStatus,
    openMicModePicker,
    refreshMicIsolationMode,
    saveConfigPatch,
    fetchVoiceProviders,
    testVoiceProvider,
    state,
    emotionSamples,
    escapeHtml,
    normalizeRuntimeMode,
    deriveRuntimeMode,
    applyRuntimeModePreset,
    sanitizePreviewUrl,
    openExternalURL,
    wireCollapsibleToggle,
    TAB_ALIAS_MAP,
    modules,
    getActiveTab() { return activeTabName; },
    activateTab,
    syncAllSwitches,
    renderAll
  };

  window.agySettings = {
    bootstrap(data) {
      if (data.config) {
        state.config = Object.assign({}, state.config, data.config);
        state.config.runtimeMode = normalizeRuntimeMode(state.config.runtimeMode);
      }
      if (Array.isArray(data.personas)) state.personas = data.personas;
      if (Array.isArray(data.voices)) state.voices = data.voices;
      if (Array.isArray(data.packs)) state.packs = data.packs;
      if (Array.isArray(data.companionModels) && data.companionModels.length > 0) {
        state.companionModels = data.companionModels;
      }
      if (typeof data.companionEffectiveModel === 'string' && data.companionEffectiveModel.trim()) {
        state.companionEffectiveModel = data.companionEffectiveModel.trim();
        if (!String((state.config && state.config.companionModel) || '').trim()) {
          state.companionAutoEffectiveModel = state.companionEffectiveModel;
        }
      }
      if (typeof data.companionModelsSource === 'string') {
        state.companionModelsSource = data.companionModelsSource.trim();
      }
      if (data.companionMemory && typeof data.companionMemory === 'object') {
        state.companionMemory = normalizeCompanionMemoryStatus(data.companionMemory);
      }
      if (Array.isArray(data.hotkeys)) state.hotkeys = data.hotkeys;
      state.connected = !!data.connected;
      if (typeof data.showcaseActive === 'boolean') state.showcaseActive = data.showcaseActive;
      state.health = data.health || null;
      if (data.ownerVoiceprint && typeof data.ownerVoiceprint === 'object') {
        state.ownerVoiceprint = data.ownerVoiceprint;
      }
      if (typeof data.micIsolationMode === 'string' && data.micIsolationMode) {
        state.micIsolationMode = data.micIsolationMode;
      }
      if (data.metrics) state.metrics = data.metrics;
      if (data.appPrefs && typeof data.appPrefs === 'object') {
        state.appPrefs = Object.assign({}, state.appPrefs, data.appPrefs);
      }
      if (data.baseUrl) state.baseUrl = data.baseUrl;
      renderAll();
    },
    updateAppPrefs(prefs) {
      if (!prefs || typeof prefs !== 'object') return;
      state.appPrefs = Object.assign({}, state.appPrefs, prefs);
      if (modules.general && modules.general.syncAppPrefsUI) modules.general.syncAppPrefsUI();
    },
    updateSystemMetrics(metrics) {
      state.metrics = metrics;
      if (activeTabName === 'security' && modules.system && modules.system.renderSystemMetrics) {
        modules.system.renderSystemMetrics();
      }
    },
    setShowcaseActive(active) {
      state.showcaseActive = !!active;
      if (modules.general && modules.general.syncShowcaseButtons) modules.general.syncShowcaseButtons();
      if (modules.packs && modules.packs.renderMotionPreview) modules.packs.renderMotionPreview();
    },
    updateLSConnected(lsConnected) {
      if (!state.health) state.health = {};
      state.health.lsConnected = !!lsConnected;
      if (modules.system && modules.system.syncDaemonStatus) modules.system.syncDaemonStatus();
      if (modules.agents && modules.agents.updateLSConnected) modules.agents.updateLSConnected(lsConnected);
    },
    selectTab(tabName) {
      if (!tabName) return;
      activateTab(tabName);
      if (tabName === 'packs' && modules.packs && modules.packs.onSelectPacksTab) {
        modules.packs.onSelectPacksTab();
      } else if (tabName === 'persona') {
        const el = document.getElementById('sec-persona-group');
        if (el) setTimeout(() => el.scrollIntoView({ behavior: 'smooth', block: 'start' }), 60);
      } else if (tabName === 'voice') {
        const el = document.getElementById('sec-voice-group');
        if (el) setTimeout(() => el.scrollIntoView({ behavior: 'smooth', block: 'start' }), 60);
      } else if (tabName === 'sysmon') {
        const el = document.getElementById('sec-sysmon-group');
        if (el) setTimeout(() => el.scrollIntoView({ behavior: 'smooth', block: 'start' }), 60);
      } else if (tabName === 'privacy') {
        const el = document.getElementById('sec-privacy-group');
        if (el) setTimeout(() => el.scrollIntoView({ behavior: 'smooth', block: 'start' }), 60);
      }
    },
    updateConfig(cfg) {
      state.config = Object.assign({}, state.config, cfg);
      state.config.runtimeMode = normalizeRuntimeMode(state.config.runtimeMode);
      markAllTabsDirty();
      if (modules.system && modules.system.syncDaemonStatus) {
        modules.system.syncDaemonStatus();
      }
      if (modules.general && modules.general.renderBrand) {
        modules.general.renderBrand();
      }
      renderTab(activeTabName);
    },
    onAuditionDone(payload) {
      if (modules.persona && modules.persona.onAuditionDone) modules.persona.onAuditionDone(payload);
    },
    onSpeakerLockResetDone(payload) {
      if (modules.persona && modules.persona.onSpeakerLockResetDone) modules.persona.onSpeakerLockResetDone(payload);
    },
    updateOwnerVoiceprintStatus(status) {
      applyOwnerVoiceprintStatus(status);
    },
    updateCompanionModels(payload) {
      applyCompanionModels(payload);
    },
    updateCompanionMemory(payload) {
      applyCompanionMemory(payload);
    },
    onOwnerEnrollProgress(payload) {
      if (modules.persona && modules.persona.onOwnerEnrollProgress) modules.persona.onOwnerEnrollProgress(payload);
    },
    updateMicIsolationMode(mode) {
      state.micIsolationMode = String(mode || 'unknown');
      if (modules.persona && modules.persona.renderMicIsolationStatus) {
        modules.persona.renderMicIsolationStatus(state.micIsolationMode);
      }
    },
    onMicIsolationFeedback(message) {
      if (modules.persona && modules.persona.onMicIsolationFeedback) {
        modules.persona.onMicIsolationFeedback(String(message || ''));
      }
    },
    onMicIsolationPickerState(payload) {
      if (modules.persona && modules.persona.onMicIsolationPickerState) {
        modules.persona.onMicIsolationPickerState(payload || {});
      }
    },
    onImport3DProgress(payload) {
      if (modules.packs && modules.packs.onImport3DProgress) modules.packs.onImport3DProgress(payload);
    },
    onImport3DDone(payload) {
      if (modules.packs && modules.packs.onImport3DDone) modules.packs.onImport3DDone(payload);
    },
    onCustomImportResult(payload) {
      if (modules.persona && modules.persona.onCustomImportResult) modules.persona.onCustomImportResult(payload);
    },
    onAgentsLoaded(data) {
      if (modules.agents && modules.agents.applyAgentsPayload) modules.agents.applyAgentsPayload(data);
    },
    onAgentMutationDone(payload) {
      if (modules.agents && modules.agents.onAgentMutationDone) modules.agents.onAgentMutationDone(payload);
    },
    onPackCatalogLoaded(data) {
      if (modules.packs && modules.packs.applyPackCatalogPayload) modules.packs.applyPackCatalogPayload(data);
    },
    onPackInstallDone(payload) {
      if (modules.packs && modules.packs.onPackInstallDone) modules.packs.onPackInstallDone(payload);
    },
    onPreviewVideoData(reqId, b64, errMsg) {
      if (modules.packs && modules.packs.onPreviewVideoData) modules.packs.onPreviewVideoData(reqId, b64, errMsg);
    },
    applyVoiceRuntimeStatus(status) {
      applyVoiceRuntimeStatus(status);
    },
    onWindowHidden() {
      cancelIdleTabPrewarm();
      if (modules.packs && modules.packs.stopInlineVideoPreview) {
        modules.packs.stopInlineVideoPreview();
      }
    }
  };

  const sidebarEl = document.querySelector('.sidebar');
  if (sidebarEl) {
    sidebarEl.addEventListener('mousedown', (ev) => {
      if (ev.button !== 0) return;
      if (ev.target && ev.target.closest('button, input, select, textarea, a, label')) return;
      postNative({ type: 'startWindowDrag' });
    });
  }

  function sendReady() {
    if (bridge) {
      postNative({ type: 'ready' });
      fetchVoiceRuntime();
      fetchVoiceProviders();
      fetchOwnerVoiceprintStatus();
    } else {
      ensureVoiceRuntimeSSE();
      fetchConfigStandalone();
      fetchVoiceRuntime();
      fetchVoiceProviders();
      fetchOwnerVoiceprintStatus();
      refreshCompanionMemory({ silent: true });
    }
  }
  if (document.readyState === 'complete') {
    sendReady();
  } else {
    document.addEventListener('DOMContentLoaded', sendReady, { once: true });
  }
})();
