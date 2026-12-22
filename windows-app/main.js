'use strict';

const {
  app,
  BrowserWindow,
  Menu,
  Tray,
  ipcMain,
  screen,
  dialog,
  shell,
  globalShortcut,
  nativeImage
} = require('electron');
const path = require('path');
const fs = require('fs');
const http = require('http');
const os = require('os');
const { spawn } = require('child_process');

const DAEMON_URL = process.env.AGY_PET_DAEMON_URL || 'http://127.0.0.1:17388';
const BASE_PET_SIZE = 220;

let petWin = null;
let bubbleWin = null;
let settingsWin = null;
let tray = null;
let daemonChild = null;
let sseReq = null;
let sseReconnectTimer = null;
let metricsTimer = null;
let lastCpuInfo = null;

let appState = {
  connected: false,
  showcaseActive: false,
  config: {
    packId: 'dafeiyu',
    runtimeMode: 'super',
    preferredAgent: 'auto',
    scale: 1.0,
    bubbleScale: 1.0,
    personaId: 'genki_helper',
    voiceId: 'mochi_moe',
    bubblePosition: 'smart_vertical',
    antiScreenshare: true,
    systemMonitorEnabled: true,
    topPillMode: 'abnormal',
    manualMood: ''
  },
  packs: [],
  personas: [],
  voices: [],
  health: null,
  metrics: {
    cpuPercent: 0,
    memoryPercent: 0,
    hasBattery: false,
    batteryPercent: 100,
    isOnline: true,
    displayCount: 1,
    activeScene: 'idle'
  }
};

let dragOriginWin = null;
let dragOriginCursor = null;

// 2.0s Edge-Dwell & Plan 4 Hang-Swing Docking State
const EDGE_SNAP_THRESHOLD = 24;
const EDGE_DWELL_MS = 2000;
let dockedEdge = 'none'; // 'none' | 'left' | 'right'
let isEdgePeekingHidden = false;
let isPetDragging = false;
let isPetHovering = false;
let pendingDockEdge = 'none';
let edgeDwellStartMs = 0;
let edgeDwellTimer = null;
let edgeHideTimer = null;
let petAnimTimer = null;

function resolveRepoRoot() {
  if (app.isPackaged) {
    return process.resourcesPath;
  }
  return path.resolve(__dirname, '..');
}

function resolveDaemonBinary() {
  const root = resolveRepoRoot();
  const exeName = process.platform === 'win32' ? 'agy-petd.exe' : 'agy-petd';
  const candidates = [
    path.join(root, 'daemon', 'bin', exeName),
    path.join(root, 'daemon', exeName)
  ];
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  return null;
}

function resolveSettingsHtml() {
  const root = resolveRepoRoot();
  const candidates = [
    path.join(root, 'web', 'settings.html'),
    path.join(root, 'app', 'Sources', 'AgyPetApp', 'Resources', 'web', 'settings.html')
  ];
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  return null;
}

async function apiRequest(method, urlPath, bodyObj = null, timeoutMs = 8000) {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const opts = { method, signal: ctrl.signal, headers: {} };
    if (bodyObj !== null) {
      opts.headers['Content-Type'] = 'application/json';
      opts.body = JSON.stringify(bodyObj);
    }
    const resp = await fetch(`${DAEMON_URL}${urlPath}`, opts);
    const text = await resp.text();
    let json = {};
    try { json = text ? JSON.parse(text) : {}; } catch { json = { raw: text }; }
    return { ok: resp.ok, status: resp.status, data: json };
  } catch (err) {
    return { ok: false, status: 0, error: String(err.message || err) };
  } finally {
    clearTimeout(t);
  }
}

async function ensureDaemonRunning() {
  const health = await apiRequest('GET', '/api/health', null, 1500);
  if (health.ok) {
    appState.connected = true;
    appState.health = health.data;
    return true;
  }
  const bin = resolveDaemonBinary();
  if (!bin) {
    console.warn('[agy-pet] agy-petd binary not found; running in offline preview mode');
    return false;
  }
  const root = resolveRepoRoot();
  const packsDir = path.join(root, 'packs');
  const args = fs.existsSync(packsDir) ? ['--packs-dir', packsDir] : [];
  try {
    daemonChild = spawn(bin, args, {
      cwd: root,
      windowsHide: true,
      stdio: 'ignore'
    });
    daemonChild.on('exit', () => { daemonChild = null; });
  } catch (err) {
    console.error('[agy-pet] failed to spawn agy-petd:', err);
    return false;
  }
  for (let i = 0; i < 20; i++) {
    await new Promise((r) => setTimeout(r, 250));
    const check = await apiRequest('GET', '/api/health', null, 1000);
    if (check.ok) {
      appState.connected = true;
      appState.health = check.data;
      return true;
    }
  }
  return false;
}

