(function() {
  const core = window.__agySettings;
  const { state, bridge, postNative, escapeHtml, sanitizePreviewUrl, modules } = core;

  // Packs Gallery & Custom 3D (.vrm / .glb) One-Click Importer
  let import3DArchetype = 'moe';
  let import3DAccessories = new Set();
  let import3DBusy = false;

  const importCard = document.getElementById('import-3d-card');
  const importNameInput = document.getElementById('import-3d-name');
  const importPickBtn = document.getElementById('btn-pick-3d-model');
  const importGeneralPickBtn = document.getElementById('btn-pick-general-pack');
  const importStatusEl = document.getElementById('import-3d-status');

  function setImport3DStatus(message, kind = '') {
    if (!importStatusEl) return;
    importStatusEl.textContent = message || '';
    importStatusEl.classList.remove('err', 'ok');
    if (kind === 'err') importStatusEl.classList.add('err');
    else if (kind === 'ok') importStatusEl.classList.add('ok');
  }

  function getImport3DOptions(fallbackFileName = '') {
    const rawName = (importNameInput ? importNameInput.value : '').trim();
    const baseName = fallbackFileName.replace(/\.(vrm|glb|fbx)$/i, '').trim();
    const name = rawName || baseName;
    return {
      name,
      selfName: rawName || name,
      archetype: import3DArchetype,
      accessories: Array.from(import3DAccessories)
    };
  }

  document.querySelectorAll('[data-import-arch]').forEach((btn) => {
    btn.addEventListener('click', () => {
      import3DArchetype = btn.getAttribute('data-import-arch') || 'moe';
      document.querySelectorAll('[data-import-arch]').forEach((b) => {
        b.classList.toggle('active', b === btn);
      });
    });
  });

  document.querySelectorAll('[data-import-acc]').forEach((chip) => {
    chip.addEventListener('click', () => {
      const acc = chip.getAttribute('data-import-acc');
      if (!acc) return;
      if (import3DAccessories.has(acc)) {
        import3DAccessories.delete(acc);
        chip.classList.remove('active');
      } else {
        import3DAccessories.add(acc);
        chip.classList.add('active');
      }
    });
  });

  if (importGeneralPickBtn) {
    importGeneralPickBtn.addEventListener('click', () => {
      if (import3DBusy) return;
      const opts = getImport3DOptions('');
      postNative(Object.assign({ type: 'pickGeneralPack' }, opts));
    });
  }

  if (importPickBtn) {
    importPickBtn.addEventListener('click', () => {
      if (import3DBusy) return;
      const opts = getImport3DOptions('');
      const pickBridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pick3DModel;
      if (pickBridge) {
        try {
          pickBridge.postMessage(opts);
          return;
        } catch (e) {}
      }
      postNative(Object.assign({ type: 'pick3DModel' }, opts));
    });
  }

  // Prevent accidental browser navigation when dragging files anywhere over the settings window
  window.addEventListener('dragover', (ev) => ev.preventDefault());
  window.addEventListener('drop', (ev) => ev.preventDefault());

  async function uploadDropped3DFile(file) {
    if (!file || import3DBusy) return;
    const fileName = String(file.name || '');
    const is3DExt = /\.(vrm|glb|fbx)$/i.test(fileName);
    const isPackExt = /\.(zip|mp4)$/i.test(fileName);
    if (!is3DExt && !isPackExt) {
      setImport3DStatus('⚠️ 仅支持拖放 .zip / .mp4 素材包，或 .vrm / .glb / .fbx 3D 模型', 'err');
      return;
    }

    const opts = getImport3DOptions(fileName.replace(/\.(zip|mp4)$/i, ''));
    const formData = new FormData();
    formData.append('file', file);
    if (opts.name) formData.append('name', opts.name);
    if (opts.selfName) formData.append('selfName', opts.selfName);
    formData.append('archetype', opts.archetype);
    if (is3DExt && opts.accessories.length > 0) {
      formData.append('accessories', opts.accessories.join(','));
    }
    formData.append('activate', 'true');

    import3DBusy = true;
    if (importPickBtn) importPickBtn.disabled = true;
    if (importGeneralPickBtn) importGeneralPickBtn.disabled = true;
    setImport3DStatus(`✨ 正在上传并校验素材：${fileName}…`);

    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const endpoint = is3DExt ? `${base}/api/packs/import-3d` : `${base}/api/packs/import-pack`;
    try {
      const resp = await fetch(endpoint, {
        method: 'POST',
        body: formData
      });
      let data = null;
      try { data = await resp.json(); } catch (e) {}
      if (!resp.ok || !data || !data.ok) {
        const errMsg = (data && (data.error || data.message)) || `导入失败（HTTP ${resp.status}）`;
        setImport3DStatus(`⚠️ ${errMsg}`, 'err');
        return;
      }

      const importedPack = data.pack;
      if (importedPack && importedPack.id) {
        const existingIdx = state.packs.findIndex((p) => p.id === importedPack.id);
        if (existingIdx >= 0) state.packs[existingIdx] = importedPack;
        else state.packs.unshift(importedPack);
        state.config.packId = importedPack.id;
        renderPacks();
        if (modules.general && modules.general.renderBrandAndHotkeys) modules.general.renderBrandAndHotkeys();
        postNative({ type: 'pack3DImported', packId: importedPack.id });
      } else {
        postNative({ type: 'refreshPacks' });
      }

      if (importNameInput) importNameInput.value = '';
      const displayLabel = (importedPack && importedPack.name) || opts.name || fileName;
      setImport3DStatus(`🎉 导入成功！已立即切换至桌宠「${displayLabel}」`, 'ok');
    } catch (err) {
      setImport3DStatus(`⚠️ 无法连接本地 Daemon（127.0.0.1:17388）：${err && err.message ? err.message : '网络错误'}`, 'err');
    } finally {
      import3DBusy = false;
      if (importPickBtn) importPickBtn.disabled = false;
      if (importGeneralPickBtn) importGeneralPickBtn.disabled = false;
    }
  }

  if (importCard) {
    let dragDepth = 0;
    importCard.addEventListener('dragenter', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      dragDepth += 1;
      importCard.classList.add('drag-over');
    });
    importCard.addEventListener('dragover', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      if (ev.dataTransfer) ev.dataTransfer.dropEffect = 'copy';
      importCard.classList.add('drag-over');
    });
    importCard.addEventListener('dragleave', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      dragDepth = Math.max(0, dragDepth - 1);
      if (dragDepth === 0) importCard.classList.remove('drag-over');
    });
    importCard.addEventListener('drop', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      dragDepth = 0;
      importCard.classList.remove('drag-over');
      const files = ev.dataTransfer && ev.dataTransfer.files;
      if (files && files.length > 0) {
        uploadDropped3DFile(files[0]);
      }
    });
  }

  function isPack3D(pack) {
    const eng = String(pack.engine || '').toLowerCase();
    if (eng === 'vrm' || eng === 'glb' || eng === 'fbx' || eng === '3d') return true;
    const mdl = String(pack.model || pack.modelUrl || '').toLowerCase();
    return mdl.endsWith('.vrm') || mdl.endsWith('.glb') || mdl.endsWith('.fbx');
  }

  let expandedMotionPackId = null; // null follows active pack on first render; '' means user explicitly closed drawer
  let lastPackGridSig = '';
  const motionUiModes = {}; // per-pack transient edit mode for idle: 'default' | 'pinned' | 'carousel'
  const motionSceneTabs = {}; // per-pack active scene tab: 'idle' | 'working' | 'busy'

  function getSortedPacks() {
    const order = ['dafeiyu', 'doujie-heisi', 'claude-ojou', 'gpt-dragon', 'doubao-hanpi', 'gemini-chan', 'gemini-violet', 'qwen-chan', 'grok-chan'];
    const rank = (p) => {
      if (String(p.id || '').startsWith('custom-')) return -1;
      const idx = order.indexOf(p.id);
      return idx >= 0 ? idx : order.length;
    };
    return [...state.packs].sort((a, b) => rank(a) - rank(b) || a.id.localeCompare(b.id));
  }

  function getDefaultPhasePool(pack, phase) {
    const catalog = (pack && Array.isArray(pack.motionCatalog)) ? pack.motionCatalog : [];
    const anims = (pack && pack.animations && typeof pack.animations === 'object') ? pack.animations : {};
    let raw = Array.isArray(anims[phase]) ? anims[phase] : [];
    if (raw.length === 0 && phase === 'busy' && Array.isArray(anims.working)) {
      raw = anims.working;
    }
    const seen = new Set();
    const out = [];
    for (const id of raw) {
      if (id && !seen.has(id) && catalog.some((m) => m.id === id)) {
        seen.add(id);
        out.push(id);
      }
    }
    if (out.length === 0 && catalog.some((m) => m.id === 'working')) {
      out.push('working');
    }
    return out;
  }

  function getPackPhaseClips(pack, configField) {
    const catalog = (pack && Array.isArray(pack.motionCatalog)) ? pack.motionCatalog : [];
    const rawMap = (state.config && state.config[configField] && typeof state.config[configField] === 'object')
      ? state.config[configField] : {};
    const list = Array.isArray(rawMap[pack.id]) ? rawMap[pack.id] : [];
    const seen = new Set();
    return list.filter((id) => {
      if (!id || seen.has(id) || !catalog.some((m) => m.id === id)) return false;
      seen.add(id);
      return true;
    });
  }

  function savePackPhaseClips(packId, configField, clips) {
    const prevMap = (state.config && state.config[configField] && typeof state.config[configField] === 'object')
      ? state.config[configField] : {};
    const nextMap = Object.assign({}, prevMap);
    const cleaned = Array.isArray(clips) ? clips.filter(Boolean) : [];
    if (cleaned.length === 0) {
      delete nextMap[packId];
    } else {
      nextMap[packId] = cleaned;
    }
    state.config[configField] = nextMap;
    postNative({ type: 'updateConfig', patch: { [configField]: { [packId]: cleaned } } });
    updatePackMotionUI();
  }

  function getPackMotionState(pack) {
    const catalog = (pack && Array.isArray(pack.motionCatalog)) ? pack.motionCatalog : [];
    const allMap = (state.config && state.config.packIdleMotions && typeof state.config.packIdleMotions === 'object')
      ? state.config.packIdleMotions : {};
    const saved = allMap[pack.id] || { mode: 'default', pin: '', clips: [] };
    const savedMode = (saved.mode === 'pinned' && saved.pin) ? 'pinned'
      : (saved.mode === 'carousel' && Array.isArray(saved.clips) && saved.clips.length > 0 ? 'carousel' : 'default');
    const savedClips = Array.isArray(saved.clips)
      ? saved.clips.filter((id) => catalog.some((m) => m.id === id))
      : [];
    const effectiveSavedMode = (savedMode === 'carousel' && savedClips.length === 0) ? 'default' : savedMode;
    const activeEditMode = motionUiModes[pack.id] || effectiveSavedMode;
    const activeScene = motionSceneTabs[pack.id] || 'idle';
    const workClips = getPackPhaseClips(pack, 'packWorkMotions');
    const busyClips = getPackPhaseClips(pack, 'packBusyMotions');
    const defaultWorkClips = getDefaultPhasePool(pack, 'working');
    const defaultBusyClips = getDefaultPhasePool(pack, 'busy');
    let badgeText = '暂无动作库';
    let badgeClass = '';
    if (catalog.length > 0) {
      if (effectiveSavedMode === 'pinned') {
        const pinName = catalog.find((m) => m.id === saved.pin)?.name || saved.pin;
        badgeText = `📌 常驻：${pinName}`;
        badgeClass = 'is-pinned';
      } else if (effectiveSavedMode === 'carousel') {
        badgeText = `🔁 轮播 ${savedClips.length}/${catalog.length}`;
        badgeClass = 'is-carousel';
      } else {
        badgeText = `✨ 智能默认 · ${catalog.length} 动作`;
      }
      if (workClips.length > 0) badgeText += ` · ⚡${workClips.length}`;
      if (busyClips.length > 0) badgeText += ` · 🔥${busyClips.length}`;
    }
    return {
      catalog,
      allMap,
      saved,
      savedMode: effectiveSavedMode,
      savedClips,
      activeEditMode,
      activeScene,
      workClips,
      busyClips,
      defaultWorkClips,
      defaultBusyClips,
      badgeText,
      badgeClass
    };
  }

  function savePackMotionCfg(packId, nextEntry) {
    const allMap = (state.config && state.config.packIdleMotions && typeof state.config.packIdleMotions === 'object')
      ? state.config.packIdleMotions : {};
    const nextMap = Object.assign({}, allMap);
    if (!nextEntry || nextEntry.mode === 'default') {
      delete nextMap[packId];
    } else {
      nextMap[packId] = nextEntry;
    }
    state.config.packIdleMotions = nextMap;
    postNative({ type: 'updateConfig', patch: { packIdleMotions: { [packId]: nextEntry || { mode: 'default' } } } });
    updatePackMotionUI();
  }

  function renderPacks() {
    const grid = document.getElementById('pack-grid');
    if (!grid) return;
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const sorted = getSortedPacks();
    if (expandedMotionPackId === null) {
      expandedMotionPackId = state.config.packId || (sorted[0] && sorted[0].id) || '';
    } else if (expandedMotionPackId && !sorted.some((p) => p.id === expandedMotionPackId)) {
      expandedMotionPackId = '';
    }

    const sig = sorted.map((p) => `${p.id}|${p.name}|${p.previewUrl || ''}|${p.engine || ''}|${(p.motionCatalog || []).length}`).join(';;');
    if (sig !== lastPackGridSig) {
      lastPackGridSig = sig;
      grid.innerHTML = sorted.map((pack) => {
        const is3D = isPack3D(pack);
        const eng = (pack.engine || 'sprite').toLowerCase();
        const isVideo = eng === 'video';
        const engLabel = isVideo ? '🎬 电影级动作' : (is3D ? '3D VRM' : (eng === 'live2d' ? 'Live2D 真分层' : '2D 灵动'));
        const idleEntry = pack.states && pack.states.idle;
        const idleAsset = typeof idleEntry === 'string'
          ? idleEntry
          : (idleEntry && (idleEntry.asset || idleEntry.file));
        const rawEmoji = pack.emoji || (is3D ? '🧊' : '✨');
        const emoji = escapeHtml(rawEmoji);
        const safeIdleAsset = idleAsset
          ? String(idleAsset).split('/').filter((seg) => seg && seg !== '..' && seg !== '.').map(encodeURIComponent).join('/')
          : '';
        const previewSrc = pack.previewUrl
          ? sanitizePreviewUrl(pack.previewUrl, base)
          : (safeIdleAsset ? sanitizePreviewUrl(`/packs/${encodeURIComponent(pack.id)}/${safeIdleAsset}`, base) : '');
        const hasPreview = !!previewSrc;
        const thumbCornerBadge = isVideo
          ? `<span class="pack-thumb-badge">🎬 电影级</span>`
          : (is3D ? `<span class="pack-thumb-badge">3D VRM</span>` : '');
        const thumbHtml = hasPreview
          ? `<img class="pack-preview-img" src="${escapeHtml(previewSrc)}" loading="lazy" decoding="async" data-fallback-emoji="${emoji}" />${thumbCornerBadge}`
          : `<span style="font-size:32px;">${emoji}</span>${thumbCornerBadge}`;
        const filteredPackTags = (pack.tags || []).filter((t) => String(t).toUpperCase() !== '3D VRM').slice(0, 2);
        const engineTagHtml = isVideo
          ? `<span class="badge-3d-vrm">🎬 电影级真动作</span>`
          : (is3D ? `<span class="badge-3d-vrm">✦ 3D VRM</span>` : `<span class="tag">${escapeHtml(engLabel)}</span>`);
        const accCount = (pack.customization && Array.isArray(pack.customization.accessories))
          ? pack.customization.accessories.length
          : 0;
        const accTagHtml = accCount > 0 ? `<span class="tag">✨ ${accCount} 件 3D 配饰</span>` : '';
        const otherTagsHtml = filteredPackTags
          .map((t) => `<span class="tag">${escapeHtml(t)}</span>`)
          .join('');
        const subtitle = pack.tagline || pack.characterBio || `ID: ${pack.id} · ${pack.author || 'custom'}`;
        const hasCatalog = Array.isArray(pack.motionCatalog) && pack.motionCatalog.length > 0;
        const isCustomPack = String(pack.id || '').startsWith('custom-') || String(pack.id || '').startsWith('custom_');
        const delPackBtn = isCustomPack ? `<button type="button" class="custom-del-btn" data-del-pack="${escapeHtml(pack.id)}">删除</button>` : '';
        return `
          <div class="pack-card" data-pack="${escapeHtml(pack.id)}">
            <div class="pack-card-main">
              <div class="pack-thumb" style="width:74px;height:74px;">${thumbHtml}</div>
              <div style="flex:1; min-width:0;">
                <div class="choice-top" style="margin-bottom:4px;">
                  <div class="choice-name" style="font-size:13.5px;"><span>${emoji}</span><span>${escapeHtml(pack.name)}</span></div>
                  <div style="display:flex; gap:6px; align-items:center;">${delPackBtn}<span class="check-pill">使用中</span></div>
                </div>
                <div class="choice-desc" style="margin-bottom:6px;">${escapeHtml(subtitle)}</div>
                <div class="tag-row" style="margin-bottom:0; align-items:center;">
                  ${engineTagHtml}${accTagHtml}${otherTagsHtml}
                </div>
              </div>
            </div>
            <div class="pack-card-footer">
              <span class="pack-mode-pill" data-motion-badge="${escapeHtml(pack.id)}"></span>
              ${hasCatalog ? `<button type="button" class="pack-motion-btn" data-motion-toggle="${escapeHtml(pack.id)}">🔁 轮播 / 多选</button>` : ''}
            </div>
          </div>
        `;
      }).join('');

      grid.querySelectorAll('img.pack-preview-img').forEach((img) => {
        img.addEventListener('error', () => {
          if (img.dataset.fallbackApplied) return;
          img.dataset.fallbackApplied = '1';
          img.style.display = 'none';
          const span = document.createElement('span');
          span.style.fontSize = '32px';
          span.textContent = img.getAttribute('data-fallback-emoji') || '✨';
          img.parentElement?.insertBefore(span, img.parentElement.firstChild);
        });
      });

      grid.querySelectorAll('.pack-card').forEach((card) => {
        card.onclick = () => {
          const packId = card.getAttribute('data-pack');
          state.config.packId = packId;
          expandedMotionPackId = packId;
          updatePackMotionUI();
          postNative({ type: 'updateConfig', patch: { packId } });
        };
      });

      grid.querySelectorAll('.pack-motion-btn').forEach((btn) => {
        btn.onclick = (ev) => {
          ev.stopPropagation();
          const packId = btn.getAttribute('data-motion-toggle');
          expandedMotionPackId = (expandedMotionPackId === packId) ? '' : packId;
          updatePackMotionUI();
        };
      });

      grid.querySelectorAll('[data-del-pack]').forEach((btn) => {
        btn.onclick = async (ev) => {
          ev.stopPropagation();
          const packId = btn.getAttribute('data-del-pack');
          if (!packId) return;
          const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
          try {
            const resp = await fetch(`${base}/api/packs/${encodeURIComponent(packId)}`, { method: 'DELETE' });
            if (resp.ok) {
              setImport3DStatus(`🗑️ 已删除自定义素材包`, 'ok');
              postNative({ type: 'refreshCatalog' });
            } else {
              const d = await resp.json().catch(() => ({}));
              setImport3DStatus(`⚠️ ${d.error || '删除失败'}`, 'err');
            }
          } catch (err) {
            setImport3DStatus(`⚠️ 删除失败：${err.message || '网络错误'}`, 'err');
          }
        };
      });
    }

    updatePackMotionUI();
  }

  function updatePackMotionUI() {
    const grid = document.getElementById('pack-grid');
    if (!grid) return;
    const sorted = getSortedPacks();
    const cards = Array.from(grid.querySelectorAll('.pack-card'));

    sorted.forEach((pack) => {
      const ms = getPackMotionState(pack);
      const card = cards.find((c) => c.getAttribute('data-pack') === pack.id);
      if (!card) return;
      card.classList.toggle('selected', pack.id === state.config.packId);
      const isDrawerOpen = expandedMotionPackId === pack.id && ms.catalog.length > 0;
      card.classList.toggle('drawer-open', isDrawerOpen);

      const badgeEl = card.querySelector('[data-motion-badge]');
      if (badgeEl) {
        badgeEl.textContent = ms.badgeText;
        badgeEl.title = ms.badgeText;
        badgeEl.className = `pack-mode-pill ${ms.badgeClass}`.trim();
      }
      const btnEl = card.querySelector('[data-motion-toggle]');
      if (btnEl) {
        btnEl.classList.toggle('active', isDrawerOpen);
        btnEl.textContent = isDrawerOpen ? '收起 ▲' : '🔁 轮播 / 多选';
      }
    });

    renderMotionPreview();
  }

  function getGlobalSpeedMultiplier() {
    const m = (state.config && state.config.motionSpeed) || 'lively';
    if (m === 'calm') return 0.85;
    if (m === 'fast') return 1.18;
    return 1.0;
  }

  function getDefaultClipSpeed(pack, clipId) {
    const raw = pack && pack.clipSpeeds && Number(pack.clipSpeeds[clipId]);
    if (Number.isFinite(raw) && raw > 0) return Math.round(raw * 100) / 100;
    return clipId === 'idle' || clipId === 'sleeping' ? 1.0 : 1.15;
  }

  function getCustomClipSpeed(packId, clipId) {
    const map = state.config && state.config.packClipSpeeds && state.config.packClipSpeeds[packId];
    const raw = map && Number(map[clipId]);
    return (Number.isFinite(raw) && raw > 0) ? Math.round(raw * 100) / 100 : null;
  }

  function getEffectiveClipSpeed(pack, clipId) {
    const custom = getCustomClipSpeed(pack.id, clipId);
    return custom !== null ? custom : getDefaultClipSpeed(pack, clipId);
  }

  function getEffectivePlaybackRate(pack, clipId) {
    return Math.max(0.5, Math.min(2.5, getEffectiveClipSpeed(pack, clipId) * getGlobalSpeedMultiplier()));
  }

  // --- Custom Signature Clips (packSignatureClips) ---
  function getDefaultSignaturePool(pack) {
    if (!pack) return [];
    const catalog = Array.isArray(pack.motionCatalog) ? pack.motionCatalog : [];
    const raw = (Array.isArray(pack.dailyIdlePool) ? pack.dailyIdlePool : [])
      .filter((id) => catalog.some((m) => m.id === id));
    if (raw.length > 0) return raw;
    return catalog.filter((m) => m.category === 'signature').map((m) => m.id);
  }

  function hasCustomSignaturePool(packId) {
    const arr = state.config && state.config.packSignatureClips && state.config.packSignatureClips[packId];
    return Array.isArray(arr) && arr.length > 0;
  }

  function getEffectiveSignaturePool(pack) {
    if (!pack) return [];
    const catalog = Array.isArray(pack.motionCatalog) ? pack.motionCatalog : [];
    const custom = state.config && state.config.packSignatureClips && state.config.packSignatureClips[pack.id];
    if (Array.isArray(custom) && custom.length > 0) {
      const valid = custom.filter((id) => catalog.some((m) => m.id === id));
      if (valid.length > 0) return valid;
    }
    return getDefaultSignaturePool(pack);
  }

  function toggleSignatureClip(pack, clipId) {
    if (!pack || !clipId) return;
    const current = getEffectiveSignaturePool(pack).slice();
    const idx = current.indexOf(clipId);
    if (idx >= 0) {
      if (current.length <= 1) return; // Keep at least 1 signature motion in default pool
      current.splice(idx, 1);
    } else {
      current.push(clipId);
    }
    const def = getDefaultSignaturePool(pack);
    const sameAsDefault = current.length === def.length && current.every((id) => def.includes(id));

    const allSigs = Object.assign({}, state.config.packSignatureClips || {});
    if (sameAsDefault) {
      delete allSigs[pack.id];
    } else {
      allSigs[pack.id] = current;
    }
    state.config.packSignatureClips = allSigs;
    postNative({
      type: 'updateConfig',
      patch: { packSignatureClips: { [pack.id]: sameAsDefault ? [] : current } }
    });
    updatePackMotionUI();
  }

  function resetSignaturePool(pack) {
    if (!pack) return;
    const allSigs = Object.assign({}, state.config.packSignatureClips || {});
    delete allSigs[pack.id];
    state.config.packSignatureClips = allSigs;
    postNative({
      type: 'updateConfig',
      patch: { packSignatureClips: { [pack.id]: [] } }
    });
    updatePackMotionUI();
  }

  // --- Inline Card Video Player (Stacked-Alpha WebGL2, Cached Blob URLs, Frame-Exact Draw Loop) ---
  const PREVIEW_BLOB_CACHE_MAX = 8;
  const previewBlobCache = new Map(); // key: `${packId}/${rel}` -> blobUrl (LRU order)

  function getCachedPreviewBlob(key) {
    if (!previewBlobCache.has(key)) return '';
    const url = previewBlobCache.get(key);
    previewBlobCache.delete(key);
    previewBlobCache.set(key, url);
    return url;
  }

  function putCachedPreviewBlob(key, blobUrl) {
    if (previewBlobCache.has(key)) {
      const old = previewBlobCache.get(key);
      if (old && old !== blobUrl) {
        try { URL.revokeObjectURL(old); } catch {}
      }
      previewBlobCache.delete(key);
    }
    previewBlobCache.set(key, blobUrl);
    while (previewBlobCache.size > PREVIEW_BLOB_CACHE_MAX) {
      const oldestKey = previewBlobCache.keys().next().value;
      const oldestUrl = previewBlobCache.get(oldestKey);
      previewBlobCache.delete(oldestKey);
      if (oldestUrl) {
        try { URL.revokeObjectURL(oldestUrl); } catch {}
      }
    }
  }

  window.addEventListener('beforeunload', () => {
    for (const url of previewBlobCache.values()) {
      try { URL.revokeObjectURL(url); } catch {}
    }
    previewBlobCache.clear();
  });

  const inlinePreview = {
    packId: '',
    clip: '',
    paused: false,
    hasFrame: false,
    reqId: '',
    cacheKey: '',
    video: null,
    canvas: null,
    gl: null,
    prog: null,
    tex: null,
    rafId: 0,
    rvfcId: 0,
    resumeLoop: null,
    cardEl: null
  };
  let previewReqSeq = 0;

  function syncDesktopPetMotion(pack, clipId, label) {
    if (!pack || !clipId) return;
    if (pack.id === state.config.packId) {
      postNative({
        type: 'playMotion',
        clip: clipId,
        label: label || clipId,
        packId: pack.id
      });
    }
  }

  function updateInlineCardButtonState() {
    const drawer = document.getElementById('pack-motion-drawer');
    if (!drawer) return;
    drawer.querySelectorAll('.motion-chip-btn').forEach((card) => {
      const c = card.getAttribute('data-clip');
      const isThis = inlinePreview.packId === drawer.getAttribute('data-drawer-pack') && inlinePreview.clip === c && (!!inlinePreview.video || !!inlinePreview.reqId);
      // Only hide the static thumbnail AFTER the first decoded video frame has actually rendered (prevents blank white box)
      card.classList.toggle('is-video-active', isThis && inlinePreview.hasFrame);
      const pbtn = card.querySelector('[data-play-toggle]');
      if (pbtn) {
        pbtn.classList.toggle('is-playing', isThis && !inlinePreview.paused);
        pbtn.classList.toggle('is-paused', isThis && inlinePreview.paused);
        pbtn.textContent = (isThis && !inlinePreview.paused) ? '⏸' : '▶';
        pbtn.title = (isThis && !inlinePreview.paused) ? '暂停预览' : (isThis ? '继续按当前倍速播放' : '在卡片内按当前倍速播放预览');
      }
    });
  }

  function cancelPreviewFrameLoop() {
    if (inlinePreview.rafId) {
      cancelAnimationFrame(inlinePreview.rafId);
      inlinePreview.rafId = 0;
    }
    if (inlinePreview.rvfcId && inlinePreview.video && typeof inlinePreview.video.cancelVideoFrameCallback === 'function') {
      try { inlinePreview.video.cancelVideoFrameCallback(inlinePreview.rvfcId); } catch {}
      inlinePreview.rvfcId = 0;
    }
  }

  function stopInlineVideoPreview() {
    cancelPreviewFrameLoop();
    if (inlinePreview.video) {
      try {
        inlinePreview.video.pause();
        inlinePreview.video.removeAttribute('src');
        inlinePreview.video.load();
        if (inlinePreview.video.parentElement) inlinePreview.video.remove();
      } catch {}
      inlinePreview.video = null;
    }
    if (inlinePreview.canvas && inlinePreview.canvas.parentElement) {
      inlinePreview.canvas.remove();
    }
    inlinePreview.canvas = null;
    inlinePreview.gl = null;
    inlinePreview.prog = null;
    inlinePreview.tex = null;
    inlinePreview.resumeLoop = null;
    inlinePreview.cardEl = null;
    inlinePreview.packId = '';
    inlinePreview.clip = '';
    inlinePreview.reqId = '';
    inlinePreview.cacheKey = '';
    inlinePreview.hasFrame = false;
    inlinePreview.paused = false;
    updateInlineCardButtonState();
  }

  function resolveInlineVideoRel(pack, clipId) {
    return ((pack && pack.videos && pack.videos[clipId]) || `videos/${clipId}.mp4`).replace(/^\/+/, '');
  }

  function resolveInlineVideoUrl(pack, clipId) {
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const rel = resolveInlineVideoRel(pack, clipId);
    if (/^https?:\/\//i.test(rel)) return rel;
    return `${base}/packs/${encodeURIComponent(pack.id)}/${rel}`;
  }

  async function base64ToBlobUrlAsync(b64, mimeType) {
    const mime = mimeType || 'video/mp4';
    try {
      const resp = await fetch(`data:${mime};base64,${b64}`);
      const blob = await resp.blob();
      return URL.createObjectURL(blob);
    } catch {
      const bin = atob(b64);
      const len = bin.length;
      const bytes = new Uint8Array(len);
      for (let i = 0; i < len; i++) {
        bytes[i] = bin.charCodeAt(i);
      }
      return URL.createObjectURL(new Blob([bytes], { type: mime }));
    }
  }

  function initStackedCanvasGL(canvas) {
    const gl = canvas.getContext('webgl2', { alpha: true, premultipliedAlpha: true, antialias: true });
    if (!gl) return null;
    const vsSrc = `#version 300 es
      const vec2 POS[4] = vec2[](vec2(-1.0,-1.0), vec2(1.0,-1.0), vec2(-1.0,1.0), vec2(1.0,1.0));
      const vec2 UV[4]  = vec2[](vec2(0.0,1.0), vec2(1.0,1.0), vec2(0.0,0.0), vec2(1.0,0.0));
      out vec2 vUv;
      void main() { gl_Position = vec4(POS[gl_VertexID], 0.0, 1.0); vUv = UV[gl_VertexID]; }`;
    const fsSrc = `#version 300 es
      precision mediump float;
      in vec2 vUv;
      uniform sampler2D uTex;
      out vec4 outColor;
      void main() {
        vec3 rgb = texture(uTex, vec2(vUv.x, vUv.y * 0.5)).rgb;
        float a = smoothstep(0.04, 0.96, texture(uTex, vec2(vUv.x, 0.5 + vUv.y * 0.5)).r);
        outColor = vec4(rgb * a, a);
      }`;
    const comp = (type, src) => {
      const sh = gl.createShader(type);
      gl.shaderSource(sh, src);
      gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
        gl.deleteShader(sh);
        return null;
      }
      return sh;
    };
    const vs = comp(gl.VERTEX_SHADER, vsSrc);
    const fs = comp(gl.FRAGMENT_SHADER, fsSrc);
    if (!vs || !fs) return null;
    const prog = gl.createProgram();
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      gl.deleteProgram(prog);
      return null;
    }
    const tex = gl.createTexture();
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.useProgram(prog);
    const uTexLoc = gl.getUniformLocation(prog, 'uTex');
    if (uTexLoc) gl.uniform1i(uTexLoc, 0);
    gl.enable(gl.BLEND);
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    return { gl, prog, tex };
  }

  function mountInlineVideoPlayback(pack, clipId, cardEl, mediaEl, videoSrc, isBlob) {
    const canvas = document.createElement('canvas');
    canvas.className = 'motion-live-canvas';
    canvas.width = 160;
    canvas.height = 160;
    mediaEl.appendChild(canvas);

    const video = document.createElement('video');
    video.muted = true;
    video.loop = true;
    video.playsInline = true;
    if (!isBlob) {
      video.crossOrigin = 'anonymous';
    }
    video.preload = 'auto';
    // Keep video attached in DOM (1px invisible) so macOS WebKit never throttles off-DOM decoding
    video.style.cssText = 'position:absolute;left:0;top:0;width:1px;height:1px;opacity:0.001;pointer-events:none;';
    mediaEl.appendChild(video);

    video.playbackRate = getEffectivePlaybackRate(pack, clipId);
    video.src = videoSrc;

    let glCtx = initStackedCanvasGL(canvas);
    let ctx2d = glCtx ? null : canvas.getContext('2d');
    let scratch2d = null;
    let scratchCtx = null;

    inlinePreview.video = video;
    inlinePreview.canvas = canvas;
    inlinePreview.gl = glCtx ? glCtx.gl : null;
    inlinePreview.prog = glCtx ? glCtx.prog : null;
    inlinePreview.tex = glCtx ? glCtx.tex : null;

    const drawStacked2D = () => {
      if (!ctx2d || video.videoWidth <= 0 || video.videoHeight <= 0) return false;
      const cw = canvas.width;
      const ch = canvas.height;
      if (!scratch2d) {
        scratch2d = document.createElement('canvas');
        scratch2d.width = cw;
        scratch2d.height = ch * 2;
        scratchCtx = scratch2d.getContext('2d', { willReadFrequently: true });
      }
      if (!scratchCtx) return false;
      scratchCtx.drawImage(video, 0, 0, cw, ch * 2);
      const rgbImg = scratchCtx.getImageData(0, 0, cw, ch);
      const alphaImg = scratchCtx.getImageData(0, ch, cw, ch);
      const rd = rgbImg.data;
      const ad = alphaImg.data;
      for (let i = 0; i < rd.length; i += 4) {
        rd[i + 3] = ad[i];
      }
      ctx2d.clearRect(0, 0, cw, ch);
      ctx2d.putImageData(rgbImg, 0, 0);
      return true;
    };

    let lastDrawnTime = -1;
    const renderCurrentFrame = (force) => {
      if (inlinePreview.video !== video) return false;
      if (video.readyState < 2 || video.videoWidth <= 0 || video.videoHeight <= 0) return false;
      const curT = video.currentTime;
      if (!force && inlinePreview.hasFrame && curT === lastDrawnTime) return false;
      let drew = false;
      if (glCtx) {
        try {
          const { gl, prog, tex } = glCtx;
          gl.viewport(0, 0, canvas.width, canvas.height);
          gl.clearColor(0, 0, 0, 0);
          gl.clear(gl.COLOR_BUFFER_BIT);
          gl.activeTexture(gl.TEXTURE0);
          gl.bindTexture(gl.TEXTURE_2D, tex);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, video);
          gl.useProgram(prog);
          gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
          drew = true;
        } catch {
          glCtx = null;
          ctx2d = canvas.getContext('2d');
        }
      }
      if (!drew && ctx2d) {
        try {
          drew = drawStacked2D();
        } catch {}
      }
      if (drew) {
        lastDrawnTime = curT;
        if (!inlinePreview.hasFrame) {
          inlinePreview.hasFrame = true;
          updateInlineCardButtonState();
        }
      }
      return drew;
    };

    const useRVFC = typeof video.requestVideoFrameCallback === 'function';
    const scheduleNextFrame = () => {
      if (inlinePreview.video !== video || inlinePreview.paused) return;
      if (useRVFC) {
        inlinePreview.rvfcId = video.requestVideoFrameCallback(() => {
          inlinePreview.rvfcId = 0;
          if (inlinePreview.video !== video || inlinePreview.paused) return;
          renderCurrentFrame(false);
          scheduleNextFrame();
        });
      } else {
        inlinePreview.rafId = requestAnimationFrame(() => {
          inlinePreview.rafId = 0;
          if (inlinePreview.video !== video || inlinePreview.paused) return;
          renderCurrentFrame(false);
          scheduleNextFrame();
        });
      }
    };

    inlinePreview.resumeLoop = () => {
      cancelPreviewFrameLoop();
      renderCurrentFrame(false);
      scheduleNextFrame();
    };

    video.onloadedmetadata = () => {
      if (inlinePreview.video !== video) return;
      video.playbackRate = getEffectivePlaybackRate(pack, clipId);
    };
    video.onloadeddata = () => {
      if (inlinePreview.video !== video) return;
      renderCurrentFrame(true);
    };
    video.onerror = () => {
      if (inlinePreview.video !== video) return;
      stopInlineVideoPreview();
      if (typeof showToast === 'function') showToast('该动作视频预览加载失败', true);
    };
    video.play().catch(() => {});
    scheduleNextFrame();
    updateInlineCardButtonState();
  }

  function startInlineVideoPreview(pack, clipId, cardEl) {
    if (!pack || !clipId || !cardEl) return;
    const mediaEl = cardEl.querySelector('.motion-thumb-media');
    if (!mediaEl) return;

    // If same card already mounted, just sync rate and resume
    if (inlinePreview.packId === pack.id && inlinePreview.clip === clipId && inlinePreview.video) {
      inlinePreview.video.playbackRate = getEffectivePlaybackRate(pack, clipId);
      if (inlinePreview.paused) {
        inlinePreview.paused = false;
        inlinePreview.video.play().catch(() => {});
        if (inlinePreview.resumeLoop) inlinePreview.resumeLoop();
        updateInlineCardButtonState();
      }
      return;
    }

    stopInlineVideoPreview();

    const rel = resolveInlineVideoRel(pack, clipId);
    const cacheKey = `${pack.id}/${rel}`;
    inlinePreview.packId = pack.id;
    inlinePreview.clip = clipId;
    inlinePreview.paused = false;
    inlinePreview.hasFrame = false;
    inlinePreview.cacheKey = cacheKey;
    inlinePreview.cardEl = cardEl;

    // On macOS WKWebView (file:// origin), reuse LRU Blob URL cache first (0ms),
    // otherwise fetch via native Swift bridge -> async Blob decode.
    if (bridge && !window.__AGY_PET_PLATFORM__) {
      const cachedUrl = getCachedPreviewBlob(cacheKey);
      if (cachedUrl) {
        mountInlineVideoPlayback(pack, clipId, cardEl, mediaEl, cachedUrl, true);
        return;
      }
      const reqId = `pv-${++previewReqSeq}`;
      inlinePreview.reqId = reqId;
      updateInlineCardButtonState();
      postNative({
        type: 'loadPreviewVideo',
        reqId,
        packId: pack.id,
        rel
      });
      return;
    }

    mountInlineVideoPlayback(pack, clipId, cardEl, mediaEl, resolveInlineVideoUrl(pack, clipId), false);
  }

  function onPreviewVideoData(reqId, b64, errMsg) {
    if (!reqId || inlinePreview.reqId !== reqId) return;
    const cardEl = inlinePreview.cardEl;
    const pack = (state.packs || []).find((p) => p.id === inlinePreview.packId);
    const clipId = inlinePreview.clip;
    const cacheKey = inlinePreview.cacheKey;
    const mediaEl = cardEl && cardEl.querySelector('.motion-thumb-media');
    if (!cardEl || !pack || !mediaEl || !b64) {
      stopInlineVideoPreview();
      if (typeof showToast === 'function') showToast(errMsg || '动作视频加载失败', true);
      return;
    }
    base64ToBlobUrlAsync(b64, 'video/mp4').then((blobUrl) => {
      if (cacheKey) {
        putCachedPreviewBlob(cacheKey, blobUrl);
      }
      if (inlinePreview.reqId !== reqId || inlinePreview.cardEl !== cardEl) {
        return;
      }
      mountInlineVideoPlayback(pack, clipId, cardEl, mediaEl, blobUrl, true);
    }).catch(() => {
      if (inlinePreview.reqId === reqId) {
        stopInlineVideoPreview();
        if (typeof showToast === 'function') showToast('动作视频解码失败', true);
      }
    });
  }

  // Returns true if now playing (or loading to play), false if paused.
  function toggleInlineVideoPreview(pack, clipId, cardEl) {
    if (inlinePreview.packId === pack.id && inlinePreview.clip === clipId && inlinePreview.video) {
      if (inlinePreview.paused) {
        inlinePreview.paused = false;
        inlinePreview.video.playbackRate = getEffectivePlaybackRate(pack, clipId);
        inlinePreview.video.play().catch(() => {});
        if (inlinePreview.resumeLoop) inlinePreview.resumeLoop();
        updateInlineCardButtonState();
        return true;
      } else {
        inlinePreview.paused = true;
        cancelPreviewFrameLoop();
        inlinePreview.video.pause();
        updateInlineCardButtonState();
        return false;
      }
    }
    startInlineVideoPreview(pack, clipId, cardEl);
    return true;
  }

  function syncInlinePreviewSpeedFor(pack, clipId, autoStartCardEl) {
    if (inlinePreview.packId === pack.id && inlinePreview.clip === clipId && inlinePreview.video) {
      inlinePreview.video.playbackRate = getEffectivePlaybackRate(pack, clipId);
      if (inlinePreview.paused) {
        inlinePreview.paused = false;
        inlinePreview.video.play().catch(() => {});
        if (inlinePreview.resumeLoop) inlinePreview.resumeLoop();
        updateInlineCardButtonState();
      }
      return;
    }
    if (autoStartCardEl) {
      startInlineVideoPreview(pack, clipId, autoStartCardEl);
    }
  }

  function saveClipSpeed(pack, clipId, nextSpeed, label, cardEl) {
    if (!pack || !clipId) return;
    const defSpd = getDefaultClipSpeed(pack, clipId);
    const rounded = nextSpeed <= 0
      ? 0
      : Math.round(Math.max(0.6, Math.min(2.2, nextSpeed)) * 100) / 100;
    const isReset = rounded <= 0 || Math.abs(rounded - defSpd) < 0.005;

    const allSpeeds = Object.assign({}, state.config.packClipSpeeds || {});
    const packMap = Object.assign({}, allSpeeds[pack.id] || {});
    if (isReset) {
      delete packMap[clipId];
    } else {
      packMap[clipId] = rounded;
    }
    if (Object.keys(packMap).length === 0) {
      delete allSpeeds[pack.id];
    } else {
      allSpeeds[pack.id] = packMap;
    }
    state.config.packClipSpeeds = allSpeeds;

    const patchVal = isReset ? 0 : rounded;
    postNative({
      type: 'updateConfig',
      patch: { packClipSpeeds: { [pack.id]: { [clipId]: patchVal } } }
    });
    updatePackMotionUI();
    syncInlinePreviewSpeedFor(pack, clipId, cardEl);

    const finalSpd = isReset ? defSpd : rounded;
    if (pack.id === state.config.packId) {
      postNative({
        type: 'playMotion',
        clip: clipId,
        label: `${label || clipId} (${finalSpd.toFixed(2)}×)`,
        packId: pack.id
      });
    }
  }

  function resetAllClipSpeeds(pack) {
    if (!pack) return;
    const allSpeeds = Object.assign({}, state.config.packClipSpeeds || {});
    delete allSpeeds[pack.id];
    state.config.packClipSpeeds = allSpeeds;
    postNative({
      type: 'updateConfig',
      patch: { packClipSpeeds: { [pack.id]: {} } }
    });
    updatePackMotionUI();
    if (inlinePreview.packId === pack.id && inlinePreview.clip && inlinePreview.video) {
      inlinePreview.video.playbackRate = getEffectivePlaybackRate(pack, inlinePreview.clip);
    }
  }

  let lastDrawerCardsSig = '';

  function renderMotionPreview() {
    const grid = document.getElementById('pack-grid');
    if (!grid) return;
    let drawer = document.getElementById('pack-motion-drawer');
    const sorted = getSortedPacks();
    const targetIdx = sorted.findIndex((p) => p.id === expandedMotionPackId);
    const targetPack = targetIdx >= 0 ? sorted[targetIdx] : null;
    const ms = targetPack ? getPackMotionState(targetPack) : null;

    if (!targetPack || !ms || !ms.catalog.length) {
      stopInlineVideoPreview();
      if (drawer) drawer.remove();
      lastDrawerCardsSig = '';
      return;
    }

    const cards = Array.from(grid.querySelectorAll('.pack-card'));
    const rowEndIdx = (targetIdx % 2 === 0 && targetIdx + 1 < cards.length) ? targetIdx + 1 : targetIdx;
    const anchorCard = cards[rowEndIdx];
    if (!anchorCard) return;

    if (!drawer) {
      drawer = document.createElement('div');
      drawer.id = 'pack-motion-drawer';
      drawer.className = 'pack-motion-drawer';
      lastDrawerCardsSig = '';
    }
    if (anchorCard.nextElementSibling !== drawer) {
      anchorCard.insertAdjacentElement('afterend', drawer);
    }

    const {
      catalog,
      saved,
      savedMode,
      savedClips,
      activeEditMode,
      activeScene,
      workClips,
      busyClips,
      defaultWorkClips,
      defaultBusyClips
    } = ms;
    const isCurrentActivePack = targetPack.id === state.config.packId;
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const dailyPool = getEffectiveSignaturePool(targetPack);
    const customSigsActive = hasCustomSignaturePool(targetPack.id);

    const idleBadge = savedMode === 'pinned'
      ? `待机常驻：${catalog.find((m) => m.id === saved.pin)?.name || saved.pin}`
      : (savedMode === 'carousel' ? `待机轮播 ${savedClips.length}/${catalog.length}` : '待机智能默认');
    const badge = activeScene === 'working'
      ? (workClips.length > 0 ? `任务执行轮播 ${workClips.length}/${catalog.length}` : `任务执行默认 ${defaultWorkClips.length} 动作`)
      : (activeScene === 'busy'
        ? (busyClips.length > 0 ? `繁忙轮播 ${busyClips.length}/${catalog.length}` : `繁忙默认 ${defaultBusyClips.length} 动作`)
        : idleBadge);

    let subText = '';
    if (activeScene === 'working') {
      subText = workClips.length > 0
        ? `任务执行中（自选轮播）：已勾选 ${workClips.length}/${catalog.length} 个动作，单任务执行时按编号顺序轮播，每个动作完整播放完再切下一个`
        : '任务执行中（默认）：单任务执行时使用角色默认动作，每个动作完整播放完再切下一个；点击下方任意卡片即可自选多个轮播动作';
    } else if (activeScene === 'busy') {
      subText = busyClips.length > 0
        ? `繁忙中（自选轮播）：已勾选 ${busyClips.length}/${catalog.length} 个动作，同时运行 2 个及以上任务时按编号顺序轮播，每个动作完整播完再切下一个`
        : '繁忙中（默认）：同时运行 2 个及以上任务时使用角色默认繁忙动作，每个动作完整播完再切下一个；点击下方任意卡片即可自选多个轮播动作';
    } else if (activeEditMode === 'pinned') {
      subText = '常驻模式：点击下方任意 1 个动作缩略图，该角色待机时将一直循环该动作';
    } else if (activeEditMode === 'carousel') {
      subText = savedClips.length > 0
        ? `多选轮播模式：已勾选 ${savedClips.length}/${catalog.length} 个动作，每个动作播完后平滑切换下一个`
        : '多选轮播模式：点击下方动作缩略图逐个勾选 / 取消勾选，或用上方快捷按钮批量选择';
    } else {
      subText = '智能默认：待机自动穿插「招牌」动作；点卡片或 ▶ 可按当前倍速播放/暂停，点左上角「招牌」可自定义招牌列表';
    }

    const cardsSig = `${targetPack.id}|${catalog.map((m) => m.id).join(',')}`;
    drawer.setAttribute('data-drawer-pack', targetPack.id);

    // Build drawer shell + thumbnail images only when switching target pack/catalog so toggling checkboxes never flickers thumbnails.
    if (cardsSig !== lastDrawerCardsSig || !drawer.querySelector('#motion-preview-grid')) {
      stopInlineVideoPreview();
      lastDrawerCardsSig = cardsSig;
      drawer.innerHTML = `
        <div class="pack-drawer-head">
          <div>
            <div class="pack-drawer-badges">
              <span class="panel-label" id="motion-drawer-title" style="margin:0;"></span>
              <span class="pack-live-tag" id="motion-drawer-live"></span>
            </div>
            <div class="sw-sub" id="motion-drawer-sub" style="margin-top:3px;"></div>
          </div>
          <div style="display:flex; gap:6px; align-items:center; flex-wrap:wrap;">
            <button type="button" class="secondary-btn" id="btn-motion-reset-sigs" style="padding:5px 10px; font-size:11.5px; display:none;">↺ 恢复默认招牌</button>
            <button type="button" class="secondary-btn" id="btn-motion-reset-speeds" style="padding:5px 10px; font-size:11.5px; display:none;">↺ 恢复默认倍速</button>
            <button type="button" class="secondary-btn" id="btn-motion-theater" style="padding:5px 10px; font-size:11.5px;"></button>
            <button type="button" class="secondary-btn" id="btn-motion-close" style="padding:5px 10px; font-size:11.5px;">收起</button>
          </div>
        </div>
        <div id="motion-scene-bar" class="motion-scene-bar"></div>
        <div id="motion-mode-bar" style="display:flex; flex-wrap:wrap; align-items:center; gap:6px; margin-top:8px;"></div>
        <div class="motion-thumb-grid" id="motion-preview-grid">
          ${catalog.map((m) => {
            const thumbSrc = sanitizePreviewUrl(`/packs/${encodeURIComponent(targetPack.id)}/thumbs/${encodeURIComponent(m.id)}.png`, base);
            const emoji = escapeHtml(m.emoji || '✨');
            return `
              <div role="button" tabindex="0" class="motion-thumb-card motion-chip-btn" data-clip="${escapeHtml(m.id)}" data-label="${escapeHtml(m.name)}" data-sig="${m.category === 'signature' ? '1' : ''}">
                <div class="motion-thumb-media">
                  <img class="motion-thumb-img" src="${escapeHtml(thumbSrc)}" loading="lazy" decoding="async" alt="${escapeHtml(m.name)}" data-fallback-emoji="${emoji}" />
                  <span class="motion-thumb-badge" data-clip-badge="${escapeHtml(m.id)}"></span>
                  <span class="motion-speed-dot" title="已自定义倍速"></span>
                  <button type="button" class="motion-play-btn" data-play-toggle="${escapeHtml(m.id)}" title="按当前倍速播放/暂停预览">▶</button>
                </div>
                <div class="motion-thumb-label">${emoji} ${escapeHtml(m.name)}</div>
                <div class="motion-speed-bar" data-speed-bar="${escapeHtml(m.id)}">
                  <button type="button" class="motion-speed-btn" data-speed-step="-0.1" title="放慢 0.1×">−</button>
                  <button type="button" class="motion-speed-val" data-speed-reset="1" title="双击恢复默认倍速">1.00×</button>
                  <button type="button" class="motion-speed-btn" data-speed-step="0.1" title="加快 0.1×">+</button>
                </div>
              </div>
            `;
          }).join('')}
        </div>
      `;
      drawer.querySelectorAll('img.motion-thumb-img').forEach((img) => {
        img.addEventListener('error', () => {
          if (img.dataset.fallbackApplied) return;
          img.dataset.fallbackApplied = '1';
          img.style.display = 'none';
          const span = document.createElement('span');
          span.className = 'motion-thumb-fallback';
          span.textContent = img.getAttribute('data-fallback-emoji') || '✨';
          img.parentElement?.appendChild(span);
        });
      });
    }

    const titleEl = drawer.querySelector('#motion-drawer-title');
    if (titleEl) {
      titleEl.textContent = `🎬 ${targetPack.emoji || '✨'} ${targetPack.selfName || targetPack.name} · 共 ${catalog.length} 个动作（${badge}）`;
    }
    const liveEl = drawer.querySelector('#motion-drawer-live');
    if (liveEl) {
      liveEl.textContent = isCurrentActivePack ? '桌面使用中 · 实时生效' : '预设保存 · 切换后生效';
      liveEl.className = `pack-live-tag ${isCurrentActivePack ? '' : 'preset'}`.trim();
    }
    const subEl = drawer.querySelector('#motion-drawer-sub');
    if (subEl) subEl.textContent = subText;

    const resetSigsBtn = drawer.querySelector('#btn-motion-reset-sigs');
    if (resetSigsBtn) {
      resetSigsBtn.style.display = (activeScene === 'idle' && customSigsActive) ? '' : 'none';
      resetSigsBtn.textContent = `↺ 恢复默认招牌 (${dailyPool.length})`;
      resetSigsBtn.onclick = () => resetSignaturePool(targetPack);
    }

    const customSpeedCount = catalog.filter((m) => getCustomClipSpeed(targetPack.id, m.id) !== null).length;
    const resetSpeedsBtn = drawer.querySelector('#btn-motion-reset-speeds');
    if (resetSpeedsBtn) {
      resetSpeedsBtn.style.display = customSpeedCount > 0 ? '' : 'none';
      resetSpeedsBtn.textContent = `↺ 恢复默认倍速 (${customSpeedCount})`;
      resetSpeedsBtn.onclick = () => resetAllClipSpeeds(targetPack);
    }

    const theaterBtn = drawer.querySelector('#btn-motion-theater');
    if (theaterBtn) {
      theaterBtn.style.display = isCurrentActivePack ? '' : 'none';
      theaterBtn.textContent = state.showcaseActive ? '⏹️ 停止动作演示' : `🎭 演示全部 (${catalog.length})`;
      theaterBtn.onclick = () => postNative({ type: 'toggleShowcase' });
    }
    const closeBtn = drawer.querySelector('#btn-motion-close');
    if (closeBtn) closeBtn.onclick = () => {
      expandedMotionPackId = '';
      updatePackMotionUI();
    };

    const sceneBar = drawer.querySelector('#motion-scene-bar');
    if (sceneBar) {
      const idleTag = savedMode === 'pinned' ? '常驻' : (savedMode === 'carousel' ? `轮播 ${savedClips.length}` : '默认');
      const workTag = workClips.length > 0 ? `自选 ${workClips.length}` : '默认';
      const busyTag = busyClips.length > 0 ? `自选 ${busyClips.length}` : '默认';
      sceneBar.innerHTML = `
        <button type="button" class="motion-scene-tab ${activeScene === 'idle' ? 'active' : ''}" data-mscene="idle">
          <span>🌿 待机时</span>
          <span class="motion-scene-count ${savedMode !== 'default' ? 'is-custom' : ''}">${escapeHtml(idleTag)}</span>
        </button>
        <button type="button" class="motion-scene-tab ${activeScene === 'working' ? 'active' : ''}" data-mscene="working">
          <span>⚡ 任务执行中</span>
          <span class="motion-scene-count ${workClips.length > 0 ? 'is-custom' : ''}">${escapeHtml(workTag)}</span>
        </button>
        <button type="button" class="motion-scene-tab ${activeScene === 'busy' ? 'active' : ''}" data-mscene="busy">
          <span>🔥 繁忙中（多任务）</span>
          <span class="motion-scene-count ${busyClips.length > 0 ? 'is-custom' : ''}">${escapeHtml(busyTag)}</span>
        </button>
      `;
      sceneBar.querySelectorAll('[data-mscene]').forEach((sb) => {
        sb.onclick = () => {
          const nextScene = sb.getAttribute('data-mscene') || 'idle';
          motionSceneTabs[targetPack.id] = nextScene;
          updatePackMotionUI();
        };
      });
    }

    const modeBar = drawer.querySelector('#motion-mode-bar');
    const isTaskScene = activeScene === 'working' || activeScene === 'busy';
    const taskField = activeScene === 'busy' ? 'packBusyMotions' : 'packWorkMotions';
    const taskClips = activeScene === 'busy' ? busyClips : workClips;
    const taskDefaults = activeScene === 'busy' ? defaultBusyClips : defaultWorkClips;

    if (modeBar) {
      if (isTaskScene) {
        const hasCustomTask = taskClips.length > 0;
        modeBar.innerHTML = `
          <button type="button" class="capsule-btn ${!hasCustomTask ? 'active' : ''}" id="btn-tm-default" style="padding:4.5px 11px; font-size:11.5px;">✨ 默认动作 (${taskDefaults.length})</button>
          <span class="capsule-btn ${hasCustomTask ? 'active' : ''}" style="padding:4.5px 11px; font-size:11.5px; cursor:default;">🔁 自选轮播 (${taskClips.length}/${catalog.length})</span>
          <button type="button" class="secondary-btn" id="btn-tm-all" style="padding:4px 9px; font-size:11px;">全选 (${catalog.length})</button>
          ${taskDefaults.length ? `<button type="button" class="secondary-btn" id="btn-tm-preset" style="padding:4px 9px; font-size:11px;">载入默认 (${taskDefaults.length})</button>` : ''}
          <button type="button" class="secondary-btn" id="btn-tm-invert" style="padding:4px 9px; font-size:11px;">反选</button>
          ${hasCustomTask ? `<button type="button" class="secondary-btn" id="btn-tm-clear" style="padding:4px 9px; font-size:11px;">恢复默认</button>` : ''}
        `;
        const defBtn = modeBar.querySelector('#btn-tm-default');
        if (defBtn) defBtn.onclick = () => savePackPhaseClips(targetPack.id, taskField, []);
        const allBtn = modeBar.querySelector('#btn-tm-all');
        if (allBtn) allBtn.onclick = () => savePackPhaseClips(targetPack.id, taskField, catalog.map((m) => m.id));
        const presetBtn = modeBar.querySelector('#btn-tm-preset');
        if (presetBtn) presetBtn.onclick = () => savePackPhaseClips(targetPack.id, taskField, taskDefaults.slice());
        const invertBtn = modeBar.querySelector('#btn-tm-invert');
        if (invertBtn) invertBtn.onclick = () => {
          const baseSet = hasCustomTask ? taskClips : [];
          const nextClips = catalog.map((m) => m.id).filter((id) => !baseSet.includes(id));
          savePackPhaseClips(targetPack.id, taskField, nextClips);
        };
        const clearBtn = modeBar.querySelector('#btn-tm-clear');
        if (clearBtn) clearBtn.onclick = () => savePackPhaseClips(targetPack.id, taskField, []);
      } else {
        modeBar.innerHTML = `
          <button type="button" class="capsule-btn ${activeEditMode === 'default' ? 'active' : ''}" data-mmode="default" style="padding:4.5px 11px; font-size:11.5px;">✨ 智能默认</button>
          <button type="button" class="capsule-btn ${activeEditMode === 'pinned' ? 'active' : ''}" data-mmode="pinned" style="padding:4.5px 11px; font-size:11.5px;">📌 常驻单个</button>
          <button type="button" class="capsule-btn ${activeEditMode === 'carousel' ? 'active' : ''}" data-mmode="carousel" style="padding:4.5px 11px; font-size:11.5px;">🔁 自选轮播 (${savedClips.length}/${catalog.length})</button>
          ${activeEditMode === 'carousel' ? `
            <button type="button" class="secondary-btn" id="btn-mm-all" style="padding:4px 9px; font-size:11px;">全选 (${catalog.length})</button>
            ${dailyPool.length ? `<button type="button" class="secondary-btn" id="btn-mm-daily" style="padding:4px 9px; font-size:11px;">招牌 (${dailyPool.length})</button>` : ''}
            <button type="button" class="secondary-btn" id="btn-mm-invert" style="padding:4px 9px; font-size:11px;">反选</button>
            <button type="button" class="secondary-btn" id="btn-mm-clear" style="padding:4px 9px; font-size:11px;">清空恢复默认</button>
          ` : ''}
        `;

        modeBar.querySelectorAll('[data-mmode]').forEach((b) => {
          b.onclick = () => {
            const m = b.getAttribute('data-mmode');
            if (m === 'default') {
              delete motionUiModes[targetPack.id];
              savePackMotionCfg(targetPack.id, { mode: 'default' });
            } else if (m === 'pinned') {
              motionUiModes[targetPack.id] = 'pinned';
              const pinId = (saved.pin && catalog.some((x) => x.id === saved.pin)) ? saved.pin : catalog[0].id;
              savePackMotionCfg(targetPack.id, { mode: 'pinned', pin: pinId, clips: savedClips });
            } else if (m === 'carousel') {
              motionUiModes[targetPack.id] = 'carousel';
              if (savedClips.length > 0) {
                savePackMotionCfg(targetPack.id, { mode: 'carousel', pin: saved.pin || '', clips: savedClips });
              } else {
                updatePackMotionUI();
              }
            }
          };
        });

        const allBtn = modeBar.querySelector('#btn-mm-all');
        if (allBtn) allBtn.onclick = () => {
          motionUiModes[targetPack.id] = 'carousel';
          savePackMotionCfg(targetPack.id, { mode: 'carousel', pin: saved.pin || '', clips: catalog.map((m) => m.id) });
        };
        const dailyBtn = modeBar.querySelector('#btn-mm-daily');
        if (dailyBtn) dailyBtn.onclick = () => {
          motionUiModes[targetPack.id] = 'carousel';
          savePackMotionCfg(targetPack.id, { mode: 'carousel', pin: saved.pin || '', clips: dailyPool });
        };
        const invertBtn = modeBar.querySelector('#btn-mm-invert');
        if (invertBtn) invertBtn.onclick = () => {
          motionUiModes[targetPack.id] = 'carousel';
          const nextClips = catalog.map((m) => m.id).filter((id) => !savedClips.includes(id));
          if (nextClips.length === 0) {
            delete motionUiModes[targetPack.id];
            savePackMotionCfg(targetPack.id, { mode: 'default' });
          } else {
            savePackMotionCfg(targetPack.id, { mode: 'carousel', pin: saved.pin || '', clips: nextClips });
          }
        };
        const clearBtn = modeBar.querySelector('#btn-mm-clear');
        if (clearBtn) clearBtn.onclick = () => {
          delete motionUiModes[targetPack.id];
          savePackMotionCfg(targetPack.id, { mode: 'default' });
        };
      }
    }

    drawer.querySelectorAll('.motion-chip-btn').forEach((btn) => {
      const clip = btn.getAttribute('data-clip');
      const label = btn.getAttribute('data-label') || clip;
      const isSig = dailyPool.includes(clip);
      const isPinned = !isTaskScene && savedMode === 'pinned' && saved.pin === clip;
      const activeList = isTaskScene ? taskClips : savedClips;
      const checkIdx = activeList.indexOf(clip);
      const isChecked = checkIdx >= 0;
      const isDefaultTaskClip = isTaskScene && taskClips.length === 0 && taskDefaults.includes(clip);

      btn.classList.toggle('is-pinned', !isTaskScene && activeEditMode === 'pinned' && isPinned);
      btn.classList.toggle('is-checked', (isTaskScene || activeEditMode === 'carousel') && isChecked);
      btn.classList.toggle('active', (!isTaskScene && activeEditMode === 'pinned' && isPinned) || ((isTaskScene || activeEditMode === 'carousel') && isChecked));
      btn.classList.toggle('is-sig', isTaskScene ? isDefaultTaskClip : (isSig && !(activeEditMode === 'pinned' && isPinned) && !(activeEditMode === 'carousel' && isChecked)));
      btn.classList.toggle('is-readonly', false);

      const badgeEl = btn.querySelector('[data-clip-badge]');
      if (badgeEl) {
        if (isTaskScene) {
          badgeEl.className = 'motion-thumb-badge';
          if (taskClips.length > 0) {
            badgeEl.textContent = isChecked ? `✓ ${checkIdx + 1}` : '○';
          } else {
            badgeEl.textContent = isDefaultTaskClip ? '默认' : '○';
          }
          badgeEl.onclick = null;
          badgeEl.title = '';
        } else if (activeEditMode === 'carousel') {
          badgeEl.className = 'motion-thumb-badge';
          badgeEl.textContent = isChecked ? `✓ ${checkIdx + 1}` : '○';
          badgeEl.onclick = null;
          badgeEl.title = '';
        } else if (activeEditMode === 'pinned') {
          badgeEl.className = 'motion-thumb-badge';
          badgeEl.textContent = isPinned ? '常驻' : '';
          badgeEl.onclick = null;
          badgeEl.title = '';
        } else {
          badgeEl.className = `motion-thumb-badge is-sig-toggle ${isSig ? 'is-sig-on' : 'is-sig-off'}`;
          badgeEl.textContent = isSig ? '★ 招牌' : '☆ 招牌';
          badgeEl.title = isSig ? '点击移出自定义招牌动作' : '点击设为自定义招牌动作';
          badgeEl.onclick = (ev) => {
            ev.stopPropagation();
            toggleSignatureClip(targetPack, clip);
          };
        }
      }

      const playBtn = btn.querySelector('[data-play-toggle]');
      if (playBtn) {
        playBtn.onclick = (ev) => {
          ev.stopPropagation();
          const playing = toggleInlineVideoPreview(targetPack, clip, btn);
          if (playing) {
            syncDesktopPetMotion(targetPack, clip, label);
          }
        };
      }

      const customSpd = getCustomClipSpeed(targetPack.id, clip);
      const defSpd = getDefaultClipSpeed(targetPack, clip);
      const effSpd = customSpd !== null ? customSpd : defSpd;
      btn.classList.toggle('has-custom-speed', customSpd !== null);
      const valBtn = btn.querySelector('[data-speed-reset]');
      if (valBtn) {
        valBtn.textContent = `${effSpd.toFixed(2)}×`;
        valBtn.classList.toggle('is-custom', customSpd !== null);
        valBtn.title = customSpd !== null
          ? `已自定义（默认 ${defSpd.toFixed(2)}×），单击播放/暂停，双击恢复默认`
          : `默认倍速 ${defSpd.toFixed(2)}×（点 − / + 实时调速并预览）`;
        valBtn.onclick = (ev) => {
          ev.stopPropagation();
          const playing = toggleInlineVideoPreview(targetPack, clip, btn);
          if (playing) {
            syncDesktopPetMotion(targetPack, clip, label);
          }
        };
        valBtn.ondblclick = (ev) => {
          ev.stopPropagation();
          saveClipSpeed(targetPack, clip, 0, label, btn);
        };
      }
      btn.querySelectorAll('[data-speed-step]').forEach((stepBtn) => {
        stepBtn.onclick = (ev) => {
          ev.stopPropagation();
          const delta = parseFloat(stepBtn.getAttribute('data-speed-step')) || 0;
          saveClipSpeed(targetPack, clip, effSpd + delta, label, btn);
        };
      });

      btn.onclick = (ev) => {
        if (ev.target && ev.target.closest('.motion-speed-bar, .motion-play-btn, .is-sig-toggle')) return;
        if (isTaskScene) {
          const adding = !isChecked;
          const nextClips = isChecked
            ? taskClips.filter((c) => c !== clip)
            : taskClips.concat([clip]);
          savePackPhaseClips(targetPack.id, taskField, nextClips);
          if (adding) {
            startInlineVideoPreview(targetPack, clip, btn);
            syncDesktopPetMotion(targetPack, clip, label);
          }
        } else if (activeEditMode === 'pinned') {
          savePackMotionCfg(targetPack.id, { mode: 'pinned', pin: clip, clips: savedClips });
          startInlineVideoPreview(targetPack, clip, btn);
          syncDesktopPetMotion(targetPack, clip, label);
        } else if (activeEditMode === 'carousel') {
          const adding = !isChecked;
          const nextClips = isChecked
            ? savedClips.filter((c) => c !== clip)
            : savedClips.concat([clip]);
          if (nextClips.length === 0) {
            delete motionUiModes[targetPack.id];
            savePackMotionCfg(targetPack.id, { mode: 'default' });
          } else {
            savePackMotionCfg(targetPack.id, { mode: 'carousel', pin: saved.pin || '', clips: nextClips });
          }
          if (adding) {
            startInlineVideoPreview(targetPack, clip, btn);
            syncDesktopPetMotion(targetPack, clip, label);
          }
        } else {
          drawer.querySelectorAll('.motion-chip-btn').forEach((b) => b.classList.remove('active'));
          btn.classList.add('active');
          const playing = toggleInlineVideoPreview(targetPack, clip, btn);
          if (playing) {
            syncDesktopPetMotion(targetPack, clip, label);
          }
        }
      };
    });
    updateInlineCardButtonState();
  }

  const refreshPacksBtn = document.getElementById('refresh-packs-btn');
  if (refreshPacksBtn) {
    refreshPacksBtn.onclick = () => {
      postNative({ type: 'refreshPacks' });
      fetchPackCatalog();
    };
  }


  // --- Optional Online Pack Catalog ("更多在线角色包") ---
  const packCatalogSection = document.getElementById('pack-catalog-section');
  const packCatalogGrid = document.getElementById('pack-catalog-grid');
  const packCatalogCount = document.getElementById('pack-catalog-count');
  const packCatalogStatus = document.getElementById('pack-catalog-status');
  let packCatalogCache = [];
  let packCatalogLoading = false;
  const installingCatalogIds = new Set();

  function setPackCatalogStatus(msg, tone) {
    if (!packCatalogStatus) return;
    packCatalogStatus.textContent = msg || '';
    packCatalogStatus.className = 'catalog-status' + (tone ? ' ' + tone : '');
  }

  function findInstalledPackForCatalog(entry) {
    const ids = [entry.id].concat(Array.isArray(entry.aliases) ? entry.aliases : []);
    return state.packs.find((p) => ids.includes(p.id)) || null;
  }

  function isCatalogPackInstalled(entry) {
    if (entry.installed) return true;
    return !!findInstalledPackForCatalog(entry);
  }

  let lastPackCatalogSig = '';

  function renderPackCatalog() {
    if (!packCatalogSection || !packCatalogGrid) return;
    const entries = Array.isArray(packCatalogCache) ? packCatalogCache.filter((e) => e && e.id) : [];
    // Gracefully hide the online catalog section if catalog is empty
    if (entries.length === 0) {
      packCatalogSection.style.display = 'none';
      if (lastPackCatalogSig !== '') {
        packCatalogGrid.innerHTML = '';
        lastPackCatalogSig = '';
      }
      return;
    }

    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const resolved = entries.map((entry) => {
      const matched = findInstalledPackForCatalog(entry);
      const installed = entry.installed || !!matched;
      const rawPreview = (matched && matched.previewUrl) ? matched.previewUrl : (entry.previewUrl || '');
      const previewSrc = rawPreview ? sanitizePreviewUrl(rawPreview, base) : '';
      return { entry, matched, installed, previewSrc };
    });

    const sig = resolved.map((r) => `${r.entry.id}|${r.installed ? 1 : 0}|${installingCatalogIds.has(r.entry.id) ? 1 : 0}|${r.previewSrc}`).join(';');
    if (sig === lastPackCatalogSig) return;
    lastPackCatalogSig = sig;

    packCatalogSection.style.display = '';
    if (packCatalogCount) {
      packCatalogCount.textContent = `${entries.length} 个`;
    }

    packCatalogGrid.innerHTML = '';
    resolved.forEach(({ entry, matched, installed, previewSrc }) => {
      const isInstalling = installingCatalogIds.has(entry.id);
      const card = document.createElement('div');
      card.className = 'catalog-card';

      const metaParts = [];
      if (entry.motionCount) metaParts.push(`${entry.motionCount} 动作`);
      if (entry.sizeLabel) {
        metaParts.push(entry.sizeLabel);
      } else if (typeof entry.sizeMB === 'number' && entry.sizeMB > 0) {
        metaParts.push(`~${entry.sizeMB.toFixed(entry.sizeMB >= 10 ? 0 : 1)} MB`);
      }
      if (entry.defaultBuiltIn) metaParts.push('内置');

      const rawEmoji = entry.emoji || '✨';
      const emojiHtml = escapeHtml(rawEmoji);
      const displayName = entry.name || entry.id;
      const subtitle = entry.tagline || entry.description || '按需下载安装角色包';
      const thumbHtml = previewSrc
        ? `<img class="catalog-preview-img" src="${escapeHtml(previewSrc)}" alt="${escapeHtml(displayName)}" loading="lazy" decoding="async" data-fallback-emoji="${emojiHtml}" />`
        : `<span class="catalog-thumb-emoji">${emojiHtml}</span>`;

      card.innerHTML = `
        <div class="catalog-card-top">
          <div class="catalog-thumb">${thumbHtml}</div>
          <div class="catalog-card-body">
            <div class="catalog-card-head">
              <div class="catalog-card-title">${escapeHtml(displayName)}</div>
              ${installed ? '<span class="catalog-badge">已安装</span>' : ''}
            </div>
            <div class="catalog-card-tagline" title="${escapeHtml(subtitle)}">${escapeHtml(subtitle)}</div>
          </div>
        </div>
        <div class="catalog-card-foot">
          <div class="catalog-meta">${escapeHtml(metaParts.join(' · ') || entry.id)}</div>
          <button type="button" class="${installed ? 'secondary-btn' : 'primary-btn'} catalog-action-btn" style="padding:4px 10px; font-size:11.5px;">
            ${installed ? '立即切换' : (isInstalling ? '下载中…' : '下载安装')}
          </button>
        </div>
      `;

      const previewImg = card.querySelector('img.catalog-preview-img');
      if (previewImg) {
        previewImg.addEventListener('error', () => {
          if (previewImg.dataset.fallbackApplied) return;
          previewImg.dataset.fallbackApplied = '1';
          previewImg.style.display = 'none';
          const span = document.createElement('span');
          span.className = 'catalog-thumb-emoji';
          span.textContent = previewImg.getAttribute('data-fallback-emoji') || '✨';
          previewImg.parentElement?.insertBefore(span, previewImg.parentElement.firstChild);
        });
      }

      const actionBtn = card.querySelector('.catalog-action-btn');
      if (actionBtn) {
        actionBtn.disabled = isInstalling;
        actionBtn.addEventListener('click', () => {
          if (installed) {
            const targetId = matched ? matched.id : entry.id;
            state.config.packId = targetId;
            renderPacks();
            if (modules.general && modules.general.renderBrandAndHotkeys) modules.general.renderBrandAndHotkeys();
            postNative({ type: 'updateConfig', patch: { packId: targetId } });
          } else {
            installCatalogPack(entry.id, displayName);
          }
        });
      }

      packCatalogGrid.appendChild(card);
    });
  }

  let lastPackCatalogFetchAt = 0;

  function applyPackCatalogPayload(data) {
    packCatalogLoading = false;
    lastPackCatalogFetchAt = Date.now();
    if (Array.isArray(data)) {
      packCatalogCache = data;
    } else if (data && Array.isArray(data.packs)) {
      packCatalogCache = data.packs;
    } else {
      packCatalogCache = [];
    }
    state.packCatalog = packCatalogCache;
    renderPackCatalog();
  }

  async function fetchPackCatalog(force = false) {
    if (packCatalogLoading) return;
    if (!force && packCatalogCache.length > 0 && (Date.now() - lastPackCatalogFetchAt) < 30000) {
      renderPackCatalog();
      return;
    }
    packCatalogLoading = true;
    if (bridge) {
      postNative({ type: 'fetchPackCatalog' });
      return;
    }
    try {
      const resp = await fetch(`${state.baseUrl}/api/packs/catalog`);
      if (!resp.ok) {
        applyPackCatalogPayload({ packs: [] });
        return;
      }
      const data = await resp.json();
      applyPackCatalogPayload(data);
    } catch (err) {
      applyPackCatalogPayload({ packs: [] });
    }
  }

  async function installCatalogPack(packId, displayName) {
    if (!packId || installingCatalogIds.has(packId)) return;
    installingCatalogIds.add(packId);
    setPackCatalogStatus(`⏳ 正在下载并安装「${displayName || packId}」…`, '');
    renderPackCatalog();

    if (bridge) {
      postNative({ type: 'installPack', id: packId });
      return;
    }

    try {
      const resp = await fetch(`${state.baseUrl}/api/packs/install`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ id: packId })
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok || data.error) {
        throw new Error(data.error || `HTTP ${resp.status}`);
      }
      if (Array.isArray(data.packs) && data.packs.length > 0) {
        state.packs = data.packs;
        renderPacks();
      }
      onPackInstallDone({
        packId,
        ok: true,
        message: data.message || `角色包「${displayName || packId}」已安装完成！`
      });
      fetchPackCatalog();
    } catch (err) {
      onPackInstallDone({
        packId,
        ok: false,
        message: err.message || String(err)
      });
    }
  }

  function onPackInstallDone({ packId, ok, message }) {
    if (packId) installingCatalogIds.delete(packId);
    setPackCatalogStatus((ok ? '✓ ' : '⚠️ ') + (message || (ok ? '安装完成' : '安装失败')), ok ? 'ok' : 'err');
    renderPacks();
    renderPackCatalog();
  }

  modules.packs = {
    renderPacks() {
      renderPacks();
      renderPackCatalog();
    },
    renderMotionPreview,
    stopInlineVideoPreview,
    onPreviewVideoData,
    fetchPackCatalog,
    applyPackCatalogPayload,
    onPackInstallDone,
    syncActiveInlinePreviewRate() {
      if (inlinePreview.video && inlinePreview.packId && inlinePreview.clip) {
        const pk = state.packs.find((p) => p.id === inlinePreview.packId);
        if (pk) inlinePreview.video.playbackRate = getEffectivePlaybackRate(pk, inlinePreview.clip);
      }
    },
    onSelectPacksTab() {
      const activeId = state.config.packId;
      if (activeId) {
        expandedMotionPackId = activeId;
        motionUiModes[activeId] = 'carousel';
      }
      renderPacks();
      renderPackCatalog();
      const mp = document.getElementById('pack-motion-drawer');
      if (mp) setTimeout(() => mp.scrollIntoView({ behavior: 'smooth', block: 'center' }), 80);
    },
    onImport3DProgress({ busy, message }) {
      import3DBusy = !!busy;
      if (importPickBtn) importPickBtn.disabled = import3DBusy;
      if (importGeneralPickBtn) importGeneralPickBtn.disabled = import3DBusy;
      setImport3DStatus(message || '');
    },
    onImport3DDone({ ok, message, packId }) {
      import3DBusy = false;
      if (importPickBtn) importPickBtn.disabled = false;
      if (importGeneralPickBtn) importGeneralPickBtn.disabled = false;
      if (ok && importNameInput) importNameInput.value = '';
      if (ok && packId) {
        state.config.packId = packId;
        renderPacks();
        if (modules.general && modules.general.renderBrandAndHotkeys) modules.general.renderBrandAndHotkeys();
      }
      setImport3DStatus(message || (ok ? '🎉 素材导入成功！' : '⚠️ 导入失败'), ok ? 'ok' : 'err');
    }
  };
})();
