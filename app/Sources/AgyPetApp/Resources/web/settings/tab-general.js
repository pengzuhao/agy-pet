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
    syncSwitches,
    syncShowcaseButtons,
    renderBrandAndHotkeys
  };
})();
