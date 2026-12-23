(function() {
  const core = window.__agySettings;
  const { state, bridge, postNative, escapeHtml, emotionSamples, modules } = core;

  // Personas & Personalization Capsules
  const presetNicks = ['', '主人', '老板', '哥们'];
  const nickCustomInput = document.getElementById('nick-custom-input');
  const nickCustomSave = document.getElementById('nick-custom-save');
  const nickPill = document.getElementById('nick-pill');
  const chatterPill = document.getElementById('chatter-pill');
  const swAutoMatchPack = document.getElementById('sw-auto-match-pack');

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
    const chatterLabels = { quiet: '安静 · 55-80s', normal: '适中 · 22-38s', lively: '爱唠嗑 · 12-22s' };
    if (chatterPill) chatterPill.textContent = chatterLabels[chatter] || chatterLabels.normal;
    document.querySelectorAll('#chatter-capsules .capsule-btn').forEach((btn) => {
      btn.classList.toggle('active', btn.getAttribute('data-chatter') === chatter);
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
      postNative({ type: 'updateConfig', patch: { userNickname: nick } });
    });
  });

  function commitCustomNickname() {
    if (!nickCustomInput) return;
    const nick = nickCustomInput.value.trim().slice(0, 12);
    state.config.userNickname = nick;
    syncPersonaPrefs();
    postNative({ type: 'updateConfig', patch: { userNickname: nick } });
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
      postNative({ type: 'updateConfig', patch: { chatterLevel: level } });
    });
  });

  if (swAutoMatchPack) {
    swAutoMatchPack.onchange = () => {
      state.config.autoMatchPackPersona = swAutoMatchPack.checked;
      postNative({ type: 'updateConfig', patch: { autoMatchPackPersona: swAutoMatchPack.checked } });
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
        postNative({ type: 'updateConfig', patch: { personaId: id } });
      };
    });

    grid.querySelectorAll('[data-del-persona]').forEach((btn) => {
      btn.onclick = async (ev) => {
        ev.stopPropagation();
        const id = btn.getAttribute('data-del-persona');
        if (!id) return;
        const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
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
          document.getElementById('audition-text').value = sample;
        }
        postNative({ type: 'updateConfig', patch: { voiceId: id } });
      };
    });

    grid.querySelectorAll('[data-del-voice]').forEach((btn) => {
      btn.onclick = async (ev) => {
        ev.stopPropagation();
        const id = btn.getAttribute('data-del-voice');
        if (!id) return;
        const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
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
      const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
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
      const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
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
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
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
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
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
    voiceImportCard.addEventListener('dragover', (ev) => { ev.preventDefault(); ev.stopPropagation(); voiceImportCard.classList.add('drag-over'); });
    voiceImportCard.addEventListener('dragleave', (ev) => { ev.preventDefault(); ev.stopPropagation(); vd = Math.max(0, vd - 1); if (vd === 0) voiceImportCard.classList.remove('drag-over'); });
    voiceImportCard.addEventListener('drop', (ev) => {
      ev.preventDefault(); ev.stopPropagation(); vd = 0; voiceImportCard.classList.remove('drag-over');
      if (ev.dataTransfer?.files?.length) uploadDroppedVoiceFile(ev.dataTransfer.files[0]);
    });
  }

  const emotionSelect = document.getElementById('audition-emotion');
  emotionSelect.addEventListener('change', () => {
    const sample = emotionSamples[emotionSelect.value];
    if (sample) document.getElementById('audition-text').value = sample;
  });

  const auditionBtn = document.getElementById('audition-btn');
  const auditionMsg = document.getElementById('audition-msg');
  auditionBtn.addEventListener('click', () => {
    const text = document.getElementById('audition-text').value.trim() || '主人，随时可以叫我哦~';
    auditionBtn.disabled = true;
    auditionMsg.textContent = '✨ 正在请求本地语音引擎合成试听…';
    postNative({
      type: 'audition',
      voiceId: state.config.voiceId,
      emotion: emotionSelect.value,
      text
    });
  });


  // Voice & STT Switches
  const swTts = document.getElementById('sw-tts');
  const selSTTBackend = document.getElementById('sel-stt-backend');
  const inpSTTHotwords = document.getElementById('inp-stt-hotwords');
  const sttSilenceSlider = document.getElementById('stt-silence-slider');
  const sttSilencePill = document.getElementById('stt-silence-pill');

  function syncSwitches() {
    if (swTts) swTts.checked = !!state.config.ttsEnabled;
    if (selSTTBackend) selSTTBackend.value = state.config.sttBackend || 'qwen3_asr';
    if (inpSTTHotwords && document.activeElement !== inpSTTHotwords) {
      const hw = Array.isArray(state.config.sttHotwords) ? state.config.sttHotwords : [];
      inpSTTHotwords.value = hw.join(', ');
    }
    if (sttSilenceSlider) {
      const sec = Math.min(8.0, Math.max(1.0, Number(state.config.sttSilenceTimeoutSec) || 2.8));
      sttSilenceSlider.value = sec.toFixed(1);
      if (sttSilencePill) sttSilencePill.textContent = `${sec.toFixed(1)}s`;
    }
  }

  if (swTts) swTts.onchange = () => {
    state.config.ttsEnabled = !!swTts.checked;
    state.config.runtimeMode = core.deriveRuntimeMode(state.config);
    core.syncAllSwitches();
    if (modules.system && modules.system.syncDaemonStatus) modules.system.syncDaemonStatus();
    postNative({ type: 'updateConfig', patch: { ttsEnabled: swTts.checked } });
  };
  if (selSTTBackend) selSTTBackend.onchange = () => {
    state.config.sttBackend = selSTTBackend.value;
    postNative({ type: 'updateConfig', patch: { sttBackend: selSTTBackend.value } });
  };
  if (inpSTTHotwords) inpSTTHotwords.onchange = () => {
    const words = inpSTTHotwords.value.split(/[,，\n]+/).map((w) => w.trim()).filter(Boolean).slice(0, 64);
    state.config.sttHotwords = words;
    inpSTTHotwords.value = words.join(', ');
    postNative({ type: 'updateConfig', patch: { sttHotwords: words } });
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
      postNative({ type: 'updateConfig', patch: { sttSilenceTimeoutSec: sec } });
    };
  }

  modules.persona = {
    renderPersonas,
    renderVoices,
    syncSwitches,
    onAuditionDone({ ok, message }) {
      auditionBtn.disabled = false;
      auditionMsg.textContent = (ok ? '🎵 ' : '⚠️ ') + (message || '');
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