async function refreshCatalog() {
  const [h, cfg, packs, personas, voices] = await Promise.all([
    apiRequest('GET', '/api/health'),
    apiRequest('GET', '/api/config'),
    apiRequest('GET', '/api/packs'),
    apiRequest('GET', '/api/personas'),
    apiRequest('GET', '/api/voices')
  ]);
  appState.connected = h.ok;
  if (h.ok) appState.health = h.data;
  if (cfg.ok && cfg.data) appState.config = Object.assign({}, appState.config, cfg.data);
  if (packs.ok && Array.isArray(packs.data.packs || packs.data)) {
    appState.packs = Array.isArray(packs.data) ? packs.data : packs.data.packs;
  }
  if (personas.ok && Array.isArray(personas.data.personas || personas.data)) {
    appState.personas = Array.isArray(personas.data) ? personas.data : personas.data.personas;
  }
  if (voices.ok && Array.isArray(voices.data.voices || voices.data)) {
    appState.voices = Array.isArray(voices.data) ? voices.data : voices.data.voices;
  }
  applyPetWindowConfig();
  pushPetBootstrap();
  pushSettingsBootstrap();
}

function createTrayIcon() {
  // 16x16 crisp purple-pink orb SVG data URL (zero external binary needed)
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 32 32">
    <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#A855F7"/><stop offset="100%" stop-color="#EC4899"/>
    </linearGradient></defs>
    <rect x="2" y="2" width="28" height="28" rx="10" fill="url(#g)"/>
    <text x="16" y="22" font-size="16" text-anchor="middle" fill="#FFFFFF" font-family="Segoe UI, sans-serif">✦</text>
  </svg>`;
  return nativeImage.createFromDataURL(`data:image/svg+xml;base64,${Buffer.from(svg).toString('base64')}`);
}

function petPixelSize(scale) {
  const s = Math.max(0.6, Math.min(2.0, Number(scale) || 1.0));
  return Math.round(BASE_PET_SIZE * s);
}

function createPetWindow() {
  const display = screen.getPrimaryDisplay();
  const wa = display.workArea;
  const size = petPixelSize(appState.config.scale);
  const x = wa.x + wa.width - size - 36;
  const y = wa.y + wa.height - size - 36;

  petWin = new BrowserWindow({
    width: size,
    height: size,
    x,
    y,
    transparent: true,
    frame: false,
    hasShadow: false,
    alwaysOnTop: true,
    skipTaskbar: true,
    resizable: false,
    webPreferences: {
      preload: path.join(__dirname, 'preload-pet.js'),
      contextIsolation: true,
      nodeIntegration: false,
      backgroundThrottling: false
    }
  });
  petWin.setAlwaysOnTop(true, 'screen-saver');
  petWin.setContentProtection(!!appState.config.antiScreenshare);
  petWin.loadFile(path.join(__dirname, 'pet-stage.html'));
  petWin.on('closed', () => { petWin = null; });
}

function createBubbleWindow() {
  bubbleWin = new BrowserWindow({
    width: 320,
    height: 110,
    show: false,
    transparent: true,
    frame: false,
    hasShadow: false,
    alwaysOnTop: true,
    skipTaskbar: true,
    resizable: false,
    focusable: true,
    webPreferences: {
      preload: path.join(__dirname, 'preload-pet.js'),
      contextIsolation: true,
      nodeIntegration: false
    }
  });
  bubbleWin.setAlwaysOnTop(true, 'screen-saver');
  bubbleWin.setContentProtection(!!appState.config.antiScreenshare);
  bubbleWin.loadFile(path.join(__dirname, 'bubble.html'));
  bubbleWin.on('closed', () => { bubbleWin = null; });
}

function positionBubble(width, height) {
  if (!petWin || !bubbleWin) return;
  const pb = petWin.getBounds();
  const disp = screen.getDisplayMatching(pb).workArea;
  const w = Math.max(180, Math.min(360, width || 300));
  const h = Math.max(54, Math.min(340, height || 92));
  const posPref = appState.config.bubblePosition || 'smart_vertical';

  let x = Math.round(pb.x + (pb.width - w) / 2);
  let y;
  const petCenterY = pb.y + pb.height / 2;
  const screenMidY = disp.y + disp.height / 2;

  if (posPref === 'top' || (posPref === 'smart_vertical' && petCenterY >= screenMidY)) {
    y = pb.y - h - 6;
    if (y < disp.y + 8) y = pb.y + pb.height + 6;
  } else if (posPref === 'bottom' || posPref === 'smart_vertical') {
    y = pb.y + pb.height + 6;
    if (y + h > disp.y + disp.height - 8) y = pb.y - h - 6;
  } else {
    // smart_side
    y = Math.round(pb.y + pb.height * 0.15);
    x = (pb.x + pb.width / 2 > disp.x + disp.width / 2) ? (pb.x - w - 8) : (pb.x + pb.width + 8);
  }

  x = Math.max(disp.x + 8, Math.min(disp.x + disp.width - w - 8, x));
  y = Math.max(disp.y + 8, Math.min(disp.y + disp.height - h - 8, y));
  bubbleWin.setBounds({ x, y, width: w, height: h });
}

function showBubble(channel, payload) {
  if (dockedEdge !== 'none' && channel === 'bubble:show') {
    return;
  }
  if (!bubbleWin) createBubbleWindow();
  bubbleWin.webContents.send('bubble:scale', { scale: appState.config.bubbleScale || 1.0 });
  bubbleWin.webContents.send(channel, payload);
  positionBubble(300, 96);
  if (!bubbleWin.isVisible()) bubbleWin.showInactive();
}

function hideBubble() {
  if (bubbleWin && bubbleWin.isVisible()) {
    bubbleWin.webContents.send('bubble:hide', {});
    bubbleWin.hide();
  }
}

function applyPetWindowConfig() {
  if (!petWin) return;
  const size = petPixelSize(appState.config.scale);
  const b = petWin.getBounds();
  if (b.width !== size || b.height !== size) {
    const cx = b.x + b.width / 2;
    const cy = b.y + b.height / 2;
    petWin.setBounds({
      x: Math.round(cx - size / 2),
      y: Math.round(cy - size / 2),
      width: size,
      height: size
    });
  }
  petWin.setContentProtection(!!appState.config.antiScreenshare);
  if (bubbleWin) bubbleWin.setContentProtection(!!appState.config.antiScreenshare);
}

function pushPetBootstrap() {
  if (!petWin || petWin.isDestroyed()) return;
  petWin.webContents.send('pet:bootstrap', {
    baseUrl: DAEMON_URL,
    config: appState.config,
    packs: appState.packs
  });
}

function openSettingsWindow(initialTab = '') {
  if (settingsWin && !settingsWin.isDestroyed()) {
    settingsWin.show();
    settingsWin.focus();
    if (initialTab) settingsWin.webContents.send('settings:eval', { method: 'selectTab', arg: initialTab });
    return;
  }
  const htmlPath = resolveSettingsHtml();
  if (!htmlPath) {
    dialog.showErrorBox('AGY-Pet', '无法找到 settings.html');
    return;
  }
  settingsWin = new BrowserWindow({
    width: 860,
    height: 700,
    minWidth: 740,
    minHeight: 580,
    title: 'AGY-Pet · 设置',
    backgroundColor: '#F5F5F7',
    autoHideMenuBar: true,
    webPreferences: {
      preload: path.join(__dirname, 'preload-settings.js'),
      contextIsolation: true,
      nodeIntegration: false
    }
  });
  settingsWin.loadFile(htmlPath);
  settingsWin.webContents.on('did-finish-load', () => {
    pushSettingsBootstrap();
    if (initialTab) {
      settingsWin.webContents.send('settings:eval', { method: 'selectTab', arg: initialTab });
    }
  });
  settingsWin.on('closed', () => { settingsWin = null; });
}

function pushSettingsBootstrap() {
  if (!settingsWin || settingsWin.isDestroyed()) return;
  settingsWin.webContents.send('settings:eval', {
    method: 'bootstrap',
    arg: {
      config: appState.config,
      personas: appState.personas,
      voices: appState.voices,
      packs: appState.packs,
      connected: appState.connected,
      showcaseActive: appState.showcaseActive,
      health: appState.health,
      metrics: appState.metrics,
      hotkeys: [
        { shortcut: 'Alt + Space', label: '唤起语音 / 指令对话', registered: true, message: '已生效' },
        { shortcut: 'Alt + Shift + Space', label: '直发多 Agent 任务', registered: true, message: '已生效' }
      ],
      platform: process.platform,
      baseUrl: DAEMON_URL
    }
  });
}

function buildContextMenu() {
  const activePack = (appState.packs || []).find((p) => p.id === appState.config.packId);
  const activeLabel = (activePack && (activePack.selfName || activePack.name)) || 'AGY-Pet';
  const packItems = (appState.packs || []).map((p) => ({
    label: p.name || p.id,
    type: 'radio',
    checked: appState.config.packId === p.id,
    click: () => patchConfig({ packId: p.id })
  }));
  if (packItems.length) {
    packItems.push({ type: 'separator' });
  }
  packItems.push({ label: '管理动作、倍速与招牌…', click: () => openSettingsWindow('packs') });

  const isMinimal = appState.config.runtimeMode === 'minimal';
  const isVisible = petWin && !petWin.isDestroyed() && petWin.isVisible();
  return Menu.buildFromTemplate([
    { label: `${activeLabel} · ${appState.connected ? '在线' : '离线'}`, enabled: false },
    { type: 'separator' },
    { label: `切换角色（${activeLabel}）`, submenu: packItems },
    { label: '查看额度', click: () => triggerRefreshQuota() },
    { type: 'separator' },
    {
      label: '极简省资源模式（关闭语音）',
      type: 'checkbox',
      checked: isMinimal,
      click: (item) => {
        if (item.checked && petWin && !petWin.isDestroyed()) {
          petWin.webContents.send('pet:audio-stop', {});
        }
        patchConfig({ runtimeMode: item.checked ? 'minimal' : 'super', ttsEnabled: !item.checked });
      }
    },
    {
      label: '防录屏 / 共享屏幕隐身',
      type: 'checkbox',
      checked: !!appState.config.antiScreenshare,
      click: (item) => patchConfig({ antiScreenshare: item.checked })
    },
    { type: 'separator' },
    { label: '设置…', click: () => openSettingsWindow('general') },
    {
      label: isVisible ? '暂时隐藏桌宠' : '显示桌宠',
      click: () => {
        if (!petWin || petWin.isDestroyed()) return;
        if (petWin.isVisible()) petWin.hide();
        else petWin.show();
      }
    },
    { type: 'separator' },
    { label: '退出 AGY-Pet', click: () => app.quit() }
  ]);
}

function createSystemTray() {
  tray = new Tray(createTrayIcon());
  tray.setToolTip('AGY-Pet · 跨平台 AI 桌面伴侣');
  tray.on('click', () => {
    if (petWin) petWin.show();
  });
  tray.on('right-click', () => {
    tray.popUpContextMenu(buildContextMenu());
  });
}

async function patchConfig(patch) {
  const nextCfg = Object.assign({}, appState.config, patch);
  if (patch && patch.packClipSpeeds && typeof patch.packClipSpeeds === 'object') {
    const merged = Object.assign({}, appState.config.packClipSpeeds || {});
    for (const [pid, clips] of Object.entries(patch.packClipSpeeds)) {
      if (!clips || typeof clips !== 'object' || Object.keys(clips).length === 0) {
        delete merged[pid];
        continue;
      }
      const cur = Object.assign({}, merged[pid] || {});
      for (const [ck, spd] of Object.entries(clips)) {
        const n = Number(spd);
        if (!Number.isFinite(n) || n <= 0) {
          delete cur[ck];
        } else {
          cur[ck] = Math.round(Math.max(0.5, Math.min(2.5, n)) * 100) / 100;
        }
      }
      if (Object.keys(cur).length === 0) delete merged[pid];
      else merged[pid] = cur;
    }
    nextCfg.packClipSpeeds = merged;
  }
  if (patch && patch.packSignatureClips && typeof patch.packSignatureClips === 'object') {
    const mergedSigs = Object.assign({}, appState.config.packSignatureClips || {});
    for (const [pid, arr] of Object.entries(patch.packSignatureClips)) {
      if (!Array.isArray(arr) || arr.length === 0) {
        delete mergedSigs[pid];
      } else {
        mergedSigs[pid] = arr.filter((s) => typeof s === 'string' && s.trim());
      }
    }
    nextCfg.packSignatureClips = mergedSigs;
  }
  appState.config = nextCfg;
  applyPetWindowConfig();
  if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:config', appState.config);
  if (settingsWin && !settingsWin.isDestroyed()) {
    settingsWin.webContents.send('settings:eval', { method: 'updateConfig', arg: appState.config });
  }
  const res = await apiRequest('POST', '/api/config', patch);
  if (res.ok && res.data) {
    appState.config = Object.assign({}, appState.config, res.data);
    if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:config', appState.config);
    if (settingsWin && !settingsWin.isDestroyed()) {
      settingsWin.webContents.send('settings:eval', { method: 'updateConfig', arg: appState.config });
    }
  }
}

function toggleShowcase() {
  appState.showcaseActive = !appState.showcaseActive;
  if (petWin && !petWin.isDestroyed()) {
    petWin.webContents.send('pet:showcase', { active: appState.showcaseActive });
  }
  if (settingsWin && !settingsWin.isDestroyed()) {
    settingsWin.webContents.send('settings:eval', { method: 'setShowcaseActive', arg: appState.showcaseActive });
  }
}

async function triggerRefreshQuota() {
  const res = await apiRequest('GET', '/api/quota');
  if (res.ok && res.data) {
    showBubble('bubble:quota', res.data);
  }
}

// --- SSE Subscriber to agy-petd ---
function connectSSE() {
  if (sseReq) {
    try { sseReq.destroy(); } catch {}
    sseReq = null;
  }
  const url = new URL('/api/events', DAEMON_URL);
  sseReq = http.get(url, (res) => {
    appState.connected = true;
    let buf = '';
    let eventName = 'message';
    let dataLines = [];

    res.setEncoding('utf8');
    res.on('data', (chunk) => {
      buf += chunk;
      const lines = buf.split(/\r?\n/);
      buf = lines.pop() || '';
      for (const line of lines) {
        if (line === '') {
          if (dataLines.length > 0) {
            handleSSEEvent(eventName, dataLines.join('\n'));
          }
          eventName = 'message';
          dataLines = [];
        } else if (line.startsWith('event:')) {
          eventName = line.slice(6).trim();
        } else if (line.startsWith('data:')) {
          dataLines.push(line.slice(5).trim());
        }
      }
    });
    res.on('end', scheduleSSEReconnect);
    res.on('error', scheduleSSEReconnect);
  });
  sseReq.on('error', scheduleSSEReconnect);
}

function scheduleSSEReconnect() {
  if (sseReconnectTimer) clearTimeout(sseReconnectTimer);
  sseReconnectTimer = setTimeout(connectSSE, 2500);
}

function handleSSEEvent(name, rawData) {
  let payload = {};
  try { payload = JSON.parse(rawData); } catch { return; }
  switch (name) {
    case 'state':
    case 'show_state':
      if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:state', payload);
      break;
    case 'pet_cue':
      if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:cue', payload);
      break;
    case 'bubble':
      showBubble('bubble:show', payload);
      break;
    case 'approval':
      showBubble('bubble:approval', payload);
      break;
    case 'quota':
      showBubble('bubble:quota', payload);
      break;
    case 'audio':
    case 'audio_play':
      if (appState.config.runtimeMode !== 'minimal' && petWin && !petWin.isDestroyed()) {
        petWin.webContents.send('pet:audio', payload);
      }
      break;
    case 'audio_stop':
      if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:audio-stop', {});
      break;
    case 'config':
      appState.config = Object.assign({}, appState.config, payload);
      applyPetWindowConfig();
      if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:config', appState.config);
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', { method: 'updateConfig', arg: appState.config });
      }
      break;
    default:
      break;
  }
}

// --- Lightweight Cross-Platform Host Metrics Poller ---
function sampleCpuPercent() {
  const cpus = os.cpus();
  let idle = 0;
  let total = 0;
  for (const c of cpus) {
    for (const k of Object.keys(c.times)) total += c.times[k];
    idle += c.times.idle;
  }
  if (!lastCpuInfo) {
    lastCpuInfo = { idle, total };
    return 0;
  }
  const dIdle = idle - lastCpuInfo.idle;
  const dTotal = total - lastCpuInfo.total;
  lastCpuInfo = { idle, total };
  if (dTotal <= 0) return 0;
  return Math.max(0, Math.min(100, Math.round((1 - dIdle / dTotal) * 100)));
}

function startMetricsPoller() {
  if (metricsTimer) clearInterval(metricsTimer);
  metricsTimer = setInterval(() => {
    const cpuPercent = sampleCpuPercent();
    const memPct = Math.round((1 - os.freemem() / Math.max(1, os.totalmem())) * 100);
    appState.metrics = {
      cpuPercent,
      memoryPercent: memPct,
      hasBattery: false,
      batteryPercent: 100,
      isOnline: true,
      networkType: 'wifi',
      displayCount: screen.getAllDisplays().length,
      thermalLabel: cpuPercent >= 88 ? '偏热' : '正常',
      activeScene: 'idle'
    };
    if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:metrics', appState.metrics);
    if (settingsWin && !settingsWin.isDestroyed()) {
      settingsWin.webContents.send('settings:eval', { method: 'updateSystemMetrics', arg: appState.metrics });
    }
    if (appState.config.systemMonitorEnabled) {
      apiRequest('POST', '/api/system/snapshot', appState.metrics, 2000).catch(() => {});
    }
  }, 5000);
}

// --- File Importers for Shared Settings UI ---
async function uploadBinaryFile(urlPath, filePath, extraHeaders = {}) {
  const buf = await fs.promises.readFile(filePath);
  const resp = await fetch(`${DAEMON_URL}${urlPath}`, {
    method: 'POST',
    headers: Object.assign({ 'Content-Type': 'application/octet-stream' }, extraHeaders),
    body: buf
  });
  const data = await resp.json().catch(() => ({}));
  return { ok: resp.ok, data };
}

async function handleSettingsMessage(msg) {
  if (!msg || typeof msg !== 'object') return;
  switch (msg.type) {
    case 'ready':
      pushSettingsBootstrap();
      break;
    case 'previewScale':
      appState.config.scale = Number(msg.scale) || 1.0;
      applyPetWindowConfig();
      break;
    case 'previewBubbleScale':
      appState.config.bubbleScale = Number(msg.bubbleScale) || 1.0;
      break;
    case 'updateConfig':
      if (msg.patch) await patchConfig(msg.patch);
      break;
    case 'audition': {
      const res = await apiRequest('POST', '/api/tts/audition', {
        voiceId: msg.voiceId || appState.config.voiceId,
        emotion: msg.emotion || 'tsundere',
        text: msg.text || '你好呀~'
      }, 20000);
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onAuditionDone',
          arg: { ok: res.ok, message: res.ok ? '已生成并播放试听语音' : (res.data.error || res.error || '试听失败') }
        });
      }
      break;
    }
    case 'playMotion':
      if (petWin && !petWin.isDestroyed()) {
        petWin.webContents.send('pet:play-motion', { clip: msg.clip, label: msg.label });
      }
      break;
    case 'toggleShowcase':
      toggleShowcase();
      break;
    case 'refreshPacks':
    case 'refreshCatalog':
      await refreshCatalog();
      break;
    case 'refreshQuota':
      await triggerRefreshQuota();
      break;
    case 'testJealous':
      await apiRequest('POST', '/api/jealous/trigger', { appName: 'Cursor' });
      break;
    case 'testApproval':
      showBubble('bubble:approval', {
        requestId: 'demo-' + Date.now(),
        agentName: 'Claude Code',
        toolName: 'Bash',
        summary: '测试高风险命令审批弹窗（可放心点放行或拒绝）',
        command: 'git push origin main'
      });
      break;
    case 'testSystemEvent':
      await apiRequest('POST', '/api/system/event', { eventType: msg.eventType || 'overheat', detail: msg.detail || '' });
      break;
    case 'openExternalURL':
      if (typeof msg.url === 'string' && /^https?:\/\//i.test(msg.url)) {
        shell.openExternal(msg.url);
      }
      break;
    case 'pickVoiceFile': {
      const picked = await dialog.showOpenDialog(settingsWin || undefined, {
        title: '选择自定义音色 WAV 参考音频',
        filters: [{ name: 'WAV Audio', extensions: ['wav'] }],
        properties: ['openFile']
      });
      if (picked.canceled || !picked.filePaths[0]) break;
      const fp = picked.filePaths[0];
      const name = (msg.name || path.basename(fp, '.wav')).trim();
      const qs = new URLSearchParams({
        name,
        refText: msg.refText || '',
        speed: String(msg.speed || 1.0),
        archetype: msg.archetype || 'moe'
      });
      const res = await uploadBinaryFile(`/api/voices/import?${qs.toString()}`, fp);
      if (res.ok) await refreshCatalog();
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onCustomImportResult',
          arg: { kind: 'voice', ok: res.ok, message: res.ok ? `已导入音色：${name}` : (res.data.error || '导入失败') }
        });
      }
      break;
    }
    case 'pickPersonaFile': {
      const picked = await dialog.showOpenDialog(settingsWin || undefined, {
        title: '选择自定义性格 JSON 文件',
        filters: [{ name: 'JSON', extensions: ['json'] }],
        properties: ['openFile']
      });
      if (picked.canceled || !picked.filePaths[0]) break;
      const raw = await fs.promises.readFile(picked.filePaths[0], 'utf8');
      const res = await apiRequest('POST', '/api/personas/import', JSON.parse(raw));
      if (res.ok) await refreshCatalog();
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onCustomImportResult',
          arg: { kind: 'persona', ok: res.ok, message: res.ok ? '自定义性格已导入并激活' : (res.data.error || '导入失败') }
        });
      }
      break;
    }
    case 'pickGeneralPack':
    case 'pick3DModel': {
      const is3D = msg.type === 'pick3DModel';
      const picked = await dialog.showOpenDialog(settingsWin || undefined, {
        title: is3D ? '选择 3D 模型（.vrm/.glb/.fbx）' : '选择素材包（.zip / .mp4）',
        filters: is3D
          ? [{ name: '3D Models', extensions: ['vrm', 'glb', 'fbx'] }]
          : [{ name: 'Pet Packs', extensions: ['zip', 'mp4'] }],
        properties: ['openFile']
      });
      if (picked.canceled || !picked.filePaths[0]) break;
      const fp = picked.filePaths[0];
      const ext = path.extname(fp).toLowerCase();
      const qs = new URLSearchParams({
        name: msg.name || path.basename(fp, ext),
        archetype: msg.archetype || 'moe',
        filename: path.basename(fp)
      });
      const endpoint = is3D ? '/api/packs/import-3d' : '/api/packs/import';
      const res = await uploadBinaryFile(`${endpoint}?${qs.toString()}`, fp);
      if (res.ok) await refreshCatalog();
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onImport3DDone',
          arg: {
            ok: res.ok,
            packId: res.data && res.data.pack && res.data.pack.id,
            message: res.ok ? '素材导入成功并已切换！' : (res.data.error || '导入失败')
          }
        });
      }
      break;
    }
    case 'checkControlPermissions': {
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onControlPermissionsChecked',
          arg: {
            ok: true,
            report: {
              platform: process.platform,
              supported: false,
              summaryText: '电脑控制与 Peekaboo 代理当前仅支持 macOS 13+，Windows 支持规划中。',
              items: []
            }
          }
        });
      }
      break;
    }
    case 'loadControlHistory': {
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onControlHistoryLoaded',
          arg: { ok: true, entries: [] }
        });
      }
      break;
    }
    case 'loadWeChatContacts': {
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onWeChatContactsLoaded',
          arg: { ok: false, error: '当前仅支持 macOS 13+' }
        });
      }
      break;
    }
    case 'saveWeChatContact':
    case 'importWeChatContacts':
    case 'deleteWeChatContact': {
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onWeChatContactMutationDone',
          arg: { ok: false, error: '当前仅支持 macOS 13+' }
        });
      }
      break;
    }
    case 'resolveWeChatContact': {
      if (settingsWin && !settingsWin.isDestroyed()) {
        settingsWin.webContents.send('settings:eval', {
          method: 'onWeChatContactResolved',
          arg: { ok: false, error: '当前仅支持 macOS 13+' }
        });
      }
      break;
    }
    case 'openPrivacySettings':
    default:
      break;
  }
}

function detectNearEdge(bounds, hysteresis = 0) {
  const wa = screen.getDisplayMatching(bounds).workArea;
  const thresh = EDGE_SNAP_THRESHOLD + hysteresis;
  if (bounds.x <= wa.x + thresh) return 'left';
  if (bounds.x + bounds.width >= wa.x + wa.width - thresh) return 'right';
  return 'none';
}

function sendPetEdgeDwell(edge, progress, remainingSec, clipInset = 0) {
  if (petWin && !petWin.isDestroyed()) {
    petWin.webContents.send('pet:edge-dwell', { edge, progress, remainingSec, clipInset });
  }
}

function sendPetEdgeDock(docked, edge, peekingHidden, swingStyle = '') {
  if (petWin && !petWin.isDestroyed()) {
    petWin.webContents.send('pet:edge-dock', { docked, edge, peekingHidden, swingStyle });
  }
}

function cancelPendingEdgeDwell() {
  if (edgeDwellTimer) {
    clearInterval(edgeDwellTimer);
    edgeDwellTimer = null;
  }
  pendingDockEdge = 'none';
  sendPetEdgeDwell('none', 0, 0, 0);
}

function animatePetX(targetX, targetY, durationMs = 260) {
  if (!petWin || petWin.isDestroyed()) return;
  if (petAnimTimer) {
    clearInterval(petAnimTimer);
    petAnimTimer = null;
  }
  const start = petWin.getBounds();
  const startTime = Date.now();
  const dx = targetX - start.x;
  const dy = targetY - start.y;
  petAnimTimer = setInterval(() => {
    if (!petWin || petWin.isDestroyed()) {
      clearInterval(petAnimTimer);
      petAnimTimer = null;
      return;
    }
    const t = Math.min(1, (Date.now() - startTime) / Math.max(1, durationMs));
    const ease = 1 - Math.pow(1 - t, 3);
    petWin.setPosition(Math.round(start.x + dx * ease), Math.round(start.y + dy * ease));
    if (bubbleWin && bubbleWin.isVisible()) {
      const bb = bubbleWin.getBounds();
      positionBubble(bb.width, bb.height);
    }
    if (t >= 1) {
      clearInterval(petAnimTimer);
      petAnimTimer = null;
    }
  }, 16);
}

function commitEdgeDock(edge) {
  if (!petWin || petWin.isDestroyed() || edge === 'none') return;
  const b = petWin.getBounds();
  const wa = screen.getDisplayMatching(b).workArea;
  dockedEdge = edge;
  isEdgePeekingHidden = true;
  const targetX = edge === 'left'
    ? Math.round(wa.x - b.width * 0.44)
    : Math.round(wa.x + wa.width - b.width * 0.56);
  const targetY = Math.max(wa.y, Math.min(wa.y + wa.height - b.height, b.y));
  sendPetEdgeDock(true, edge, true, 'dock');
  hideBubble();
  animatePetX(targetX, targetY, 260);
}

function startEdgeDwellTimer() {
  if (edgeDwellTimer) clearInterval(edgeDwellTimer);
  const tick = () => {
    if (pendingDockEdge === 'none' || !isPetDragging) {
      cancelPendingEdgeDwell();
      return;
    }
    const elapsed = Math.max(0, Date.now() - edgeDwellStartMs);
    const progress = Math.min(1, elapsed / EDGE_DWELL_MS);
    const remainingSec = Math.max(0, (EDGE_DWELL_MS - elapsed) / 1000);
    let clipInset = 0;
    if (petWin && !petWin.isDestroyed()) {
      const b = petWin.getBounds();
      const wa = screen.getDisplayMatching(b).workArea;
      clipInset = pendingDockEdge === 'right'
        ? Math.max(0, (b.x + b.width) - (wa.x + wa.width))
        : Math.max(0, wa.x - b.x);
    }
    sendPetEdgeDwell(pendingDockEdge, progress, remainingSec, clipInset);
    if (elapsed >= EDGE_DWELL_MS) {
      const edge = pendingDockEdge;
      isPetDragging = false;
      dragOriginWin = null;
      dragOriginCursor = null;
      cancelPendingEdgeDwell();
      commitEdgeDock(edge);
    }
  };
  tick();
  edgeDwellTimer = setInterval(tick, 50);
}

function revealFromEdge() {
  if (!petWin || petWin.isDestroyed() || dockedEdge === 'none' || !isEdgePeekingHidden) return;
  const b = petWin.getBounds();
  const wa = screen.getDisplayMatching(b).workArea;
  isEdgePeekingHidden = false;
  const targetX = dockedEdge === 'left' ? (wa.x + 8) : (wa.x + wa.width - b.width - 8);
  sendPetEdgeDock(true, dockedEdge, false, 'peek');
  animatePetX(targetX, b.y, 280);
}

function hideToEdge() {
  if (!petWin || petWin.isDestroyed() || dockedEdge === 'none' || isEdgePeekingHidden || isPetHovering || isPetDragging) return;
  const b = petWin.getBounds();
  const wa = screen.getDisplayMatching(b).workArea;
  isEdgePeekingHidden = true;
  const targetX = dockedEdge === 'left'
    ? Math.round(wa.x - b.width * 0.44)
    : Math.round(wa.x + wa.width - b.width * 0.56);
  sendPetEdgeDock(true, dockedEdge, true, 'resnap');
  animatePetX(targetX, b.y, 280);
}

// --- IPC Handlers ---
ipcMain.on('pet:ready', () => pushPetBootstrap());
ipcMain.on('pet:drag-start', (_ev, { screenX, screenY }) => {
  if (!petWin) return;
  if (edgeHideTimer) { clearTimeout(edgeHideTimer); edgeHideTimer = null; }
  if (petAnimTimer) { clearInterval(petAnimTimer); petAnimTimer = null; }
  cancelPendingEdgeDwell();
  isPetDragging = true;
  if (dockedEdge !== 'none') {
    dockedEdge = 'none';
    isEdgePeekingHidden = false;
    sendPetEdgeDock(false, 'none', false, '');
  }
  dragOriginWin = petWin.getBounds();
  dragOriginCursor = { x: screenX, y: screenY };
});
ipcMain.on('pet:drag-move', (_ev, { screenX, screenY }) => {
  if (!petWin || !dragOriginWin || !dragOriginCursor) return;
  const nx = Math.round(dragOriginWin.x + (screenX - dragOriginCursor.x));
  const ny = Math.round(dragOriginWin.y + (screenY - dragOriginCursor.y));
  petWin.setPosition(nx, ny);
  const b = petWin.getBounds();
  const near = detectNearEdge(b, pendingDockEdge !== 'none' ? 10 : 0);
  if (near === 'none') {
    if (pendingDockEdge !== 'none') cancelPendingEdgeDwell();
  } else if (pendingDockEdge !== near) {
    pendingDockEdge = near;
    edgeDwellStartMs = Date.now();
    startEdgeDwellTimer();
  }
  if (bubbleWin && bubbleWin.isVisible()) {
    const bb = bubbleWin.getBounds();
    positionBubble(bb.width, bb.height);
  }
});
ipcMain.on('pet:drag-end', () => {
  const wasDragging = isPetDragging;
  isPetDragging = false;
  dragOriginWin = null;
  dragOriginCursor = null;
  cancelPendingEdgeDwell();
  if (!wasDragging || !petWin || petWin.isDestroyed() || dockedEdge !== 'none') return;
  // Releasing before holding 2.0s never docks: keep the full pet cleanly flush inside screen bounds.
  const b = petWin.getBounds();
  const wa = screen.getDisplayMatching(b).workArea;
  const clampedX = Math.max(wa.x, Math.min(wa.x + wa.width - b.width, b.x));
  const clampedY = Math.max(wa.y, Math.min(wa.y + wa.height - b.height, b.y));
  if (clampedX !== b.x || clampedY !== b.y) {
    petWin.setPosition(Math.round(clampedX), Math.round(clampedY));
  }
});
ipcMain.on('pet:hover-changed', (_ev, { hovering }) => {
  isPetHovering = !!hovering;
  if (edgeHideTimer) { clearTimeout(edgeHideTimer); edgeHideTimer = null; }
  if (dockedEdge === 'none') return;
  if (isPetHovering) {
    if (isEdgePeekingHidden) revealFromEdge();
  } else {
    edgeHideTimer = setTimeout(() => {
      edgeHideTimer = null;
      hideToEdge();
    }, 750);
  }
});
ipcMain.on('pet:ack-tasks', () => {
  apiRequest('POST', '/api/tasks/ack', {}).catch(() => {});
});
ipcMain.on('pet:context-menu', () => {
  buildContextMenu().popup({ window: petWin || undefined });
});
ipcMain.on('pet:scale-delta', (_ev, { delta }) => {
  const next = Math.max(0.6, Math.min(2.0, Number((appState.config.scale + delta).toFixed(2))));
  patchConfig({ scale: next });
});
ipcMain.on('pet:open-settings', (_ev, { tab }) => openSettingsWindow(tab || 'size'));
ipcMain.on('pet:click', () => {
  apiRequest('POST', '/api/pet/interact', { action: 'pat' }).catch(() => {});
});
ipcMain.on('bubble:close', () => {
  hideBubble();
  if (petWin && !petWin.isDestroyed()) petWin.webContents.send('pet:audio-stop', {});
});
ipcMain.on('bubble:resize', (_ev, { width, height }) => {
  positionBubble(width, height);
});
ipcMain.on('bubble:approve', (_ev, { requestId, decision }) => {
  apiRequest('POST', `/api/approval/${encodeURIComponent(requestId)}`, { decision }).catch(() => {});
});
ipcMain.on('settings:msg', (_ev, msg) => {
  handleSettingsMessage(msg).catch((err) => console.error('[agy-pet settings]', err));
});

app.whenReady().then(async () => {
  await ensureDaemonRunning();
  createPetWindow();
  createBubbleWindow();
  createSystemTray();
  await refreshCatalog();
  connectSSE();
  startMetricsPoller();

  globalShortcut.register('Alt+Space', () => {
    openSettingsWindow('agents');
  });
  globalShortcut.register('Alt+Shift+Space', () => {
    if (petWin) petWin.show();
  });
});

app.on('before-quit', () => {
  globalShortcut.unregisterAll();
  if (sseReq) { try { sseReq.destroy(); } catch {} }
  if (metricsTimer) clearInterval(metricsTimer);
  if (daemonChild && !daemonChild.killed) {
    try { daemonChild.kill(); } catch {}
  }
});

app.on('window-all-closed', (e) => {
  e.preventDefault();
});
