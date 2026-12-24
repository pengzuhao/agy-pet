(function() {
  const core = window.__agySettings;
  const { state, bridge, postNative, escapeHtml, modules } = core;

  // Multi-Agent Integration Tab
  let agentsCache = [];
  let agentsLoading = false;
  let lastAgentsFetchAt = 0;
  const agentGridEl = document.getElementById('agent-grid');
  const agentStatusEl = document.getElementById('agent-action-status');
  const agentPlatformPill = document.getElementById('agent-platform-pill');
  const btnRefreshAgents = document.getElementById('btn-refresh-agents');

  function setAgentStatus(msg, tone) {
    if (!agentStatusEl) return;
    agentStatusEl.textContent = msg || '';
    agentStatusEl.classList.remove('ok', 'err');
    if (tone === 'ok') agentStatusEl.classList.add('ok');
    if (tone === 'err') agentStatusEl.classList.add('err');
  }

  function renderAgents() {
    if (!agentGridEl) return;
    if (!Array.isArray(agentsCache) || agentsCache.length === 0) {
      agentGridEl.innerHTML = `<div class="panel" style="grid-column:1/-1; margin:0;"><div class="sw-sub">${agentsLoading ? '正在扫描本机已安装的 AI Agent…' : '暂无检测数据（请确认 agy-petd 正在运行后点击右上角刷新）'}</div></div>`;
      return;
    }
    agentGridEl.innerHTML = agentsCache.map((a) => {
      const caps = Array.isArray(a.capabilities) ? a.capabilities : [];
      const connected = !!(a.connected || a.hookInstalled || a.mcpInstalled);
      const pills = [];
      if (a.detected) {
        pills.push('<span class="agent-pill ok">✓ 已检测到</span>');
      } else if (a.id !== 'generic') {
        pills.push('<span class="agent-pill">未检测到本机目录</span>');
      }
      if (a.id === 'agy') {
        if (a.lsConnected) {
          pills.push('<span class="agent-pill ok">✓ 侧边栏 LS 已直连</span>');
        } else {
          pills.push('<span class="agent-pill warn">⚠ 侧边栏 LS 未同步</span>');
        }
      }
      if (a.hookInstalled) pills.push('<span class="agent-pill ok">Hook / Skill 已就绪</span>');
      if (a.mcpInstalled) pills.push('<span class="agent-pill ok">MCP 已接入</span>');
      if (a.activeTasks > 0) pills.push(`<span class="agent-pill active">🔥 运行中 ${a.activeTasks}</span>`);
      if (caps.includes('dispatch')) pills.push('<span class="agent-pill warn">🎙️ 支持语音派活</span>');

      const lsCopyBtn = (a.id === 'agy' && !a.lsConnected)
        ? `<button type="button" class="secondary-btn" data-copy-pet-connect="1" style="padding:6px 10px; font-size:11.5px;">📋 复制 /pet-connect</button>`
        : '';

      const actionHtml = a.id === 'generic'
        ? '<span class="agent-pill">使用下方 CLI / Webhook 接入</span>'
        : `
          <button type="button" class="primary-btn" data-agent-install="${escapeHtml(a.id)}" style="padding:6px 12px; font-size:11.5px;">${connected ? '↻ 重新同步接入' : '⚡ 一键接入'}</button>
          ${lsCopyBtn}
          ${connected ? `<button type="button" class="secondary-btn" data-agent-uninstall="${escapeHtml(a.id)}" style="padding:6px 10px; font-size:11.5px;">卸载</button>` : ''}
        `;

      const pathLines = [a.hookConfig, a.mcpConfig].filter(Boolean);
      const pathHtml = pathLines.length > 0
        ? `<div class="agent-path">${escapeHtml(pathLines.join(' · '))}</div>`
        : '';

      return `
        <div class="agent-card ${connected ? 'is-connected' : ''}">
          <div class="agent-head">
            <div class="agent-title">${escapeHtml(a.emoji || '🤖')} ${escapeHtml(a.name || a.id)}</div>
            <span class="agent-vendor">${escapeHtml(a.vendor || '')}</span>
          </div>
          <div class="agent-badges">${pills.join('')}</div>
          <div class="agent-desc">${escapeHtml(a.description || '')}</div>
          ${pathHtml}
          <div class="agent-actions">${actionHtml}</div>
        </div>
      `;
    }).join('');

    agentGridEl.querySelectorAll('[data-agent-install]').forEach((btn) => {
      btn.addEventListener('click', () => runAgentMutation(btn.getAttribute('data-agent-install'), 'install', btn));
    });
    agentGridEl.querySelectorAll('[data-agent-uninstall]').forEach((btn) => {
      btn.addEventListener('click', () => runAgentMutation(btn.getAttribute('data-agent-uninstall'), 'uninstall', btn));
    });
    agentGridEl.querySelectorAll('[data-copy-pet-connect]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const cmdText = '/pet-connect';
        if (bridge) {
          postNative({ type: 'copyText', text: cmdText });
        } else if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(cmdText).catch(() => {});
        }
        setAgentStatus('📋 已复制 /pet-connect —— 请粘贴到 Antigravity 左侧 AI 对话框发送即可 1 秒接通（注意：IDE 底部 Terminal 面板拿不到侧边栏令牌）', 'ok');
      });
    });
  }

  function applyAgentsPayload(data) {
    agentsLoading = false;
    if (!data || data.error) {
      setAgentStatus(`⚠️ 获取 Agent 列表失败：${(data && data.error) || '未知错误'}`, 'err');
      renderAgents();
      return;
    }
    lastAgentsFetchAt = Date.now();
    agentsCache = Array.isArray(data.agents) ? data.agents : [];
    if (agentPlatformPill && data.platform) {
      agentPlatformPill.textContent = `${data.platform}`;
    }
    if (data.preferredAgent) {
      state.config.preferredAgent = data.preferredAgent;
      const selPreferredAgent = document.getElementById('sel-preferred-agent');
      if (selPreferredAgent) selPreferredAgent.value = data.preferredAgent;
    }
    setAgentStatus('');
    renderAgents();
  }

  async function loadAgents(force = false) {
    if (agentsLoading) return;
    const hasCache = Array.isArray(agentsCache) && agentsCache.length > 0;
    if (!force && hasCache && (Date.now() - lastAgentsFetchAt) < 15000) {
      renderAgents();
      return;
    }
    agentsLoading = true;
    if (!hasCache) {
      renderAgents();
    }
    if (bridge) {
      postNative({ type: 'loadAgents' });
      return;
    }
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/+$/, '');
    try {
      const resp = await fetch(`${base}/api/agents`, { method: 'GET' });
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const data = await resp.json();
      applyAgentsPayload(data);
    } catch (err) {
      applyAgentsPayload({ error: err.message || String(err) });
    }
  }

  async function runAgentMutation(agentId, action, btnEl) {
    if (!agentId) return;
    if (btnEl) btnEl.disabled = true;
    setAgentStatus(action === 'install' ? `正在一键配置 ${agentId}（自动备份原配置）…` : `正在安全移除 ${agentId} 的 AGY-Pet 接入项…`);
    if (bridge) {
      postNative({ type: 'agentMutation', agentId, action });
      return;
    }
    const base = (state.baseUrl || 'http://127.0.0.1:17388').replace(/\/+$/, '');
    try {
      const resp = await fetch(`${base}/api/agents/${encodeURIComponent(agentId)}/${action}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({})
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok || data.error) {
        throw new Error(data.error || `HTTP ${resp.status}`);
      }
      const files = Array.isArray(data.modifiedFiles) && data.modifiedFiles.length > 0 ? ` (${data.modifiedFiles.join(', ')})` : '';
      const detail = (data.message || (action === 'install' ? '接入成功' : '已卸载')) + files;
      setAgentStatus(`✓ ${agentId}：${detail}`, 'ok');
      await loadAgents(true);
    } catch (err) {
      setAgentStatus(`⚠️ ${agentId} 操作失败：${err.message || err}`, 'err');
      if (btnEl) btnEl.disabled = false;
    }
  }

  if (btnRefreshAgents) btnRefreshAgents.onclick = () => loadAgents(true);


  modules.agents = {
    loadAgents,
    renderAgents,
    applyAgentsPayload,
    updateLSConnected(lsConnected) {
      if (Array.isArray(agentsCache) && agentsCache.length > 0) {
        agentsCache = agentsCache.map((a) => (a.id === 'agy' ? Object.assign({}, a, { lsConnected: !!lsConnected }) : a));
        renderAgents();
      }
    },
    onAgentMutationDone({ agentId, ok, message }) {
      setAgentStatus((ok ? `✓ ${agentId}：` : `⚠️ ${agentId} 操作失败：`) + (message || ''), ok ? 'ok' : 'err');
    }
  };
})();
