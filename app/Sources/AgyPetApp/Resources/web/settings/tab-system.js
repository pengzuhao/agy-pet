(function() {
  const core = window.__agySettings;
  const { state, postNative, modules } = core;

  const swApprovalEnabled = document.getElementById('sw-approval-enabled');
  const swAnti = document.getElementById('sw-anti');
  const swJealous = document.getElementById('sw-jealous');
  const swSysEnabled = document.getElementById('sw-sys-enabled');
  const swSysPerf = document.getElementById('sw-sys-perf');
  const swSysPower = document.getElementById('sw-sys-power');
  const swSysNetwork = document.getElementById('sw-sys-network');
  const swSysWellness = document.getElementById('sw-sys-wellness');
  const swSysScene = document.getElementById('sw-sys-scene');
  const swSysSound = document.getElementById('sw-sys-sound');

  function syncSwitches() {
    if (swApprovalEnabled) swApprovalEnabled.checked = !!state.config.approvalEnabled;
    if (swAnti) swAnti.checked = !!state.config.antiScreenshare;
    if (swJealous) swJealous.checked = !!state.config.jealousyEnabled;
    if (swSysEnabled) swSysEnabled.checked = state.config.systemMonitorEnabled !== false;
    if (swSysPerf) swSysPerf.checked = state.config.monitorPerfEnabled !== false;
    if (swSysPower) swSysPower.checked = state.config.monitorPowerEnabled !== false;
    if (swSysNetwork) swSysNetwork.checked = state.config.monitorNetworkEnabled !== false;
    if (swSysWellness) swSysWellness.checked = state.config.monitorWellnessEnabled !== false;
    if (swSysScene) swSysScene.checked = state.config.monitorSceneEnabled !== false;
    if (swSysSound) swSysSound.checked = state.config.monitorSoundEnabled !== false;
  }

  if (swApprovalEnabled) swApprovalEnabled.onchange = () => postNative({ type: 'updateConfig', patch: { approvalEnabled: swApprovalEnabled.checked } });
  if (swAnti) swAnti.onchange = () => postNative({ type: 'updateConfig', patch: { antiScreenshare: swAnti.checked } });
  if (swJealous) swJealous.onchange = () => postNative({ type: 'updateConfig', patch: { jealousyEnabled: swJealous.checked } });
  if (swSysEnabled) swSysEnabled.onchange = () => {
    state.config.systemMonitorEnabled = !!swSysEnabled.checked;
    state.config.runtimeMode = core.deriveRuntimeMode(state.config);
    core.syncAllSwitches();
    syncDaemonStatus();
    postNative({ type: 'updateConfig', patch: { systemMonitorEnabled: swSysEnabled.checked } });
  };
  if (swSysPerf) swSysPerf.onchange = () => postNative({ type: 'updateConfig', patch: { monitorPerfEnabled: swSysPerf.checked } });
  if (swSysPower) swSysPower.onchange = () => postNative({ type: 'updateConfig', patch: { monitorPowerEnabled: swSysPower.checked } });
  if (swSysNetwork) swSysNetwork.onchange = () => postNative({ type: 'updateConfig', patch: { monitorNetworkEnabled: swSysNetwork.checked } });
  if (swSysWellness) swSysWellness.onchange = () => postNative({ type: 'updateConfig', patch: { monitorWellnessEnabled: swSysWellness.checked } });
  if (swSysScene) swSysScene.onchange = () => postNative({ type: 'updateConfig', patch: { monitorSceneEnabled: swSysScene.checked } });
  if (swSysSound) swSysSound.onchange = () => postNative({ type: 'updateConfig', patch: { monitorSoundEnabled: swSysSound.checked } });

  document.querySelectorAll('[data-sys-test]').forEach((btn) => {
    btn.addEventListener('click', () => {
      postNative({
        type: 'testSystemEvent',
        eventType: btn.getAttribute('data-sys-test'),
        detail: btn.getAttribute('data-sys-detail') || ''
      });
    });
  });

  const btnOpenSysCard = document.getElementById('btn-open-sys-card');
  if (btnOpenSysCard) {
    btnOpenSysCard.onclick = () => postNative({ type: 'showSystemMonitor' });
  }

  const btnTestJealous = document.getElementById('btn-test-jealous');
  if (btnTestJealous) btnTestJealous.onclick = () => postNative({ type: 'testJealous' });
  const btnTestApproval = document.getElementById('btn-test-approval');
  if (btnTestApproval) btnTestApproval.onclick = () => postNative({ type: 'testApproval' });
  const btnTestQuota = document.getElementById('btn-test-quota');
  if (btnTestQuota) btnTestQuota.onclick = () => postNative({ type: 'refreshQuota' });

  function renderSystemMetrics() {
    const m = state.metrics;
    if (!m) return;
    const sceneMap = {
      coding_focus: '专注写代码',
      coding: '写代码',
      music: '听音乐',
      video_chill: '看视频放松',
      video: '看视频',
      meeting: '开会中',
      browser: '浏览网页',
      chat: '聊天沟通',
      idle: '桌面空闲'
    };
    const scenePill = document.getElementById('sys-live-scene');
    const cpuEl = document.getElementById('sys-live-cpu');
    const thermEl = document.getElementById('sys-live-thermal');
    const powerEl = document.getElementById('sys-live-power');
    const netEl = document.getElementById('sys-live-net');
    if (scenePill) scenePill.textContent = `${sceneMap[m.activeScene] || '日常'}${m.activeAppName ? ' · ' + m.activeAppName : ''}`;
    if (cpuEl) {
      const swapTag = (Number(m.swapUsedMB) || 0) >= 512 ? ` · Swap ${(Number(m.swapUsedMB) / 1024).toFixed(1)}G` : '';
      cpuEl.textContent = `CPU ${m.cpuPercent}% · MEM ${m.memoryPercent}%${swapTag}`;
    }
    if (thermEl) thermEl.textContent = `${m.thermalLabel || '正常'} · ${m.displayCount || 1} 屏${m.headphonesConnected ? ' · 🎧耳机' : ''}`;
    if (powerEl) {
      powerEl.textContent = m.hasBattery
        ? `${m.isCharging ? '⚡充电' : (m.isPluggedIn ? '🔌接电' : '🔋电池')} ${m.batteryPercent}%`
        : '🔌 外接电源';
    }
    if (netEl) {
      const net = m.isOnline ? (m.networkType === 'wired' ? '有线在线' : 'Wi-Fi 在线') : '已离线';
      netEl.textContent = m.inMeeting ? `${net} · 🤫开会静音中` : (m.audioPlaying ? `${net} · 🎵音频播放` : net);
    }
  }


  function syncDaemonStatus() {
    const dot = document.getElementById('daemon-dot');
    const stText = document.getElementById('daemon-status');
    const meta = document.getElementById('daemon-meta');

    dot.classList.toggle('online', !!state.connected);
    stText.textContent = state.connected ? 'Daemon 已连接' : '离线预览模式';

    if (state.connected && state.health) {
      const mode = core.normalizeRuntimeMode(state.config.runtimeMode || state.health.runtimeMode);
      const modeLabels = {
        eco: '极省模式',
        minimal: '轻量伴侣',
        super: '全能语音',
        custom: '自定义'
      };
      const modeTag = modeLabels[mode] || '全能语音';
      const ls = state.health.lsConnected ? 'LS 已连' : '侧边栏未连';
      const tts = !state.config.ttsEnabled ? '已关闭' : (state.health.ttsStatus || 'sleeping');
      meta.textContent = `${modeTag} · ${ls} · 语音:${tts}`;
    } else {
      meta.textContent = '127.0.0.1:17388 未响应';
    }
    if (modules.general && modules.general.syncRuntimeModeUI) {
      modules.general.syncRuntimeModeUI();
    }
  }


  modules.system = {
    syncSwitches,
    renderSystemMetrics,
    syncDaemonStatus
  };
})();
