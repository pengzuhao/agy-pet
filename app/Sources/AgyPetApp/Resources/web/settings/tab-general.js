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
  const rowCompanionModel = document.getElementById('row-companion-model');
  const selCompanionModel = document.getElementById('sel-companion-model');
  const companionModelHint = document.getElementById('companion-model-hint');
  const btnRefreshCompanionModels = document.getElementById('btn-refresh-companion-models');
  const sectionCompanionMemory = document.getElementById('section-companion-memory');
  const companionMemoryVaultBadge = document.getElementById('companion-memory-vault-badge');
  const companionKnowledgeSub = document.getElementById('companion-knowledge-sub');
  const companionIdeContextSub = document.getElementById('companion-ide-context-sub');
  const swCompanionKnowledgeRead = document.getElementById('sw-companion-knowledge-read');
  const swCompanionIdeContext = document.getElementById('sw-companion-ide-context');
  const swCompanionProfile = document.getElementById('sw-companion-profile');
  const companionMemorySummaryTitle = document.getElementById('companion-memory-summary-title');
  const companionMemoryNoteList = document.getElementById('companion-memory-note-list');
  const inputCompanionNote = document.getElementById('input-companion-note');
  const btnAddCompanionNote = document.getElementById('btn-add-companion-note');
  const companionMemoryFeedback = document.getElementById('companion-memory-feedback');
  const btnClearCompanionProfile = document.getElementById('btn-clear-companion-profile');
  const btnClearCompanionRecent = document.getElementById('btn-clear-companion-recent');
  const btnRefreshCompanionMemory = document.getElementById('btn-refresh-companion-memory');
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
    renderCompanionModels();
    renderCompanionMemory();
    if (typeof renderVoiceRuntimeStatus === 'function' && state.voiceRuntime) {
      renderVoiceRuntimeStatus(state.voiceRuntime);
    }
  }

  let lastCompanionModelOptionsSig = '';

  function renderCompanionModels() {
    if (!selCompanionModel) return;
    const currentModel = String(state.config.companionModel || '').trim();
    const rawList = Array.isArray(state.companionModels) && state.companionModels.length > 0
      ? state.companionModels
      : (core.DEFAULT_COMPANION_MODELS || []);

    const options = [];
    const seen = new Set();
    let hasAuto = false;
    for (let i = 0; i < rawList.length; i++) {
      const item = rawList[i];
      if (!item || typeof item !== 'object') continue;
      const id = String(item.id != null ? item.id : '').trim();
      if (seen.has(id)) continue;
      seen.add(id);
      if (id === '') hasAuto = true;
      const label = String(item.label || '').trim() || (id || '自动最快（推荐）');
      options.push({ id, label });
    }
    if (!hasAuto) {
      options.unshift({ id: '', label: '自动最快（推荐 · Gemini Helium Low）' });
      seen.add('');
    }
    if (currentModel && !seen.has(currentModel)) {
      options.push({ id: currentModel, label: `${currentModel}（当前已保存）` });
    }

    const sig = options.map((o) => `${o.id}|${o.label}`).join(';;');
    if (sig !== lastCompanionModelOptionsSig) {
      lastCompanionModelOptionsSig = sig;
      selCompanionModel.innerHTML = options.map((o) => (
        `<option value="${escapeHtml(o.id)}">${escapeHtml(o.label)}</option>`
      )).join('');
    }
    selCompanionModel.value = currentModel;

    const loading = !!state.companionModelsLoading;
    if (btnRefreshCompanionModels) {
      btnRefreshCompanionModels.disabled = loading;
      btnRefreshCompanionModels.textContent = loading ? '刷新中…' : '刷新';
    }

    const companionOn = state.config.companionEnabled !== false;
    if (rowCompanionModel) {
      rowCompanionModel.classList.toggle('is-muted', !companionOn);
    }

    if (companionModelHint) {
      const effective = currentModel
        || String(state.companionEffectiveModel || state.companionAutoEffectiveModel || 'gemini-helium-low').trim()
        || 'gemini-helium-low';
      companionModelHint.classList.remove('is-error', 'is-ok');
      if (loading) {
        companionModelHint.textContent = '正在刷新可用模型列表…';
      } else if (state.companionModelsError) {
        companionModelHint.textContent = `${state.companionModelsError} · 当前生效：${effective}`;
        companionModelHint.classList.add('is-error');
      } else if (!companionOn) {
        companionModelHint.textContent = `AI 伴侣引擎已关闭 · 开启后将使用：${effective}`;
      } else if (state.companionModelsMessage) {
        companionModelHint.textContent = `${state.companionModelsMessage} · 当前生效：${effective}`;
        companionModelHint.classList.add('is-ok');
      } else if (!currentModel) {
        companionModelHint.textContent = `当前生效：${effective}（自动最快）`;
      } else {
        companionModelHint.textContent = `当前生效：${effective}`;
      }
    }
  }

  if (selCompanionModel) {
    selCompanionModel.onchange = () => {
      const selectedId = String(selCompanionModel.value || '').trim();
      state.config.companionModel = selectedId;
      state.companionModelsError = '';
      state.companionModelsMessage = '';
      state.companionEffectiveModel = selectedId
        || String(state.companionAutoEffectiveModel || 'gemini-helium-low').trim()
        || 'gemini-helium-low';
      renderCompanionModels();
      core.saveConfigPatch({ companionModel: selectedId });
    };
  }

  if (btnRefreshCompanionModels) {
    btnRefreshCompanionModels.onclick = () => {
      core.refreshCompanionModels();
    };
  }

  let lastCompanionNotesSig = '';

  function renderCompanionMemory() {
    const companionOn = state.config.companionEnabled !== false;
    if (sectionCompanionMemory) {
      sectionCompanionMemory.classList.toggle('is-muted', !companionOn);
    }
    if (swCompanionKnowledgeRead) {
      swCompanionKnowledgeRead.checked = state.config.companionKnowledgeReadEnabled !== false;
    }
    if (swCompanionIdeContext) {
      swCompanionIdeContext.checked = state.config.companionIdeContextEnabled !== false;
    }
    if (swCompanionProfile) {
      swCompanionProfile.checked = state.config.companionProfileEnabled !== false;
    }

    const mem = state.companionMemory;
    const loading = !!state.companionMemoryLoading;
    const notes = (mem && Array.isArray(mem.profileNotes)) ? mem.profileNotes : [];
    const recentCount = mem ? Math.max(0, Number(mem.recentTurnsCount) || 0) : 0;

    if (companionKnowledgeSub) {
      if (!mem) {
        companionKnowledgeSub.textContent = '仅在工作/技术提问时只读参考（绝不写入）';
      } else if (mem.knowledgeVaultAvailable) {
        const count = Math.max(0, Number(mem.knowledgeActiveCount) || 0);
        companionKnowledgeSub.textContent = `仅在工作/技术提问时只读参考 · 已发现 ${count} 条（绝不写入）`;
      } else {
        companionKnowledgeSub.textContent = '未检测到本地知识库（自动跳过）';
      }
    }

    if (companionMemoryVaultBadge) {
      companionMemoryVaultBadge.classList.remove('is-active', 'is-idle');
      if (loading && !mem) {
        companionMemoryVaultBadge.textContent = '检测中…';
        companionMemoryVaultBadge.classList.add('is-idle');
      } else if (mem && mem.knowledgeVaultAvailable) {
        const count = Math.max(0, Number(mem.knowledgeActiveCount) || 0);
        companionMemoryVaultBadge.textContent = `知识库只读 · ${count} 条`;
        companionMemoryVaultBadge.classList.add('is-active');
      } else if (mem) {
        companionMemoryVaultBadge.textContent = '无本地知识库';
        companionMemoryVaultBadge.classList.add('is-idle');
      } else {
        companionMemoryVaultBadge.textContent = '按需读取';
        companionMemoryVaultBadge.classList.add('is-idle');
      }
    }

    if (companionIdeContextSub) {
      const ws = (mem && mem.lastIdeContextWorkspace) ? String(mem.lastIdeContextWorkspace).trim() : '';
      companionIdeContextSub.textContent = ws
        ? `聊天时顺手了解你当前 IDE 正在聊什么（最近：${ws}）`
        : '聊天时顺手了解你当前 IDE 正在聊什么';
    }

    if (companionMemorySummaryTitle) {
      companionMemorySummaryTitle.textContent = `查看与管理宠物小本本 (${notes.length} 条)`;
    }

    if (companionMemoryNoteList) {
      const sig = notes.map((n) => `${n.id}|${n.text}`).join(';;');
      if (sig !== lastCompanionNotesSig) {
        lastCompanionNotesSig = sig;
        if (notes.length === 0) {
          companionMemoryNoteList.innerHTML = '<div class="companion-memory-empty">小本本还是空的，聊天时说「以后叫我…」「记住我喜欢…」会自动记下，也可在下方手动添加。</div>';
        } else {
          companionMemoryNoteList.innerHTML = notes.map((n) => (
            `<div class="companion-memory-note-item">` +
              `<span class="companion-memory-note-text">${escapeHtml(n.text)}</span>` +
              `<button type="button" class="companion-note-del" data-note-id="${escapeHtml(n.id)}" title="删除这条记录" aria-label="删除">×</button>` +
            `</div>`
          )).join('');
        }
      }
    }

    if (btnAddCompanionNote) {
      btnAddCompanionNote.disabled = loading;
    }
    if (btnClearCompanionProfile) {
      btnClearCompanionProfile.disabled = loading || notes.length === 0;
    }
    if (btnClearCompanionRecent) {
      btnClearCompanionRecent.textContent = `清空近聊记录 (${recentCount} 轮)`;
      btnClearCompanionRecent.disabled = loading || recentCount === 0;
    }
    if (btnRefreshCompanionMemory) {
      btnRefreshCompanionMemory.disabled = loading;
      btnRefreshCompanionMemory.textContent = loading ? '刷新中…' : '刷新';
    }
    if (companionMemoryFeedback) {
      companionMemoryFeedback.classList.remove('is-ok', 'is-error');
      if (state.companionMemoryError) {
        companionMemoryFeedback.textContent = state.companionMemoryError;
        companionMemoryFeedback.classList.add('is-error');
        companionMemoryFeedback.style.display = '';
      } else if (state.companionMemoryMessage) {
        companionMemoryFeedback.textContent = state.companionMemoryMessage;
        companionMemoryFeedback.classList.add('is-ok');
        companionMemoryFeedback.style.display = '';
      } else {
        companionMemoryFeedback.textContent = '';
        companionMemoryFeedback.style.display = 'none';
      }
    }
  }

  function bindCompanionMemorySwitch(el, key) {
    if (!el) return;
    el.onchange = () => {
      const checked = !!el.checked;
      state.config[key] = checked;
      core.saveConfigPatch({ [key]: checked });
    };
  }
  bindCompanionMemorySwitch(swCompanionKnowledgeRead, 'companionKnowledgeReadEnabled');
  bindCompanionMemorySwitch(swCompanionIdeContext, 'companionIdeContextEnabled');
  bindCompanionMemorySwitch(swCompanionProfile, 'companionProfileEnabled');

  function submitCompanionNote() {
    if (!inputCompanionNote) return;
    const raw = String(inputCompanionNote.value || '').trim();
    if (!raw) return;
    const clipped = Array.from(raw).slice(0, 80).join('');
    inputCompanionNote.value = '';
    core.addCompanionProfileNote(clipped);
  }

  if (btnAddCompanionNote) {
    btnAddCompanionNote.onclick = submitCompanionNote;
  }
  if (inputCompanionNote) {
    inputCompanionNote.addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter' && !ev.isComposing) {
        ev.preventDefault();
        submitCompanionNote();
      }
    });
  }
  if (companionMemoryNoteList) {
    companionMemoryNoteList.addEventListener('click', (ev) => {
      const btn = ev.target && ev.target.closest ? ev.target.closest('.companion-note-del') : null;
      if (!btn) return;
      const id = String(btn.getAttribute('data-note-id') || '').trim();
      if (id) {
        core.deleteCompanionProfileNote(id);
      }
    });
  }
  if (btnClearCompanionProfile) {
    btnClearCompanionProfile.onclick = () => core.clearCompanionMemory('profile');
  }
  if (btnClearCompanionRecent) {
    btnClearCompanionRecent.onclick = () => core.clearCompanionMemory('recent');
  }
  if (btnRefreshCompanionMemory) {
    btnRefreshCompanionMemory.onclick = () => core.refreshCompanionMemory();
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
      if ((key === 'ttsEnabled' || key === 'sttEnabled') && !state.config.ttsEnabled && !state.config.sttEnabled) {
        setTimeout(() => core.fetchVoiceRuntime(), 450);
      }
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

  // Managed Voice Runtime Card (Scheme B: Process-first controls + collapsible danger drawer)
  const voiceRtBadge = document.getElementById('voice-rt-status-badge');
  const voiceRtTitle = document.getElementById('voice-rt-title');
  const voiceRtProcDot = document.getElementById('voice-rt-proc-dot');
  const voiceRtProcText = document.getElementById('voice-rt-proc-text');
  const voiceRtDiskChip = document.getElementById('voice-rt-disk-chip');
  const voiceRtDevChip = document.getElementById('voice-rt-dev-chip');
  const voiceRtProgressWrap = document.getElementById('voice-rt-progress-wrap');
  const voiceRtStepLabel = document.getElementById('voice-rt-step-label');
  const voiceRtPct = document.getElementById('voice-rt-pct');
  const voiceRtProgressFill = document.getElementById('voice-rt-progress-fill');
  const voiceRtProgressMsg = document.getElementById('voice-rt-progress-msg');
  const voiceRtErrorBox = document.getElementById('voice-rt-error-box');
  const voiceRtFeedbackBox = document.getElementById('voice-rt-feedback-box');
  const voiceRtInstallControls = document.getElementById('voice-rt-install-controls');
  const voiceRtInstalledControls = document.getElementById('voice-rt-installed-controls');
  const voiceRtDangerSection = document.getElementById('voice-rt-danger-section');
  const btnVoiceRtFold = document.getElementById('btn-voice-rt-fold');
  const voiceRtFoldLabel = document.getElementById('voice-rt-fold-label');
  const voiceRtFoldArrow = document.getElementById('voice-rt-fold-arrow');
  const voiceRtFoldBody = document.getElementById('voice-rt-fold-body');
  const voiceRtCleanModelsSub = document.getElementById('voice-rt-clean-models-sub');
  const btnVoiceRtCleanModels = document.getElementById('btn-voice-rt-clean-models');
  const voiceRtDevNote = document.getElementById('voice-rt-dev-note');
  const voiceRtConfirmBar = document.getElementById('voice-rt-confirm-bar');
  const voiceRtConfirmText = document.getElementById('voice-rt-confirm-text');
  const voiceRtMirrorSel = document.getElementById('voice-rt-mirror');
  const voiceRtDownloadModelsChk = document.getElementById('voice-rt-download-models');
  const btnVoiceRtInstall = document.getElementById('btn-voice-rt-install');
  const btnVoiceRtStopProc = document.getElementById('btn-voice-rt-stop-proc');
  const btnVoiceRtToggleVoice = document.getElementById('btn-voice-rt-toggle-voice');
  const btnVoiceRtWarmup = document.getElementById('btn-voice-rt-warmup');
  const btnVoiceRtUninstall = document.getElementById('btn-voice-rt-uninstall');
  const btnVoiceRtConfirmUninstall = document.getElementById('btn-voice-rt-confirm-uninstall');
  const btnVoiceRtCancelUninstall = document.getElementById('btn-voice-rt-cancel-uninstall');
  const btnVoiceRtRefresh = document.getElementById('btn-voice-rt-refresh');

  let voiceFoldOpen = false;
  let voiceConfirmMode = ''; // '' | 'models' | 'all'
  let voiceUninstallBusy = false;
  let voiceStopBusy = false;
  let voiceWarmupBusy = false;
  let pendingVoiceAction = ''; // '' | 'stop' | 'clean_models' | 'uninstall_all'
  let voiceFeedbackTimer = null;

  const VOICE_STEP_LABELS = {
    uv: '安装独立 uv 工具',
    python: '安装隔离 Python 3.12',
    venv: '同步隔离虚拟环境与依赖',
    models: '下载本地离线语音模型',
    verify: '校验本地语音运行时'
  };

  function formatStorageMB(mb) {
    const val = Math.max(0, Number(mb) || 0);
    if (val >= 1024) return `${(val / 1024).toFixed(2)} GB`;
    return `${Math.round(val)} MB`;
  }

  function showVoiceFeedback(msg) {
    if (!voiceRtFeedbackBox) return;
    clearTimeout(voiceFeedbackTimer);
    if (!msg) {
      voiceRtFeedbackBox.style.display = 'none';
      voiceRtFeedbackBox.textContent = '';
      return;
    }
    voiceRtFeedbackBox.textContent = msg;
    voiceRtFeedbackBox.style.display = '';
    voiceFeedbackTimer = setTimeout(() => {
      if (voiceRtFeedbackBox) {
        voiceRtFeedbackBox.style.display = 'none';
        voiceRtFeedbackBox.textContent = '';
      }
    }, 4500);
  }

  function isVoiceSwitchEnabled() {
    return !!state.config.ttsEnabled || state.config.sttEnabled !== false;
  }

  function resolveVoiceProcessState(status) {
    const raw = String((status && status.processStatus) || '').toLowerCase();
    if (raw === 'running' || raw === 'ready') return 'running';
    if (raw === 'starting') return 'starting';
    if (raw === 'sleeping') return 'sleeping';
    const h = state.health || {};
    const hs = String(h.ttsStatus || h.sttStatus || '').toLowerCase();
    if (hs === 'ready' || hs === 'running') return 'running';
    if (hs === 'starting') return 'starting';
    return 'sleeping';
  }

  function renderVoiceRuntimeStatus(rawStatus) {
    if (!voiceRtBadge) return;
    const status = rawStatus || state.voiceRuntime;
    const defaultBackend = core.isWindowsPlatform ? 'onnx' : 'mlx';

    if (!status) {
      voiceRtBadge.textContent = '检测中…';
      voiceRtBadge.className = 'voice-rt-badge is-idle';
      if (voiceRtProcText) voiceRtProcText.textContent = '内存进程：检测中…';
      if (voiceRtDiskChip) voiceRtDiskChip.textContent = '磁盘环境：检测中…';
      return;
    }

    const st = String(status.state || 'idle').toLowerCase();
    const installed = !!status.installed;
    const usingDevVenv = !!status.usingDevVenv;
    const pct = Math.max(0, Math.min(100, Math.round(Number(status.progress) || 0)));
    const backendKey = String(status.platformBackend || defaultBackend).toLowerCase();
    const backendLabel = backendKey === 'mlx' ? 'Apple MLX' : 'ONNX';
    const diskMB = Math.max(0, Math.round(Number(status.diskUsageMB) || 0));
    const modelsMB = Math.max(0, Math.round(Number(status.modelsDiskUsageMB) || 0));
    const procState = resolveVoiceProcessState(status);
    const procRunning = procState === 'running';
    const procStarting = procState === 'starting';
    const procPID = Math.max(0, Math.round(Number(status.processPid) || 0));
    const procMemMB = Math.max(0, Math.round(Number(status.processMemMB) || 0));
    const procRssMB = Math.max(0, Number(status.processRssMb) || 0);
    const metalActiveMB = Math.max(0, Number(status.metalActiveMb) || 0);
    const metalPeakMB = Math.max(0, Number(status.metalPeakMb) || 0);
    const metalCacheMB = Math.max(0, Number(status.metalCacheMb) || 0);
    const voiceOn = isVoiceSwitchEnabled();

    if (voiceRtTitle) {
      voiceRtTitle.textContent = `离线语音运行时（${backendLabel} · Python 3.12）`;
    }

    if (st === 'installing') {
      voiceConfirmMode = '';
      voiceUninstallBusy = false;
      voiceStopBusy = false;
      voiceWarmupBusy = false;
      voiceRtBadge.textContent = `安装中 ${pct}%`;
      voiceRtBadge.className = 'voice-rt-badge is-installing';
    } else if (st === 'error') {
      voiceUninstallBusy = false;
      voiceStopBusy = false;
      voiceWarmupBusy = false;
      pendingVoiceAction = '';
      showVoiceFeedback('');
      voiceRtBadge.textContent = '操作失败';
      voiceRtBadge.className = 'voice-rt-badge is-error';
    } else if (installed) {
      voiceUninstallBusy = false;
      if (!procRunning && !procStarting) {
        if (pendingVoiceAction === 'stop') {
          pendingVoiceAction = '';
          showVoiceFeedback('已停止语音进程并释放内存，本地模型已保留。');
        }
        voiceStopBusy = false;
      }
      if (pendingVoiceAction === 'clean_models') {
        pendingVoiceAction = '';
        showVoiceFeedback('已清理本地语音模型缓存，托管 Python 环境已保留。');
      }
      if (procRunning) voiceWarmupBusy = false;
      if (procRunning) {
        voiceRtBadge.textContent = '进程运行中';
        voiceRtBadge.className = 'voice-rt-badge is-ready';
      } else if (procStarting) {
        voiceRtBadge.textContent = '进程启动中';
        voiceRtBadge.className = 'voice-rt-badge is-installing';
      } else {
        voiceRtBadge.textContent = '进程已停止';
        voiceRtBadge.className = 'voice-rt-badge is-idle';
      }
    } else {
      voiceFoldOpen = false;
      voiceConfirmMode = '';
      voiceUninstallBusy = false;
      voiceStopBusy = false;
      voiceWarmupBusy = false;
      if (pendingVoiceAction === 'uninstall_all') {
        pendingVoiceAction = '';
        showVoiceFeedback('已彻底卸载本地语音运行时与模型，并切换为轻量模式。');
      }
      voiceRtBadge.textContent = '未安装';
      voiceRtBadge.className = 'voice-rt-badge is-idle';
    }

    if (voiceRtProcDot) {
      voiceRtProcDot.className = 'voice-rt-dot' + (procRunning ? ' is-running' : (procStarting ? ' is-starting' : ''));
    }
    if (voiceRtProcText) {
      if (!installed) {
        voiceRtProcText.textContent = '内存进程：未运行 · 0 MB';
        voiceRtProcText.title = '';
      } else if (procRunning) {
        const pidPart = procPID > 0 ? ` (PID ${procPID})` : '';
        const hasMetal = metalActiveMB > 0 || metalPeakMB > 0;
        if (hasMetal) {
          const metalPart = (metalPeakMB > 0 && Math.round(metalPeakMB) > Math.round(metalActiveMB))
            ? `Metal 显存 ${formatStorageMB(metalActiveMB)}（峰值 ${formatStorageMB(metalPeakMB)}）`
            : (metalActiveMB > 0
              ? `Metal 显存 ${formatStorageMB(metalActiveMB)}`
              : `Metal 显存 0 MB（峰值 ${formatStorageMB(metalPeakMB)}）`);
          const rssPart = procRssMB > 0 ? `RSS ${formatStorageMB(procRssMB)}` : '';
          const detailParts = [metalPart, rssPart].filter(Boolean).join(' · ');
          voiceRtProcText.textContent = `内存进程：运行中 · ${detailParts}${pidPart}`;
          const tipParts = [
            `Metal 活跃显存: ${formatStorageMB(metalActiveMB)}`,
            `Metal 峰值显存: ${formatStorageMB(metalPeakMB)}`,
            procRssMB > 0 ? `进程 RSS: ${formatStorageMB(procRssMB)}` : '',
            metalCacheMB > 0 ? `Metal 缓存池: ${formatStorageMB(metalCacheMB)}` : ''
          ].filter(Boolean);
          voiceRtProcText.title = tipParts.join(' | ');
        } else if (procRssMB > 0) {
          voiceRtProcText.textContent = `内存进程：运行中 · RSS ${formatStorageMB(procRssMB)}${pidPart}`;
          voiceRtProcText.title = `进程 RSS: ${formatStorageMB(procRssMB)}`;
        } else {
          const memPart = procMemMB > 0 ? ` · ${formatStorageMB(procMemMB)}` : '';
          voiceRtProcText.textContent = `内存进程：运行中${memPart}${pidPart}`;
          voiceRtProcText.title = '';
        }
      } else if (procStarting) {
        voiceRtProcText.textContent = '内存进程：启动中…';
        voiceRtProcText.title = '';
      } else {
        voiceRtProcText.textContent = '内存进程：未运行 · 0 MB';
        voiceRtProcText.title = '';
      }
    }

    if (voiceRtDiskChip) {
      if (!installed) {
        voiceRtDiskChip.textContent = '磁盘环境：未安装';
      } else if (usingDevVenv) {
        voiceRtDiskChip.textContent = diskMB > 0 ? `磁盘环境：开发模式 · ${formatStorageMB(diskMB)}` : '磁盘环境：开发模式 (.venv)';
      } else {
        voiceRtDiskChip.textContent = `磁盘环境：已安装 · ${formatStorageMB(diskMB)}`;
      }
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

    // Action buttons visibility:
    // - Install bar when not installed (or installing)
    // - Installed runtime controls whenever installed (both managed and dev mode!)
    const showInstall = (!installed || st === 'installing') && !usingDevVenv;
    const showInstalledControls = installed && st !== 'installing';
    const showDangerSection = installed && !usingDevVenv && st !== 'installing';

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
      voiceRtInstalledControls.style.display = showInstalledControls ? '' : 'none';
    }
    if (btnVoiceRtStopProc) {
      const canStop = (procRunning || procStarting) && !voiceStopBusy && !voiceUninstallBusy;
      btnVoiceRtStopProc.disabled = !canStop;
      btnVoiceRtStopProc.classList.toggle('voice-rt-stop-active', procRunning || procStarting);
      if (voiceStopBusy) {
        btnVoiceRtStopProc.textContent = '正在停止进程…';
      } else if (procRunning) {
        const releaseMB = Math.max(procMemMB, Math.round(metalActiveMB), Math.round(procRssMB));
        if (metalActiveMB > 0) {
          btnVoiceRtStopProc.textContent = `立即停止进程（释放 ${formatStorageMB(metalActiveMB)} 显存）`;
        } else if (releaseMB > 0) {
          btnVoiceRtStopProc.textContent = `立即停止进程（释放 ${formatStorageMB(releaseMB)}）`;
        } else {
          btnVoiceRtStopProc.textContent = '立即停止进程';
        }
      } else if (procStarting) {
        btnVoiceRtStopProc.textContent = '取消并停止进程';
      } else {
        btnVoiceRtStopProc.textContent = '进程已停止（0 内存）';
      }
    }
    if (btnVoiceRtToggleVoice) {
      btnVoiceRtToggleVoice.disabled = voiceUninstallBusy;
      if (voiceOn) {
        btnVoiceRtToggleVoice.textContent = '停用语音（保留模型）';
        btnVoiceRtToggleVoice.classList.remove('primary-btn');
        btnVoiceRtToggleVoice.classList.add('secondary-btn');
      } else {
        btnVoiceRtToggleVoice.textContent = '恢复启用语音';
        btnVoiceRtToggleVoice.classList.remove('secondary-btn');
        btnVoiceRtToggleVoice.classList.add('primary-btn');
      }
    }
    if (btnVoiceRtWarmup) {
      const showWarmup = showInstalledControls && !procRunning && !procStarting && voiceOn;
      btnVoiceRtWarmup.style.display = showWarmup ? '' : 'none';
      btnVoiceRtWarmup.disabled = voiceWarmupBusy || voiceUninstallBusy;
      btnVoiceRtWarmup.textContent = voiceWarmupBusy ? '预热中…' : '手动预热';
    }

    // Collapsible danger drawer
    if (voiceRtDangerSection) {
      voiceRtDangerSection.style.display = showDangerSection ? '' : 'none';
    }
    if (btnVoiceRtFold) {
      btnVoiceRtFold.setAttribute('aria-expanded', voiceFoldOpen ? 'true' : 'false');
    }
    if (voiceRtFoldLabel) {
      voiceRtFoldLabel.textContent = `以后不用了？磁盘清理与卸载选项（当前占用 ${formatStorageMB(diskMB)}）`;
    }
    if (voiceRtFoldArrow) {
      voiceRtFoldArrow.textContent = voiceFoldOpen ? '收起 ▴' : '展开 ▾';
    }
    if (voiceRtFoldBody) {
      voiceRtFoldBody.style.display = (showDangerSection && voiceFoldOpen) ? '' : 'none';
    }
    if (voiceRtCleanModelsSub) {
      voiceRtCleanModelsSub.textContent = modelsMB > 0
        ? `释放约 ${formatStorageMB(modelsMB)} 磁盘；下次开启语音仅需重新拉取模型。`
        : '当前未检测到已缓存模型文件；Python 运行时已保留。';
    }
    if (btnVoiceRtCleanModels) {
      btnVoiceRtCleanModels.disabled = voiceUninstallBusy || modelsMB <= 0;
      btnVoiceRtCleanModels.textContent = modelsMB <= 0 ? '模型已清空' : '仅清模型';
    }
    if (btnVoiceRtUninstall) {
      btnVoiceRtUninstall.disabled = voiceUninstallBusy;
    }
    if (voiceRtConfirmBar) {
      voiceRtConfirmBar.style.display = (showDangerSection && voiceFoldOpen && !!voiceConfirmMode) ? '' : 'none';
    }
    if (voiceRtConfirmText && voiceConfirmMode) {
      if (voiceConfirmMode === 'models') {
        voiceRtConfirmText.textContent = `确认仅删除已下载语音模型缓存（释放约 ${formatStorageMB(modelsMB)}）？托管 Python 运行时将保留。`;
      } else {
        voiceRtConfirmText.textContent = `确认彻底删除托管 Python 运行时与全部语音模型（释放 ${formatStorageMB(diskMB)}）？删除后将切回轻量模式。`;
      }
    }
    if (btnVoiceRtConfirmUninstall) {
      btnVoiceRtConfirmUninstall.disabled = voiceUninstallBusy;
      btnVoiceRtConfirmUninstall.textContent = voiceUninstallBusy ? '清理中…' : '确认删除';
    }
    if (voiceRtDevNote) {
      voiceRtDevNote.style.display = (installed && usingDevVenv) ? '' : 'none';
    }
    if (btnVoiceRtRefresh) {
      btnVoiceRtRefresh.disabled = (st === 'installing');
    }
  }

  if (btnVoiceRtInstall) {
    btnVoiceRtInstall.addEventListener('click', () => {
      const mirror = voiceRtMirrorSel ? voiceRtMirrorSel.value : 'auto';
      const downloadModels = voiceRtDownloadModelsChk ? !!voiceRtDownloadModelsChk.checked : true;
      voiceConfirmMode = '';
      showVoiceFeedback('');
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

  if (btnVoiceRtStopProc) {
    btnVoiceRtStopProc.addEventListener('click', () => {
      voiceStopBusy = true;
      pendingVoiceAction = 'stop';
      showVoiceFeedback('');
      renderVoiceRuntimeStatus(state.voiceRuntime);
      core.stopVoiceProcess();
    });
  }

  if (btnVoiceRtToggleVoice) {
    btnVoiceRtToggleVoice.addEventListener('click', () => {
      const enableNext = !isVoiceSwitchEnabled();
      state.config.ttsEnabled = enableNext;
      state.config.sttEnabled = enableNext;
      state.config.runtimeMode = core.deriveRuntimeMode(state.config);
      syncRuntimeModeUI();
      core.syncAllSwitches();
      if (modules.system && modules.system.syncDaemonStatus) modules.system.syncDaemonStatus();
      postNative({ type: 'updateConfig', patch: { ttsEnabled: enableNext, sttEnabled: enableNext } });
      if (!enableNext) {
        showVoiceFeedback('已停用 TTS 与 STT 并终止语音进程；本地模型文件已保留。');
        setTimeout(() => core.fetchVoiceRuntime(), 450);
      } else {
        showVoiceFeedback('已恢复 TTS 与 STT 开关（按需启动，当前不占用内存）。');
      }
    });
  }

  if (btnVoiceRtWarmup) {
    btnVoiceRtWarmup.addEventListener('click', () => {
      voiceWarmupBusy = true;
      renderVoiceRuntimeStatus(state.voiceRuntime);
      core.warmupVoiceProcess();
      showVoiceFeedback('正在后台预热语音进程，就绪后将显示内存占用…');
      setTimeout(() => {
        voiceWarmupBusy = false;
        renderVoiceRuntimeStatus(state.voiceRuntime);
      }, 6000);
    });
  }

  if (btnVoiceRtFold) {
    btnVoiceRtFold.addEventListener('click', () => {
      voiceFoldOpen = !voiceFoldOpen;
      if (!voiceFoldOpen) voiceConfirmMode = '';
      renderVoiceRuntimeStatus(state.voiceRuntime);
    });
  }

  if (btnVoiceRtCleanModels) {
    btnVoiceRtCleanModels.addEventListener('click', () => {
      voiceConfirmMode = (voiceConfirmMode === 'models') ? '' : 'models';
      renderVoiceRuntimeStatus(state.voiceRuntime);
    });
  }

  if (btnVoiceRtUninstall) {
    btnVoiceRtUninstall.addEventListener('click', () => {
      voiceConfirmMode = (voiceConfirmMode === 'all') ? '' : 'all';
      renderVoiceRuntimeStatus(state.voiceRuntime);
    });
  }

  if (btnVoiceRtCancelUninstall) {
    btnVoiceRtCancelUninstall.addEventListener('click', () => {
      voiceConfirmMode = '';
      renderVoiceRuntimeStatus(state.voiceRuntime);
    });
  }

  if (btnVoiceRtConfirmUninstall) {
    btnVoiceRtConfirmUninstall.addEventListener('click', () => {
      const keepRuntime = voiceConfirmMode === 'models';
      voiceUninstallBusy = true;
      pendingVoiceAction = keepRuntime ? 'clean_models' : 'uninstall_all';
      voiceConfirmMode = '';
      showVoiceFeedback('');
      renderVoiceRuntimeStatus(state.voiceRuntime);
      core.uninstallVoiceRuntime({ removeModels: true, keepRuntime });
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
    renderCompanionModels,
    renderCompanionMemory,
    renderBrand,
    renderHotkeys,
    renderBrandAndHotkeys,
    renderVoiceRuntimeStatus
  };
})();
