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

  const PACK_SEARCH_THRESHOLD = 6;

  let expandedMotionPackId = null; // null follows active pack on first render; '' means user explicitly closed drawer
  let packQuery = '';
  let lastPackGridSig = '';
  const motionSceneTabs = {}; // per-pack active editing scene row: 'idle' | 'working' | 'busy'
  const motionSpeedModeVisible = {}; // per-pack speed stepper bar toggle (ON by default)

  const MOTION_SCENES = [
    { key: 'idle',    label: '待机',   sub: '0 个任务' },
    { key: 'working', label: '任务中', sub: '1 个任务' },
    { key: 'busy',    label: '繁忙',   sub: '2+ 个任务' }
  ];

  const MOTION_ORDERS = [
    { key: 'seq',    label: '顺序',               short: '顺序' },
    { key: 'srswor', label: '洗牌随机（不重复）', short: '洗牌随机' },
    { key: 'srswr',  label: '完全随机（可重复）', short: '完全随机' }
  ];

  const MOTION_PACES = [
    { key: 'once',    label: '播完即切' },
    { key: 'relaxed', label: '舒缓停留' }
  ];

  function getPackMotionPolicy(packId) {
    const rawMap = (state.config && state.config.packMotionPolicies && typeof state.config.packMotionPolicies === 'object')
      ? state.config.packMotionPolicies : {};
    const raw = (packId && rawMap[packId]) ? rawMap[packId] : {};
    const normOrd = (v, fb) => (v === 'seq' || v === 'srswor' || v === 'srswr') ? v : fb;
    return {
      idleOrder: normOrd(raw.idleOrder, 'srswor'),
      idlePace: raw.idlePace === 'relaxed' ? 'relaxed' : 'once',
      workOrder: normOrd(raw.workOrder, 'srswor'),
      workPace: raw.workPace === 'relaxed' ? 'relaxed' : 'once',
      busyOrder: normOrd(raw.busyOrder, 'srswor'),
      busyPace: raw.busyPace === 'relaxed' ? 'relaxed' : 'once',
      busyFollowWork: !!raw.busyFollowWork
    };
  }

  function isDefaultPackMotionPolicy(pol) {
    return pol.idleOrder === 'srswor'
      && pol.idlePace === 'once'
      && pol.workOrder === 'srswor'
      && pol.workPace === 'once'
      && pol.busyOrder === 'srswor'
      && pol.busyPace === 'once'
      && !pol.busyFollowWork;
  }

  function savePackMotionPolicy(packId, patchObj) {
    if (!packId) return;
    const cur = getPackMotionPolicy(packId);
    const merged = Object.assign({}, cur, patchObj || {});
    const prevMap = (state.config && state.config.packMotionPolicies && typeof state.config.packMotionPolicies === 'object')
      ? state.config.packMotionPolicies : {};
    const nextMap = Object.assign({}, prevMap);
    if (isDefaultPackMotionPolicy(merged)) {
      delete nextMap[packId];
    } else {
      nextMap[packId] = merged;
    }
    state.config.packMotionPolicies = nextMap;
    postNative({ type: 'updateConfig', patch: { packMotionPolicies: { [packId]: merged } } });
    updatePackMotionUI();
  }

  function getSortedPacks() {
    const order = ['gemini-chan', 'gemini-violet', 'claude-ojou', 'gpt-dragon', 'qwen-chan', 'grok-chan', 'doubao-hanpi', 'doujie-heisi'];
    const rank = (p) => {
      const id = String((p && p.id) || '');
      if (id.startsWith('custom-') || id.startsWith('custom_')) return -1;
      const idx = order.indexOf(id);
      return idx >= 0 ? idx : order.length;
    };
    return [...state.packs].sort((a, b) => rank(a) - rank(b) || String(a.id || '').localeCompare(String(b.id || '')));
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
    const idleCustomClips = (savedMode === 'pinned' && catalog.some((m) => m.id === saved.pin))
      ? [saved.pin]
      : (savedMode === 'carousel' ? savedClips : []);
    const defaultIdleClips = getEffectiveSignaturePool(pack);
    const workClips = getPackPhaseClips(pack, 'packWorkMotions');
    const busyClips = getPackPhaseClips(pack, 'packBusyMotions');
    const defaultWorkClips = getDefaultPhasePool(pack, 'working');
    const defaultBusyClips = getDefaultPhasePool(pack, 'busy');
    const policy = getPackMotionPolicy(pack.id);
    const activeScene = motionSceneTabs[pack.id] || 'idle';

    const scenes = {
      idle: {
        source: idleCustomClips.length > 0 ? 'custom' : 'default',
        customClips: idleCustomClips,
        defaultClips: defaultIdleClips,
        effectiveClips: idleCustomClips.length > 0 ? idleCustomClips : defaultIdleClips,
        order: policy.idleOrder,
        pace: policy.idlePace,
        followWorking: false
      },
      working: {
        source: workClips.length > 0 ? 'custom' : 'default',
        customClips: workClips,
        defaultClips: defaultWorkClips,
        effectiveClips: workClips.length > 0 ? workClips : defaultWorkClips,
        order: policy.workOrder,
        pace: policy.workPace,
        followWorking: false
      },
      busy: {
        source: policy.busyFollowWork ? 'follow' : (busyClips.length > 0 ? 'custom' : 'default'),
        customClips: busyClips,
        defaultClips: defaultBusyClips,
        effectiveClips: policy.busyFollowWork
          ? (workClips.length > 0 ? workClips : defaultWorkClips)
          : (busyClips.length > 0 ? busyClips : defaultBusyClips),
        order: policy.busyFollowWork ? policy.workOrder : policy.busyOrder,
        pace: policy.busyFollowWork ? policy.workPace : policy.busyPace,
        followWorking: policy.busyFollowWork
      }
    };

    const hasAnyCustom = idleCustomClips.length > 0
      || workClips.length > 0
      || busyClips.length > 0
      || !isDefaultPackMotionPolicy(policy)
      || hasCustomSignaturePool(pack.id)
      || catalog.some((m) => getCustomClipSpeed(pack.id, m.id) !== null);

    let badgeText = '暂无动作库';
    let badgeClass = '';
    if (catalog.length > 0) {
      if (idleCustomClips.length === 1) {
        const pinName = catalog.find((m) => m.id === idleCustomClips[0])?.name || idleCustomClips[0];
        badgeText = `📌 待机常驻：${pinName}`;
        badgeClass = 'is-pinned';
      } else if (idleCustomClips.length > 1) {
        badgeText = `🔁 待机自选 ${idleCustomClips.length}/${catalog.length}`;
        badgeClass = 'is-carousel';
      } else {
        badgeText = `✨ 默认 · ${catalog.length} 动作`;
      }
      if (workClips.length > 0) badgeText += ` · 任务${workClips.length}`;
      if (policy.busyFollowWork) badgeText += ' · 繁忙同任务';
      else if (busyClips.length > 0) badgeText += ` · 繁忙${busyClips.length}`;
    }
    return {
      catalog,
      allMap,
      saved,
      savedMode: idleCustomClips.length === 1 ? 'pinned' : (idleCustomClips.length > 1 ? 'carousel' : 'default'),
      savedClips: idleCustomClips,
      activeScene,
      workClips,
      busyClips,
      defaultIdleClips,
      defaultWorkClips,
      defaultBusyClips,
      policy,
      scenes,
      hasAnyCustom,
      badgeText,
      badgeClass
    };
  }

  function saveSceneCustomClips(pack, sceneKey, clips) {
    if (!pack) return;
    const catalog = Array.isArray(pack.motionCatalog) ? pack.motionCatalog : [];
    const seen = new Set();
    const cleaned = (Array.isArray(clips) ? clips : []).filter((id) => {
      if (!id || seen.has(id) || !catalog.some((m) => m.id === id)) return false;
      seen.add(id);
      return true;
    });
    if (sceneKey === 'idle') {
      if (cleaned.length === 0) {
        savePackMotionCfg(pack.id, { mode: 'default' });
      } else if (cleaned.length === 1) {
        savePackMotionCfg(pack.id, { mode: 'pinned', pin: cleaned[0], clips: cleaned });
      } else {
        savePackMotionCfg(pack.id, { mode: 'carousel', pin: '', clips: cleaned });
      }
      return;
    }
    if (sceneKey === 'working') {
      savePackPhaseClips(pack.id, 'packWorkMotions', cleaned);
      return;
    }
    if (sceneKey === 'busy') {
      const pol = getPackMotionPolicy(pack.id);
      if (pol.busyFollowWork) {
        savePackMotionPolicy(pack.id, { busyFollowWork: false });
      }
      savePackPhaseClips(pack.id, 'packBusyMotions', cleaned);
    }
  }

  function resetPackAllMotionSettings(pack) {
    if (!pack) return;
    const pid = pack.id;
    const nextIdle = Object.assign({}, state.config.packIdleMotions || {});
    delete nextIdle[pid];
    const nextWork = Object.assign({}, state.config.packWorkMotions || {});
    delete nextWork[pid];
    const nextBusy = Object.assign({}, state.config.packBusyMotions || {});
    delete nextBusy[pid];
    const nextPol = Object.assign({}, state.config.packMotionPolicies || {});
    delete nextPol[pid];
    const nextSigs = Object.assign({}, state.config.packSignatureClips || {});
    delete nextSigs[pid];
    const nextSpd = Object.assign({}, state.config.packClipSpeeds || {});
    delete nextSpd[pid];

    state.config.packIdleMotions = nextIdle;
    state.config.packWorkMotions = nextWork;
    state.config.packBusyMotions = nextBusy;
    state.config.packMotionPolicies = nextPol;
    state.config.packSignatureClips = nextSigs;
    state.config.packClipSpeeds = nextSpd;

    postNative({
      type: 'updateConfig',
      patch: {
        packIdleMotions: { [pid]: { mode: 'default' } },
        packWorkMotions: { [pid]: [] },
        packBusyMotions: { [pid]: [] },
        packMotionPolicies: { [pid]: getPackMotionPolicy('') },
        packSignatureClips: { [pid]: [] },
        packClipSpeeds: { [pid]: {} }
      }
    });
    updatePackMotionUI();
    if (inlinePreview.packId === pid && inlinePreview.clip && inlinePreview.video) {
      inlinePreview.video.playbackRate = getEffectivePlaybackRate(pack, inlinePreview.clip);
    }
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

  function getFilteredSortedPacks() {
    const sorted = getSortedPacks();
    const q = packQuery.trim().toLowerCase();
    let filtered = sorted;
    if (q) {
      filtered = sorted.filter((pk) => {
        const hay = [pk.id, pk.name, pk.selfName, pk.tagline, pk.characterBio, ...(pk.tags || [])].filter(Boolean).join(' ').toLowerCase();
        return hay.includes(q);
      });
    }
    return { sorted, filtered, q };
  }

  function parkMotionDrawerOutsideGrid() {
    const drawer = document.getElementById('pack-motion-drawer');
    const grid = document.getElementById('pack-grid');
    if (drawer && grid && drawer.parentElement === grid) {
      grid.insertAdjacentElement('afterend', drawer);
    }
  }

  function renderPacks() {
    const grid = document.getElementById('pack-grid');
    if (!grid) return;
    ensurePackGridResizeObserver(grid);
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const { sorted, filtered, q } = getFilteredSortedPacks();

    const searchEl = document.getElementById('pack-search');
    if (searchEl) {
      searchEl.style.display = sorted.length > PACK_SEARCH_THRESHOLD ? '' : 'none';
    }
    const countEl = document.getElementById('pack-count');
    if (countEl) {
      countEl.textContent = q
        ? `匹配 ${filtered.length} / ${sorted.length} 个已安装角色`
        : `已安装 ${sorted.length} 个角色`;
    }

    if (expandedMotionPackId === null) {
      expandedMotionPackId = state.config.packId || (sorted[0] && sorted[0].id) || '';
    } else if (expandedMotionPackId && !sorted.some((p) => p.id === expandedMotionPackId)) {
      expandedMotionPackId = '';
    }

    const sig = filtered.length === 0
      ? `__EMPTY__|${q}`
      : filtered.map((p) => `${p.id}|${p.name}|${p.previewUrl || ''}|${p.engine || ''}|${(p.motionCatalog || []).length}`).join(';;');
    if (sig !== lastPackGridSig) {
      lastPackGridSig = sig;
      parkMotionDrawerOutsideGrid();
      if (filtered.length === 0) {
        grid.innerHTML = `<div class="pack-empty-hint">未找到匹配角色</div>`;
      } else {
        grid.innerHTML = filtered.map((pack) => {
        const is3D = isPack3D(pack);
        const eng = (pack.engine || 'sprite').toLowerCase();
        const isVideo = eng === 'video';
        const engLabel = isVideo ? '🎬 电影级动作' : (is3D ? '3D VRM' : '2D 灵动');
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
      }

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
    if (Number.isFinite(raw) && raw > 0) return Math.round(Math.max(0.6, Math.min(2.2, raw)) * 100) / 100;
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
    return catalog.map((m) => m.id);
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
    label: '',
    paused: false,
    hasFrame: false,
    desktopSynced: false,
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

  function syncDesktopPetPlay(pack, clipId, label) {
    if (!pack || !clipId) return;
    if (pack.id === state.config.packId) {
      inlinePreview.desktopSynced = true;
      postNative({
        type: 'playMotion',
        clip: clipId,
        label: label || clipId,
        packId: pack.id
      });
    } else {
      inlinePreview.desktopSynced = false;
    }
  }

  function syncDesktopPetPause(pack, label) {
    if (!pack) return;
    if (pack.id === state.config.packId) {
      inlinePreview.desktopSynced = true;
      postNative({
        type: 'pauseMotionPreview',
        label: label || '',
        packId: pack.id
      });
    }
  }

  function syncDesktopPetResume(pack, clipId, label) {
    if (!pack || !clipId) return;
    if (pack.id === state.config.packId) {
      inlinePreview.desktopSynced = true;
      postNative({
        type: 'resumeMotionPreview',
        clip: clipId,
        label: label || clipId,
        packId: pack.id
      });
    }
  }

  function updateInlineCardButtonState() {
    const drawer = document.getElementById('pack-motion-drawer');
    if (!drawer) return;
    const drawerPackId = drawer.getAttribute('data-drawer-pack') || '';
    const isActivePack = drawerPackId === state.config.packId;
    const hasActivePreview = inlinePreview.packId === drawerPackId && !!inlinePreview.clip && (!!inlinePreview.video || !!inlinePreview.reqId);

    drawer.querySelectorAll('.motion-chip-btn').forEach((card) => {
      const c = card.getAttribute('data-clip');
      const isThis = hasActivePreview && inlinePreview.clip === c;
      // Only hide the static thumbnail AFTER the first decoded video frame has actually rendered (prevents blank white box)
      card.classList.toggle('is-video-active', isThis && inlinePreview.hasFrame);
      card.classList.toggle('is-preview-playing', isThis && !inlinePreview.paused);
      card.classList.toggle('is-preview-paused', isThis && inlinePreview.paused);
      const pbtn = card.querySelector('[data-play-toggle]');
      if (pbtn) {
        pbtn.classList.toggle('is-playing', isThis && !inlinePreview.paused);
        pbtn.classList.toggle('is-paused', isThis && inlinePreview.paused);
        pbtn.textContent = (isThis && !inlinePreview.paused) ? '⏸' : '▶';
        pbtn.title = (isThis && !inlinePreview.paused)
          ? (isActivePack ? '暂停播放（同步暂停桌面宠物）' : '暂停预览')
          : (isThis
            ? (isActivePack ? '继续播放（同步继续桌面宠物）' : '继续预览')
            : (isActivePack ? '播放预览（桌面宠物将立即暂停当前动作并同步播放）' : '播放预览'));
      }
    });

    const previewBar = drawer.querySelector('#motion-preview-bar');
    if (previewBar) {
      previewBar.classList.toggle('visible', hasActivePreview);
      if (hasActivePreview) {
        const statusEl = previewBar.querySelector('#motion-preview-status');
        const toggleBtn = previewBar.querySelector('#btn-preview-toggle');
        const exitBtn = previewBar.querySelector('#btn-preview-exit');
        const clipTitle = inlinePreview.label || inlinePreview.clip;
        if (statusEl) {
          const icon = inlinePreview.paused ? '⏸' : '▶';
          const stateText = inlinePreview.paused ? '已暂停' : '正在播放';
          const syncText = isActivePack
            ? (inlinePreview.paused ? '桌面宠物已同步暂停' : '桌面宠物已同步播放')
            : '仅菜单内预览（切至该角色后与桌面同步）';
          statusEl.innerHTML = `<span>${icon} ${stateText}：${escapeHtml(clipTitle)}</span><span class="motion-preview-bar-sub">· ${escapeHtml(syncText)}</span>`;
        }
        if (toggleBtn) {
          toggleBtn.textContent = inlinePreview.paused ? '▶ 继续' : '⏸ 暂停';
          toggleBtn.onclick = () => {
            const pk = (state.packs || []).find((p) => p.id === drawerPackId);
            if (pk && inlinePreview.clip && inlinePreview.cardEl) {
              toggleCardPlayPause(pk, inlinePreview.clip, inlinePreview.label || inlinePreview.clip, inlinePreview.cardEl);
            }
          };
        }
        if (exitBtn) {
          exitBtn.onclick = () => {
            stopInlineVideoPreview({ notifyDesktop: true, announce: true });
          };
        }
      }
    }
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

  function stopInlineVideoPreview(opts) {
    const notifyDesktop = !(opts && opts.notifyDesktop === false);
    const announce = !!(opts && opts.announce);
    const shouldReleaseDesktop = notifyDesktop && inlinePreview.desktopSynced;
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
    inlinePreview.label = '';
    inlinePreview.reqId = '';
    inlinePreview.cacheKey = '';
    inlinePreview.hasFrame = false;
    inlinePreview.paused = false;
    inlinePreview.desktopSynced = false;
    if (shouldReleaseDesktop) {
      postNative({ type: 'stopMotionPreview', announce });
    }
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
      stopInlineVideoPreview({ notifyDesktop: false });
      if (typeof showToast === 'function') showToast('该动作视频预览加载失败', true);
    };
    if (!inlinePreview.paused) {
      video.play().catch(() => {});
      scheduleNextFrame();
    } else {
      video.pause();
    }
    updateInlineCardButtonState();
  }

  function startInlineVideoPreview(pack, clipId, cardEl, label) {
    if (!pack || !clipId || !cardEl) return;
    const mediaEl = cardEl.querySelector('.motion-thumb-media');
    if (!mediaEl) return;

    // If same card already mounted, just sync rate and resume
    if (inlinePreview.packId === pack.id && inlinePreview.clip === clipId && inlinePreview.video) {
      inlinePreview.label = label || inlinePreview.label || clipId;
      inlinePreview.video.playbackRate = getEffectivePlaybackRate(pack, clipId);
      if (inlinePreview.paused) {
        inlinePreview.paused = false;
        inlinePreview.video.play().catch(() => {});
        if (inlinePreview.resumeLoop) inlinePreview.resumeLoop();
        updateInlineCardButtonState();
      }
      return;
    }

    // Switching straight to a new clip: keep desktop preview locked seamlessly without bouncing back to idle
    stopInlineVideoPreview({ notifyDesktop: false });

    const rel = resolveInlineVideoRel(pack, clipId);
    const cacheKey = `${pack.id}/${rel}`;
    inlinePreview.packId = pack.id;
    inlinePreview.clip = clipId;
    inlinePreview.label = label || clipId;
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
      stopInlineVideoPreview({ notifyDesktop: true });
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
        stopInlineVideoPreview({ notifyDesktop: true });
        if (typeof showToast === 'function') showToast('动作视频解码失败', true);
      }
    });
  }

  // Toggle play/pause on any motion card and synchronize 1:1 with the desktop pet.
  function toggleCardPlayPause(pack, clipId, label, cardEl) {
    if (!pack || !clipId || !cardEl) return false;
    const isSame = inlinePreview.packId === pack.id && inlinePreview.clip === clipId && (!!inlinePreview.video || !!inlinePreview.reqId);
    if (isSame) {
      if (inlinePreview.paused) {
        inlinePreview.paused = false;
        inlinePreview.label = label || inlinePreview.label || clipId;
        if (inlinePreview.video) {
          inlinePreview.video.playbackRate = getEffectivePlaybackRate(pack, clipId);
          inlinePreview.video.play().catch(() => {});
          if (inlinePreview.resumeLoop) inlinePreview.resumeLoop();
        }
        syncDesktopPetResume(pack, clipId, inlinePreview.label);
        updateInlineCardButtonState();
        return true;
      } else {
        inlinePreview.paused = true;
        cancelPreviewFrameLoop();
        if (inlinePreview.video) {
          inlinePreview.video.pause();
        }
        syncDesktopPetPause(pack, label || inlinePreview.label || clipId);
        updateInlineCardButtonState();
        return false;
      }
    }
    startInlineVideoPreview(pack, clipId, cardEl, label);
    syncDesktopPetPlay(pack, clipId, label);
    return true;
  }

  function syncInlinePreviewSpeedFor(pack, clipId, label, autoStartCardEl) {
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
      startInlineVideoPreview(pack, clipId, autoStartCardEl, label);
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
    syncInlinePreviewSpeedFor(pack, clipId, label, cardEl);

    const finalSpd = isReset ? defSpd : rounded;
    syncDesktopPetPlay(pack, clipId, `${label || clipId} (${finalSpd.toFixed(2)}×)`);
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
  let motionSearchQuery = '';
  let observedPackGridEl = null;
  let packGridResizeObserver = null;
  let lastObservedGridWidth = 0;
  let lastObservedGridCols = 0;
  let drawerReanchorTimer = 0;

  function getPackGridColumnCount(grid) {
    if (!grid) return 0;
    try {
      const raw = (window.getComputedStyle(grid).gridTemplateColumns || '').trim();
      if (raw && raw !== 'none' && !raw.includes('(')) {
        const tracks = raw.split(/\s+/).filter(Boolean);
        if (tracks.length > 0 && tracks.some((t) => parseFloat(t) > 0)) {
          return tracks.length;
        }
      }
    } catch {}
    return 0;
  }

  function resolvePackDrawerAnchor(grid, cards, targetIdx) {
    if (!cards || cards.length === 0 || targetIdx < 0 || targetIdx >= cards.length) {
      return { cols: 0, rowEndIdx: -1 };
    }
    const cols = getPackGridColumnCount(grid);
    if (cols > 0) {
      const rowEndIdx = Math.min(cards.length - 1, Math.floor(targetIdx / cols) * cols + cols - 1);
      return { cols, rowEndIdx };
    }
    // Fallback: compare cards[i].offsetTop to find the actual last card in targetIdx's visual row
    if (cards[targetIdx].offsetWidth > 0) {
      const targetTop = cards[targetIdx].offsetTop;
      let rowStartIdx = targetIdx;
      while (rowStartIdx > 0 && Math.abs(cards[rowStartIdx - 1].offsetTop - targetTop) <= 4) {
        rowStartIdx--;
      }
      let rowEndIdx = targetIdx;
      while (rowEndIdx + 1 < cards.length && Math.abs(cards[rowEndIdx + 1].offsetTop - targetTop) <= 4) {
        rowEndIdx++;
      }
      return { cols: rowEndIdx - rowStartIdx + 1, rowEndIdx };
    }
    return { cols: 1, rowEndIdx: targetIdx };
  }

  function moveDrawerAfterAnchor(anchorCard, drawer) {
    if (!anchorCard || !drawer) return false;
    if (anchorCard.nextElementSibling === drawer) return false;
    const wasPlaying = !!(inlinePreview.video && !inlinePreview.paused);
    anchorCard.insertAdjacentElement('afterend', drawer);
    // Re-inserting a DOM subtree containing <video> can auto-pause playback in WebKit; resume seamlessly.
    if (wasPlaying && inlinePreview.video) {
      if (inlinePreview.video.paused) {
        inlinePreview.video.play().catch(() => {});
      }
      if (inlinePreview.resumeLoop) {
        inlinePreview.resumeLoop();
      }
    }
    return true;
  }

  function reanchorMotionDrawer() {
    const grid = document.getElementById('pack-grid');
    const drawer = document.getElementById('pack-motion-drawer');
    if (!grid || !drawer || !expandedMotionPackId) return false;
    const cards = Array.from(grid.querySelectorAll('.pack-card'));
    if (cards.length === 0) return false;
    const targetIdx = cards.findIndex((c) => c.getAttribute('data-pack') === expandedMotionPackId);
    if (targetIdx < 0) return false;

    const { cols, rowEndIdx } = resolvePackDrawerAnchor(grid, cards, targetIdx);
    if (cols > 0) lastObservedGridCols = cols;
    const anchorCard = cards[rowEndIdx];
    return moveDrawerAfterAnchor(anchorCard, drawer);
  }

  function scheduleDrawerReanchor() {
    if (drawerReanchorTimer) {
      clearTimeout(drawerReanchorTimer);
    }
    drawerReanchorTimer = setTimeout(() => {
      drawerReanchorTimer = 0;
      reanchorMotionDrawer();
    }, 50);
  }

  function ensurePackGridResizeObserver(grid) {
    if (!grid || observedPackGridEl === grid) return;
    if (packGridResizeObserver) {
      try { packGridResizeObserver.disconnect(); } catch {}
      packGridResizeObserver = null;
    }
    observedPackGridEl = grid;
    lastObservedGridWidth = grid.clientWidth || 0;
    lastObservedGridCols = getPackGridColumnCount(grid);
    if (typeof ResizeObserver === 'function') {
      packGridResizeObserver = new ResizeObserver((entries) => {
        const entry = entries && entries[0];
        const nextWidth = entry && entry.contentRect ? entry.contentRect.width : (grid.clientWidth || 0);
        const nextCols = getPackGridColumnCount(grid);
        if (Math.abs(nextWidth - lastObservedGridWidth) >= 1 || (nextCols > 0 && nextCols !== lastObservedGridCols)) {
          lastObservedGridWidth = nextWidth;
          if (document.getElementById('pack-motion-drawer') && expandedMotionPackId) {
            scheduleDrawerReanchor();
          } else if (nextCols > 0) {
            lastObservedGridCols = nextCols;
          }
        }
      });
      packGridResizeObserver.observe(grid);
    }
  }

  window.addEventListener('resize', () => {
    if (document.getElementById('pack-motion-drawer') && expandedMotionPackId) {
      scheduleDrawerReanchor();
    }
  });

  function renderMotionPreview() {
    const grid = document.getElementById('pack-grid');
    if (!grid) return;
    ensurePackGridResizeObserver(grid);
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
    const cardIdx = cards.findIndex((c) => c.getAttribute('data-pack') === targetPack.id);
    if (cardIdx < 0) {
      stopInlineVideoPreview();
      if (drawer) drawer.remove();
      lastDrawerCardsSig = '';
      return;
    }
    const { cols, rowEndIdx } = resolvePackDrawerAnchor(grid, cards, cardIdx);
    if (cols > 0) lastObservedGridCols = cols;
    const anchorCard = cards[rowEndIdx];
    if (!anchorCard) return;

    if (!drawer) {
      drawer = document.createElement('div');
      drawer.id = 'pack-motion-drawer';
      drawer.className = 'pack-motion-drawer';
      lastDrawerCardsSig = '';
    }
    moveDrawerAfterAnchor(anchorCard, drawer);

    const {
      catalog,
      activeScene,
      scenes,
      hasAnyCustom
    } = ms;
    const isCurrentActivePack = targetPack.id === state.config.packId;
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/$/, '');
    const showSpeeds = motionSpeedModeVisible[targetPack.id] !== false;

    const cardsSig = `${targetPack.id}|${catalog.map((m) => m.id).join(',')}`;
    drawer.setAttribute('data-drawer-pack', targetPack.id);

    // Build drawer shell + thumbnail images only when switching target pack/catalog so toggling checkboxes never flickers thumbnails.
    if (cardsSig !== lastDrawerCardsSig || !drawer.querySelector('#motion-preview-grid')) {
      stopInlineVideoPreview({ notifyDesktop: true });
      lastDrawerCardsSig = cardsSig;
      motionSearchQuery = '';
      drawer.innerHTML = `
        <div class="pack-drawer-head">
          <div class="pack-drawer-meta" style="min-width:0; flex:1;">
            <div class="pack-drawer-badges">
              <span class="panel-label" id="motion-drawer-title" style="margin:0;"></span>
              <span class="pack-live-tag" id="motion-drawer-live"></span>
            </div>
            <div class="sw-sub" id="motion-drawer-sub" style="margin-top:3px;"></div>
          </div>
          <div class="pack-drawer-actions" style="display:flex; gap:6px; align-items:center; flex-wrap:nowrap; flex-shrink:0; white-space:nowrap;">
            <button type="button" class="secondary-btn" id="btn-motion-speed-toggle" style="padding:5px 10px; font-size:11.5px;"></button>
            <button type="button" class="secondary-btn" id="btn-motion-reset-all" style="padding:5px 10px; font-size:11.5px; display:none;">↺ 全部恢复默认</button>
            <button type="button" class="secondary-btn" id="btn-motion-theater" style="padding:5px 10px; font-size:11.5px;"></button>
            <button type="button" class="secondary-btn" id="btn-motion-close" style="padding:5px 10px; font-size:11.5px;">收起</button>
          </div>
        </div>
        <div class="motion-strategy-wrap">
          <table class="motion-strategy-table">
            <thead>
              <tr>
                <th>触发状态</th>
                <th>动作集</th>
                <th>播放顺序</th>
                <th>切换节奏</th>
                <th style="text-align:right;">操作</th>
              </tr>
            </thead>
            <tbody id="motion-strategy-tbody"></tbody>
          </table>
        </div>
        <div id="motion-editor-bar" class="motion-editor-bar"></div>
        <div id="motion-preview-bar" class="motion-preview-bar">
          <div class="motion-preview-bar-status" id="motion-preview-status"></div>
          <div class="motion-editor-actions">
            <button type="button" class="secondary-btn" id="btn-preview-toggle" style="padding:3.5px 9px; font-size:11px;">⏸ 暂停</button>
            <button type="button" class="secondary-btn" id="btn-preview-exit" style="padding:3.5px 9px; font-size:11px;">退出预览 · 恢复自动</button>
          </div>
        </div>
        <div class="motion-search-bar" id="motion-search-bar" style="display:none; margin:6px 0 8px;">
          <input type="search" id="motion-search" class="pack-search-input" placeholder="筛选动作名称或关键词…" autocomplete="off" style="width:100%; max-width:280px;" />
        </div>
        <div class="motion-thumb-grid" id="motion-preview-grid">
          ${catalog.map((m) => {
            const thumbSrc = sanitizePreviewUrl(`/packs/${encodeURIComponent(targetPack.id)}/thumbs/${encodeURIComponent(m.id)}.png`, base);
            const emoji = escapeHtml(m.emoji || '✨');
            return `
              <div role="button" tabindex="0" class="motion-thumb-card motion-chip-btn" data-clip="${escapeHtml(m.id)}" data-label="${escapeHtml(m.name)}">
                <div class="motion-thumb-media">
                  <img class="motion-thumb-img" src="${escapeHtml(thumbSrc)}" loading="lazy" decoding="async" alt="${escapeHtml(m.name)}" data-fallback-emoji="${emoji}" />
                  <span class="motion-thumb-badge" data-clip-badge="${escapeHtml(m.id)}"></span>
                  <span class="motion-speed-dot" title="已自定义倍速"></span>
                  <button type="button" class="motion-play-btn" data-play-toggle="${escapeHtml(m.id)}" title="播放/暂停预览（同步桌面宠物）">▶</button>
                </div>
                <div class="motion-thumb-label">${emoji} ${escapeHtml(m.name)}</div>
                <div class="motion-speed-bar" data-speed-bar="${escapeHtml(m.id)}">
                  <button type="button" class="motion-speed-btn" data-speed-step="-0.1" title="放慢 0.1×">−</button>
                  <button type="button" class="motion-speed-val" data-speed-reset="1" title="单击播放/暂停，双击恢复默认倍速">1.00×</button>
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

    const previewGrid = drawer.querySelector('#motion-preview-grid');
    if (previewGrid) {
      previewGrid.classList.toggle('hide-speeds', !showSpeeds);
    }

    const titleEl = drawer.querySelector('#motion-drawer-title');
    if (titleEl) {
      titleEl.textContent = `🎬 ${targetPack.emoji || '✨'} ${targetPack.selfName || targetPack.name} · 共 ${catalog.length} 个动作`;
    }
    const liveEl = drawer.querySelector('#motion-drawer-live');
    if (liveEl) {
      liveEl.textContent = isCurrentActivePack ? '桌面使用中 · 实时生效' : '预设保存 · 切换后生效';
      liveEl.className = `pack-live-tag ${isCurrentActivePack ? '' : 'preset'}`.trim();
    }
    const subEl = drawer.querySelector('#motion-drawer-sub');
    if (subEl) {
      subEl.textContent = isCurrentActivePack
        ? '点击卡片勾选/取消当前状态动作（只留 1 个自动常驻）；点右下角 ▶/⏸ 同步播放或暂停桌面宠物。'
        : '点击卡片勾选/取消当前状态动作（只留 1 个自动常驻）；点右下角 ▶/⏸ 在卡片内预览播放。';
    }

    const customSpeedCount = catalog.filter((m) => getCustomClipSpeed(targetPack.id, m.id) !== null).length;
    const speedToggleBtn = drawer.querySelector('#btn-motion-speed-toggle');
    if (speedToggleBtn) {
      speedToggleBtn.textContent = showSpeeds
        ? '倍速微调：开'
        : (customSpeedCount > 0 ? `倍速微调：关 (${customSpeedCount})` : '倍速微调：关');
      speedToggleBtn.classList.toggle('active', showSpeeds);
      speedToggleBtn.onclick = () => {
        motionSpeedModeVisible[targetPack.id] = !showSpeeds;
        updatePackMotionUI();
      };
    }

    const resetAllBtn = drawer.querySelector('#btn-motion-reset-all');
    if (resetAllBtn) {
      resetAllBtn.style.display = hasAnyCustom ? '' : 'none';
      resetAllBtn.onclick = () => resetPackAllMotionSettings(targetPack);
    }

    const theaterBtn = drawer.querySelector('#btn-motion-theater');
    if (theaterBtn) {
      theaterBtn.style.display = isCurrentActivePack ? '' : 'none';
      theaterBtn.textContent = state.showcaseActive ? '⏹️ 停止动作演示' : `🎭 演示全部 (${catalog.length})`;
      theaterBtn.onclick = () => {
        stopInlineVideoPreview({ notifyDesktop: false });
        postNative({ type: 'toggleShowcase' });
      };
    }
    const closeBtn = drawer.querySelector('#btn-motion-close');
    if (closeBtn) closeBtn.onclick = () => {
      stopInlineVideoPreview({ notifyDesktop: true });
      expandedMotionPackId = '';
      updatePackMotionUI();
    };

    // --- Plan B: Render 3-State Strategy Overview Table ---
    const tbody = drawer.querySelector('#motion-strategy-tbody');
    if (tbody) {
      tbody.innerHTML = MOTION_SCENES.map((sc) => {
        const info = scenes[sc.key];
        const isEditing = activeScene === sc.key;
        const isSingle = info.effectiveClips.length === 1;
        const isFollow = sc.key === 'busy' && info.followWorking;
        const customCountLabel = info.source === 'custom' ? info.customClips.length : info.defaultClips.length;

        const sourceOptionsHtml = `
          <option value="default" ${info.source === 'default' ? 'selected' : ''}>默认推荐 (${info.defaultClips.length})</option>
          <option value="custom" ${info.source === 'custom' ? 'selected' : ''}>自定义 (${customCountLabel})</option>
          ${sc.key === 'busy' ? `<option value="follow" ${isFollow ? 'selected' : ''}>同「任务中」</option>` : ''}
        `;

        const orderCellHtml = isSingle
          ? `<span class="motion-strategy-pin-pill">单动作常驻</span>`
          : `<select class="motion-strategy-select" data-st-order="${sc.key}" ${isFollow ? 'disabled' : ''}>
              ${MOTION_ORDERS.map((o) => `<option value="${o.key}" ${info.order === o.key ? 'selected' : ''}>${escapeHtml(o.label)}</option>`).join('')}
            </select>`;

        const paceCellHtml = isSingle
          ? `<span style="color:var(--text-muted);">—</span>`
          : `<select class="motion-strategy-select" data-st-pace="${sc.key}" ${isFollow ? 'disabled' : ''}>
              ${MOTION_PACES.map((p) => `<option value="${p.key}" ${info.pace === p.key ? 'selected' : ''}>${escapeHtml(p.label)}</option>`).join('')}
            </select>`;

        return `
          <tr class="${isEditing ? 'is-editing' : ''}" data-st-row="${sc.key}">
            <td>
              <div class="motion-strategy-state">
                <span class="motion-strategy-state-title">${escapeHtml(sc.label)}</span>
                <span class="motion-strategy-state-sub">${escapeHtml(sc.sub)}</span>
              </div>
            </td>
            <td>
              <select class="motion-strategy-select" data-st-source="${sc.key}">
                ${sourceOptionsHtml}
              </select>
            </td>
            <td>${orderCellHtml}</td>
            <td>${paceCellHtml}</td>
            <td style="text-align:right;">
              <button type="button" class="motion-strategy-edit-btn ${isEditing ? 'active' : ''}" data-st-edit="${sc.key}">
                ${isEditing ? '正在挑选' : '挑选动作'}
              </button>
            </td>
          </tr>
        `;
      }).join('');

      tbody.querySelectorAll('[data-st-row]').forEach((tr) => {
        tr.onclick = (ev) => {
          if (ev.target && ev.target.closest('select, button')) return;
          const sk = tr.getAttribute('data-st-row') || 'idle';
          if (motionSceneTabs[targetPack.id] !== sk) {
            motionSceneTabs[targetPack.id] = sk;
            updatePackMotionUI();
          }
        };
      });

      tbody.querySelectorAll('[data-st-edit]').forEach((btn) => {
        btn.onclick = (ev) => {
          ev.stopPropagation();
          const sk = btn.getAttribute('data-st-edit') || 'idle';
          motionSceneTabs[targetPack.id] = sk;
          updatePackMotionUI();
        };
      });

      tbody.querySelectorAll('[data-st-source]').forEach((sel) => {
        sel.onchange = () => {
          const sk = sel.getAttribute('data-st-source') || 'idle';
          const val = sel.value;
          motionSceneTabs[targetPack.id] = sk;
          if (sk === 'busy' && val === 'follow') {
            savePackMotionPolicy(targetPack.id, { busyFollowWork: true });
            return;
          }
          if (sk === 'busy' && scenes.busy.followWorking) {
            savePackMotionPolicy(targetPack.id, { busyFollowWork: false });
          }
          if (val === 'default') {
            saveSceneCustomClips(targetPack, sk, []);
          } else {
            // Pre-fill custom pool from scene's default pool so user doesn't start from 0/N
            const existing = scenes[sk].customClips;
            const initial = existing.length > 0 ? existing : scenes[sk].defaultClips;
            saveSceneCustomClips(targetPack, sk, initial.length > 0 ? initial : catalog.map((m) => m.id));
          }
        };
      });

      tbody.querySelectorAll('[data-st-order]').forEach((sel) => {
        sel.onchange = () => {
          const sk = sel.getAttribute('data-st-order') || 'idle';
          const val = sel.value;
          motionSceneTabs[targetPack.id] = sk;
          const field = sk === 'working' ? 'workOrder' : (sk === 'busy' ? 'busyOrder' : 'idleOrder');
          savePackMotionPolicy(targetPack.id, { [field]: val });
        };
      });

      tbody.querySelectorAll('[data-st-pace]').forEach((sel) => {
        sel.onchange = () => {
          const sk = sel.getAttribute('data-st-pace') || 'idle';
          const val = sel.value;
          motionSceneTabs[targetPack.id] = sk;
          const field = sk === 'working' ? 'workPace' : (sk === 'busy' ? 'busyPace' : 'idlePace');
          savePackMotionPolicy(targetPack.id, { [field]: val });
        };
      });
    }

    // --- Active Scene Editor Bar ---
    const activeInfo = scenes[activeScene] || scenes.idle;
    const activeSceneMeta = MOTION_SCENES.find((s) => s.key === activeScene) || MOTION_SCENES[0];
    const effectivePool = activeInfo.effectiveClips;
    const isSinglePool = effectivePool.length === 1;
    const showSeqNumbers = !isSinglePool && activeInfo.order === 'seq';

    const editorBar = drawer.querySelector('#motion-editor-bar');
    if (editorBar) {
      let descHtml = '';
      if (activeScene === 'busy' && activeInfo.followWorking) {
        descHtml = `<span class="motion-editor-bar-title">正在查看「繁忙」</span> · 当前跟随「任务中」（${effectivePool.length}/${catalog.length}），直接点任意卡片即可转为独立自定义`;
      } else if (isSinglePool) {
        const onlyName = catalog.find((m) => m.id === effectivePool[0])?.name || effectivePool[0];
        descHtml = `<span class="motion-editor-bar-title">正在编辑「${escapeHtml(activeSceneMeta.label)}」</span> · 已固定单动作常驻「${escapeHtml(onlyName)}」，再点其他卡片即可多选轮播`;
      } else if (activeInfo.source === 'default') {
        descHtml = `<span class="motion-editor-bar-title">正在编辑「${escapeHtml(activeSceneMeta.label)}」</span> · 默认推荐（${effectivePool.length}/${catalog.length}），直接点卡片可基于默认微调为自定义`;
      } else {
        const ordHint = showSeqNumbers ? '角标数字即播放顺序' : '当前为随机播放';
        descHtml = `<span class="motion-editor-bar-title">正在编辑「${escapeHtml(activeSceneMeta.label)}」</span> · 自定义（${effectivePool.length}/${catalog.length}），${ordHint}；只留 1 个自动常驻`;
      }

      editorBar.innerHTML = `
        <div>${descHtml}</div>
        <div class="motion-editor-actions">
          <button type="button" class="secondary-btn" id="btn-ed-all" style="padding:3.5px 8px; font-size:11px;">全选 (${catalog.length})</button>
          <button type="button" class="secondary-btn" id="btn-ed-invert" style="padding:3.5px 8px; font-size:11px;">反选</button>
          ${activeInfo.source === 'custom' ? `<button type="button" class="secondary-btn" id="btn-ed-reset" style="padding:3.5px 8px; font-size:11px;">恢复默认</button>` : ''}
        </div>
      `;

      const edAll = editorBar.querySelector('#btn-ed-all');
      if (edAll) edAll.onclick = () => saveSceneCustomClips(targetPack, activeScene, catalog.map((m) => m.id));
      const edInvert = editorBar.querySelector('#btn-ed-invert');
      if (edInvert) edInvert.onclick = () => {
        const nextList = catalog.map((m) => m.id).filter((id) => !effectivePool.includes(id));
        saveSceneCustomClips(targetPack, activeScene, nextList);
      };
      const edReset = editorBar.querySelector('#btn-ed-reset');
      if (edReset) edReset.onclick = () => saveSceneCustomClips(targetPack, activeScene, []);
    }

    const motionSearchBar = drawer.querySelector('#motion-search-bar');
    const motionSearchInput = drawer.querySelector('#motion-search');
    if (motionSearchBar) {
      motionSearchBar.style.display = catalog.length > 8 ? '' : 'none';
    }
    const applyMotionSearch = () => {
      const q = motionSearchQuery.trim().toLowerCase();
      drawer.querySelectorAll('.motion-chip-btn').forEach((card) => {
        if (!q) {
          card.style.display = '';
          return;
        }
        const hay = `${card.getAttribute('data-clip') || ''} ${card.getAttribute('data-label') || ''}`.toLowerCase();
        card.style.display = hay.includes(q) ? '' : 'none';
      });
    };
    if (motionSearchInput) {
      if (motionSearchInput.value !== motionSearchQuery) {
        motionSearchInput.value = motionSearchQuery;
      }
      motionSearchInput.oninput = (ev) => {
        motionSearchQuery = (ev.target && ev.target.value) || '';
        applyMotionSearch();
      };
    }

    // --- Update Each Motion Card ---
    drawer.querySelectorAll('.motion-chip-btn').forEach((btn) => {
      const clip = btn.getAttribute('data-clip');
      const label = btn.getAttribute('data-label') || clip;
      const poolIdx = effectivePool.indexOf(clip);
      const isSelected = poolIdx >= 0;

      btn.classList.toggle('is-pinned', isSelected && isSinglePool);
      btn.classList.toggle('is-checked', isSelected && !isSinglePool);
      btn.classList.toggle('active', isSelected);
      btn.classList.toggle('is-readonly', !isSelected);

      const badgeEl = btn.querySelector('[data-clip-badge]');
      if (badgeEl) {
        badgeEl.className = 'motion-thumb-badge';
        badgeEl.onclick = null;
        badgeEl.title = '';
        if (isSelected) {
          if (isSinglePool) {
            badgeEl.textContent = '常驻';
          } else if (showSeqNumbers) {
            badgeEl.textContent = String(poolIdx + 1);
          } else {
            badgeEl.textContent = '✓';
          }
        } else {
          badgeEl.textContent = '';
        }
      }

      const playBtn = btn.querySelector('[data-play-toggle]');
      if (playBtn) {
        playBtn.onclick = (ev) => {
          ev.stopPropagation();
          toggleCardPlayPause(targetPack, clip, label, btn);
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
          toggleCardPlayPause(targetPack, clip, label, btn);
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
        if (ev.target && ev.target.closest('.motion-speed-bar, .motion-play-btn')) return;
        const baseList = effectivePool.slice();
        const idx = baseList.indexOf(clip);
        if (idx >= 0) {
          if (baseList.length <= 1) {
            // Removing the last clip reverts cleanly back to default recommendation (never traps at 0/N)
            saveSceneCustomClips(targetPack, activeScene, []);
          } else {
            baseList.splice(idx, 1);
            saveSceneCustomClips(targetPack, activeScene, baseList);
          }
        } else {
          baseList.push(clip);
          saveSceneCustomClips(targetPack, activeScene, baseList);
        }
      };
    });
    applyMotionSearch();
    updateInlineCardButtonState();
  }

  const packSearchInput = document.getElementById('pack-search');
  if (packSearchInput) {
    packSearchInput.addEventListener('input', (ev) => {
      packQuery = ev.target.value || '';
      renderPacks();
    });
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

  function toJsDelivrMirrorUrl(rawUrl) {
    const m = String(rawUrl || '').match(/^https:\/\/raw\.githubusercontent\.com\/([^/]+)\/([^/]+)\/([^/]+)\/(.+)$/i);
    if (!m) return '';
    return `https://cdn.jsdelivr.net/gh/${m[1]}/${m[2]}@${m[3]}/${m[4]}`;
  }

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
    const downloadable = resolved.filter((r) => !r.installed);
    const hasStatusMsg = !!(packCatalogStatus && packCatalogStatus.textContent && packCatalogStatus.textContent.trim());

    const sig = downloadable.length === 0
      ? `__NONE__|${hasStatusMsg ? packCatalogStatus.textContent.trim() : ''}`
      : downloadable.map((r) => `${r.entry.id}|${installingCatalogIds.has(r.entry.id) ? 1 : 0}|${r.previewSrc}`).join(';');
    if (sig === lastPackCatalogSig) return;
    lastPackCatalogSig = sig;

    if (downloadable.length === 0) {
      packCatalogGrid.innerHTML = '';
      if (hasStatusMsg) {
        packCatalogSection.style.display = '';
        if (packCatalogCount) {
          packCatalogCount.textContent = '全部已安装';
        }
      } else {
        packCatalogSection.style.display = 'none';
      }
      return;
    }

    packCatalogSection.style.display = '';
    if (packCatalogCount) {
      packCatalogCount.textContent = `${downloadable.length} 个可下载`;
    }

    packCatalogGrid.innerHTML = '';
    downloadable.forEach(({ entry, matched, installed, previewSrc }) => {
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
          if (!previewImg.dataset.mirrorTried) {
            const mirrorUrl = toJsDelivrMirrorUrl(previewImg.currentSrc || previewImg.getAttribute('src') || '');
            if (mirrorUrl) {
              previewImg.dataset.mirrorTried = '1';
              previewImg.src = mirrorUrl;
              return;
            }
          }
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
    reanchorMotionDrawer,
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
      }
      renderPacks();
      renderPackCatalog();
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
