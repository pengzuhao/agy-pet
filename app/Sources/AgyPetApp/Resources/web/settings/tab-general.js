(function() {
  const core = window.__agySettings;
  const { state, postNative, escapeHtml, modules } = core;

  // Scale Controls
  const scaleSlider = document.getElementById('scale-slider');
  const scalePill = document.getElementById('scale-pill');
  const bubbleSlider = document.getElementById('bubble-scale-slider');
  const bubblePill = document.getElementById('bubble-scale-pill');
  const bubbleScaleHint = document.getElementById('bubble-scale-hint');

  function isBubbleScaleLinked() {
    return state.config.bubbleScaleLinked !== false;
  }

  function syncScaleUI() {
    const scaleVal = Number(state.config.scale) || 1.0;
    const linked = isBubbleScaleLinked();
    const bubbleVal = linked ? scaleVal : (Number(state.config.bubbleScale) || 1.0);

    const pct = Math.round(scaleVal * 100);
    const pt = Math.round(220 * scaleVal);
    scaleSlider.value = String(pct);
    scalePill.textContent = `${pct}% · ${pt}×${pt} pt`;

    document.querySelectorAll('#scale-presets .preset-btn').forEach((btn) => {
      const val = parseFloat(btn.getAttribute('data-scale'));
      btn.classList.toggle('active', Math.abs(scaleVal - val) < 0.04);
    });

    const bPct = Math.round(bubbleVal * 100);
    bubbleSlider.value = String(bPct);
    bubblePill.textContent = linked ? `🔗 ${bPct}%` : `${bPct}%`;
    document.querySelectorAll('#bubble-link-mode [data-bubble-link]').forEach((btn) => {
      const wantLinked = btn.getAttribute('data-bubble-link') === 'linked';
      btn.classList.toggle('active', wantLinked === linked);
    });
    if (bubbleScaleHint) {
      bubbleScaleHint.textContent = linked
        ? '当前与人物大小 1:1 等比例联动；直接拖动气泡滑块可随时切为任意调节。'
        : '当前为独立任意调节模式（60% – 200%）；点击「等比例」可立即对齐人物尺寸。';
    }
  }

  scaleSlider.addEventListener('input', () => {
    const val = Number(scaleSlider.value) / 100;
    state.config.scale = val;
    if (isBubbleScaleLinked()) {
      state.config.bubbleScale = val;
    }
    syncScaleUI();
    postNative({ type: 'previewScale', scale: val });
  });

  document.querySelectorAll('#scale-presets .preset-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const val = parseFloat(btn.getAttribute('data-scale'));
      state.config.scale = val;
      const patch = { scale: val };
      if (isBubbleScaleLinked()) {
        state.config.bubbleScale = val;
        patch.bubbleScale = val;
      }
      syncScaleUI();
      postNative({ type: 'updateConfig', patch });
    });
  });

  bubbleSlider.addEventListener('input', () => {
    const val = Number(bubbleSlider.value) / 100;
    state.config.bubbleScale = val;
    if (isBubbleScaleLinked()) {
      state.config.bubbleScaleLinked = false;
    }
    syncScaleUI();
    postNative({ type: 'previewBubbleScale', bubbleScale: val });
  });

  document.querySelectorAll('#bubble-link-mode [data-bubble-link]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const wantLinked = btn.getAttribute('data-bubble-link') === 'linked';
      state.config.bubbleScaleLinked = wantLinked;
      const patch = { bubbleScaleLinked: wantLinked };
      if (wantLinked) {
        const target = Number(state.config.scale) || 1.0;
        state.config.bubbleScale = target;
        patch.bubbleScale = target;
      }
      syncScaleUI();
      postNative({ type: 'updateConfig', patch });
    });
  });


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

  function syncRuntimeModeUI() {
    const mode = state.config.runtimeMode === 'minimal' ? 'minimal' : 'super';
    if (runtimeModePill) {
      runtimeModePill.textContent = mode === 'minimal' ? '🪶 极简模式 · 省资源' : '🚀 超级模式 · 全功能';
    }
    document.querySelectorAll('#runtime-mode-grid [data-runtime-mode]').forEach((card) => {
      card.classList.toggle('selected', card.getAttribute('data-runtime-mode') === mode);
    });
  }

  document.querySelectorAll('#runtime-mode-grid [data-runtime-mode]').forEach((card) => {
    card.addEventListener('click', () => {
      const mode = card.getAttribute('data-runtime-mode') || 'super';
      state.config.runtimeMode = mode;
      state.config.ttsEnabled = (mode !== 'minimal');
      syncRuntimeModeUI();
      core.syncAllSwitches();
      postNative({ type: 'updateConfig', patch: { runtimeMode: mode, ttsEnabled: mode !== 'minimal' } });
    });
  });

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

  // Brand Header & Hotkeys
  function renderBrandAndHotkeys() {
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
    `;
    listEl.innerHTML = hkHtml + gestureHtml;
  }


  modules.general = {
    syncScaleUI,
    syncRuntimeModeUI,
    syncAppPrefsUI,
    syncSwitches,
    syncShowcaseButtons,
    renderBrandAndHotkeys,
    renderVoiceRuntimeStatus
  };
})();
