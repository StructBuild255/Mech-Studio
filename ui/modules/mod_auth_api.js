window.MechModAuthApi = {
    authHeaders(extra = {}) {
      return this.authToken
        ? { 'X-Mech-Token': this.authToken, 'X-Requested-With': 'XMLHttpRequest', ...extra }
        : { 'X-Requested-With': 'XMLHttpRequest', ...extra };
    },

    async apiGet(url) {
      const res = await fetch(url, { headers: this.authHeaders() });
      if (res.status === 401) {
        this.clearAuthSession();
        return { ok: false, auth_required: true };
      }
      return await res.json();
    },

    deleteMasterTask(tname) {
      const target = (tname || (this.taskForm && this.taskForm.task_name) || '').trim();
      if (!target) return;
      this.askConfirm(`Permanently delete Master Task '${target}'?`, async () => {
        const data = await this.apiPost('/api/task/delete', { task_name: target });
        if (data.ok) {
          if (this.state.tasks && this.state.tasks.length > 0) {
            this.selectTask(this.state.tasks[0]);
          } else {
            this.newTask();
          }
        }
      });
    },

    async quickAddSubBlock(parentBlk) {
      if (!parentBlk || !parentBlk.name) return;
      const pName = parentBlk.name;
      const allBlocks = this.state.blocks || [];
      const existingKids = allBlocks.filter(b => (b.parent_block || '').toLowerCase() === pName.toLowerCase());
      let idx = existingKids.length + 1;
      let subName = `${pName}_sub${idx}`;
      while (allBlocks.some(b => b.name.toLowerCase() === subName.toLowerCase())) {
        idx++;
        subName = `${pName}_sub${idx}`;
      }
      const btype = (parentBlk.block_type || 'DLANG').toUpperCase();
      let starterCode = `# Sub-Module of ${pName}\nprint("Running ${subName}")\n`;
      if (btype === 'DLANG') {
        starterCode = `// Sub-Module of ${pName}\nmech_print("Running ${subName}");\n`;
      } else if (btype === 'CPP' || btype === 'CPP_HEADER') {
        starterCode = `// Sub-Module of ${pName}\nmech_printf("Running %s", "${subName}");\n`;
      } else if (btype === 'HTML') {
        starterCode = `<!-- Sub-Module of ${pName}: Insert via {{block:${subName}}} -->\n<div>\n</div>\n`;
      }
      const payload = {
        name: subName,
        original_name: '',
        block_type: btype,
        family: parentBlk.family || 'GENERAL',
        parent_block: pName,
        task_name: 'NONE',
        task_order: idx * 10,
        description: `Sub-module of ${pName}`,
        code: starterCode,
        commit_msg: `Created sub-block under ${pName}`,
        commit_rev: true
      };
      const data = await this.apiPost('/api/block/save', payload);
      if (data.ok) {
        const created = (this.state.blocks || []).find(b => b.name.toLowerCase() === subName.toLowerCase());
        if (created) this.selectBlock(created);
      }
    },

    async openCharter() {
      const res = await fetch('/api/charter', { headers: this.authHeaders() });
      if (res.status === 401) { this.currentUser = null; return; }
      const data = await res.json();
      this.charterText = data.charter || '';
      this.charterModal = true;
    },

    async openLicense() {
      const res = await fetch('/api/license', { headers: this.authHeaders() });
      if (res.status === 401) { this.currentUser = null; return; }
      const data = await res.json();
      this.licenseText = data.license || '';
      this.licenseModal = true;
    },

    async openAiManifest() {
      const res = await fetch('/api/ai/manifest', { headers: this.authHeaders() });
      if (res.status === 401) { this.currentUser = null; return; }
      const data = await res.json();
      this.aiManifestText = data.manifest || '';
      this.aiManifestModal = true;
    },

    copyManifest() {
      navigator.clipboard.writeText(this.aiManifestText);
    },

    warmRestartEngine() {
      this.askConfirm("Perform Warm Engine Restart? (Flushes open hardware handles, reloads packages & recompiles all blocks)", async () => {
        const res = await this.apiPost('/api/system/restart', {});
        if (!res.ok && res.error) this.showToast(res.error, 'error');
      }, 'WARM ENGINE RESTART', 'Restart Engine');
    },

    openArchIntentionsModal() {
      this.archIntentionsModal = true;
    },

    async forceAllOutputsSafeState() {
      const res = await this.apiPost('/api/hal/force_safe_state', {});
      if (res && res.ok) {
        this.showToast('All Digital & Analog Outputs forced to SAFE STATE', 'amber');
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    formatUptimeHuman(ms) {
      const totalSec = Math.max(0, Math.floor(Number(ms || 0) / 1000));
      const d = Math.floor(totalSec / 86400);
      const h = Math.floor((totalSec % 86400) / 3600);
      const m = Math.floor((totalSec % 3600) / 60);
      const s = totalSec % 60;
      if (d > 0) return `${d}d ${h}h ${m}m ${s}s`;
      if (h > 0) return `${h}h ${m}m ${s}s`;
      if (m > 0) return `${m}m ${s}s`;
      return `${s}s (${Math.round(Number(ms || 0))} ms)`;
    },

    async saveSystemRamLimit() {
      const lim = Math.max(16, Number(this.sysRamLimitInput || 256));
      this.sysRamLimitInput = lim;
      const res = await this.apiPost('/api/system/ram_limit', { sys_ram_limit_mb: lim });
      if (res && res.ok) {
        if (this.state) {
          this.state.sys_ram_limit_mb = Number(res.sys_ram_limit_mb || lim);
          this.state.sys_ram_over_limit = Boolean(res.sys_ram_over_limit);
          if (res.sys_ram_mb !== undefined) this.state.process_rss_mb = res.sys_ram_mb;
        }
        this.showToast(`✓ Soft RAM Threshold saved (${lim} MB)`, 'green');
      } else if (res && res.error) {
        this.showToast(res.error, 'coral');
      }
    },

    sanitizeGitRemoteUrl(raw) {
      const s = String(raw || '').trim();
      if (!s) return 'origin';
      if (/(?:192\.168\.[0-9]+\.[0-9]+|10\.[0-9]+\.[0-9]+\.[0-9]+|172\.(?:1[6-9]|2[0-9]|3[0-1])\.[0-9]+\.[0-9]+)/.test(s)) {
        const parts = s.split('/').filter(Boolean);
        const repo = parts.length ? parts[parts.length - 1] : 'Mech-Studio.git';
        return `origin/${repo}`;
      }
      return s;
    },

    openSystemUpdateModal() {
      this.sysUpdateModalOpen = true;
      this.sysUpdateLog = '';
      const curRemote = this.sanitizeGitRemoteUrl(
        (this.sysUpdateInfo && this.sysUpdateInfo.remote_url)
        || (this.state && this.state.git_remote)
        || (this.state && this.state.system_diag && this.state.system_diag.git_remote)
        || ''
      );
      if (!this.sysUpdateRemoteInput && curRemote) {
        this.sysUpdateRemoteInput = curRemote;
      }
      this.checkSystemUpdate();
    },

    async checkSystemUpdate() {
      this.sysUpdateChecking = true;
      try {
        const res = await fetch('/api/system/check_update', {
          method: 'POST',
          headers: this.authHeaders({ 'Content-Type': 'application/json' }),
          body: JSON.stringify({})
        });
        const data = await res.json();
        const cleanRemote = this.sanitizeGitRemoteUrl(data.remote_url || '');
        this.sysUpdateInfo = {
          remote_url: cleanRemote,
          branch: data.branch || 'main',
          local_hash: data.local_hash || (this.state && this.state.git_hash) || 'HEAD',
          remote_hash: data.remote_hash || data.local_hash || 'HEAD',
          behind_count: Number(data.behind_count) || 0,
          update_available: Boolean(data.update_available || (Number(data.behind_count) > 0)),
          changelog: data.changelog || '',
          changelog_lines: Array.isArray(data.changelog_lines) ? data.changelog_lines : [],
          fetch_warning: data.fetch_warning || ''
        };
        const activeEl = (typeof document !== 'undefined') ? document.activeElement : null;
        if (cleanRemote && (!activeEl || activeEl.id !== 'inp-system-git-remote')) {
          this.sysUpdateRemoteInput = cleanRemote;
        }
        if (this.state) {
          if (data.local_hash) this.state.git_hash = data.local_hash;
          if (data.branch) this.state.git_branch = data.branch;
          if (data.remote_url !== undefined) this.state.git_remote = cleanRemote;
        }
      } catch (e) {
        if (typeof this.showToast === 'function') {
          this.showToast('Unable to check upstream Git remote', 'coral');
        }
      } finally {
        this.sysUpdateChecking = false;
      }
    },

    async saveSystemGitRemote() {
      const url = (this.sysUpdateRemoteInput || '').trim();
      if (!url) {
        return this.showToast('Enter a valid Git remote URL', 'coral');
      }
      this.sysUpdateSavingRemote = true;
      try {
        const res = await this.apiPost('/api/system/git_remote', { remote_url: url });
        if (res && res.ok) {
          if (this.state) {
            this.state.git_remote = res.remote_url || url;
            if (res.git_branch) this.state.git_branch = res.git_branch;
            if (res.git_hash) this.state.git_hash = res.git_hash;
          }
          this.showToast('✓ Saved Git remote origin URL', 'green');
          await this.checkSystemUpdate();
        } else if (res && res.error) {
          this.showToast(res.error, 'coral');
        }
      } finally {
        this.sysUpdateSavingRemote = false;
      }
    },

    async runSystemUpdate() {
      if (this.sysUpdateBusy) return;
      const targetHash = (this.sysUpdateInfo && this.sysUpdateInfo.remote_hash) || '';
      const prevHash = (this.state && this.state.git_hash) || '';
      this.sysUpdateBusy = true;
      this.sysUpdateLog = 'Running ./update.sh (git pull + LDC2 native compilation)...';
      try {
        const res = await fetch('/api/system/update', {
          method: 'POST',
          headers: this.authHeaders({ 'Content-Type': 'application/json' }),
          body: JSON.stringify({})
        });
        const data = await res.json();
        const buildOut = data.log || data.output || '';
        if (!res.ok || !data.ok) {
          this.sysUpdateLog = buildOut || data.error || 'Update or compilation failed.';
          this.showToast(data.error || 'System update failed', 'coral');
          this.sysUpdateBusy = false;
          return;
        }
        this.sysUpdateLog = `${buildOut}\n[RESTART] Build succeeded! Waiting for Mech Studio service to restart and come back online...`;
        this.showToast('✓ Build succeeded! Restarting service & reloading UI...', 'green');
        await new Promise(r => setTimeout(r, 1800));
        let okPolls = 0;
        for (let attempt = 0; attempt < 30; attempt++) {
          try {
            const stRes = await fetch(`/api/state?_t=${Date.now()}`, {
              cache: 'no-store',
              headers: this.authHeaders()
            });
            if (stRes.ok) {
              const stData = await stRes.json();
              const liveHash = stData.git_hash || (stData.system_diag && stData.system_diag.git_hash) || '';
              okPolls++;
              if ((targetHash && targetHash !== prevHash && liveHash === targetHash) || okPolls >= 2) {
                window.location.reload();
                return;
              }
            }
          } catch (pollErr) {}
          await new Promise(r => setTimeout(r, 1000));
        }
        window.location.reload();
      } catch (e) {
        this.sysUpdateLog += '\n[RESTART] Service is restarting... polling until back online...';
        await new Promise(r => setTimeout(r, 2200));
        for (let attempt = 0; attempt < 25; attempt++) {
          try {
            const stRes = await fetch(`/api/state?_t=${Date.now()}`, {
              cache: 'no-store',
              headers: this.authHeaders()
            });
            if (stRes.ok) {
              window.location.reload();
              return;
            }
          } catch (pollErr) {}
          await new Promise(r => setTimeout(r, 1000));
        }
        this.sysUpdateBusy = false;
      }
    },

    persistAuthSession(token, user) {
      try {
        if (token) {
          this.authToken = token;
          localStorage.setItem('mech_token', token);
          sessionStorage.setItem('mech_token', token);
        }
        if (user && user.username) {
          this.currentUser = user;
          const uStr = JSON.stringify(user);
          localStorage.setItem('mech_user', uStr);
          sessionStorage.setItem('mech_user', uStr);
        }
      } catch (e) {}
    },

    clearAuthSession() {
      this.authToken = '';
      this.currentUser = null;
      try {
        localStorage.removeItem('mech_token');
        localStorage.removeItem('mech_user');
        sessionStorage.removeItem('mech_token');
        sessionStorage.removeItem('mech_user');
      } catch (e) {}
    },

    async login() {
      this.loginForm.error = '';
      const res = await fetch('/api/auth/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ username: this.loginForm.username, password: this.loginForm.password })
      });
      const data = await res.json();
      if (!data.ok) {
        this.loginForm.error = data.error || 'Login failed';
        return;
      }
      this.persistAuthSession(data.token, data.user);
      this.loginForm.password = '';
      if (!this.popoutMode) this.activeTab = 'studio';
      this.applyThemeDom(data.user.theme || 'dark');
      this.syncEditorPermissions();
      await this.fetchFullState(true);
    },

    async logout() {
      await fetch('/api/auth/logout', {
        method: 'POST',
        headers: this.authHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify({})
      });
      this.clearAuthSession();
    },

    async saveOwnPortal() {
      this.portalForm.msg = '';
      const res = await this.apiPost('/api/auth/portal', {
        current_password: this.portalForm.current_password,
        new_password: this.portalForm.new_password,
        theme: this.portalForm.theme
      });
      if (!res.ok) return this.showToast(res.error, 'error');
      this.applyThemeDom(this.portalForm.theme);
      this.portalForm.current_password = '';
      this.portalForm.new_password = '';
      this.portalForm.msg = 'Preferences & password saved!';
    },

    selectAdminUser(u) {
      this.selAdminUser = u.username;
      this.portalSubView = 'users';
      this.adminUserForm = {
        username: u.username, original_username: u.username, role: u.role,
        theme: u.theme || 'dark', max_attempts: u.max_attempts || 5,
        locked: Boolean(u.locked), new_password: ''
      };
    },

    newAdminUser() {
      this.selAdminUser = '';
      this.portalSubView = 'users';
      this.adminUserForm = { username: '', original_username: '', role: 'OPERATOR', theme: 'dark', max_attempts: 5, locked: false, new_password: '' };
    },

    async saveAdminUser() {
      const res = await this.apiPost('/api/admin/user/save', this.adminUserForm);
      if (!res.ok) this.showToast(res.error, 'error');
      else {
        this.selAdminUser = this.adminUserForm.username.toLowerCase();
        this.adminUserForm.original_username = this.selAdminUser;
        this.adminUserForm.new_password = '';
      }
    },

    async unlockUser(uname) {
      await this.apiPost('/api/admin/user/unlock', { username: uname });
      if (this.selAdminUser === uname) this.adminUserForm.locked = false;
    },

    deleteAdminUser() {
      if (!this.selAdminUser) return;
      const target = this.selAdminUser;
      this.askConfirm(`Delete user '${target}'?`, async () => {
        const res = await this.apiPost('/api/admin/user/delete', { username: target });
        if (!res.ok) this.showToast(res.error, 'error');
        else this.selAdminUser = '';
      });
    },

    async createApiKey() {
      const label = (this.apiKeyForm && this.apiKeyForm.name ? this.apiKeyForm.name : '').trim();
      if (!label) return this.showToast('Enter a label for the new API Key.', 'error');
      const res = await this.apiPost('/api/admin/apikey/create', {
        name: label,
        role: (this.apiKeyForm && this.apiKeyForm.role) || 'ENGINEER'
      });
      if (!res.ok) return this.showToast(res.error || 'Failed to generate API key.', 'error');
      if (res.key && res.key.key_token) {
        this.lastCreatedApiKey = res.key.key_token;
      }
      this.apiKeyForm.name = '';
    },

    revokeApiKey(keyId) {
      this.askConfirm('Revoke this Fleet / RPC API Key? Any remote node using it will lose access.', async () => {
        const res = await this.apiPost('/api/admin/apikey/revoke', { id: keyId });
        if (!res.ok && res.error) this.showToast(res.error, 'error');
      }, 'REVOKE FLEET API KEY', 'Revoke Key');
    },

    clearSecurityAuditLogs() {
      this.askConfirm('Clear old security & RPC audit log entries?', async () => {
        const res = await this.apiPost('/api/admin/logs/clear', { keep_recent: 0 });
        if (res.ok) this.auditPage = 1;
      });
    },

    filteredSecurityLogs() {
      const all = (this.state && Array.isArray(this.state.security_logs)) ? this.state.security_logs : [];
      const cat = (this.auditCategoryFilter || 'ALL').toUpperCase();
      const q = (this.auditSearchQuery || '').trim().toLowerCase();
      return all.filter(sl => {
        const ev = (sl.event_type || '').toUpperCase();
        if (cat === 'LOGINS' && !(ev.includes('LOGIN') || ev.includes('LOGOUT') || ev.includes('LOCK'))) return false;
        if (cat === 'RPC' && !ev.includes('RPC')) return false;
        if (cat === 'CONFIG' && (ev.includes('LOGIN') || ev.includes('LOGOUT') || ev.includes('RPC'))) return false;
        if (q) {
          const hay = `${sl.username || ''} ${sl.event_type || ''} ${sl.details || ''} ${sl.timestamp || ''}`.toLowerCase();
          if (!hay.includes(q)) return false;
        }
        return true;
      });
    },

    auditTotalPages() {
      return Math.max(1, Math.ceil(this.filteredSecurityLogs().length / 50));
    },

    paginatedSecurityLogs() {
      const list = this.filteredSecurityLogs();
      const page = Math.min(Math.max(1, Number(this.auditPage) || 1), Math.max(1, Math.ceil(list.length / 50)));
      const start = (page - 1) * 50;
      return list.slice(start, start + 50);
    },

    async apiPost(url, payload) {
      const res = await fetch(url, {
        method: 'POST',
        headers: this.authHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify(payload)
      });
      const data = await res.json();
      if (res.status === 401 || data.auth_required) {
        this.clearAuthSession();
        return data;
      }
      await this.fetchFullState(false);
      if (res.ok && data && data.ok && typeof this.broadcastStudioUpdate === 'function') {
        this.broadcastStudioUpdate('api_post', { url });
      }
      return data;
    },

    async fetchFullState(isFirst) {
      try {
        if (!this.authToken) {
          try {
            this.authToken = localStorage.getItem('mech_token') || sessionStorage.getItem('mech_token') || '';
          } catch (e) {}
        }
        const res = await fetch('/api/state', { headers: this.authHeaders() });
        if (res.status === 401) {
          this.clearAuthSession();
          return;
        }
        const data = await res.json();
        if (data.auth_required || !Array.isArray(data.blocks)) {
          this.clearAuthSession();
          return;
        }
        if (data.current_user) {
          this.persistAuthSession(this.authToken, data.current_user);
        }
        const prevUnsavedGlobals = (!isFirst && this.state && Array.isArray(this.state.globals))
          ? this.state.globals.filter(g => g && g._isNew)
          : [];
        const prevEditingGlobals = {};
        const prevUidMap = {};
        const activeEl = (typeof document !== 'undefined') ? document.activeElement : null;
        const activeRowKey = activeEl?.closest?.('tr[data-gvl-row]')?.getAttribute?.('data-gvl-row') || '';
        const activeLiveKey = activeEl?.getAttribute?.('data-gvl-live-input') || '';
        if (!isFirst && this.state && Array.isArray(this.state.globals)) {
          this.state.globals.forEach(g => {
            if (!g) return;
            const gKey = g._orig_name || g.name;
            const gFam = String(g._orig_family || g.family || 'GENERAL').toUpperCase();
            if (g._uid) {
              prevUidMap[gFam + '.' + gKey] = g._uid;
              prevUidMap[String(g.family || 'GENERAL').toUpperCase() + '.' + g.name] = g._uid;
              prevUidMap[gKey] = g._uid;
            }
            if (gKey && (g._editing || g._saving || activeRowKey === gKey)) {
              const isRowFocused = Boolean(g._saving || activeRowKey === gKey || activeRowKey === g.name);
              const isLiveFocused = Boolean(activeLiveKey === gKey || activeLiveKey === g.name);
              if (isRowFocused) {
                const edObj = {
                  name: g.name,
                  family: g.family,
                  var_type: g.var_type,
                  persistent: g.persistent,
                  initial_value: g.initial_value,
                  description: g.description,
                  access_scope: g.access_scope || 'private',
                  bob_exposure: g.bob_exposure || 'EXCLUDED',
                  bob_min_tier: g.bob_min_tier !== undefined ? Number(g.bob_min_tier) : 1,
                  _editing: Boolean(g._editing),
                  _live_editing: isLiveFocused,
                  _uid: g._uid
                };
                if (isLiveFocused) {
                  edObj._edit_val = g._edit_val;
                }
                prevEditingGlobals[gFam + '.' + gKey] = edObj;
                prevEditingGlobals[gKey] = edObj;
              } else {
                g._editing = false;
                g._live_editing = false;
              }
            }
          });
        }
        const prevUnsavedWatchers = (!isFirst && this.state && Array.isArray(this.state.watchers))
          ? this.state.watchers.filter(w => w && w._isNew)
          : [];
        // Only a dirty layout that actually has widgets is preserved: an empty placeholder (state still loading)
        // must never shadow the server layout.
        const preserveDirtyHmi = (!isFirst && this.hmiDirty && this.state && this.state.hmi
          && Array.isArray(this.state.hmi.widgets) && this.state.hmi.widgets.length > 0)
          ? this.state.hmi
          : null;
        const preserveDirtyWebApp = (!isFirst && this.webAppDirty && this.state && this.state.webapp)
          ? this.state.webapp
          : null;
        const prevHmi = (this.state && this.state.hmi) || null;

        this.state = data;
        if (data.sys_ram_limit_mb !== undefined) {
          const activeEl = (typeof document !== 'undefined') ? document.activeElement : null;
          if (!activeEl || activeEl.id !== 'inp-sys-ram-limit-mb') {
            this.sysRamLimitInput = Number(data.sys_ram_limit_mb) || 256;
          }
        }
        if (preserveDirtyWebApp) {
          if (data.webapp) {
            preserveDirtyWebApp.running = data.webapp.running;
            preserveDirtyWebApp.status_badge = data.webapp.status_badge;
            preserveDirtyWebApp.listening_port = data.webapp.listening_port;
          }
          this.state.webapp = preserveDirtyWebApp;
        }
        if (preserveDirtyHmi) {
          if (data.hmi) {
            preserveDirtyHmi.running = data.hmi.running;
            preserveDirtyHmi.pid = data.hmi.pid;
            preserveDirtyHmi.status_badge = data.hmi.status_badge;
            preserveDirtyHmi.display_ok = data.hmi.display_ok;
            preserveDirtyHmi.hmi_monitors = data.hmi.hmi_monitors;
          }
          this.state.hmi = preserveDirtyHmi;
        } else if (data.hmi && typeof data.hmi.full_code !== 'string' && prevHmi
          && typeof prevHmi.full_code === 'string' && prevHmi.updated_at === data.hmi.updated_at) {
          // /api/state omits full_code (fetched via GET /api/hmi): keep the already-loaded code for an unchanged layout
          data.hmi.full_code = prevHmi.full_code;
        }
        this.hmiForm = this.state.hmi;
        if (this.state.hmi && Array.isArray(this.state.hmi.widgets) && this.state.hmi.widgets.length > 0) {
          this._hmiLoaded = true;
          if (this.activeTab === 'hmi' && typeof this.drawHmiCanvas === 'function') {
            this.drawHmiCanvas();
            if (this.hmiSubView === 'code' && typeof this.state.hmi.full_code !== 'string' && typeof this.ensureHmiFullCode === 'function') {
              this.ensureHmiFullCode();
            }
          }
        } else if ((isFirst || this.activeTab === 'hmi') && typeof this.initHmiCanvas === 'function') {
          this.initHmiCanvas();
        }
        if (this.prepGridState) this.prepGridState(prevUnsavedGlobals, prevEditingGlobals, prevUnsavedWatchers, prevUidMap);
        if (typeof this.syncLiveGvlInputsDom === 'function') this.syncLiveGvlInputsDom();
        const activeBlockId = (this.blkForm && this.blkForm.block_id) || window.g_active_block_id || '';
        if (!isFirst && (activeBlockId || this.selBlock || (this.popoutMode === 'block' && this.popoutTarget))) {
          const curBlk = (data.blocks || []).find(b =>
            (activeBlockId && b.block_id === activeBlockId) ||
            (this.selBlock && b.name.toLowerCase() === this.selBlock.toLowerCase()) ||
            (this.popoutMode === 'block' && this.popoutTarget && b.name.toLowerCase() === this.popoutTarget.toLowerCase())
          );
          if (curBlk) {
            this.selBlock = curBlk.name;
            this.selectedBlock = curBlk.name;
            if (this.popoutMode === 'block') {
              this.popoutTarget = curBlk.name;
              document.title = `Studio: ${curBlk.name} — Mech Studio`;
              try {
                const u = new URL(window.location.href);
                if (u.searchParams.has('name')) u.searchParams.set('name', curBlk.name);
                if (u.searchParams.has('block')) u.searchParams.set('block', curBlk.name);
                window.history.replaceState(null, '', u.toString());
              } catch (e) {}
            }
            const nameInpFocused = activeEl && activeEl.closest && activeEl.closest('#studio-def-signature-bar') && activeEl.tagName === 'INPUT';
            const origNm = (this.blkForm.original_name || this.blkForm.orig_name || '').trim().toLowerCase();
            const localNm = (this.blkForm.name || '').trim().toLowerCase();
            const srvNm = (curBlk.name || '').trim().toLowerCase();
            const hasUnsavedRename = Boolean(origNm && localNm && localNm !== origNm && srvNm === origNm);
            if (!nameInpFocused && !hasUnsavedRename) {
              this.blkForm.name = curBlk.name;
              this.blkForm.original_name = curBlk.name;
              this.blkForm.orig_name = curBlk.name;
              window.g_active_block_orig_name = curBlk.name;
            }
            this.blkForm.block_id = curBlk.block_id || this.blkForm.block_id || '';
            this.blkForm.uid = this.blkForm.block_id;
            window.g_active_block_id = this.blkForm.block_id;
            this.blkForm.current_rev = curBlk.current_rev || 1;
            this.blkForm.last_author = curBlk.last_author || 'admin';
            this.blkForm.last_duration_ms = curBlk.last_duration_ms || 0;
            this.blkForm.run_count = curBlk.run_count || 0;
            this.blkForm.last_status = curBlk.last_status || 'IDLE';
            this.blkForm.last_output = curBlk.last_output || '';
            this.blkForm.last_run = curBlk.last_run || 'NEVER';
            this.blkForm.task_name = curBlk.task_name || 'NONE';
            this.blkForm.task_order = curBlk.task_order || 10;
            this.blkForm.allow_remote_rpc = Boolean(curBlk.allow_remote_rpc);
            this.blkForm.bob_exposure = String(curBlk.bob_exposure || 'EXCLUDED').toUpperCase();
            this.blkForm.bob_min_tier = Number(curBlk.bob_min_tier || 1);
            this.blkForm.bob_require_confirm = Boolean(curBlk.bob_require_confirm);
            if (!activeEl || activeEl.tagName !== 'INPUT') {
              this.blkForm.bob_spoken_alias = curBlk.bob_spoken_alias || '';
            }
            this.blkForm.family = (curBlk.family || 'GENERAL').toUpperCase();
            if (typeof blockCM !== 'undefined' && blockCM && !blockCM.hasFocus() && blockCM.getValue() !== (curBlk.code || '')) {
              blockCM.setValue(curBlk.code || '');
            }
          }
        }
        if (!isFirst && !this.selTask && !this.taskModalOpen && Array.isArray(data.tasks) && data.tasks.length > 0) {
          this.selectTask(data.tasks[0]);
        }
        this.currentUser = data.current_user;
        this.syncEditorPermissions();
        if (data.hal_io && (data.hal_io.hal_target_profile !== undefined || data.hal_io.active_profile !== undefined || data.hal_io.mode !== undefined)) {
          const rawProf = data.hal_target_profile || data.hal_io.hal_target_profile || data.hal_io.active_profile || data.hal_io.mode || 'NONE';
          const ioMode = (typeof this.normalizeHalProfileKey === 'function')
            ? this.normalizeHalProfileKey(rawProf)
            : String(rawProf).toUpperCase();
          this.halIoTargetProfile = ioMode;
          this.selectedHwProfile = ioMode;
          if (!this.applianceSettingsModalOpen) {
            this.halSettingsSelectedProfile = ioMode;
          }
        }
        if (this.currentUser && isFirst) this.applyThemeDom(this.currentUser.theme || 'dark');
        if (isFirst) {
          window._mechActiveApp = this;
          window.initializeSelectedHalBoard = (profIdOverride = null) => this.initializeSelectedHalBoard(profIdOverride);
          window.deinitializeHalBoard = () => this.deinitializeHalBoard();
          if (this.popoutMode === 'block' && this.popoutTarget) {
            const targetBlk = (data.blocks || []).find(b => b.name.toLowerCase() === this.popoutTarget.toLowerCase());
            if (targetBlk) {
              this.selectBlock(targetBlk);
            } else {
              this.selBlock = this.popoutTarget;
              this.selectedBlock = this.popoutTarget;
              this.blkForm.name = this.popoutTarget;
              this.blkForm.original_name = this.popoutTarget;
            }
            document.title = `Studio: ${this.popoutTarget} — Mech Studio`;
            setTimeout(() => { if (typeof blockCM !== 'undefined' && blockCM) blockCM.refresh(); }, 50);
          } else if (data.blocks.length) {
            this.selectBlock(data.blocks[0]);
          }
          if (data.globals.length) this.selectGlobal(data.globals[0]);
          if (data.tasks.length) this.selectTask(data.tasks[0]);
          if (data.devices.length) {
            if (this.popoutMode === 'device' && this.popoutTarget) {
              const targetDev = data.devices.find(d => d.name.toLowerCase() === this.popoutTarget.toLowerCase());
              if (targetDev) {
                this.selectDevice(targetDev);
                this.devViewMode = 'workspace';
              } else {
                this.selDevice = this.popoutTarget;
                this.devForm.name = this.popoutTarget;
                this.devForm.original_name = this.popoutTarget;
                this.devForm.orig_name = this.popoutTarget;
                this.devViewMode = 'workspace';
              }
              document.title = `Device Studio: ${this.popoutTarget} — Mech Studio`;
            } else {
              this.selectDevice(data.devices[0]);
            }
            const firstDb = data.devices.find(d => this.isDbProto && this.isDbProto(d.protocol));
            if (firstDb && this.inspectDbConnector) {
              this.selDbConn = firstDb.name;
              this.loadDbTables(firstDb.name);
            }
          }
          if (data.ai_models && data.ai_models.length) this.selectAi(data.ai_models[0]);
          if (data.hal_primitives.length) {
            const preferredHalName = (this.halIoTargetProfile === 'RPI_GPIO')
              ? 'raspberry_pi_gpio'
              : ((this.halIoTargetProfile === 'BECKHOFF_CX2030')
                  ? 'beckhoff_cx2030'
                  : ((this.halIoTargetProfile === 'DELL_LATITUDE_7212')
                      ? 'dell_latitude_7212'
                      : ((this.halIoTargetProfile === 'PANASONIC_FZ_G1')
                          ? 'panasonic_toughpad_fzg1'
                          : ((this.halIoTargetProfile === 'DELL_GATEWAY_3001') ? 'dell_edge_gateway_3001' : 'karbon_300'))));
            const targetHal = (this.popoutMode === 'hal_driver' && this.popoutTarget)
              ? data.hal_primitives.find(h => h.name.toLowerCase() === this.popoutTarget.toLowerCase())
              : data.hal_primitives.find(h => h.name.toLowerCase() === preferredHalName);
            this.selectHal(targetHal || data.hal_primitives[0], this.popoutMode !== 'hal_driver');
            if (this.popoutMode === 'hal_driver') {
              document.title = `HAL Studio: hal.${(targetHal || data.hal_primitives[0]).name} — Mech Studio`;
              setTimeout(() => { if (typeof halCM !== 'undefined' && halCM) halCM.refresh(); }, 50);
            }
          }
          if (data.users && data.users.length) this.selectAdminUser(data.users[0]);
          if (typeof this.syncGpsFormFromState === 'function') this.syncGpsFormFromState();
          if (typeof this.syncHistorianFormFromState === 'function') this.syncHistorianFormFromState();
          if (Array.isArray(data.flight_recordings) && data.flight_recordings.length && typeof this.selectFlightRecording === 'function') {
            this.selectFlightRecording(data.flight_recordings[0]);
          }
        }
        if (typeof this.refreshXrayGhostValues === 'function') {
          this.refreshXrayGhostValues();
        }
      } catch (e) {}
    },

    async fetchTelemetry() {
      if (!this._visListenerBound && typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
        this._visListenerBound = true;
        document.addEventListener('visibilitychange', () => {
          if (!document.hidden && this.currentUser) {
            this.fetchTelemetry();
          }
        });
      }
      if ((typeof document !== 'undefined' && document.hidden) || this.dragBlockName || !this.currentUser || this._telemetryInFlight) return;
      this._telemetryInFlight = true;
      try {
        const res = await fetch('/api/telemetry', { headers: this.authHeaders() });
        if (res.status === 401) {
          this.clearAuthSession();
          return;
        }
        const tel = await res.json();
        if (tel.auth_required || !tel.globals_telemetry) {
          if (tel.auth_required) this.clearAuthSession();
          return;
        }

        if (
          tel.current_user && (
            !this.currentUser ||
            this.currentUser.username !== tel.current_user?.username ||
            this.currentUser.role !== tel.current_user?.role ||
            this.currentUser.theme !== tel.current_user?.theme
          )
        ) {
          this.currentUser = tel.current_user;
          this.syncEditorPermissions();
        }
        if (this.state.cyclic_enabled !== tel.cyclic_enabled) this.state.cyclic_enabled = tel.cyclic_enabled;
        if (this.state.tick_count !== tel.tick_count) this.state.tick_count = tel.tick_count;
        if (tel.queue_rev !== undefined && tel.queue_rev !== this._hmiQueueRev) {
          this.state.queue_rev = tel.queue_rev;
          if (typeof this.fetchHmiQueue === 'function') this.fetchHmiQueue();
        }
        if (tel.loop_ticks !== undefined && this.state.loop_ticks !== tel.loop_ticks) this.state.loop_ticks = tel.loop_ticks;
        if (this.state.safe_mode !== tel.safe_mode) this.state.safe_mode = tel.safe_mode;
        if (tel.git_hash && this.state.git_hash !== tel.git_hash) {
          this.state.git_hash = tel.git_hash;
          const bootCommit = (typeof window !== 'undefined' && window.__MECH_BOOT_COMMIT) ? String(window.__MECH_BOOT_COMMIT) : '';
          if (bootCommit && bootCommit !== '{{GIT_HASH}}' && bootCommit !== tel.git_hash && !this.editorDirty && !this._reloadingForOta) {
            this._reloadingForOta = true;
            window.location.reload();
            return;
          }
        }
        if (tel.git_branch && this.state.git_branch !== tel.git_branch) this.state.git_branch = tel.git_branch;
        if (tel.git_remote !== undefined && this.state.git_remote !== tel.git_remote) this.state.git_remote = tel.git_remote;
        if (tel.cpu_count !== undefined && this.state.cpu_count !== tel.cpu_count) this.state.cpu_count = tel.cpu_count;
        if (tel.node_uuid && this.state.node_uuid !== tel.node_uuid) this.state.node_uuid = tel.node_uuid;
        if (tel.manager_url !== undefined && this.state.manager_url !== tel.manager_url) this.state.manager_url = tel.manager_url;
        if (tel.fleet_role && this.state.fleet_role !== tel.fleet_role) this.state.fleet_role = tel.fleet_role;
        if (tel.manager_enrolled !== undefined && this.state.manager_enrolled !== tel.manager_enrolled) this.state.manager_enrolled = tel.manager_enrolled;
        if (tel.local_api_token && this.state.local_api_token !== tel.local_api_token) this.state.local_api_token = tel.local_api_token;

        if (Array.isArray(tel.logs)) {
          const curLogs = this.state.logs || [];
          if (tel.logs.length !== curLogs.length || (tel.logs[0]?.id !== curLogs[0]?.id)) {
            this.state.logs = tel.logs;
          }
        }
        if (Array.isArray(tel.terminal_lines)) {
          const curTerm = this.state.terminal_lines || [];
          if (
            tel.terminal_lines.length !== curTerm.length ||
            tel.terminal_lines[tel.terminal_lines.length - 1] !== curTerm[curTerm.length - 1]
          ) {
            this.state.terminal_lines = tel.terminal_lines;
          }
        }
        if (this.state.term_cwd !== tel.term_cwd) this.state.term_cwd = tel.term_cwd;
        if (tel.process_rss_mb !== undefined && this.state.process_rss_mb !== tel.process_rss_mb) {
          this.state.process_rss_mb = tel.process_rss_mb;
        }
        if (tel.sys_ram_limit_mb !== undefined) {
          this.state.sys_ram_limit_mb = tel.sys_ram_limit_mb;
          const activeEl = (typeof document !== 'undefined') ? document.activeElement : null;
          if (!activeEl || activeEl.id !== 'inp-sys-ram-limit-mb') {
            this.sysRamLimitInput = Number(tel.sys_ram_limit_mb) || 256;
          }
        }
        if (tel.sys_ram_over_limit !== undefined) {
          this.state.sys_ram_over_limit = Boolean(tel.sys_ram_over_limit);
        }
        if (tel.sys_uptime_ms !== undefined) {
          this.state.sys_uptime_ms = tel.sys_uptime_ms;
        }
        if (tel.webhook_queue) {
          this.state.webhook_queue = tel.webhook_queue;
        }
        if (tel.system_diag) {
          if (!this.state.system_diag) this.state.system_diag = tel.system_diag;
          else Object.assign(this.state.system_diag, tel.system_diag);
        }
        if (tel.host_btop) {
          if (!this.state.host_btop) this.state.host_btop = tel.host_btop;
          else Object.assign(this.state.host_btop, tel.host_btop);
        }
        if (tel.hal_io) {
          this.state.hal_io = tel.hal_io;
        }
        if (Array.isArray(tel.nic_roles)) {
          this.state.nic_roles = tel.nic_roles;
          if (this.state.system_hw) {
            this.state.system_hw.physical_nics = tel.nic_roles;
          }
        }
        if (tel.mech_mini) {
          this.state.mech_mini = tel.mech_mini;
          if (Array.isArray(tel.mech_mini.adopted) && Array.isArray(this.state.devices)) {
            tel.mech_mini.adopted.forEach(mm => {
              const dv = this.state.devices.find(x => x && x.name && mm.alias_name && x.name.toLowerCase() === mm.alias_name.toLowerCase());
              if (dv) {
                dv.last_status = mm.online ? (mm.safe_off_active ? 'SAFE_OFF' : 'ONLINE') : (mm.watchdog_state === 'TRIPPED' ? 'FAULT' : 'OFFLINE');
                dv.slot_num = Number(mm.slot_num || 0);
                dv.io_ifname = mm.io_ifname || '';
                dv.assigned_ip = mm.assigned_ip || '';
                if (mm.endpoint) {
                  dv.address = mm.endpoint;
                  dv.endpoint = mm.transport === 'USB_COBS' ? mm.endpoint : `${mm.endpoint}:${mm.udp_port || 12077}`;
                }
                dv.rtt_ms = Number(mm.rtt_ms || 0);
                dv.last_latency_ms = Number(mm.rtt_ms || 0);
                dv.rx_ok_count = Number(mm.rx_ok_count || 0);
                dv.crc_err_count = Number(mm.crc_err_count || 0);
                dv.timeout_count = Number(mm.timeout_count || 0);
                dv.watchdog_state = String(mm.watchdog_state || 'OFFLINE');
              }
            });
          }
        }
        if (tel.mechlink) {
          this.state.mechlink = tel.mechlink;
          if (Array.isArray(tel.mechlink.adopted) && Array.isArray(this.state.devices)) {
            tel.mechlink.adopted.forEach(ml => {
              const dv = this.state.devices.find(x => x && x.name && ml.alias_name && x.name.toLowerCase() === ml.alias_name.toLowerCase());
              if (dv) {
                dv.last_status = ml.online ? (ml.safe_off_active ? 'SAFE_OFF' : 'ONLINE') : (ml.watchdog_state === 'TRIPPED' ? 'FAULT' : 'OFFLINE');
                dv.slot_num = Number(ml.slot_num || 0);
                dv.io_ifname = ml.io_ifname || '';
                dv.assigned_ip = ml.assigned_ip || '';
                if (ml.endpoint) {
                  dv.address = ml.endpoint;
                  dv.endpoint = `${ml.endpoint}:${ml.udp_port || 12077}`;
                }
                dv.rtt_ms = Number(ml.rtt_ms || 0);
                dv.last_latency_ms = Number(ml.rtt_ms || 0);
                dv.rx_ok_count = Number(ml.rx_ok_count || 0);
                dv.crc_err_count = Number(ml.crc_err_count || 0);
                dv.timeout_count = Number(ml.timeout_count || 0);
                dv.watchdog_state = String(ml.watchdog_state || 'OFFLINE');
                dv.scan_us = Number(ml.scan_us || 0);
                dv.base_24v_ok = Boolean(ml.base_24v_active);
              }
            });
          }
        }
        if (tel.hal_target_profile !== undefined) {
          this.state.hal_target_profile = tel.hal_target_profile;
        }
        if (tel.hal_initialized !== undefined) {
          this.state.hal_initialized = Boolean(tel.hal_initialized);
        }
        if (tel.io_mode !== undefined) {
          this.state.io_mode = tel.io_mode;
        }
        if (tel.ecat_bus_up !== undefined) {
          this.state.ecat_bus_up = Boolean(tel.ecat_bus_up);
        }
        if (tel.ecat_wkc_actual !== undefined) {
          this.state.ecat_wkc_actual = Number(tel.ecat_wkc_actual || 0);
        }
        if (tel.ecat_wkc_expected !== undefined) {
          this.state.ecat_wkc_expected = Number(tel.ecat_wkc_expected || 0);
        }
        if (tel.ecat_slave_count !== undefined) {
          this.state.ecat_slave_count = Number(tel.ecat_slave_count || 0);
        }
        if (tel.mech_ai_installed !== undefined) {
          this.state.mech_ai_installed = Boolean(tel.mech_ai_installed);
        }
        this.state.globals_telemetry = tel.globals_telemetry;
        if (tel.controllers_telemetry) {
          this.state.controllers_telemetry = tel.controllers_telemetry;
          (this.state.controllers || []).forEach(c => {
            if (tel.controllers_telemetry[c.card_id]) {
              c.runtime = tel.controllers_telemetry[c.card_id];
            }
          });
          if (this.ctrlCurveModalOpen && typeof this.drawTargetCurveCanvas === 'function' && this._ctrlDragWaypointIdx < 0) {
            this.drawTargetCurveCanvas();
          }
        }
        if (tel.historian) {
          this.state.historian = tel.historian;
        }
        if (tel.hmi_telemetry) {
          if (!this.state.hmi_telemetry) this.state.hmi_telemetry = tel.hmi_telemetry;
          else Object.assign(this.state.hmi_telemetry, tel.hmi_telemetry);
        }
        if (tel.webapp_telemetry) {
          if (!this.state.webapp_telemetry) this.state.webapp_telemetry = tel.webapp_telemetry;
          else Object.assign(this.state.webapp_telemetry, tel.webapp_telemetry);
        }
        if (Array.isArray(tel.hmi_monitors)) {
          const curMons = this.state.hmi_monitors || [];
          if (JSON.stringify(tel.hmi_monitors) !== JSON.stringify(curMons)) {
            this.state.hmi_monitors = tel.hmi_monitors;
          }
        }

        const seenFullKeys = new Set();
        (this.state.globals || []).forEach(g => {
          const gFamKey = String(g._orig_family || g.family || 'GENERAL').toUpperCase();
          const fullKey = gFamKey + '.' + (g._orig_name || g.name);
          seenFullKeys.add(fullKey);
          const gt = tel.globals_telemetry[fullKey] || tel.globals_telemetry[g.name] || (g._orig_name ? tel.globals_telemetry[g._orig_name] : null);
          if (gt) {
            if (g.live_value !== gt.live_value) g.live_value = gt.live_value;
            if (gt.value !== undefined && g.value_str !== gt.value) {
              g.value_str = gt.value;
              g.value = gt.value;
            }
            if (g.updated_at !== gt.updated_at) g.updated_at = gt.updated_at;
            if (gt.quality !== undefined && g.quality !== gt.quality) g.quality = gt.quality;
            if (gt.forced !== undefined && g.forced !== gt.forced) g.forced = Boolean(gt.forced);
            if (gt.forced_value !== undefined && g.forced_value !== gt.forced_value) g.forced_value = gt.forced_value;
            if (gt.age_ms !== undefined) g.age_ms = gt.age_ms;
            if (gt.stale_timeout_ms !== undefined) g.stale_timeout_ms = gt.stale_timeout_ms;
            if (gt.access_scope !== undefined && g.access_scope !== gt.access_scope) g.access_scope = gt.access_scope;
            if (gt.bob_exposure !== undefined && g.bob_exposure !== gt.bob_exposure) g.bob_exposure = gt.bob_exposure;
            if (gt.bob_min_tier !== undefined && g.bob_min_tier !== gt.bob_min_tier) g.bob_min_tier = Number(gt.bob_min_tier);
            if (!g._live_editing && this.displayGvlVal) {
              const nextDisp = this.displayGvlVal(g);
              if (g._edit_val !== nextDisp) g._edit_val = nextDisp;
            }
          }
        });
        /* Auto-adopt sidecar slots (e.g. MOTION.* / COM.*) that appeared after initial /api/state load */
        if (Array.isArray(this.state.globals) && tel.globals_telemetry) {
          for (const [tKey, gt] of Object.entries(tel.globals_telemetry)) {
            if (!gt || typeof gt !== 'object') continue;
            const fam = String(gt.family || '').toUpperCase();
            if ((fam === 'MOTION' || fam === 'COM') && tKey.startsWith(fam + '.') && !seenFullKeys.has(tKey)) {
              const shortNm = tKey.slice(fam.length + 1);
              if (!shortNm) continue;
              seenFullKeys.add(tKey);
              const lv = gt.live_value;
              const vType = typeof lv === 'boolean' ? 'bool' : (typeof lv === 'number' ? (Number.isInteger(lv) && String(gt.value || '').indexOf('.') < 0 ? 'int' : 'float') : 'str');
              this.state.globals.push({
                name: shortNm,
                _orig_name: shortNm,
                family: fam,
                _orig_family: fam,
                var_type: vType,
                value_str: String(gt.value ?? ''),
                value: String(gt.value ?? ''),
                live_value: lv,
                access_scope: gt.access_scope || 'read_only',
                bob_exposure: gt.bob_exposure || 'EXCLUDED',
                bob_min_tier: gt.bob_min_tier !== undefined ? Number(gt.bob_min_tier) : 1,
                quality: gt.quality || 'GOOD',
                forced: Boolean(gt.forced),
                forced_value: gt.forced_value || '',
                persistent: 0,
                initial_value: String(gt.value ?? ''),
                description: '',
                updated_at: gt.updated_at || '',
                _editing: false,
                _live_editing: false
              });
            }
          }
        }
        if (typeof this.syncLiveGvlInputsDom === 'function') {
          this.syncLiveGvlInputsDom();
        }

        if (Array.isArray(tel.flight_recordings)) {
          this.state.flight_recordings = tel.flight_recordings;
        }
        if (typeof this.refreshXrayGhostValues === 'function') {
          this.refreshXrayGhostValues(false);
        }

        (this.state.tasks || []).forEach(t => {
          const tt = tel.tasks_telemetry[t.task_name];
          if (tt) {
            if (tt.last_cycle_ms !== undefined && t.last_cycle_ms !== tt.last_cycle_ms) t.last_cycle_ms = tt.last_cycle_ms;
            if (tt.last_cycle_us !== undefined && t.last_cycle_us !== tt.last_cycle_us) t.last_cycle_us = tt.last_cycle_us;
            if (tt.max_cycle_ms !== undefined && t.max_cycle_ms !== tt.max_cycle_ms) t.max_cycle_ms = tt.max_cycle_ms;
            if (tt.max_cycle_us !== undefined && t.max_cycle_us !== tt.max_cycle_us) t.max_cycle_us = tt.max_cycle_us;
            if (tt.jitter_us !== undefined && t.jitter_us !== tt.jitter_us) t.jitter_us = tt.jitter_us;
            if (tt.max_jitter_us !== undefined && t.max_jitter_us !== tt.max_jitter_us) t.max_jitter_us = tt.max_jitter_us;
            if (tt.cycle_count !== undefined && t.cycle_count !== tt.cycle_count) t.cycle_count = tt.cycle_count;
            if (tt.last_run !== undefined && t.last_run !== tt.last_run) t.last_run = tt.last_run;
            if (tt.consec_faults !== undefined && t.consec_faults !== tt.consec_faults) t.consec_faults = tt.consec_faults;
            if (tt.overrun_count !== undefined && t.overrun_count !== tt.overrun_count) t.overrun_count = tt.overrun_count;
            if (tt.exceed_count !== undefined && t.exceed_count !== tt.exceed_count) t.exceed_count = tt.exceed_count;
            if (tt.os_tid !== undefined && t.os_tid !== tt.os_tid) t.os_tid = tt.os_tid;
            if (tt.cpu_core !== undefined && t.cpu_core !== tt.cpu_core) t.cpu_core = tt.cpu_core;
            if (tt.active_core !== undefined && t.active_core !== tt.active_core) t.active_core = tt.active_core;
            if (tt.thread_state !== undefined && t.thread_state !== tt.thread_state) t.thread_state = tt.thread_state;
            if (tt.owned_families !== undefined && t.owned_families !== tt.owned_families) t.owned_families = tt.owned_families;
            if (tt.owned_families_list !== undefined) t.owned_families_list = tt.owned_families_list;
            if (tt.status !== undefined && t.status !== tt.status) t.status = tt.status;
            if (tt.enabled !== undefined && t.enabled !== tt.enabled) t.enabled = tt.enabled;
            if (this.selTask === t.task_name) {
              this.taskForm.consec_faults = tt.consec_faults;
              this.taskForm.overrun_count = tt.overrun_count;
              this.taskForm.exceed_count = tt.exceed_count ?? tt.overrun_count ?? 0;
              this.taskForm.active_core = tt.active_core ?? 0;
              this.taskForm.thread_state = tt.thread_state || (tt.enabled ? 'IDLE' : 'IDLE');
              this.taskForm.status = tt.status;
              if (!this.taskModalOpen) {
                this.taskForm.enabled = Boolean(tt.enabled);
              }
            }
          }
        });

        const hasOpenTaskDraft = (this.activeTab === 'tasks' && Array.isArray(this.taskDraftRows) && this.taskDraftRows.length > 0);
        if (!hasOpenTaskDraft) {
          (this.state.blocks || []).forEach(b => {
            const bt = tel.blocks_telemetry[b.name];
            if (bt) {
              if (bt.current_rev !== undefined && b.current_rev !== bt.current_rev) b.current_rev = bt.current_rev;
              if (bt.last_author !== undefined && b.last_author !== bt.last_author) b.last_author = bt.last_author;
              if (bt.last_duration_ms !== undefined && b.last_duration_ms !== bt.last_duration_ms) b.last_duration_ms = bt.last_duration_ms;
              if (bt.run_count !== undefined && b.run_count !== bt.run_count) b.run_count = bt.run_count;
              if (bt.last_status !== undefined && b.last_status !== bt.last_status) b.last_status = bt.last_status;
              if (bt.last_run !== undefined && b.last_run !== bt.last_run) b.last_run = bt.last_run;
              if (bt.last_output !== undefined && b.last_output !== bt.last_output) b.last_output = bt.last_output;
              if (this.selBlock === b.name) {
                this.blkForm.current_rev = bt.current_rev;
                this.blkForm.last_author = bt.last_author;
                this.blkForm.last_duration_ms = bt.last_duration_ms;
                this.blkForm.run_count = bt.run_count;
                this.blkForm.last_status = bt.last_status || 'IDLE';
                this.blkForm.last_run = bt.last_run || 'NEVER';
                if (bt.last_output !== undefined) this.blkForm.last_output = bt.last_output;
              }
            }
          });
        }

        (this.state.devices || []).forEach(d => {
          if (tel.devices_telemetry[d.name]) Object.assign(d, tel.devices_telemetry[d.name]);
        });

        if (Array.isArray(tel.dataframes)) {
          this.state.dataframes = tel.dataframes;
        }
        if (Array.isArray(tel.processes)) {
          this.state.processes = tel.processes;
        }

        if (this.state.ai_models && tel.ai_telemetry) {
          this.state.ai_models.forEach(m => {
            if (tel.ai_telemetry[m.name]) {
              Object.assign(m, tel.ai_telemetry[m.name]);
              if (this.selAi === m.name) this.aiForm.last_output = m.last_output;
            }
          });
        }

        if (this.state.watchers) {
          this.state.watchers.forEach(w => {
            if (tel.watchers_telemetry[w.id]) Object.assign(w, tel.watchers_telemetry[w.id]);
          });
        }
        if (tel.gps_telemetry && this.state.gps) {
          if (tel.gps_telemetry.live) this.state.gps.live = tel.gps_telemetry.live;
          if (Array.isArray(tel.gps_telemetry.geofences)) this.state.gps.geofences = tel.gps_telemetry.geofences;
        }
        if (tel.pending_proposals_count !== undefined) {
          this.state.pending_proposals_count = tel.pending_proposals_count;
        }
      } catch (e) {
      } finally {
        this._telemetryInFlight = false;
      }
    },

    toggleRightDrawer() {
      this.rightDrawerOpen = !this.rightDrawerOpen;
      this.showRightSidebar = this.rightDrawerOpen;
      setTimeout(() => {
        if (blockCM) blockCM.refresh();
        if (halCM) halCM.refresh();
        if (typeof this.drawHmiRulers === 'function') this.drawHmiRulers();
      }, 30);
    },

    switchTab(tab) {
      const prevTab = this.activeTab;
      if (prevTab === 'patchbay' && tab !== 'patchbay' && typeof this.onLeavePatchbayTab === 'function') {
        this.onLeavePatchbayTab();
      }
      if (prevTab === 'sequences' && tab !== 'sequences' && typeof this.onLeaveSequencesTab === 'function') {
        this.onLeaveSequencesTab();
      }
      if (prevTab === 'scope' && tab !== 'scope' && typeof this.onLeaveScopeTab === 'function') {
        this.onLeaveScopeTab();
      }
      if (tab === 'databases') {
        this.activeTab = 'devices';
        if (typeof this.setDevSubTab === 'function') this.setDevSubTab('db');
        else { this.devCategory = 'db'; this.devSubTab = 'db'; }
        tab = 'devices';
      } else {
        this.activeTab = tab;
      }
      if (tab === 'patchbay' && typeof this.onEnterPatchbayTab === 'function') {
        this.onEnterPatchbayTab();
      }
      if (tab === 'sequences' && typeof this.onEnterSequencesTab === 'function') {
        this.onEnterSequencesTab();
      }
      if (tab === 'scope' && typeof this.onEnterScopeTab === 'function') {
        this.onEnterScopeTab();
      }
      this.filter = '';
      this.rightDrawerOpen = (tab === 'hmi');
      this.showRightSidebar = this.rightDrawerOpen;
      if (tab === 'tasks' && this.state && Array.isArray(this.state.tasks) && this.state.tasks.length > 0) {
        if (!this.selTask || !this.state.tasks.some(t => t.task_name === this.selTask)) {
          this.selectTask(this.state.tasks[0]);
        }
      }
      if (tab === 'studio' && blockCM) setTimeout(() => blockCM.refresh(), 20);
      if (tab === 'hal' && halCM) {
        if (this.halSubView === 'driver' && this.state && Array.isArray(this.state.hal_primitives) && this.state.hal_primitives.length) {
          const cur = this.state.hal_primitives.find(h => h.name === this.selHal) || this.state.hal_primitives[0];
          if (cur && (!halCM.getValue() || halCM.getValue().trim().length < 80)) {
            this.selectHal(cur, true);
          }
        }
        setTimeout(() => halCM.refresh(), 30);
        setTimeout(() => halCM.refresh(), 120);
      }
      if (tab === 'hmi') {
        if (typeof this.initHmiCanvas === 'function') this.initHmiCanvas();
        setTimeout(() => {
          if (typeof this.drawHmiCanvas === 'function') this.drawHmiCanvas();
          else if (typeof this.drawHmiRulers === 'function') this.drawHmiRulers();
        }, 40);
      }
      if (tab === 'devices') {
        if (typeof this.loadSnapOnModules === 'function') this.loadSnapOnModules();
        if (this.devCategory === 'db' && this.selDbConn) this.loadDbTables(this.selDbConn);
      }
      if (tab === 'gps' && typeof this.syncGpsFormFromState === 'function') this.syncGpsFormFromState();
    },

    leftHeaderTitle() {
      return {
        studio: 'Function Blocks', gvl: 'Globals & Watchers',
        tasks: 'Master Tasks', devices: 'Snap-On Modules & Devices', ai: 'AI Models & Agents', hal: 'HAL Drivers & Ports',
        hmi: 'HMI Screen Config', terminal: 'Shell Shortcuts', portal: 'User Portal & Admin'
      }[this.activeTab] || 'Explorer';
    },

    leftNewLabel() {
      if (this.activeTab === 'portal') return (this.currentUser && this.currentUser.role === 'ADMIN') ? '+ New User' : '';
      if (!this.canEdit()) return '';
      return {
        studio: '+ Create Block', gvl: '+ New Global',
        tasks: '+ New Task', devices: '+ New Device', ai: '+ New AI Model', hal: '+ New HAL Fn', terminal: ''
      }[this.activeTab] || '';
    },

    handleLeftNew() {
      if (this.activeTab === 'studio') this.newBlock();
      else if (this.activeTab === 'gvl') this.newGlobal();
      else if (this.activeTab === 'tasks') this.newTask();
      else if (this.activeTab === 'devices') this.newDevice();
      else if (this.activeTab === 'ai') this.newAi();
      else if (this.activeTab === 'hal') this.newHal();
      else if (this.activeTab === 'portal') this.newAdminUser();
    },
};
