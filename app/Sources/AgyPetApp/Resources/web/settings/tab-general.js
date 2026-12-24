(function() {
  const core = window.__agySettings;
  const { state, postNative, escapeHtml, modules } = core;

  // Scale Controls (with custom-ratio proportional lock & preset buttons)
  const scaleSlider = document.getElementById('scale-slider');
  const scalePill = document.getElementById('scale-pill');
  const bubbleSlider = document.getElementById('bubble-scale-slider');
  const bubblePill = document.getElementById('bubble-scale-pill');
  const bubbleScaleHint = document.getElementById('bubble-scale-hint');
  const btnBubbleRatioReset = document.getElementById('btn-bubble-ratio-reset');

  function clampScaleVal(v) {
    const n = Number(v);
    if (!Number.isFinite(n) || n <= 0) return 1.0;
    return Math.round(Math.min(2.0, Math.max(0.6, n)) * 100) / 100;
  }

  function clampRatioVal(r) {
    const n = Number(r);
    if (!Number.isFinite(n) || n <= 0) return 1.0;
    return Math.round(Math.min(3.35, Math.max(0.30, n)) * 1000) / 1000;
  }

  function isBubbleScaleLinked() {
    return state.config.bubbleScaleLinked !== false;
  }

  function getBubbleScaleRatio() {
    const raw = Number(state.config.bubbleScaleRatio);
    if (Number.isFinite(raw) && raw > 0) return clampRatioVal(raw);
    const sc = clampScaleVal(state.config.scale);
    const bs = clampScaleVal(state.config.bubbleScale);
    return clampRatioVal(bs / sc);
  }

  function syncScaleUI() {
    const scaleVal = clampScaleVal(state.config.scale);
    const linked = isBubbleScaleLinked();
    const ratio = getBubbleScaleRatio();
    const bubbleVal = clampScaleVal(state.config.bubbleScale);

    const pct = Math.round(scaleVal * 100);
    const pt = Math.round(220 * scaleVal);
    scaleSlider.value = String(pct);
    scalePill.textContent = `${pct}% · ${pt}×${pt} pt`;

    document.querySelectorAll('#scale-presets .preset-btn').forEach((btn) => {
      const val = parseFloat(btn.getAttribute('data-scale'));
      btn.classList.toggle('active', Math.abs(scaleVal - val) < 0.04);
    });

    const bPct = Math.round(bubbleVal * 100);
    const isCustomRatio = Math.abs(ratio - 1.0) >= 0.02;
    const isDivergedFrom1To1 = Math.abs(bubbleVal - scaleVal) >= 0.015 || isCustomRatio;
    bubbleSlider.value = String(bPct);
    bubblePill.textContent = linked
      ? (isCustomRatio ? `🔗 ${bPct}% (${ratio.toFixed(2)}×)` : `🔗 ${bPct}%`)
      : `${bPct}%`;

    document.querySelectorAll('#bubble-scale-presets .preset-btn').forEach((btn) => {
      const val = parseFloat(btn.getAttribute('data-bubble-scale'));
      btn.classList.toggle('active', Math.abs(bubbleVal - val) < 0.04);
    });

    document.querySelectorAll('#bubble-link-mode [data-bubble-link]').forEach((btn) => {
      const wantLinked = btn.getAttribute('data-bubble-link') === 'linked';
      btn.classList.toggle('active', wantLinked === linked);
    });

    if (btnBubbleRatioReset) {
      btnBubbleRatioReset.style.display = isDivergedFrom1To1 ? '' : 'none';
    }

    if (bubbleScaleHint) {
      if (linked) {
        bubbleScaleHint.textContent = isCustomRatio
          ? `已锁定自定义比例（气泡约为人物的 ${ratio.toFixed(2)}×）：缩放人物时将按此比例同步缩放气泡与任务汇报文字。`
          : '已锁定等比例（1:1）：缩放人物时气泡同步缩放；直接调整上方大小可自定义比例并保持联动。';
      } else {
        bubbleScaleHint.textContent = '独立调节中：人物大小与气泡/汇报文字互不影响；点击「等比例联动」将按当前大小锁定自定义比例。';
      }
    }
  }

  let scalePreviewRaf = 0;
  let pendingScalePreviewVal = null;
  let bubblePreviewRaf = 0;
  let pendingBubblePreviewVal = null;

  scaleSlider.addEventListener('input', () => {
    const val = clampScaleVal(Number(scaleSlider.value) / 100);
    state.config.scale = val;
    if (isBubbleScaleLinked()) {
      const ratio = getBubbleScaleRatio();
      state.config.bubbleScaleRatio = ratio;
      state.config.bubbleScale = clampScaleVal(val * ratio);
    }
    syncScaleUI();
    pendingScalePreviewVal = val;
    if (!scalePreviewRaf) {
      scalePreviewRaf = requestAnimationFrame(() => {
        scalePreviewRaf = 0;
        if (pendingScalePreviewVal !== null) {
          const v = pendingScalePreviewVal;
          pendingScalePreviewVal = null;
          postNative({ type: 'previewScale', scale: v });
        }
      });
    }
  });

  scaleSlider.addEventListener('change', () => {
    const val = clampScaleVal(Number(scaleSlider.value) / 100);
    state.config.scale = val;
    const patch = { scale: val };
    if (isBubbleScaleLinked()) {
      const ratio = getBubbleScaleRatio();
      const nextBubble = clampScaleVal(val * ratio);
      state.config.bubbleScaleRatio = ratio;
      state.config.bubbleScale = nextBubble;
      patch.bubbleScale = nextBubble;
      patch.bubbleScaleRatio = ratio;
    }
    syncScaleUI();
    postNative({ type: 'updateConfig', patch });
  });

  document.querySelectorAll('#scale-presets .preset-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const val = clampScaleVal(parseFloat(btn.getAttribute('data-scale')));
      state.config.scale = val;
      const patch = { scale: val };
      if (isBubbleScaleLinked()) {
        const ratio = getBubbleScaleRatio();
        const nextBubble = clampScaleVal(val * ratio);
        state.config.bubbleScaleRatio = ratio;
        state.config.bubbleScale = nextBubble;
        patch.bubbleScale = nextBubble;
        patch.bubbleScaleRatio = ratio;
      }
      syncScaleUI();
      postNative({ type: 'updateConfig', patch });
    });
  });

  bubbleSlider.addEventListener('input', () => {
    const val = clampScaleVal(Number(bubbleSlider.value) / 100);
    const ratio = clampRatioVal(val / clampScaleVal(state.config.scale));
    state.config.bubbleScale = val;
    state.config.bubbleScaleRatio = ratio;
    syncScaleUI();
    pendingBubblePreviewVal = val;
    if (!bubblePreviewRaf) {
      bubblePreviewRaf = requestAnimationFrame(() => {
        bubblePreviewRaf = 0;
        if (pendingBubblePreviewVal !== null) {
          const v = pendingBubblePreviewVal;
          pendingBubblePreviewVal = null;
          postNative({ type: 'previewBubbleScale', bubbleScale: v });
        }
      });
    }
  });

  bubbleSlider.addEventListener('change', () => {
    const val = clampScaleVal(Number(bubbleSlider.value) / 100);
    const ratio = clampRatioVal(val / clampScaleVal(state.config.scale));
    state.config.bubbleScale = val;
    state.config.bubbleScaleRatio = ratio;
    syncScaleUI();
    postNative({
      type: 'updateConfig',
      patch: { bubbleScale: val, bubbleScaleRatio: ratio }
    });
  });

  document.querySelectorAll('#bubble-scale-presets .preset-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const val = clampScaleVal(parseFloat(btn.getAttribute('data-bubble-scale')));
      const ratio = clampRatioVal(val / clampScaleVal(state.config.scale));
      state.config.bubbleScale = val;
      state.config.bubbleScaleRatio = ratio;
      syncScaleUI();
      postNative({
        type: 'updateConfig',
        patch: { bubbleScale: val, bubbleScaleRatio: ratio }
      });
    });
  });

  document.querySelectorAll('#bubble-link-mode [data-bubble-link]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const wantLinked = btn.getAttribute('data-bubble-link') === 'linked';
      state.config.bubbleScaleLinked = wantLinked;
      const patch = { bubbleScaleLinked: wantLinked };
      if (wantLinked) {
        // Capture current custom ratio without snapping bubble size back to 1:1.
        const ratio = clampRatioVal(clampScaleVal(state.config.bubbleScale) / clampScaleVal(state.config.scale));
        state.config.bubbleScaleRatio = ratio;
        patch.bubbleScaleRatio = ratio;
      }
      syncScaleUI();
      postNative({ type: 'updateConfig', patch });
    });
  });

  if (btnBubbleRatioReset) {
    btnBubbleRatioReset.addEventListener('click', () => {
      const target = clampScaleVal(state.config.scale);
      state.config.bubbleScale = target;
      state.config.bubbleScaleRatio = 1.0;
      state.config.bubbleScaleLinked = true;
      syncScaleUI();
      postNative({
        type: 'updateConfig',
        patch: { bubbleScale: target, bubbleScaleRatio: 1.0, bubbleScaleLinked: true }
      });
    });
  }


  // General Runtime Mode & Display Controls
  const swSceneBg = document.getElementById('sw-scene-bg');
  const swAutoLife = document.getElementById('sw-auto-life');
  const swPatrolEnabled = document.getElementById('sw-patrol-enabled');
  const selTaskReport = document.getElementById('sel-task-report');
  const selPreferredAgent = document.getElementById('sel-preferred-agent');
  const selTopPillMode = document.getElementById('sel-top-pill-mode');
  const selManualMood = document.getElementById('sel-manual-mood');
  const selBubblePosition = document.getElementById('sel-bubble-position');
  const selFxLevel = document.getElementById('sel-fx-level');
  const selMotionSpeed = document.getElementById('sel-motion-speed');
  const runtimeModePill = document.getElementById('runtime-mode-pill');
  const servicesSummaryPill = document.getElementById('services-summary-pill');
  const swSvcPetWindow = document.getElementById('sw-svc-pet-window');
  const swSvcTts = document.getElementById('sw-svc-tts');
  const swSvcStt = document.getElementById('sw-svc-stt');
  const swSvcCompanion = document.getElementById('sw-svc-companion');
  const swSvcSysmon = document.getElementById('sw-svc-sysmon');
  const svcStatusPet = document.getElementById('svc-status-pet');
  const svcStatusTts = document.getElementById('svc-status-tts');
  const svcStatusStt = document.getElementById('svc-status-stt');
  const svcStatusCompanion = document.getElementById('svc-status-companion');
  const svcStatusSysmon = document.getElementById('svc-status-sysmon');
  const swShowInDock = document.getElementById('sw-show-in-dock');
  const swLaunchAtLogin = document.getElementById('sw-launch-at-login');
  const btnRelaunchApp = document.getElementById('btn-relaunch-app');
  const btnQuitApp = document.getElementById('btn-quit-app');
  const headingAppLifecycle = document.getElementById('heading-app-lifecycle');
  const panelAppLifecycle = document.getElementById('panel-app-lifecycle');

  function syncAppPrefsUI() {
    if (core.isWindowsPlatform) {
      if (headingAppLifecycle) headingAppLifecycle.style.display = 'none';
      if (panelAppLifecycle) panelAppLifecycle.style.display = 'none';
      return;
    }
    const prefs = state.appPrefs || {};
    if (swShowInDock) swShowInDock.checked = prefs.showInDock !== false;
    if (swLaunchAtLogin) swLaunchAtLogin.checked = !!prefs.launchAtLogin;
  }

  if (swShowInDock) {
    swShowInDock.onchange = () => {
      state.appPrefs = Object.assign({}, state.appPrefs, { showInDock: swShowInDock.checked });
      postNative({ type: 'setShowInDock', visible: swShowInDock.checked });
    };
  }
  if (swLaunchAtLogin) {
    swLaunchAtLogin.onchange = () => {
      postNative({ type: 'toggleLaunchAtLogin', enabled: swLaunchAtLogin.checked });
    };
  }
  if (btnRelaunchApp) {
    btnRelaunchApp.onclick = () => postNative({ type: 'relaunchApp' });
  }
  if (btnQuitApp) {
    btnQuitApp.onclick = () => postNative({ type: 'quitApp' });
  }

  function setSvcChip(el, text, kind) {
    if (!el) return;
    el.textContent = text;
    el.className = `svc-status-chip ${kind || ''}`.trim();
  }

  function formatRuntimeStatusChip(enabled, rawStatus) {
    if (!enabled) return { text: '已关闭', kind: 'is-off' };
    const s = String(rawStatus || '').toLowerCase();
    if (s === 'ready' || s === 'running') return { text: '运行中', kind: 'is-active' };
    if (s === 'starting') return { text: '启动中', kind: 'is-sleep' };
    if (s === 'disabled') return { text: '已关闭', kind: 'is-off' };
    return { text: '休眠待命', kind: 'is-sleep' };
  }

  function syncRuntimeModeUI() {
    const mode = core.normalizeRuntimeMode(state.config.runtimeMode);
    if (runtimeModePill) {
      if (mode === 'eco') runtimeModePill.textContent = '🪫 极省模式 · 仅提醒';
      else if (mode === 'minimal') runtimeModePill.textContent = '🪶 轻量伴侣 · 零语音模型';
      else if (mode === 'custom') runtimeModePill.textContent = '🎛️ 自定义服务组合 (自定义)';
      else runtimeModePill.textContent = '🚀 全能语音 · 完整功能';
    }
    document.querySelectorAll('#runtime-mode-grid [data-runtime-mode]').forEach((card) => {
      card.classList.toggle('selected', card.getAttribute('data-runtime-mode') === mode);
    });

    const petOn = state.config.petWindowEnabled !== false;
    const ttsOn = !!state.config.ttsEnabled;
    const sttOn = state.config.sttEnabled !== false;
    const compOn = state.config.companionEnabled !== false;
    const sysOn = state.config.systemMonitorEnabled !== false;

    if (swSvcPetWindow) swSvcPetWindow.checked = petOn;
    if (swSvcTts) swSvcTts.checked = ttsOn;
    if (swSvcStt) swSvcStt.checked = sttOn;
    if (swSvcCompanion) swSvcCompanion.checked = compOn;
    if (swSvcSysmon) swSvcSysmon.checked = sysOn;

    const activeCount = [petOn, ttsOn, sttOn, compOn, sysOn].filter(Boolean).length;
    if (servicesSummaryPill) {
      servicesSummaryPill.textContent = `${activeCount} / 5 已开启`;
    }

    const h = state.health || {};
    setSvcChip(svcStatusPet, petOn ? '显示中' : '已关闭 · 0 GPU', petOn ? 'is-active' : 'is-off');
    const ttsChip = formatRuntimeStatusChip(ttsOn, h.ttsStatus);
    setSvcChip(svcStatusTts, ttsChip.text, ttsChip.kind);
    const sttChip = formatRuntimeStatusChip(sttOn, h.sttStatus);
    setSvcChip(svcStatusStt, sttChip.text, sttChip.kind);
    const compChip = formatRuntimeStatusChip(compOn, h.companionStatus);
    setSvcChip(svcStatusCompanion, compChip.text, compChip.kind);
    setSvcChip(svcStatusSysmon, sysOn ? '轮询中' : '已停止', sysOn ? 'is-active' : 'is-off');
  }

  document.querySelectorAll('#runtime-mode-grid [data-runtime-mode]').forEach((card) => {
    card.addEventListener('click', () => {
      const mode = core.normalizeRuntimeMode(card.getAttribute('data-runtime-mode') || 'super');
      core.applyRuntimeModePreset(mode, state.config);
      syncRuntimeModeUI();
      core.syncAllSwitches();
      if (modules.system && modules.system.syncDaemonStatus) modules.system.syncDaemonStatus();
      postNative({ type: 'updateConfig', patch: { runtimeMode: mode } });
    });
  });

  function bindServiceToggle(el, key) {
    if (!el) return;
    el.onchange = () => {
      const checked = !!el.checked;
      state.config[key] = checked;
      state.config.runtimeMode = core.deriveRuntimeMode(state.config);
      syncRuntimeModeUI();
      core.syncAllSwitches();
      if (modules.system && modules.system.syncDaemonStatus) modules.system.syncDaemonStatus();
      postNative({ type: 'updateConfig', patch: { [key]: checked } });
    };
  }
  bindServiceToggle(swSvcPetWindow, 'petWindowEnabled');
  bindServiceToggle(swSvcTts, 'ttsEnabled');
  bindServiceToggle(swSvcStt, 'sttEnabled');
  bindServiceToggle(swSvcCompanion, 'companionEnabled');
  bindServiceToggle(swSvcSysmon, 'systemMonitorEnabled');

  function syncSwitches() {
    syncRuntimeModeUI();
    syncAppPrefsUI();
    if (swSceneBg) swSceneBg.checked = !!state.config.sceneBackground;
    if (swAutoLife) swAutoLife.checked = state.config.autonomousLife !== false;
    if (swPatrolEnabled) swPatrolEnabled.checked = state.config.patrolEnabled !== false;
    if (selTaskReport) selTaskReport.value = state.config.taskReportMode || 'dispatched';
    if (selPreferredAgent) selPreferredAgent.value = state.config.preferredAgent || 'auto';
    if (selTopPillMode) selTopPillMode.value = state.config.topPillMode || 'abnormal';
    if (selManualMood) selManualMood.value = state.config.manualMood || '';
    if (selBubblePosition) selBubblePosition.value = state.config.bubblePosition || 'smart_vertical';
    if (selFxLevel) selFxLevel.value = state.config.fxLevel || 'minimal';
    if (selMotionSpeed) selMotionSpeed.value = state.config.motionSpeed || 'lively';
  }

  if (swSceneBg) swSceneBg.onchange = () => postNative({ type: 'updateConfig', patch: { sceneBackground: swSceneBg.checked } });
  if (swAutoLife) swAutoLife.onchange = () => postNative({ type: 'updateConfig', patch: { autonomousLife: swAutoLife.checked } });
  if (swPatrolEnabled) swPatrolEnabled.onchange = () => postNative({ type: 'updateConfig', patch: { patrolEnabled: swPatrolEnabled.checked } });
  if (selTaskReport) selTaskReport.onchange = () => postNative({ type: 'updateConfig', patch: { taskReportMode: selTaskReport.value } });
  if (selPreferredAgent) selPreferredAgent.onchange = () => {
    state.config.preferredAgent = selPreferredAgent.value;
    postNative({ type: 'updateConfig', patch: { preferredAgent: selPreferredAgent.value } });
  };
  if (selTopPillMode) selTopPillMode.onchange = () => {
    const mode = selTopPillMode.value;
    const patch = { topPillMode: mode };
    if (mode !== 'hidden' && state.config.manualMood === 'off') {
      patch.manualMood = '';
    }
    postNative({ type: 'updateConfig', patch });
  };
  if (selManualMood) selManualMood.onchange = () => {
    const mood = selManualMood.value;
    const patch = { manualMood: mood };
    if (mood === 'off') {
      patch.topPillMode = 'hidden';
    } else if (state.config.topPillMode === 'hidden') {
      patch.topPillMode = 'abnormal';
    }
    postNative({ type: 'updateConfig', patch });
  };
  if (selBubblePosition) selBubblePosition.onchange = () => {
    state.config.bubblePosition = selBubblePosition.value;
    postNative({ type: 'updateConfig', patch: { bubblePosition: selBubblePosition.value } });
  };
  if (selFxLevel) selFxLevel.onchange = () => {
    state.config.fxLevel = selFxLevel.value;
    postNative({ type: 'updateConfig', patch: { fxLevel: selFxLevel.value } });
  };
  if (selMotionSpeed) selMotionSpeed.onchange = () => {
    state.config.motionSpeed = selMotionSpeed.value;
    postNative({ type: 'updateConfig', patch: { motionSpeed: selMotionSpeed.value } });
    if (modules.packs && modules.packs.syncActiveInlinePreviewRate) {
      modules.packs.syncActiveInlinePreviewRate();
    }
  };

  // Showcase Buttons
  const btnTestShowcase = document.getElementById('btn-test-showcase');
  const btnPacksShowcase = document.getElementById('packs-showcase-btn');

  // Managed Voice Runtime Card
  const voiceRtBadge = document.getElementById('voice-rt-status-badge');
  const voiceRtBackendChip = document.getElementById('voice-rt-backend-chip');
  const voiceRtDiskChip = document.getElementById('voice-rt-disk-chip');
  const voiceRtDevChip = document.getElementById('voice-rt-dev-chip');
  const voiceRtProgressWrap = document.getElementById('voice-rt-progress-wrap');
  const voiceRtStepLabel = document.getElementById('voice-rt-step-label');
  const voiceRtPct = document.getElementById('voice-rt-pct');
  const voiceRtProgressFill = document.getElementById('voice-rt-progress-fill');
  const voiceRtProgressMsg = document.getElementById('voice-rt-progress-msg');
  const voiceRtErrorBox = document.getElementById('voice-rt-error-box');
  const voiceRtInstallControls = document.getElementById('voice-rt-install-controls');
  const voiceRtInstalledControls = document.getElementById('voice-rt-installed-controls');
  const voiceRtDevNote = document.getElementById('voice-rt-dev-note');
  const voiceRtConfirmBar = document.getElementById('voice-rt-confirm-bar');
  const voiceRtMirrorSel = document.getElementById('voice-rt-mirror');
  const voiceRtDownloadModelsChk = document.getElementById('voice-rt-download-models');
  const btnVoiceRtInstall = document.getElementById('btn-voice-rt-install');
  const btnVoiceRtUninstall = document.getElementById('btn-voice-rt-uninstall');
  const btnVoiceRtConfirmUninstall = document.getElementById('btn-voice-rt-confirm-uninstall');
  const btnVoiceRtCancelUninstall = document.getElementById('btn-voice-rt-cancel-uninstall');
  const btnVoiceRtRefresh = document.getElementById('btn-voice-rt-refresh');

  let voiceUninstallConfirmOpen = false;
  let voiceUninstallBusy = false;

  const VOICE_STEP_LABELS = {
    uv: '安装独立 uv 工具',
    python: '安装隔离 Python 3.12',
    venv: '同步隔离虚拟环境与依赖',
    models: '下载本地离线语音模型',
    verify: '校验本地语音运行时'
  };

  function renderVoiceRuntimeStatus(rawStatus) {
    if (!voiceRtBadge) return;
    const status = rawStatus || state.voiceRuntime;
    const defaultBackend = core.isWindowsPlatform ? 'onnx' : 'mlx';

    if (!status) {
      voiceRtBadge.textContent = '检测中…';
      voiceRtBadge.className = 'voice-rt-badge is-idle';
      if (voiceRtBackendChip) voiceRtBackendChip.textContent = `后端：${defaultBackend === 'mlx' ? 'Apple MLX' : 'ONNX'}`;
      if (voiceRtDiskChip) voiceRtDiskChip.textContent = '占用：-- MB';
      return;
    }

    const st = String(status.state || 'idle').toLowerCase();
    const installed = !!status.installed;
    const ready = !!status.ready;
    const usingDevVenv = !!status.usingDevVenv;
    const pct = Math.max(0, Math.min(100, Math.round(Number(status.progress) || 0)));
    const backendKey = String(status.platformBackend || defaultBackend).toLowerCase();
    const backendLabel = backendKey === 'mlx' ? 'Apple MLX' : 'ONNX';
    const diskMB = Math.max(0, Math.round(Number(status.diskUsageMB) || 0));

    if (st === 'installing') {
      voiceUninstallConfirmOpen = false;
      voiceUninstallBusy = false;
      voiceRtBadge.textContent = `安装中 ${pct}%`;
      voiceRtBadge.className = 'voice-rt-badge is-installing';
    } else if (st === 'ready' || (installed && ready && st !== 'error')) {
      voiceUninstallBusy = false;
      voiceRtBadge.textContent = '已就绪';
      voiceRtBadge.className = 'voice-rt-badge is-ready';
    } else if (st === 'error') {
      voiceUninstallBusy = false;
      voiceRtBadge.textContent = '安装失败';
      voiceRtBadge.className = 'voice-rt-badge is-error';
    } else {
      voiceUninstallConfirmOpen = false;
      voiceUninstallBusy = false;
      voiceRtBadge.textContent = '未安装';
      voiceRtBadge.className = 'voice-rt-badge is-idle';
    }

    if (voiceRtBackendChip) {
      voiceRtBackendChip.textContent = `后端：${backendLabel}`;
    }
    if (voiceRtDiskChip) {
      voiceRtDiskChip.textContent = `占用：${diskMB} MB`;
    }
    if (voiceRtDevChip) {
      voiceRtDevChip.style.display = usingDevVenv ? '' : 'none';
    }

    // Progress bar during installation
    const showProgress = st === 'installing';
    if (voiceRtProgressWrap) {
      voiceRtProgressWrap.style.display = showProgress ? '' : 'none';
    }
    if (showProgress) {
      const stepKey = String(status.step || '').toLowerCase();
      const stepText = VOICE_STEP_LABELS[stepKey] || (status.step ? `步骤：${status.step}` : '正在配置本地语音运行时');
      if (voiceRtStepLabel) voiceRtStepLabel.textContent = stepText;
      if (voiceRtPct) voiceRtPct.textContent = `${pct}%`;
      if (voiceRtProgressFill) voiceRtProgressFill.style.width = `${pct}%`;
      if (voiceRtProgressMsg) voiceRtProgressMsg.textContent = status.message || '请稍候，安装过程仅写入应用数据目录…';
    }

    // Error detail box
    const errText = (st === 'error' && status.error) ? String(status.error) : '';
    if (voiceRtErrorBox) {
      voiceRtErrorBox.style.display = errText ? '' : 'none';
      voiceRtErrorBox.textContent = errText ? `⚠️ ${errText}` : '';
    }

    // Action buttons visibility
    const showInstall = (!installed || st === 'error' || st === 'installing') && !usingDevVenv;
    const showUninstall = installed && !usingDevVenv && st !== 'installing';

    if (voiceRtInstallControls) {
      voiceRtInstallControls.style.display = showInstall ? '' : 'none';
    }
    if (voiceRtMirrorSel) voiceRtMirrorSel.disabled = (st === 'installing');
    if (voiceRtDownloadModelsChk) voiceRtDownloadModelsChk.disabled = (st === 'installing');
    if (btnVoiceRtInstall) {
      btnVoiceRtInstall.disabled = (st === 'installing');
      if (st === 'installing') {
        btnVoiceRtInstall.textContent = `安装中 ${pct}%…`;
      } else if (st === 'error') {
        btnVoiceRtInstall.textContent = '重试安装本地语音';
      } else {
        btnVoiceRtInstall.textContent = '一键安装本地语音';
      }
    }

    if (voiceRtInstalledControls) {
      voiceRtInstalledControls.style.display = showUninstall ? '' : 'none';
    }
    if (btnVoiceRtUninstall) {
      btnVoiceRtUninstall.disabled = voiceUninstallBusy;
    }
    if (voiceRtDevNote) {
      voiceRtDevNote.style.display = usingDevVenv ? '' : 'none';
    }
    if (voiceRtConfirmBar) {
      voiceRtConfirmBar.style.display = (showUninstall && voiceUninstallConfirmOpen) ? '' : 'none';
    }
    if (btnVoiceRtConfirmUninstall) {
      btnVoiceRtConfirmUninstall.disabled = voiceUninstallBusy;
      btnVoiceRtConfirmUninstall.textContent = voiceUninstallBusy ? '清理中…' : '确认清理';
    }
    if (btnVoiceRtRefresh) {
      btnVoiceRtRefresh.disabled = (st === 'installing');
    }
  }

  if (btnVoiceRtInstall) {
    btnVoiceRtInstall.addEventListener('click', () => {
      const mirror = voiceRtMirrorSel ? voiceRtMirrorSel.value : 'auto';
      const downloadModels = voiceRtDownloadModelsChk ? !!voiceRtDownloadModelsChk.checked : true;
      voiceUninstallConfirmOpen = false;
      core.applyVoiceRuntimeStatus(Object.assign({}, state.voiceRuntime || {}, {
        state: 'installing',
        step: 'uv',
        progress: Math.max(5, Number((state.voiceRuntime && state.voiceRuntime.progress) || 0)),
        message: '正在启动隔离 Python 3.12 环境安装…',
        error: ''
      }));
      core.startVoiceSetup({ downloadModels, mirror });
    });
  }

  if (btnVoiceRtUninstall) {
    btnVoiceRtUninstall.addEventListener('click', () => {
      voiceUninstallConfirmOpen = !voiceUninstallConfirmOpen;
      renderVoiceRuntimeStatus(state.voiceRuntime);
    });
  }

  if (btnVoiceRtCancelUninstall) {
    btnVoiceRtCancelUninstall.addEventListener('click', () => {
      voiceUninstallConfirmOpen = false;
      renderVoiceRuntimeStatus(state.voiceRuntime);
    });
  }

  if (btnVoiceRtConfirmUninstall) {
    btnVoiceRtConfirmUninstall.addEventListener('click', () => {
      voiceUninstallBusy = true;
      renderVoiceRuntimeStatus(state.voiceRuntime);
      core.uninstallVoiceRuntime({ removeModels: true });
    });
  }

  if (btnVoiceRtRefresh) {
    btnVoiceRtRefresh.addEventListener('click', () => {
      core.fetchVoiceRuntime();
    });
  }

  function syncShowcaseButtons() {
    const active = !!state.showcaseActive;
    const label = active ? '⏹️ 停止表情动作演示' : '🎭 轮播演示全部表情动作';
    const packLabel = active ? '⏹️ 停止表情演示' : '🎭 演示全部表情动作';
    if (btnTestShowcase) {
      btnTestShowcase.textContent = label;
      btnTestShowcase.classList.toggle('primary-btn', active);
      btnTestShowcase.classList.toggle('secondary-btn', !active);
    }
    if (btnPacksShowcase) {
      btnPacksShowcase.textContent = packLabel;
      btnPacksShowcase.classList.toggle('primary-btn', active);
      btnPacksShowcase.classList.toggle('secondary-btn', !active);
    }
  }

  if (btnTestShowcase) btnTestShowcase.onclick = () => postNative({ type: 'toggleShowcase' });
  if (btnPacksShowcase) btnPacksShowcase.onclick = () => postNative({ type: 'toggleShowcase' });

  // Brand Header & Hotkeys (split so config updates never rebuild shortcut DOM)
  function renderBrand() {
    const activePack = state.packs.find((p) => p.id === state.config.packId);
    const brandSub = document.getElementById('brand-sub');
    const brandOrb = document.getElementById('brand-orb');
    if (brandSub) {
      const name = activePack ? (activePack.selfName || activePack.name) : '桌面伴侣';
      brandSub.textContent = name;
    }
    if (brandOrb && activePack && activePack.emoji) {
      brandOrb.textContent = activePack.emoji;
    }
  }

  function renderHotkeys() {
    const listEl = document.getElementById('shortcut-list');
    if (!listEl) return;
    const hks = Array.isArray(state.hotkeys) && state.hotkeys.length > 0
      ? state.hotkeys
      : [
          { shortcut: '⌥ ⌃ Space', label: '开启/关闭连续聊天模式（免唤醒）', registered: true, message: '已生效' },
          { shortcut: '⌥ Space', label: '按住语音对话（自动判断）', registered: true, message: '已生效' },
          { shortcut: '⌥ ⇧ Space', label: '按住直发侧边栏任务', registered: true, message: '已生效' }
        ];
    const hkHtml = hks.map((hk) => {
      const ok = !!hk.registered;
      const badge = ok
        ? `<span class="kbd-status ok">✓ ${escapeHtml(hk.message || '已生效')}</span>`
        : `<span class="kbd-status err">⚠ ${escapeHtml(hk.message || '注册冲突')}</span>`;
      return `
        <div class="kbd-item">
          <div class="kbd-row"><span>${escapeHtml(hk.label)}</span><kbd>${escapeHtml(hk.shortcut)}</kbd></div>
          ${badge}
        </div>
      `;
    }).join('');
    const gestureHtml = `
      <div class="kbd-item"><div class="kbd-row"><span>悬停宠物无级缩放</span><kbd>⌘ + 滚轮</kbd></div></div>
      <div class="kbd-item"><div class="kbd-row"><span>拖到边缘按住 2 秒贴边</span><kbd>按住贴边</kbd></div></div>
      <div class="kbd-item"><div class="kbd-row"><span>贴边时上下拖调位置 · 向内拉出取消</span><kbd>沿边滑轨</kbd></div></div>
    `;
    listEl.innerHTML = hkHtml + gestureHtml;
  }

  function renderBrandAndHotkeys() {
    renderBrand();
    renderHotkeys();
  }


  modules.general = {
    syncScaleUI,
    syncRuntimeModeUI,
    syncAppPrefsUI,
    syncSwitches,
    syncShowcaseButtons,
    renderBrand,
    renderHotkeys,
    renderBrandAndHotkeys,
    renderVoiceRuntimeStatus
  };
})();
