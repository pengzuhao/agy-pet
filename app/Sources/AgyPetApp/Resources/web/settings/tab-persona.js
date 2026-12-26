(function() {
  const core = window.__agySettings;
  const { state, postNative, escapeHtml, emotionSamples, modules } = core;

  // Save toast helper
  const voiceSaveToast = document.getElementById('voice-save-toast');
  let voiceToastTimer = null;
  function flashVoiceToast(msg) {
    if (!voiceSaveToast) return;
    voiceSaveToast.textContent = msg || '设置已实时生效';
    voiceSaveToast.classList.add('is-visible');
    if (voiceToastTimer) clearTimeout(voiceToastTimer);
    voiceToastTimer = setTimeout(() => {
      voiceSaveToast.classList.remove('is-visible');
    }, 1800);
  }

  // Personas & Personalization Capsules (Decoupled ChatterLevel vs VoiceVerbosity)
  const presetNicks = ['', '主人', '老板', '哥们'];
  const nickCustomInput = document.getElementById('nick-custom-input');
  const nickCustomSave = document.getElementById('nick-custom-save');
  const nickPill = document.getElementById('nick-pill');
  const chatterPill = document.getElementById('chatter-pill');
  const verbosityPill = document.getElementById('verbosity-pill');
  const swAutoMatchPack = document.getElementById('sw-auto-match-pack');

  const CHATTER_LABELS = {
    quiet: '安静 · 55–80s',
    normal: '适中 · 22–38s',
    lively: '活跃 · 12–22s'
  };

  const VERBOSITY_LABELS = {
    auto: '智能自动 · L0–L3',
    concise: '极简 · L0/L1',
    balanced: '精讲 · L1/L2',
    text_only: '仅看文字 · 静默卡片'
  };

  function normalizeVoiceVerbosity(raw) {
    const v = String(raw || 'auto').trim().toLowerCase();
    if (v === 'concise' || v === 'balanced' || v === 'text_only' || v === 'auto') return v;
    return 'auto';
  }

  function syncPersonaPrefs() {
    const nick = String(state.config.userNickname || '').trim();
    if (nickPill) nickPill.textContent = nick || '自动';
    document.querySelectorAll('#nick-capsules .capsule-btn').forEach((btn) => {
      const val = btn.getAttribute('data-nick') || '';
      btn.classList.toggle('active', val === nick);
    });
    if (nickCustomInput) {
      nickCustomInput.value = presetNicks.includes(nick) ? '' : nick;
    }

    const chatter = state.config.chatterLevel || 'normal';
    if (chatterPill) chatterPill.textContent = CHATTER_LABELS[chatter] || CHATTER_LABELS.normal;
    document.querySelectorAll('#chatter-capsules .capsule-btn').forEach((btn) => {
      btn.classList.toggle('active', btn.getAttribute('data-chatter') === chatter);
    });

    const verbosity = normalizeVoiceVerbosity(state.config.voiceVerbosity);
    state.config.voiceVerbosity = verbosity;
    if (verbosityPill) verbosityPill.textContent = VERBOSITY_LABELS[verbosity] || VERBOSITY_LABELS.auto;
    document.querySelectorAll('#verbosity-capsules .capsule-btn').forEach((btn) => {
      const active = btn.getAttribute('data-verbosity') === verbosity;
      btn.classList.toggle('active', active);
      btn.setAttribute('aria-checked', active ? 'true' : 'false');
    });

    if (swAutoMatchPack) {
      swAutoMatchPack.checked = state.config.autoMatchPackPersona !== false;
    }
  }

  document.querySelectorAll('#nick-capsules .capsule-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const nick = btn.getAttribute('data-nick') || '';
      state.config.userNickname = nick;
      syncPersonaPrefs();
      core.saveConfigPatch({ userNickname: nick });
      flashVoiceToast('称呼方式已更新');
    });
  });

  function commitCustomNickname() {
    if (!nickCustomInput) return;
    const nick = nickCustomInput.value.trim().slice(0, 12);
    state.config.userNickname = nick;
    syncPersonaPrefs();
    core.saveConfigPatch({ userNickname: nick });
    flashVoiceToast('称呼方式已更新');
  }
  if (nickCustomSave) nickCustomSave.addEventListener('click', commitCustomNickname);
  if (nickCustomInput) {
    nickCustomInput.addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter') {
        ev.preventDefault();
        commitCustomNickname();
      }
    });
  }

  document.querySelectorAll('#chatter-capsules .capsule-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const level = btn.getAttribute('data-chatter') || 'normal';
      state.config.chatterLevel = level;
      syncPersonaPrefs();
      core.saveConfigPatch({ chatterLevel: level });
      flashVoiceToast('待机搭话频率已更新（不影响聊天输出量）');
    });
  });

  document.querySelectorAll('#verbosity-capsules .capsule-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const verbosity = normalizeVoiceVerbosity(btn.getAttribute('data-verbosity'));
      state.config.voiceVerbosity = verbosity;
      syncPersonaPrefs();
      core.saveConfigPatch({ voiceVerbosity: verbosity });
      flashVoiceToast('聊天输出量档位已实时生效');
    });
  });

  if (swAutoMatchPack) {
    swAutoMatchPack.onchange = () => {
      state.config.autoMatchPackPersona = swAutoMatchPack.checked;
      core.saveConfigPatch({ autoMatchPackPersona: swAutoMatchPack.checked });
    };
  }

  let lastPersonasSig = '';

  function renderPersonas() {
    syncPersonaPrefs();
    const grid = document.getElementById('persona-grid');
    if (!grid) return;
    const sig = state.personas.map((p) => `${p.id}|${p.name}|${p.isCustom ? 1 : 0}`).join(';;');
    if (sig === lastPersonasSig && grid.children.length > 0) {
      grid.querySelectorAll('.choice-card').forEach((card) => {
        card.classList.toggle('selected', card.getAttribute('data-persona') === state.config.personaId);
      });
      return;
    }
    lastPersonasSig = sig;
    grid.innerHTML = state.personas.map((p) => {
      const selected = p.id === state.config.personaId;
      const tags = (p.traits || []).map((t) => `<span class="tag">${escapeHtml(t)}</span>`).join('');
      const customBadge = p.isCustom ? `<span class="badge-3d-vrm">自定义</span>` : '';
      const delBtn = p.isCustom ? `<button type="button" class="custom-del-btn" data-del-persona="${escapeHtml(p.id)}">删除</button>` : '';
      const sample = p.sampleLine || p.sampleQuote || '';
      return `
        <div class="choice-card ${selected ? 'selected' : ''}" data-persona="${escapeHtml(p.id)}">
          <div class="choice-top">
            <div class="choice-name"><span>${escapeHtml(p.emoji || '✨')}</span><span>${escapeHtml(p.name)}</span></div>
            <div style="display:flex; gap:6px; align-items:center;">${delBtn}<span class="check-pill">使用中</span></div>
          </div>
          <div class="choice-desc">${escapeHtml(p.tagline || p.description || '')}</div>
          <div class="tag-row">${customBadge}${tags}</div>
          ${sample ? `<div class="quote">“${escapeHtml(sample)}”</div>` : ''}
        </div>
      `;
    }).join('');

    grid.querySelectorAll('.choice-card').forEach((card) => {
      card.onclick = () => {
        const id = card.getAttribute('data-persona');
        state.config.personaId = id;
        renderPersonas();
        core.saveConfigPatch({ personaId: id });
      };
    });

    grid.querySelectorAll('[data-del-persona]').forEach((btn) => {
      btn.onclick = async (ev) => {
        ev.stopPropagation();
        const id = btn.getAttribute('data-del-persona');
        if (!id) return;
        const base = core.getDaemonBaseUrl();
        try {
          const resp = await fetch(`${base}/api/personas/${encodeURIComponent(id)}`, { method: 'DELETE' });
          if (resp.ok) {
            setPersonaImportStatus(`🗑️ 已删除自定义性格`, 'ok');
            postNative({ type: 'refreshCatalog' });
          } else {
            const d = await resp.json().catch(() => ({}));
            setPersonaImportStatus(`⚠️ ${d.error || '删除失败'}`, 'err');
          }
        } catch (err) {
          setPersonaImportStatus(`⚠️ 删除失败：${err.message || '网络错误'}`, 'err');
        }
      };
    });
  }

  // Voices (built-in + custom cloned voices)
  const archetypeBadgeMap = { moe: '极致萌', genki: '活力满满', ojou: '优雅御姐' };
  let lastVoicesSig = '';

  function renderVoices() {
    const grid = document.getElementById('voice-grid');
    if (!grid) return;
    const activeVoiceId = state.config.voiceId === 'healing_loli' ? 'mochi_moe' : state.config.voiceId;
    const sig = state.voices.map((v) => `${v.id}|${v.name}|${v.isCustom ? 1 : 0}`).join(';;');
    if (sig === lastVoicesSig && grid.children.length > 0) {
      grid.querySelectorAll('.choice-card').forEach((card) => {
        card.classList.toggle('selected', card.getAttribute('data-voice') === activeVoiceId);
      });
      return;
    }
    lastVoicesSig = sig;
    grid.innerHTML = state.voices.map((v) => {
      const selected = v.id === activeVoiceId;
      const rawTags = Array.isArray(v.tags) ? [...v.tags] : [];
      if (v.archetype && archetypeBadgeMap[v.archetype] && !rawTags.includes(archetypeBadgeMap[v.archetype])) {
        rawTags.unshift(archetypeBadgeMap[v.archetype]);
      }
      const customBadge = v.isCustom ? `<span class="badge-3d-vrm">自定义克隆</span>` : '';
      const delBtn = v.isCustom ? `<button type="button" class="custom-del-btn" data-del-voice="${escapeHtml(v.id)}">删除</button>` : '';
      const tags = rawTags.slice(0, 4).map((t) => `<span class="tag">${escapeHtml(t)}</span>`).join('');
      const sample = v.sampleText || v.defaultSample || '';
      return `
        <div class="choice-card ${selected ? 'selected' : ''}" data-voice="${escapeHtml(v.id)}">
          <div class="choice-top">
            <div class="choice-name"><span>${escapeHtml(v.emoji || '🎵')}</span><span>${escapeHtml(v.name)}</span></div>
            <div style="display:flex; gap:6px; align-items:center;">${delBtn}<span class="check-pill">已选</span></div>
          </div>
          <div class="choice-desc">${escapeHtml(v.description || v.tagline || '')}</div>
          <div class="tag-row">${customBadge}${tags}</div>
          ${sample ? `<div class="quote">“${escapeHtml(sample)}”</div>` : ''}
        </div>
      `;
    }).join('');

    grid.querySelectorAll('.choice-card').forEach((card) => {
      card.onclick = () => {
        const id = card.getAttribute('data-voice');
        state.config.voiceId = id;
        renderVoices();
        const voiceObj = state.voices.find((x) => x.id === id);
        const sample = voiceObj && (voiceObj.sampleText || voiceObj.defaultSample);
        if (sample) {
          const auditionInput = document.getElementById('audition-text');
          if (auditionInput) auditionInput.value = sample;
        }
        core.saveConfigPatch({ voiceId: id });
      };
    });

    grid.querySelectorAll('[data-del-voice]').forEach((btn) => {
      btn.onclick = async (ev) => {
        ev.stopPropagation();
        const id = btn.getAttribute('data-del-voice');
        if (!id) return;
        const base = core.getDaemonBaseUrl();
        try {
          const resp = await fetch(`${base}/api/voices/${encodeURIComponent(id)}`, { method: 'DELETE' });
          if (resp.ok) {
            setVoiceImportStatus(`🗑️ 已删除自定义音色`, 'ok');
            postNative({ type: 'refreshCatalog' });
          } else {
            const d = await resp.json().catch(() => ({}));
            setVoiceImportStatus(`⚠️ ${d.error || '删除失败'}`, 'err');
          }
        } catch (err) {
          setVoiceImportStatus(`⚠️ 删除失败：${err.message || '网络错误'}`, 'err');
        }
      };
    });
  }

  // Custom Persona Import & Quick Create Handlers
  const personaImportCard = document.getElementById('import-persona-card');
  const personaStatusEl = document.getElementById('import-persona-status');
  const personaFormEl = document.getElementById('custom-persona-form');
  function setPersonaImportStatus(msg, kind = '') {
    if (!personaStatusEl) return;
    personaStatusEl.textContent = msg || '';
    personaStatusEl.classList.remove('err', 'ok');
    if (kind === 'err') personaStatusEl.classList.add('err');
    else if (kind === 'ok') personaStatusEl.classList.add('ok');
  }
  const btnTogglePersonaForm = document.getElementById('btn-toggle-persona-form');
  const btnCancelPersonaForm = document.getElementById('btn-cancel-persona-form');
  if (btnTogglePersonaForm && personaFormEl) {
    btnTogglePersonaForm.addEventListener('click', () => {
      personaFormEl.style.display = (personaFormEl.style.display === 'none') ? 'block' : 'none';
    });
  }
  if (btnCancelPersonaForm && personaFormEl) {
    btnCancelPersonaForm.addEventListener('click', () => { personaFormEl.style.display = 'none'; });
  }
  const btnDlPersonaTpl = document.getElementById('btn-dl-persona-tpl');
  if (btnDlPersonaTpl) {
    btnDlPersonaTpl.addEventListener('click', async () => {
      const base = core.getDaemonBaseUrl();
      try {
        const resp = await fetch(`${base}/api/personas/template`);
        if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
        const blob = await resp.blob();
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        a.download = 'agy-pet-persona-template.json';
        document.body.appendChild(a);
        a.click();
        a.remove();
        setTimeout(() => URL.revokeObjectURL(url), 1000);
        setPersonaImportStatus('📄 已下载标准性格模板 agy-pet-persona-template.json', 'ok');
      } catch (err) {
        setPersonaImportStatus(`⚠️ 模板下载失败：${err.message || '网络错误'}`, 'err');
      }
    });
  }
  const btnPickPersona = document.getElementById('btn-pick-persona-file');
  if (btnPickPersona) {
    btnPickPersona.addEventListener('click', () => postNative({ type: 'pickPersonaFile' }));
  }
  const btnSaveCustomPersona = document.getElementById('btn-save-custom-persona');
  if (btnSaveCustomPersona) {
    btnSaveCustomPersona.addEventListener('click', async () => {
      const name = (document.getElementById('cp-name')?.value || '').trim();
      const description = (document.getElementById('cp-desc')?.value || '').trim();
      const defaultUserAddr = (document.getElementById('cp-addr')?.value || '').trim();
      const jealousyLevel = Number(document.getElementById('cp-jealousy')?.value || 3);
      const systemPrompt = (document.getElementById('cp-prompt')?.value || '').trim();
      const sampleLine = (document.getElementById('cp-sample')?.value || '').trim();
      if (!name || !systemPrompt) {
        setPersonaImportStatus('⚠️ 请至少填写「性格名称」和「核心性格设定 System Prompt」', 'err');
        return;
      }
      const base = core.getDaemonBaseUrl();
      btnSaveCustomPersona.disabled = true;
      setPersonaImportStatus('✨ 正在保存自定义性格…');
      try {
        const resp = await fetch(`${base}/api/personas/import`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ name, description, defaultUserAddr, jealousyLevel, systemPrompt, sampleLine, activate: true })
        });
        const data = await resp.json().catch(() => ({}));
        if (!resp.ok || !data.ok) {
          setPersonaImportStatus(`⚠️ ${data.error || '保存失败'}`, 'err');
          return;
        }
        if (personaFormEl) personaFormEl.style.display = 'none';
        ['cp-name', 'cp-desc', 'cp-addr', 'cp-prompt', 'cp-sample'].forEach((id) => {
          const el = document.getElementById(id);
          if (el) el.value = '';
        });
        setPersonaImportStatus(`🎉 自定义性格「${data.persona?.name || name}」已创建并切换！`, 'ok');
        postNative({ type: 'refreshCatalog' });
      } catch (err) {
        setPersonaImportStatus(`⚠️ 保存失败：${err.message || '网络错误'}`, 'err');
      } finally {
        btnSaveCustomPersona.disabled = false;
      }
    });
  }
  async function uploadDroppedPersonaFile(file) {
    if (!file) return;
    if (!/\.json$/i.test(file.name || '')) {
      setPersonaImportStatus('⚠️ 仅支持导入 .json 格式的性格配置文件', 'err');
      return;
    }
    const fd = new FormData();
    fd.append('file', file);
    fd.append('activate', 'true');
    const base = core.getDaemonBaseUrl();
    setPersonaImportStatus(`✨ 正在导入性格：${file.name}…`);
    try {
      const resp = await fetch(`${base}/api/personas/import`, { method: 'POST', body: fd });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok || !data.ok) {
        setPersonaImportStatus(`⚠️ ${data.error || '导入失败'}`, 'err');
        return;
      }
      setPersonaImportStatus(`🎉 自定义性格「${data.persona?.name || file.name}」已导入并激活！`, 'ok');
      postNative({ type: 'refreshCatalog' });
    } catch (err) {
      setPersonaImportStatus(`⚠️ 导入失败：${err.message || '网络错误'}`, 'err');
    }
  }
  if (personaImportCard) {
    let pd = 0;
    personaImportCard.addEventListener('dragenter', (ev) => { ev.preventDefault(); ev.stopPropagation(); pd += 1; personaImportCard.classList.add('drag-over'); });
    personaImportCard.addEventListener('dragover', (ev) => { ev.preventDefault(); ev.stopPropagation(); personaImportCard.classList.add('drag-over'); });
    personaImportCard.addEventListener('dragleave', (ev) => { ev.preventDefault(); ev.stopPropagation(); pd = Math.max(0, pd - 1); if (pd === 0) personaImportCard.classList.remove('drag-over'); });
    personaImportCard.addEventListener('drop', (ev) => {
      ev.preventDefault(); ev.stopPropagation(); pd = 0; personaImportCard.classList.remove('drag-over');
      if (ev.dataTransfer?.files?.length) uploadDroppedPersonaFile(ev.dataTransfer.files[0]);
    });
  }

  // Custom Voice WAV Import Handlers
  const voiceImportCard = document.getElementById('import-voice-card');
  const voiceStatusEl = document.getElementById('import-voice-status');
  function setVoiceImportStatus(msg, kind = '') {
    if (!voiceStatusEl) return;
    voiceStatusEl.textContent = msg || '';
    voiceStatusEl.classList.remove('err', 'ok');
    if (kind === 'err') voiceStatusEl.classList.add('err');
    else if (kind === 'ok') voiceStatusEl.classList.add('ok');
  }
  function getVoiceImportOptions() {
    return {
      name: (document.getElementById('iv-name')?.value || '').trim(),
      refText: (document.getElementById('iv-reftext')?.value || '').trim(),
      speed: Number(document.getElementById('iv-speed')?.value || 1.0),
      archetype: document.getElementById('iv-arch')?.value || 'moe'
    };
  }
  const btnPickVoice = document.getElementById('btn-pick-voice-file');
  if (btnPickVoice) {
    btnPickVoice.addEventListener('click', () => {
      postNative(Object.assign({ type: 'pickVoiceFile' }, getVoiceImportOptions()));
    });
  }
  async function uploadDroppedVoiceFile(file) {
    if (!file) return;
    if (!/\.wav$/i.test(file.name || '')) {
      setVoiceImportStatus('⚠️ 仅支持导入 .wav 格式的参考音频文件', 'err');
      return;
    }
    const opts = getVoiceImportOptions();
    const fd = new FormData();
    fd.append('file', file);
    if (opts.name) fd.append('name', opts.name);
    if (opts.refText) fd.append('refText', opts.refText);
    fd.append('speed', String(opts.speed || 1.0));
    fd.append('archetype', opts.archetype || 'moe');
    fd.append('activate', 'true');
    const base = core.getDaemonBaseUrl();
    setVoiceImportStatus(`✨ 正在导入参考音色：${file.name}…`);
    try {
      const resp = await fetch(`${base}/api/voices/import`, { method: 'POST', body: fd });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok || !data.ok) {
        setVoiceImportStatus(`⚠️ ${data.error || '导入失败'}`, 'err');
        return;
      }
      ['iv-name', 'iv-reftext'].forEach((id) => { const el = document.getElementById(id); if (el) el.value = ''; });
      setVoiceImportStatus(`🎉 自定义音色「${data.voice?.name || file.name}」已导入并激活！点击下方即可试听克隆效果`, 'ok');
      postNative({ type: 'refreshCatalog' });
    } catch (err) {
      setVoiceImportStatus(`⚠️ 导入失败：${err.message || '网络错误'}`, 'err');
    }
  }
  if (voiceImportCard) {
    let vd = 0;
    voiceImportCard.addEventListener('dragenter', (ev) => { ev.preventDefault(); ev.stopPropagation(); vd += 1; voiceImportCard.classList.add('drag-over'); });
    voiceImportCard.addEventListener('dragover', (ev) => { ev.preventDefault(); ev.stopPropagation(); vd += 1; voiceImportCard.classList.add('drag-over'); });
    voiceImportCard.addEventListener('dragleave', (ev) => { ev.preventDefault(); ev.stopPropagation(); vd = Math.max(0, vd - 1); if (vd === 0) voiceImportCard.classList.remove('drag-over'); });
    voiceImportCard.addEventListener('drop', (ev) => {
      ev.preventDefault(); ev.stopPropagation(); vd = 0; voiceImportCard.classList.remove('drag-over');
      if (ev.dataTransfer?.files?.length) uploadDroppedVoiceFile(ev.dataTransfer.files[0]);
    });
  }

  // Real-time Emotion Audition
  const emotionSelect = document.getElementById('audition-emotion');
  if (emotionSelect) {
    emotionSelect.addEventListener('change', () => {
      const sample = emotionSamples[emotionSelect.value];
      const auditionInput = document.getElementById('audition-text');
      if (sample && auditionInput) auditionInput.value = sample;
    });
  }

  const auditionBtn = document.getElementById('audition-btn');
  const auditionMsg = document.getElementById('audition-msg');
  if (auditionBtn) {
    auditionBtn.addEventListener('click', () => {
      const auditionInput = document.getElementById('audition-text');
      const text = (auditionInput ? auditionInput.value.trim() : '') || '主人，随时可以叫我哦~';
      auditionBtn.disabled = true;
      if (auditionMsg) auditionMsg.textContent = '✨ 正在请求本地语音引擎合成试听…';
      postNative({
        type: 'audition',
        voiceId: state.config.voiceId,
        emotion: emotionSelect ? emotionSelect.value : 'tsundere',
        text
      });
    });
  }

  // =========================================================================
  // Local Voice Engine Primary Zone (TTS, STT, Silence, SSOT Hotwords Tags)
  // =========================================================================
  const swTts = document.getElementById('sw-tts');
  const selSTTBackend = document.getElementById('sel-stt-backend');
  const sttSilenceSlider = document.getElementById('stt-silence-slider');
  const sttSilencePill = document.getElementById('stt-silence-pill');
  const swNeuralVad = document.getElementById('sw-neural-vad');
  const swSpeakerLock = document.getElementById('sw-speaker-lock');
  const selSpeakerLockMode = document.getElementById('sel-speaker-lock-mode');
  const btnResetSpeakerLock = document.getElementById('btn-reset-speaker-lock');
  const swSpeakerGuestBypass = document.getElementById('sw-speaker-guest-bypass');
  const swSpeakerGuestWake = document.getElementById('sw-speaker-guest-wake');
  const guestWakeDynamicHint = document.getElementById('guest-wake-dynamic-hint');
  const inputSpeakerGuestWakeWords = document.getElementById('input-speaker-guest-wake-words');
  const swSpeakerOverlapSep = document.getElementById('sw-speaker-overlap-sep');
  const speakerOverlapSepSub = document.getElementById('speaker-overlap-sep-sub');
  const micIsolationRow = document.getElementById('mic-isolation-row');
  const micIsolationBadge = document.getElementById('mic-isolation-badge');
  const btnOpenMicModePicker = document.getElementById('btn-open-mic-mode-picker');
  const micIsolationGuide = document.getElementById('mic-isolation-guide');
  let micPickerActive = false;
  const ownerVpStatusPill = document.getElementById('owner-vp-status-pill');
  const ownerVpActions = document.getElementById('owner-vp-actions');
  const btnOwnerVpEnroll = document.getElementById('btn-owner-vp-enroll');
  const btnOwnerVpReenroll = document.getElementById('btn-owner-vp-reenroll');
  const btnOwnerVpDelete = document.getElementById('btn-owner-vp-delete');
  const ownerVpRecorder = document.getElementById('owner-vp-recorder');
  const ownerVpRecDot = document.getElementById('owner-vp-rec-dot');
  const ownerVpRecLabel = document.getElementById('owner-vp-rec-label');
  const ownerVpTimer = document.getElementById('owner-vp-timer');
  const ownerVpLevelFill = document.getElementById('owner-vp-level-fill');
  const ownerVpVoicedMeta = document.getElementById('owner-vp-voiced-meta');
  const btnOwnerVpFinish = document.getElementById('btn-owner-vp-finish');
  const btnOwnerVpCancel = document.getElementById('btn-owner-vp-cancel');
  const ownerVpBanner = document.getElementById('owner-vp-banner');
  const voiceLocalBadge = document.getElementById('voice-local-badge');
  const voiceLocalSttChip = document.getElementById('voice-local-stt-chip');
  const voiceLocalTtsChip = document.getElementById('voice-local-tts-chip');

  const sttHotwordsCount = document.getElementById('stt-hotwords-count');
  const sttHotwordsTags = document.getElementById('stt-hotwords-tags');
  const sttHotwordInput = document.getElementById('stt-hotword-input');
  const btnSttHotwordAdd = document.getElementById('btn-stt-hotword-add');
  const btnSttHotwordsExpand = document.getElementById('btn-stt-hotwords-expand');
  const btnSttHotwordsReset = document.getElementById('btn-stt-hotwords-reset');

  const DEFAULT_SSOT_HOTWORDS = [
    'Antigravity', 'AGY-Pet', '大肥鱼', 'DeepSeek',
    'Claude', 'Gemini', 'GPT', 'Qwen', 'Qwen3',
    'Kubernetes', 'K8s', 'Docker', 'GitHub', 'API', 'MCP',
    'Swift', 'Go', 'Python', 'MLX', 'Daemon', 'Cursor',
    'PR', 'CPU', 'RAM', 'SSE', 'Pod', 'Bug', 'Commit', 'Deploy',
    'Grok', 'Grok 娘', 'Claude 大小姐', 'Gemini 娘', 'GPT 大小姐', 'G姐',
    '千问娘', '美女豆姐', '豆姐', '憨批豆包', '豆包',
    '阿虾', 'OpenClaw', '禅豚大师', '小麦机'
  ];
  const DEFAULT_HOTWORD_SET = new Set(DEFAULT_SSOT_HOTWORDS.map((w) => w.toLowerCase()));
  const HOTWORDS_COLLAPSED_LIMIT = 18;
  let hotwordsExpanded = false;

  function getHotwordsList() {
    if (!Array.isArray(state.config.sttHotwords)) return [];
    return state.config.sttHotwords.map((w) => String(w || '').trim()).filter(Boolean);
  }

  function renderHotwordsTags() {
    if (!sttHotwordsTags) return;
    const words = getHotwordsList();
    const customWords = [];
    const builtinWords = [];
    for (let i = 0; i < words.length; i++) {
      const w = words[i];
      if (DEFAULT_HOTWORD_SET.has(w.toLowerCase())) {
        builtinWords.push({ text: w, isCustom: false });
      } else {
        customWords.push({ text: w, isCustom: true });
      }
    }
    const ordered = customWords.concat(builtinWords);

    if (sttHotwordsCount) {
      if (words.length <= 15) {
        sttHotwordsCount.textContent = `${words.length} / 15 词 · 全量注入`;
      } else {
        const customHint = customWords.length > 0 ? `（含 ${customWords.length} 个优先专词）` : '';
        sttHotwordsCount.textContent = `已存 ${words.length} 词 · 动态精选 ≤15${customHint}`;
      }
    }

    if (ordered.length === 0) {
      sttHotwordsTags.innerHTML = '<span class="voice-hw-empty">暂无专词，输入常用项目名、技术栈或昵称后回车即可添加。</span>';
      if (btnSttHotwordsExpand) btnSttHotwordsExpand.style.display = 'none';
      return;
    }

    const needFold = ordered.length > HOTWORDS_COLLAPSED_LIMIT;
    const visible = (needFold && !hotwordsExpanded) ? ordered.slice(0, HOTWORDS_COLLAPSED_LIMIT) : ordered;

    sttHotwordsTags.innerHTML = visible.map((item) => {
      const cls = item.isCustom ? 'voice-hw-tag is-custom' : 'voice-hw-tag';
      const title = item.isCustom ? '个人新增专词（优先注入前 15 词）' : 'SSOT 默认词库';
      return `<span class="${cls}" title="${title}"><span>${escapeHtml(item.text)}</span><button type="button" class="voice-hw-del" data-del-hotword="${escapeHtml(item.text)}" aria-label="删除 ${escapeHtml(item.text)}">×</button></span>`;
    }).join('');

    if (btnSttHotwordsExpand) {
      if (needFold) {
        btnSttHotwordsExpand.style.display = '';
        btnSttHotwordsExpand.textContent = hotwordsExpanded
          ? '收起词库'
          : `展开全部 (${ordered.length})`;
      } else {
        btnSttHotwordsExpand.style.display = 'none';
      }
    }

    sttHotwordsTags.querySelectorAll('[data-del-hotword]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const target = btn.getAttribute('data-del-hotword');
        if (!target) return;
        const next = getHotwordsList().filter((w) => w !== target);
        state.config.sttHotwords = next;
        renderHotwordsTags();
        core.saveConfigPatch({ sttHotwords: next });
        flashVoiceToast(`已移除专词「${target}」`);
      });
    });
  }

  function addHotwordsFromInput() {
    if (!sttHotwordInput) return;
    const raw = sttHotwordInput.value.trim();
    if (!raw) return;
    const incoming = raw.split(/[,，\n]+/).map((s) => s.trim()).filter(Boolean);
    if (incoming.length === 0) return;

    const current = getHotwordsList();
    const seen = new Set(current.map((w) => w.toLowerCase()));
    const added = [];
    for (let i = 0; i < incoming.length; i++) {
      const term = incoming[i].slice(0, 32);
      const key = term.toLowerCase();
      if (!seen.has(key)) {
        seen.add(key);
        added.push(term);
      }
    }
    sttHotwordInput.value = '';
    if (added.length === 0) {
      flashVoiceToast('该专词已在专词本中');
      return;
    }
    // Prepend new custom terms so they always get top priority in dynamic top-15 selection.
    const next = added.concat(current).slice(0, 64);
    state.config.sttHotwords = next;
    renderHotwordsTags();
    core.saveConfigPatch({ sttHotwords: next });
    flashVoiceToast(added.length === 1 ? `已添加专词「${added[0]}」` : `已添加 ${added.length} 个专词`);
  }

  if (btnSttHotwordAdd) {
    btnSttHotwordAdd.addEventListener('click', addHotwordsFromInput);
  }
  if (sttHotwordInput) {
    sttHotwordInput.addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter') {
        ev.preventDefault();
        addHotwordsFromInput();
      }
    });
  }
  if (btnSttHotwordsExpand) {
    btnSttHotwordsExpand.addEventListener('click', () => {
      hotwordsExpanded = !hotwordsExpanded;
      renderHotwordsTags();
    });
  }
  if (btnSttHotwordsReset) {
    btnSttHotwordsReset.addEventListener('click', () => {
      const next = DEFAULT_SSOT_HOTWORDS.slice();
      state.config.sttHotwords = next;
      renderHotwordsTags();
      core.saveConfigPatch({ sttHotwords: next });
      flashVoiceToast('已恢复默认 SSOT 专词库');
    });
  }

  function syncLocalVoiceBadge() {
    const rt = state.voiceRuntime || {};
    const h = state.health || {};
    const vp = state.voiceProviders || null;
    const isWin = !!core.isWindowsPlatform;
    const engineBrand = isWin ? 'ONNX' : 'MLX';
    const procStatus = String(rt.processStatus || h.ttsStatus || '').toLowerCase();
    const running = procStatus === 'ready' || procStatus === 'running';
    const cloudActive = !!(vp && vp.cloud_enabled && (
      (vp.stt_provider && vp.stt_provider !== 'local') ||
      (vp.tts_provider && vp.tts_provider !== 'local')
    ));

    if (voiceLocalBadge) {
      voiceLocalBadge.classList.remove('is-success', 'is-warn');
      if (cloudActive) {
        voiceLocalBadge.textContent = `本地 ${engineBrand} 兜底就绪 · 云端按需路由中`;
        voiceLocalBadge.classList.add('is-warn');
      } else if (running) {
        voiceLocalBadge.textContent = `本地 ${engineBrand} 运行中 · 0 费用隐私离线`;
        voiceLocalBadge.classList.add('is-success');
      } else {
        voiceLocalBadge.textContent = `本地 ${engineBrand} 运行 · 0 费用隐私离线`;
        voiceLocalBadge.classList.add('is-success');
      }
    }

    if (voiceLocalSttChip) {
      const b = state.config.sttBackend || 'qwen3_asr';
      if (b === 'sensevoice') {
        voiceLocalSttChip.textContent = 'STT · SenseVoiceSmall（静音修剪 + 300s 保活）';
      } else if (b === 'apple') {
        voiceLocalSttChip.textContent = 'STT · macOS 系统原生识别';
      } else {
        voiceLocalSttChip.textContent = 'STT · Qwen3-ASR（静音修剪 + 300s 保活）';
      }
    }
    if (voiceLocalTtsChip) {
      voiceLocalTtsChip.textContent = state.config.ttsEnabled
        ? 'TTS · Qwen3-TTS（24kHz PCM 流式）'
        : 'TTS · 已静音（本地模型保留）';
    }
  }

  // =========================================================================
  // Persistent Owner Voiceprint Enrollment & Guest Mode Controls
  // =========================================================================
  let ownerEnrollState = 'idle'; // 'idle' | 'recording' | 'uploading' | 'done' | 'error'
  let ownerBannerTimer = null;

  function setOwnerBanner(text, kind) {
    if (!ownerVpBanner) return;
    clearTimeout(ownerBannerTimer);
    if (!text) {
      ownerVpBanner.style.display = 'none';
      ownerVpBanner.textContent = '';
      ownerVpBanner.className = 'owner-vp-banner';
      return;
    }
    ownerVpBanner.textContent = text;
    ownerVpBanner.className = `owner-vp-banner${kind ? ' is-' + kind : ''}`;
    ownerVpBanner.style.display = '';
    if (kind === 'ok') {
      ownerBannerTimer = setTimeout(() => {
        if (ownerVpBanner && ownerVpBanner.classList.contains('is-ok')) {
          ownerVpBanner.style.display = 'none';
        }
      }, 5000);
    }
  }

  function renderOwnerVoiceprintStatus(rawStatus) {
    const vp = rawStatus || state.ownerVoiceprint;
    const enrolled = !!(vp && vp.enrolled);
    const speechSec = Math.max(0, Number((vp && vp.speechSec) || 0));
    const isBusy = ownerEnrollState === 'recording' || ownerEnrollState === 'uploading';
    const hasNative = !!core.bridge;

    if (ownerVpStatusPill) {
      if (enrolled) {
        const secLabel = speechSec > 0 ? `${speechSec.toFixed(1)}s · ` : '';
        ownerVpStatusPill.textContent = `已录入主人声纹 (${secLabel}对话即锁)`;
        ownerVpStatusPill.className = 'owner-vp-pill is-enrolled';
      } else {
        ownerVpStatusPill.textContent = '未录入 · 当前使用首句动态锁定';
        ownerVpStatusPill.className = 'owner-vp-pill is-idle';
      }
    }

    if (ownerVpActions) {
      ownerVpActions.style.display = isBusy ? 'none' : '';
    }
    if (btnOwnerVpEnroll) {
      btnOwnerVpEnroll.style.display = enrolled ? 'none' : '';
      btnOwnerVpEnroll.disabled = isBusy || !hasNative;
    }
    if (btnOwnerVpReenroll) {
      btnOwnerVpReenroll.style.display = enrolled ? '' : 'none';
      btnOwnerVpReenroll.disabled = isBusy || !hasNative;
    }
    if (btnOwnerVpDelete) {
      btnOwnerVpDelete.style.display = enrolled ? '' : 'none';
      btnOwnerVpDelete.disabled = isBusy;
    }
    syncOverlapSepSubtitle(vp);
  }

  function syncOverlapSepSubtitle(rawStatus) {
    if (!speakerOverlapSepSub) return;
    const vp = rawStatus || state.ownerVoiceprint || {};
    const voxAvail = !!(vp.voxlockAvailable ?? vp.voxlock_available);
    const voxRefReady = !!(vp.voxlockRefReady ?? vp.voxlock_ref_ready);
    if (voxAvail && voxRefReady) {
      speakerOverlapSepSub.textContent = '已就绪 · 同秒重叠说话时自动按需抠出你的声音（单人对话零开销）';
    } else if (voxAvail && !voxRefReady) {
      speakerOverlapSepSub.textContent = '本地模型已就绪 · 录入或重新录入一次主人声纹即可启用';
    } else {
      speakerOverlapSepSub.textContent = '未检测到本地 VoxLock 模型（当前使用 1 秒滑动窗切片）';
    }
  }

  function onOwnerEnrollProgress(payload) {
    if (!payload || typeof payload !== 'object') return;
    const nextState = String(payload.state || 'idle').toLowerCase();
    ownerEnrollState = nextState;

    const elapsed = Math.max(0, Number(payload.elapsedSec) || 0);
    const target = Math.max(1, Number(payload.targetSec) || 8.0);
    const level = Math.max(0, Math.min(1, Number(payload.level) || 0));
    const voiced = Math.max(0, Number(payload.voicedSec) || 0);
    const canFinishEarly = !!payload.canFinishEarly;

    if (nextState === 'recording' || nextState === 'uploading') {
      if (ownerVpRecorder) ownerVpRecorder.style.display = '';
      setOwnerBanner('', '');
      if (ownerVpTimer) {
        ownerVpTimer.textContent = `${elapsed.toFixed(1)}s / ${target.toFixed(1)}s`;
      }
      if (ownerVpVoicedMeta) {
        ownerVpVoicedMeta.textContent = nextState === 'uploading'
          ? '正在本地提取 CAM++ 声纹特征…'
          : `已录人声 ${voiced.toFixed(1)}s`;
      }
      if (ownerVpRecLabel) {
        ownerVpRecLabel.textContent = nextState === 'uploading'
          ? '录音完成 · 正在本地提取声纹向量…'
          : '正在录音 · 请以自然音量朗读下方句子';
      }
      if (ownerVpRecDot) {
        ownerVpRecDot.classList.toggle('is-uploading', nextState === 'uploading');
      }
      if (ownerVpLevelFill) {
        const pct = nextState === 'uploading' ? 100 : Math.max(4, Math.round(level * 100));
        ownerVpLevelFill.style.width = `${pct}%`;
        ownerVpLevelFill.classList.toggle('is-uploading', nextState === 'uploading');
      }
      if (btnOwnerVpFinish) {
        btnOwnerVpFinish.disabled = nextState === 'uploading' || !canFinishEarly;
        btnOwnerVpFinish.textContent = nextState === 'uploading' ? '提取中…' : '提前完成';
      }
      if (btnOwnerVpCancel) {
        btnOwnerVpCancel.disabled = nextState === 'uploading';
      }
    } else {
      if (ownerVpRecorder) ownerVpRecorder.style.display = 'none';
      if (ownerVpLevelFill) {
        ownerVpLevelFill.style.width = '0%';
        ownerVpLevelFill.classList.remove('is-uploading');
      }
      if (nextState === 'error') {
        setOwnerBanner(`⚠️ ${payload.error || '主人声纹录入失败，请重试。'}`, 'err');
      } else if (nextState === 'done') {
        setOwnerBanner(`✓ ${payload.message || '主人声纹录入完成，连续聊天开局即锁。'}`, 'ok');
        flashVoiceToast('主人声纹已保存');
      } else if (payload.message) {
        setOwnerBanner(payload.message, 'ok');
        flashVoiceToast(payload.message);
      } else {
        setOwnerBanner('', '');
      }
    }
    renderOwnerVoiceprintStatus(state.ownerVoiceprint);
  }

  if (btnOwnerVpEnroll) {
    btnOwnerVpEnroll.addEventListener('click', () => {
      setOwnerBanner('', '');
      core.startOwnerVoiceEnroll();
    });
  }
  if (btnOwnerVpReenroll) {
    btnOwnerVpReenroll.addEventListener('click', () => {
      setOwnerBanner('', '');
      core.startOwnerVoiceEnroll();
    });
  }
  if (btnOwnerVpFinish) {
    btnOwnerVpFinish.addEventListener('click', () => {
      core.finishOwnerVoiceEnroll();
    });
  }
  if (btnOwnerVpCancel) {
    btnOwnerVpCancel.addEventListener('click', () => {
      core.cancelOwnerVoiceEnroll();
    });
  }
  if (btnOwnerVpDelete) {
    btnOwnerVpDelete.addEventListener('click', () => {
      setOwnerBanner('', '');
      core.deleteOwnerVoiceprint();
    });
  }

  function setMicIsolationGuide(msg, kind) {
    if (!micIsolationGuide) return;
    if (!msg) {
      micIsolationGuide.style.display = 'none';
      micIsolationGuide.textContent = '';
      micIsolationGuide.className = 'mic-iso-guide';
      return;
    }
    micIsolationGuide.style.display = '';
    micIsolationGuide.textContent = msg;
    micIsolationGuide.className = 'mic-iso-guide' + (kind === 'ok' ? ' is-ok' : kind === 'err' ? ' is-err' : '');
  }

  function renderMicIsolationStatus(rawMode) {
    if (!micIsolationRow || !micIsolationBadge) return;
    if (core.isWindowsPlatform || !core.bridge) {
      micIsolationRow.style.display = 'none';
      return;
    }
    micIsolationRow.style.display = '';
    const mode = String(rawMode || state.micIsolationMode || 'unknown');
    if (mode === 'voiceIsolation') {
      micPickerActive = false;
      micIsolationBadge.textContent = '系统语音突显已开启（Mac 3麦阵列定向收音）';
      micIsolationBadge.className = 'mic-iso-badge is-on';
      if (btnOpenMicModePicker) {
        btnOpenMicModePicker.style.display = 'none';
        btnOpenMicModePicker.classList.remove('is-active');
        btnOpenMicModePicker.textContent = '开启系统语音突显';
      }
    } else {
      micIsolationBadge.textContent = '建议开启 macOS「语音突显」压低旁人同频说话';
      micIsolationBadge.className = 'mic-iso-badge is-off';
      if (btnOpenMicModePicker) {
        btnOpenMicModePicker.style.display = '';
        if (!micPickerActive) {
          btnOpenMicModePicker.classList.remove('is-active');
          btnOpenMicModePicker.textContent = '开启系统语音突显';
        }
      }
    }
  }

  function onMicIsolationPickerState(payload) {
    if (!payload || typeof payload !== 'object') return;
    const active = !!payload.active;
    const remainingSec = Number(payload.remainingSec || 0);
    const mode = String(payload.mode || state.micIsolationMode || 'unknown');
    const kind = String(payload.kind || 'info');
    const msg = String(payload.message || '');
    micPickerActive = active;
    state.micIsolationMode = mode;
    renderMicIsolationStatus(mode);
    if (btnOpenMicModePicker && mode !== 'voiceIsolation') {
      if (active) {
        btnOpenMicModePicker.classList.add('is-active');
        btnOpenMicModePicker.textContent = remainingSec > 0 ? `等待切换 (${remainingSec}s) · 取消` : '等待切换中 · 取消';
      } else {
        btnOpenMicModePicker.classList.remove('is-active');
        btnOpenMicModePicker.textContent = '开启系统语音突显';
      }
    }
    setMicIsolationGuide(msg, kind);
  }

  if (btnOpenMicModePicker) {
    btnOpenMicModePicker.addEventListener('click', () => {
      if (!micPickerActive) {
        btnOpenMicModePicker.classList.add('is-active');
        btnOpenMicModePicker.textContent = '正在激活麦克风…';
        setMicIsolationGuide('正在临时激活麦克风，以便屏幕右上角菜单栏出现橙色麦克风图标…', 'info');
      }
      core.openMicModePicker();
    });
  }

  function resolveActivePackDisplayName() {
    const packs = Array.isArray(state.packs) ? state.packs : [];
    const active = packs.find((p) => p && p.id === state.config.packId);
    if (active) {
      const candidate = String(active.selfName || active.name || '').trim();
      if (candidate) return candidate;
    }
    return '当前角色';
  }

  function parseWakeWordsInput(raw) {
    const parts = String(raw || '').split(/[,，、\n]+/).map((s) => s.trim()).filter(Boolean);
    const seen = new Set();
    const out = [];
    for (let i = 0; i < parts.length; i++) {
      const term = parts[i].slice(0, 24);
      const key = term.toLowerCase();
      if (!seen.has(key)) {
        seen.add(key);
        out.push(term);
      }
    }
    return out.slice(0, 12);
  }

  function syncGuestWakeHint() {
    if (!guestWakeDynamicHint) return;
    const packLabel = resolveActivePackDisplayName();
    guestWakeDynamicHint.textContent = `喊「${packLabel}」或「小宠物 / 桌宠」可解锁旁人提问，30秒内可连续追问`;
  }

  function syncSwitches() {
    syncPersonaPrefs();
    if (swTts) swTts.checked = !!state.config.ttsEnabled;
    if (selSTTBackend) selSTTBackend.value = state.config.sttBackend || 'qwen3_asr';
    if (sttSilenceSlider) {
      const sec = Math.min(8.0, Math.max(1.0, Number(state.config.sttSilenceTimeoutSec) || 2.8));
      sttSilenceSlider.value = sec.toFixed(1);
      if (sttSilencePill) sttSilencePill.textContent = `${sec.toFixed(1)}s`;
    }
    if (swNeuralVad) swNeuralVad.checked = state.config.neuralVadEnabled !== false;
    const speakerLockOn = state.config.speakerLockEnabled !== false;
    if (swSpeakerLock) swSpeakerLock.checked = speakerLockOn;
    if (selSpeakerLockMode) {
      const m = String(state.config.speakerLockMode || 'balanced').toLowerCase();
      selSpeakerLockMode.value = (m === 'relaxed' || m === 'strict') ? m : 'balanced';
      selSpeakerLockMode.disabled = !speakerLockOn;
    }
    if (swSpeakerGuestBypass) {
      swSpeakerGuestBypass.checked = !!state.config.speakerGuestBypass;
      swSpeakerGuestBypass.disabled = !speakerLockOn;
    }
    const guestWakeOn = state.config.speakerGuestWakeEnabled !== false;
    if (swSpeakerGuestWake) {
      swSpeakerGuestWake.checked = guestWakeOn;
      swSpeakerGuestWake.disabled = !speakerLockOn;
    }
    if (inputSpeakerGuestWakeWords) {
      const words = Array.isArray(state.config.speakerGuestWakeWords) ? state.config.speakerGuestWakeWords : [];
      if (document.activeElement !== inputSpeakerGuestWakeWords) {
        inputSpeakerGuestWakeWords.value = words.join(', ');
      }
      inputSpeakerGuestWakeWords.disabled = !speakerLockOn || !guestWakeOn;
    }
    if (swSpeakerOverlapSep) {
      swSpeakerOverlapSep.checked = state.config.speakerOverlapSepEnabled !== false;
      swSpeakerOverlapSep.disabled = !speakerLockOn;
    }
    syncGuestWakeHint();
    renderOwnerVoiceprintStatus(state.ownerVoiceprint);
    renderMicIsolationStatus(state.micIsolationMode);
    renderHotwordsTags();
    syncLocalVoiceBadge();
  }

  if (swTts) swTts.onchange = () => {
    state.config.ttsEnabled = !!swTts.checked;
    state.config.runtimeMode = core.deriveRuntimeMode(state.config);
    core.syncAllSwitches();
    if (modules.system && modules.system.syncDaemonStatus) modules.system.syncDaemonStatus();
    core.saveConfigPatch({ ttsEnabled: swTts.checked });
    syncLocalVoiceBadge();
  };
  if (selSTTBackend) selSTTBackend.onchange = () => {
    state.config.sttBackend = selSTTBackend.value;
    syncLocalVoiceBadge();
    core.saveConfigPatch({ sttBackend: selSTTBackend.value });
    flashVoiceToast('本地识别后端已更新');
  };
  if (sttSilenceSlider) {
    sttSilenceSlider.oninput = () => {
      const sec = Math.min(8.0, Math.max(1.0, parseFloat(sttSilenceSlider.value) || 2.8));
      if (sttSilencePill) sttSilencePill.textContent = `${sec.toFixed(1)}s`;
    };
    sttSilenceSlider.onchange = () => {
      const sec = Math.min(8.0, Math.max(1.0, parseFloat(sttSilenceSlider.value) || 2.8));
      state.config.sttSilenceTimeoutSec = sec;
      if (sttSilencePill) sttSilencePill.textContent = `${sec.toFixed(1)}s`;
      core.saveConfigPatch({ sttSilenceTimeoutSec: sec });
      flashVoiceToast(`断句等待已设为 ${sec.toFixed(1)}s`);
    };
  }
  if (swNeuralVad) swNeuralVad.onchange = () => {
    const enabled = !!swNeuralVad.checked;
    state.config.neuralVadEnabled = enabled;
    core.saveConfigPatch({ neuralVadEnabled: enabled });
    flashVoiceToast(enabled ? '已开启神经人声检测' : '已关闭神经人声检测');
  };
  if (swSpeakerLock) swSpeakerLock.onchange = () => {
    const enabled = !!swSpeakerLock.checked;
    state.config.speakerLockEnabled = enabled;
    if (selSpeakerLockMode) selSpeakerLockMode.disabled = !enabled;
    if (swSpeakerGuestBypass) swSpeakerGuestBypass.disabled = !enabled;
    if (swSpeakerGuestWake) swSpeakerGuestWake.disabled = !enabled;
    if (swSpeakerOverlapSep) swSpeakerOverlapSep.disabled = !enabled;
    if (inputSpeakerGuestWakeWords) {
      inputSpeakerGuestWakeWords.disabled = !enabled || state.config.speakerGuestWakeEnabled === false;
    }
    core.saveConfigPatch({ speakerLockEnabled: enabled });
    flashVoiceToast(enabled ? '已开启连续聊天首音锁定' : '已关闭连续聊天首音锁定');
  };
  if (swSpeakerGuestBypass) swSpeakerGuestBypass.onchange = () => {
    const enabled = !!swSpeakerGuestBypass.checked;
    state.config.speakerGuestBypass = enabled;
    core.saveConfigPatch({ speakerGuestBypass: enabled });
    flashVoiceToast(enabled ? '已开启访客模式（临时放行所有说话人）' : '已关闭访客模式，恢复主人声纹锁');
  };
  if (swSpeakerGuestWake) swSpeakerGuestWake.onchange = () => {
    const enabled = !!swSpeakerGuestWake.checked;
    state.config.speakerGuestWakeEnabled = enabled;
    if (inputSpeakerGuestWakeWords) {
      inputSpeakerGuestWakeWords.disabled = state.config.speakerLockEnabled === false || !enabled;
    }
    core.saveConfigPatch({ speakerGuestWakeEnabled: enabled });
    flashVoiceToast(enabled ? '已开启喊称呼临时解锁旁人（30秒客串）' : '已关闭喊称呼临时解锁旁人');
  };
  if (inputSpeakerGuestWakeWords) {
    const commitGuestWakeWords = () => {
      const words = parseWakeWordsInput(inputSpeakerGuestWakeWords.value);
      state.config.speakerGuestWakeWords = words;
      inputSpeakerGuestWakeWords.value = words.join(', ');
      core.saveConfigPatch({ speakerGuestWakeWords: words });
      flashVoiceToast(words.length > 0 ? `已保存 ${words.length} 个额外唤醒昵称` : '已清空额外唤醒昵称');
    };
    inputSpeakerGuestWakeWords.addEventListener('change', commitGuestWakeWords);
    inputSpeakerGuestWakeWords.addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter') {
        ev.preventDefault();
        inputSpeakerGuestWakeWords.blur();
      }
    });
  }
  if (swSpeakerOverlapSep) swSpeakerOverlapSep.onchange = () => {
    const enabled = !!swSpeakerOverlapSep.checked;
    state.config.speakerOverlapSepEnabled = enabled;
    core.saveConfigPatch({ speakerOverlapSepEnabled: enabled });
    flashVoiceToast(enabled ? '已开启同秒抢话人声分离（VoxLock）' : '已关闭同秒抢话人声分离');
  };
  if (selSpeakerLockMode) selSpeakerLockMode.onchange = () => {
    const mode = selSpeakerLockMode.value || 'balanced';
    state.config.speakerLockMode = mode;
    core.saveConfigPatch({ speakerLockMode: mode });
    flashVoiceToast(`声纹锁定严格度已设为「${mode === 'relaxed' ? '宽松' : mode === 'strict' ? '严格' : '均衡'}」`);
  };
  if (btnResetSpeakerLock) btnResetSpeakerLock.addEventListener('click', () => {
    btnResetSpeakerLock.disabled = true;
    const hasNative = !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.agyPet);
    if (hasNative) {
      postNative({ type: 'resetSpeakerLock' });
      setTimeout(() => { btnResetSpeakerLock.disabled = false; }, 1200);
    } else {
      fetch(`${core.getDaemonBaseUrl()}/api/voice/speaker/reset`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ reason: 'manual' })
      }).then((r) => {
        btnResetSpeakerLock.disabled = false;
        flashVoiceToast(r.ok ? '已重置当前说话人声纹，下次开口将重新锁定' : '重置声纹失败，请检查本地服务');
      }).catch(() => {
        btnResetSpeakerLock.disabled = false;
        flashVoiceToast('重置声纹失败，请检查本地服务');
      });
    }
  });

  // =========================================================================
  // 5.3 Commercial Cloud Provider Optional Extension (Collapsed & OFF Default)
  // =========================================================================
  const CLOUD_PROVIDER_META = {
    volcengine: {
      id: 'volcengine',
      patchKey: 'volcengine',
      shortName: '火山引擎',
      title: '火山引擎（Seed-ASR / Seed TTS）',
      defaultBaseUrl: 'https://openspeech.bytedance.com',
      defaultModel: 'volc.bigasr.auc_turbo',
      defaultSttModel: 'volc.bigasr.auc_turbo',
      defaultTtsModel: '',
      requiresAppId: true,
      appIdLabel: 'App ID（火山引擎必填）',
      appIdPlaceholder: '填写火山语音控制台 App ID',
      supportsTts: true
    },
    dashscope: {
      id: 'dashscope',
      patchKey: 'dashscope',
      shortName: '阿里云百炼',
      title: '阿里云百炼（Paraformer / CosyVoice v3.5-flash）',
      defaultBaseUrl: 'https://dashscope.aliyuncs.com/api/v1',
      defaultModel: 'cosyvoice-v3.5-flash',
      defaultSttModel: 'paraformer-realtime-v2',
      defaultTtsModel: 'cosyvoice-v3.5-flash',
      requiresAppId: false,
      appIdLabel: 'App ID / Workspace（可选）',
      appIdPlaceholder: '可选，默认留空即可',
      supportsTts: true
    },
    deepgram: {
      id: 'deepgram',
      patchKey: 'deepgram',
      shortName: 'Deepgram',
      title: 'Deepgram（Nova-3 STT）',
      defaultBaseUrl: 'https://api.deepgram.com/v1',
      defaultModel: 'nova-3',
      defaultSttModel: 'nova-3',
      defaultTtsModel: '',
      requiresAppId: false,
      appIdLabel: 'App ID / Project（可选）',
      appIdPlaceholder: '可选，默认留空即可',
      supportsTts: false
    },
    openai_compatible: {
      id: 'openai_compatible',
      patchKey: 'openaiCompatible',
      shortName: 'OpenAI-Compatible',
      title: 'OpenAI-Compatible（自定义云端网关）',
      defaultBaseUrl: 'https://api.openai.com/v1',
      defaultModel: 'gpt-4o-mini-transcribe',
      defaultSttModel: 'gpt-4o-mini-transcribe',
      defaultTtsModel: 'gpt-4o-mini-tts',
      requiresAppId: false,
      appIdLabel: 'App ID / Org ID（可选）',
      appIdPlaceholder: '可选，兼容自定义网关时按需填写',
      supportsTts: true
    }
  };

  const cloudFoldBtn = document.getElementById('cloud-provider-fold-btn');
  const cloudBody = document.getElementById('cloud-provider-body');
  const cloudStateLabel = document.getElementById('cloud-provider-state-label');
  const swCloudEnabled = document.getElementById('sw-cloud-enabled');
  const cloudProviderGrid = document.getElementById('cloud-provider-grid');

  const cpActiveTitle = document.getElementById('cp-active-provider-title');
  const cpActiveBadge = document.getElementById('cp-active-provider-badge');
  const swCpProviderEnabled = document.getElementById('sw-cp-provider-enabled');
  const cpApiKeyMaskBadge = document.getElementById('cp-api-key-mask-badge');
  const btnCpClearKey = document.getElementById('btn-cp-clear-key');
  const cpApiKey = document.getElementById('cp-api-key');
  const btnCpToggleKey = document.getElementById('btn-cp-toggle-key');
  const cpAppIdLabel = document.getElementById('cp-app-id-label');
  const cpAppId = document.getElementById('cp-app-id');
  const cpBaseUrl = document.getElementById('cp-base-url');
  const cpModel = document.getElementById('cp-model');
  const cpSttModel = document.getElementById('cp-stt-model');
  const cpTtsModel = document.getElementById('cp-tts-model');
  const cpTtsModelHint = document.getElementById('cp-tts-model-hint');
  const cpVoiceIdHint = document.getElementById('cp-voice-id-hint');
  const cpVoiceId = document.getElementById('cp-voice-id');
  const btnCpSave = document.getElementById('btn-cp-save');
  const cpSaveStatus = document.getElementById('cp-save-status');

  const selCpSttProvider = document.getElementById('sel-cp-stt-provider');
  const selCpTtsProvider = document.getElementById('sel-cp-tts-provider');
  const swCpFallbackLocal = document.getElementById('sw-cp-fallback-local');
  const btnCpTest = document.getElementById('btn-cp-test');
  const cpTestResult = document.getElementById('cp-test-result');

  let cloudExpanded = false;
  let activeCloudProviderId = 'volcengine';
  let cloudFormDirty = false;
  let cloudSaveBusy = false;
  let cloudTestBusy = false;

  function syncCloudFoldUI() {
    if (cloudBody) cloudBody.style.display = cloudExpanded ? '' : 'none';
    if (cloudFoldBtn) cloudFoldBtn.setAttribute('aria-expanded', cloudExpanded ? 'true' : 'false');
  }

  function setCloudSaveStatus(msg, tone) {
    if (!cpSaveStatus) return;
    cpSaveStatus.textContent = msg || '';
    cpSaveStatus.classList.remove('is-ok', 'is-err');
    if (tone === 'ok') cpSaveStatus.classList.add('is-ok');
    else if (tone === 'err') cpSaveStatus.classList.add('is-err');
  }

  function setCloudTestResult(html, tone) {
    if (!cpTestResult) return;
    if (!html) {
      cpTestResult.style.display = 'none';
      cpTestResult.innerHTML = '';
      cpTestResult.className = 'cloud-test-result';
      return;
    }
    cpTestResult.style.display = '';
    cpTestResult.className = `cloud-test-result ${tone ? 'is-' + tone : ''}`.trim();
    cpTestResult.innerHTML = html;
  }

  function getProviderStatusEntry(providerId) {
    const vp = state.voiceProviders;
    if (vp && Array.isArray(vp.providers)) {
      const found = vp.providers.find((p) => p && p.id === providerId);
      if (found) return found;
    }
    const meta = CLOUD_PROVIDER_META[providerId] || CLOUD_PROVIDER_META.volcengine;
    return {
      id: meta.id,
      name: meta.title,
      type: 'cloud',
      capabilities: meta.supportsTts ? ['stt', 'tts'] : ['stt'],
      enabled: false,
      configured: false,
      active_stt: false,
      active_tts: false,
      has_key: false,
      api_key_mask: '',
      base_url: meta.defaultBaseUrl,
      app_id: '',
      model: meta.defaultModel,
      stt_model: meta.defaultSttModel || '',
      tts_model: meta.defaultTtsModel || '',
      voice_id: ''
    };
  }

  function populateCloudForm(providerId) {
    const meta = CLOUD_PROVIDER_META[providerId] || CLOUD_PROVIDER_META.volcengine;
    const entry = getProviderStatusEntry(meta.id);
    const cfgVp = (state.config && state.config.voiceProviders) || null;
    const cfgEp = cfgVp && cfgVp[meta.patchKey];

    if (cpActiveTitle) cpActiveTitle.textContent = meta.title;
    if (cpActiveBadge) {
      if (entry.configured) {
        cpActiveBadge.textContent = entry.enabled ? '已配置 · 已启用' : '已配置';
      } else if (entry.has_key) {
        cpActiveBadge.textContent = meta.requiresAppId && !entry.app_id ? '缺少 App ID' : '已存 Key';
      } else {
        cpActiveBadge.textContent = '未配置';
      }
    }

    if (swCpProviderEnabled) {
      // entry.enabled from backend is (cloud_enabled && ep.enabled); also reflect local config if cloud is off.
      swCpProviderEnabled.checked = cfgEp ? !!cfgEp.enabled : !!entry.enabled;
    }

    if (cpApiKey) {
      cpApiKey.value = '';
      cpApiKey.type = 'password';
      cpApiKey.placeholder = entry.has_key
        ? `已安全存储（${entry.api_key_mask || '****'}），留空保存不覆盖原 Key`
        : `输入 ${meta.shortName} API Key…`;
    }
    if (btnCpToggleKey) btnCpToggleKey.textContent = '显示';

    if (cpApiKeyMaskBadge) {
      if (entry.has_key) {
        cpApiKeyMaskBadge.style.display = '';
        cpApiKeyMaskBadge.textContent = `已存储：${entry.api_key_mask || '****'}`;
      } else {
        cpApiKeyMaskBadge.style.display = 'none';
        cpApiKeyMaskBadge.textContent = '';
      }
    }
    if (btnCpClearKey) {
      btnCpClearKey.style.display = entry.has_key ? '' : 'none';
    }

    if (cpAppIdLabel) cpAppIdLabel.textContent = meta.appIdLabel;
    if (cpAppId) {
      cpAppId.placeholder = meta.appIdPlaceholder;
      cpAppId.value = entry.app_id || '';
    }
    if (cpBaseUrl) {
      cpBaseUrl.placeholder = meta.defaultBaseUrl;
      cpBaseUrl.value = entry.base_url || meta.defaultBaseUrl;
    }
    if (cpModel) {
      cpModel.placeholder = meta.defaultModel;
      cpModel.value = entry.model || (cfgEp && cfgEp.model) || meta.defaultModel;
    }
    if (cpSttModel) {
      const resolvedSttModel = entry.stt_model || entry.sttModel || (cfgEp && cfgEp.sttModel) || '';
      cpSttModel.placeholder = meta.defaultSttModel
        ? `可选（推荐：${meta.defaultSttModel}）`
        : '可选，留空沿用默认 Model';
      cpSttModel.value = resolvedSttModel;
    }
    if (cpTtsModel) {
      const resolvedTtsModel = entry.tts_model || entry.ttsModel || (cfgEp && cfgEp.ttsModel) || '';
      cpTtsModel.disabled = !meta.supportsTts;
      cpTtsModel.placeholder = meta.supportsTts
        ? (meta.defaultTtsModel ? `可选（推荐：${meta.defaultTtsModel}）` : '可选，留空沿用默认 Model')
        : 'Deepgram 仅支持 STT 语音识别';
      cpTtsModel.value = meta.supportsTts ? resolvedTtsModel : '';
    }
    if (cpTtsModelHint) {
      cpTtsModelHint.textContent = meta.supportsTts ? '留空沿用 Model' : '仅支持 STT';
    }
    if (cpVoiceId) {
      cpVoiceId.value = entry.voice_id || '';
      cpVoiceId.disabled = !meta.supportsTts;
      cpVoiceId.placeholder = meta.supportsTts
        ? '可选，留空使用服务端默认音色'
        : 'Deepgram 仅支持 STT 语音识别';
    }
    if (cpVoiceIdHint) {
      cpVoiceIdHint.textContent = meta.supportsTts ? '可选' : '仅支持 STT';
    }

    cloudFormDirty = false;
  }

  function renderVoiceProviders(overview, fetchErrMsg) {
    const vp = overview || state.voiceProviders || {
      cloud_enabled: false,
      stt_provider: 'local',
      tts_provider: 'local',
      fallback_to_local: true,
      providers: []
    };

    const cloudOn = !!vp.cloud_enabled;
    if (swCloudEnabled) swCloudEnabled.checked = cloudOn;
    if (cloudStateLabel) {
      cloudStateLabel.textContent = cloudOn ? '已开启' : '已关闭';
      cloudStateLabel.classList.toggle('is-on', cloudOn);
    }
    if (selCpSttProvider) selCpSttProvider.value = vp.stt_provider || 'local';
    if (selCpTtsProvider) selCpTtsProvider.value = vp.tts_provider || 'local';
    if (swCpFallbackLocal) swCpFallbackLocal.checked = vp.fallback_to_local !== false;

    if (cloudProviderGrid) {
      cloudProviderGrid.querySelectorAll('[data-cloud-provider]').forEach((card) => {
        const pid = card.getAttribute('data-cloud-provider');
        card.classList.toggle('selected', pid === activeCloudProviderId);
        const badge = card.querySelector(`[data-prov-badge="${pid}"]`);
        if (!badge) return;
        const entry = getProviderStatusEntry(pid);
        badge.classList.remove('is-configured', 'is-partial');
        if (entry.configured) {
          const roles = [];
          if (entry.active_stt) roles.push('STT');
          if (entry.active_tts) roles.push('TTS');
          badge.textContent = roles.length > 0 ? roles.join('+') : '已配置';
          badge.classList.add('is-configured');
        } else if (entry.has_key) {
          badge.textContent = '待补全';
          badge.classList.add('is-partial');
        } else {
          badge.textContent = '未配置';
        }
      });
    }

    if (!cloudFormDirty) {
      populateCloudForm(activeCloudProviderId);
    }

    if (fetchErrMsg) {
      setCloudSaveStatus(`⚠️ 状态同步失败：${fetchErrMsg}`, 'err');
    }
    syncLocalVoiceBadge();
  }

  async function saveActiveCloudProvider(opts) {
    const options = opts || {};
    const meta = CLOUD_PROVIDER_META[activeCloudProviderId] || CLOUD_PROVIDER_META.volcengine;
    const entry = getProviderStatusEntry(meta.id);

    const rawKey = cpApiKey ? cpApiKey.value.trim() : '';
    const appId = cpAppId ? cpAppId.value.trim() : '';
    const baseUrl = (cpBaseUrl ? cpBaseUrl.value.trim() : '') || meta.defaultBaseUrl;
    const modelName = (cpModel ? cpModel.value.trim() : '') || meta.defaultModel;
    const sttModel = cpSttModel ? cpSttModel.value.trim() : null;
    const ttsModel = (cpTtsModel && meta.supportsTts) ? cpTtsModel.value.trim() : null;
    const voiceId = (cpVoiceId && meta.supportsTts) ? cpVoiceId.value.trim() : '';

    // Auto-enable this provider if the user just entered a new API key and didn't explicitly disable it.
    let providerEnabled = swCpProviderEnabled ? !!swCpProviderEnabled.checked : false;
    if (rawKey && !providerEnabled && !options.respectDisabled) {
      providerEnabled = true;
      if (swCpProviderEnabled) swCpProviderEnabled.checked = true;
    }

    const endpointPatch = {
      enabled: providerEnabled,
      baseUrl,
      appId,
      model: modelName,
      voiceId
    };
    // Optional sttModel/ttsModel fields: include only when inputs exist while staying 100% compatible with model.
    if (sttModel !== null) {
      endpointPatch.sttModel = sttModel;
    }
    if (ttsModel !== null) {
      endpointPatch.ttsModel = ttsModel;
    }
    // Critical: omit apiKey when input is blank so an existing saved key is NEVER overwritten!
    if (rawKey.length > 0) {
      endpointPatch.apiKey = rawKey;
    }

    cloudSaveBusy = true;
    if (btnCpSave) {
      btnCpSave.disabled = true;
      btnCpSave.textContent = '保存中…';
    }
    setCloudSaveStatus(`正在保存 ${meta.shortName} 配置…`, '');

    const res = await core.saveConfigPatch({
      voiceProviders: {
        [meta.patchKey]: endpointPatch
      }
    }, { directHttp: true });

    cloudSaveBusy = false;
    if (btnCpSave) {
      btnCpSave.disabled = false;
      btnCpSave.textContent = '保存凭证与端点';
    }

    if (!res.ok) {
      setCloudSaveStatus(`⚠️ 保存失败（HTTP ${res.status || 'ERR'}）：${res.error || '未知错误'}`, 'err');
      return false;
    }

    cloudFormDirty = false;
    await core.fetchVoiceProviders();
    const refreshed = getProviderStatusEntry(meta.id);
    const keyHint = rawKey
      ? `（Key 已脱敏存储：${refreshed.api_key_mask || '****'}）`
      : (entry.has_key ? '（已保留原有 Key）' : '');
    setCloudSaveStatus(`✓ 已保存 ${meta.shortName} 配置${keyHint}`, 'ok');
    flashVoiceToast(`${meta.shortName} 配置已保存`);
    return true;
  }

  if (cloudFoldBtn) {
    cloudFoldBtn.addEventListener('click', () => {
      cloudExpanded = !cloudExpanded;
      syncCloudFoldUI();
      if (cloudExpanded && !state.voiceProviders) {
        core.fetchVoiceProviders();
      }
    });
  }

  if (swCloudEnabled) {
    swCloudEnabled.addEventListener('change', async () => {
      const enabled = !!swCloudEnabled.checked;
      if (enabled && !cloudExpanded) {
        cloudExpanded = true;
        syncCloudFoldUI();
      }
      setCloudTestResult('', '');
      const res = await core.saveConfigPatch({
        voiceProviders: { cloudEnabled: enabled }
      }, { directHttp: true });
      if (!res.ok) {
        swCloudEnabled.checked = !enabled;
        setCloudSaveStatus(`⚠️ 切换云端总开关失败：${res.error || '未知错误'}`, 'err');
        return;
      }
      await core.fetchVoiceProviders();
      setCloudSaveStatus(enabled ? '已开启商业云端扩展（支持失败自动降级本地）' : '已关闭云端扩展，恢复纯本地零费用模式', 'ok');
      flashVoiceToast(enabled ? '商业云端扩展已开启' : '已恢复纯本地零费用模式');
    });
  }

  if (cloudProviderGrid) {
    cloudProviderGrid.querySelectorAll('[data-cloud-provider]').forEach((card) => {
      card.addEventListener('click', () => {
        const pid = card.getAttribute('data-cloud-provider');
        if (!pid || !CLOUD_PROVIDER_META[pid]) return;
        activeCloudProviderId = pid;
        cloudFormDirty = false;
        setCloudSaveStatus('', '');
        setCloudTestResult('', '');
        renderVoiceProviders(state.voiceProviders);
      });
    });
  }

  [cpApiKey, cpAppId, cpBaseUrl, cpModel, cpSttModel, cpTtsModel, cpVoiceId, swCpProviderEnabled].forEach((el) => {
    if (!el) return;
    const evName = el.type === 'checkbox' ? 'change' : 'input';
    el.addEventListener(evName, () => {
      cloudFormDirty = true;
    });
  });

  if (btnCpToggleKey && cpApiKey) {
    btnCpToggleKey.addEventListener('click', () => {
      const hidden = cpApiKey.type === 'password';
      cpApiKey.type = hidden ? 'text' : 'password';
      btnCpToggleKey.textContent = hidden ? '隐藏' : '显示';
    });
  }

  if (btnCpClearKey) {
    btnCpClearKey.addEventListener('click', async () => {
      const meta = CLOUD_PROVIDER_META[activeCloudProviderId] || CLOUD_PROVIDER_META.volcengine;
      btnCpClearKey.disabled = true;
      setCloudSaveStatus(`正在清除 ${meta.shortName} 已存 API Key…`, '');
      const res = await core.saveConfigPatch({
        voiceProviders: {
          [meta.patchKey]: { apiKey: '' }
        }
      }, { directHttp: true });
      btnCpClearKey.disabled = false;
      if (!res.ok) {
        setCloudSaveStatus(`⚠️ 清除 Key 失败：${res.error || '未知错误'}`, 'err');
        return;
      }
      cloudFormDirty = false;
      await core.fetchVoiceProviders();
      setCloudSaveStatus(`✓ 已清除 ${meta.shortName} 的已存 API Key`, 'ok');
    });
  }

  if (btnCpSave) {
    btnCpSave.addEventListener('click', () => {
      if (cloudSaveBusy) return;
      saveActiveCloudProvider();
    });
  }

  if (selCpSttProvider) {
    selCpSttProvider.addEventListener('change', async () => {
      const val = selCpSttProvider.value || 'local';
      const res = await core.saveConfigPatch({
        voiceProviders: { sttProvider: val }
      }, { directHttp: true });
      if (!res.ok) {
        setCloudSaveStatus(`⚠️ 更新 STT 路由失败：${res.error || '未知错误'}`, 'err');
        await core.fetchVoiceProviders();
        return;
      }
      await core.fetchVoiceProviders();
      flashVoiceToast('STT 路由绑定已更新');
    });
  }

  if (selCpTtsProvider) {
    selCpTtsProvider.addEventListener('change', async () => {
      const val = selCpTtsProvider.value || 'local';
      const res = await core.saveConfigPatch({
        voiceProviders: { ttsProvider: val }
      }, { directHttp: true });
      if (!res.ok) {
        setCloudSaveStatus(`⚠️ 更新 TTS 路由失败：${res.error || '未知错误'}`, 'err');
        await core.fetchVoiceProviders();
        return;
      }
      await core.fetchVoiceProviders();
      flashVoiceToast(val === 'local' ? 'TTS 已保持本地（完整保留角色克隆音色）' : 'TTS 路由绑定已更新');
    });
  }

  if (swCpFallbackLocal) {
    swCpFallbackLocal.addEventListener('change', async () => {
      const val = !!swCpFallbackLocal.checked;
      const res = await core.saveConfigPatch({
        voiceProviders: { fallbackToLocal: val }
      }, { directHttp: true });
      if (!res.ok) {
        swCpFallbackLocal.checked = !val;
        setCloudSaveStatus(`⚠️ 更新失败降级策略失败：${res.error || '未知错误'}`, 'err');
        return;
      }
      await core.fetchVoiceProviders();
      flashVoiceToast(val ? '已开启失败自动降级本地' : '已关闭失败自动降级本地');
    });
  }

  if (btnCpTest) {
    btnCpTest.addEventListener('click', async () => {
      if (cloudTestBusy) return;
      const meta = CLOUD_PROVIDER_META[activeCloudProviderId] || CLOUD_PROVIDER_META.volcengine;
      const capability = meta.supportsTts ? 'both' : 'stt';

      if (cloudFormDirty) {
        const saved = await saveActiveCloudProvider();
        if (!saved) {
          setCloudTestResult(
            `<strong>✗ 保存配置失败，未发起连通测试</strong><br/>请先修正上方错误后重试。`,
            'err'
          );
          return;
        }
      }

      cloudTestBusy = true;
      btnCpTest.disabled = true;
      btnCpTest.textContent = '探测中…';
      setCloudTestResult(`正在调用 <code>POST /api/voice/providers/test</code> 验证 ${escapeHtml(meta.shortName)} 连通性…`, 'busy');

      const res = await core.testVoiceProvider(meta.id, capability);

      cloudTestBusy = false;
      btnCpTest.disabled = false;
      btnCpTest.textContent = '测试连通性';

      if (res.ok) {
        const latency = (res.data && typeof res.data.latency_ms === 'number') ? `${res.data.latency_ms} ms` : '--';
        const msg = (res.data && res.data.message) ? ` · ${escapeHtml(res.data.message)}` : '';
        setCloudTestResult(
          `<strong>✓ 连通性测试通过（HTTP ${res.status} · ${escapeHtml(latency)}）</strong><br/>服务商：${escapeHtml(meta.shortName)}（<code>${escapeHtml(meta.id)}</code>）${msg}`,
          'ok'
        );
      } else {
        const statusTag = res.status ? `HTTP ${res.status}` : '网络错误';
        const errText = escapeHtml(res.error || (res.data && res.data.error) || '连通性测试失败');
        setCloudTestResult(
          `<strong>✗ 连通性测试失败（${escapeHtml(statusTag)}）</strong><br/>服务商：${escapeHtml(meta.shortName)}（<code>${escapeHtml(meta.id)}</code>）<br/>错误信息：${errText}`,
          'err'
        );
      }
    });
  }

  syncCloudFoldUI();

  modules.persona = {
    renderPersonas,
    renderVoices,
    syncSwitches,
    syncLocalVoiceBadge,
    renderVoiceProviders,
    renderOwnerVoiceprintStatus,
    renderMicIsolationStatus,
    onMicIsolationPickerState,
    onMicIsolationFeedback(message) {
      if (message) setMicIsolationGuide(message, 'info');
    },
    onOwnerEnrollProgress,
    onAuditionDone({ ok, message }) {
      if (auditionBtn) auditionBtn.disabled = false;
      if (auditionMsg) auditionMsg.textContent = (ok ? '🎵 ' : '⚠️ ') + (message || '');
    },
    onSpeakerLockResetDone({ ok, message }) {
      if (btnResetSpeakerLock) btnResetSpeakerLock.disabled = false;
      flashVoiceToast(message || (ok ? '已重置当前说话人声纹' : '重置声纹失败'));
    },
    onCustomImportResult({ kind, ok, message }) {
      if (kind === 'voice') {
        if (ok) {
          ['iv-name', 'iv-reftext'].forEach((id) => { const el = document.getElementById(id); if (el) el.value = ''; });
        }
        setVoiceImportStatus(message || '', ok ? 'ok' : 'err');
      } else if (kind === 'persona') {
        setPersonaImportStatus(message || '', ok ? 'ok' : 'err');
      }
    }
  };
})();
