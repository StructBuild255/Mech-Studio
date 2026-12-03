let blockCM = null;
let halCM = null;
let lastCursor = { line: 0, ch: 0 };

document.addEventListener('alpine:init', () => {
  Alpine.data('mechStudio', () => ({
    ...window.MechModCore,
    ...window.MechModAuthApi,
    ...window.MechModStudio,
    ...window.MechModGvl,
    ...window.MechModTasks,
    ...window.MechModDevices,
    ...window.MechModHal,
    ...window.MechModControl,
    ...window.MechModPatchbay,
    ...window.MechModSequences,
    ...window.MechModScope,
    ...window.MechModProposals,
    cartModalOpen: false,
    cartSearch: '',
    filteredCartridges() {
      const list = (this.state.cartridge_info && this.state.cartridge_info.cartridges) || [];
      const q = (this.cartSearch || '').toLowerCase().trim();
      if (!q) return list;
      return list.filter(c => c.name.toLowerCase().includes(q) || c.path.toLowerCase().includes(q) || c.storage.toLowerCase().includes(q));
    },
    pickEmptySlot(slotNum) {
      const count = ((this.state.cartridge_info && this.state.cartridge_info.cartridges) || []).length + slotNum;
      this.cartNewMode = 'clone';
      this.cartNewName = `machine_0${count}.sqlite`;
      const inp = document.getElementById('cart-new-name-inp');
      if (inp) inp.focus();
    },
    deleteCartridgeFile(c) {
      this.askConfirm(`Remove cartridge '${c.name}'? (A .deleted.bak backup will be kept on disk)`, async () => {
        const r = await this.apiPost('/api/cartridge/delete', { path: c.path });
        if (r && r.ok) { this.state.cartridge_info = r.cartridge_info; this.cartMsg = `Removed ${c.name}`; }
        else if (r && r.error) this.showToast(r.error, 'error');
      });
    },
    refreshActiveEditorsAfterMount() {
      this.hmiDirty = false;
      this.webAppDirty = false;
      if (this.state.blocks && this.state.blocks.length) this.selectBlock(this.state.blocks[0]);
      else { this.selBlock = ''; this.newBlock(); }
      if (this.state.hal_primitives && this.state.hal_primitives.length) this.selectHal(this.state.hal_primitives[0]);
      else this.newHal();
      // /api/state no longer carries hmi.full_code — reload the complete HMI record (widgets + runner code).
      if (typeof this.reloadHmiFromServer === 'function') this.reloadHmiFromServer();
      else if (typeof hmiCM !== 'undefined' && hmiCM && this.state.hmi && this.state.hmi.full_code) hmiCM.setValue(this.state.hmi.full_code);
    },
    cartDirInput: '',
    cartNewName: '',
    cartNewMode: 'blank',
    cartUploadName: '',
    cartUploadBytes: null,
    cartUploadMount: true,
    cartCollision: null,
    cartMsg: '',
    lastActiveByDomain: {
      CONTROL: 'mod_blocks',
      HMI_HW: 'mod_patchbay',
      DATA_INT: 'mod_db_conn',
      SYS_SEC: 'mod_field_devs'
    },
    domainContainers: [
      {
        id: 'CONTROL',
        label: 'Control & Automation',
        defaultModId: 'mod_blocks',
        dotClass: 'bg-cyan-400 shadow-[0_0_6px_#22d3ee]',
        activeClass: 'bg-cyan-500/15 border-gh-cyan text-white font-extrabold shadow-[0_0_10px_rgba(88,166,255,0.2)]',
        items: [
          { key: 'studio', modId: 'mod_blocks', label: 'Function Blocks' },
          { key: 'gvl', modId: 'mod_gvl', label: 'Globals & Watchers' },
          { key: 'tasks', modId: 'mod_tasks', label: 'Master Tasks' },
          { key: 'control', modId: 'mod_control', label: 'PID & Control Loops' },
          { key: 'sequences', modId: 'mod_sequences', label: 'Sequences & Interlocks' },
          { key: 'scope', modId: 'mod_scope', label: 'MechScope 1 kHz' }
        ]
      },
      {
        id: 'HMI_HW',
        label: 'Field I/O & HMI',
        defaultModId: 'mod_patchbay',
        dotClass: 'bg-emerald-400 shadow-[0_0_6px_#34d399]',
        activeClass: 'bg-emerald-500/15 border-emerald-400 text-white font-extrabold shadow-[0_0_10px_rgba(52,211,153,0.2)]',
        items: [
          { key: 'patchbay', modId: 'mod_patchbay', label: 'Hardware Patchbay' },
          { key: 'hmi', modId: 'mod_hmi', label: 'HMI Builder' },
          { key: 'hal_dio', modId: 'mod_dio', label: 'Digital I/O & Relays' },
          { key: 'hal_matrix', modId: 'mod_bus', label: 'Hardware Matrix' },
          { key: 'hal_drivers', modId: 'mod_hal_drv', label: 'HAL Drivers (C++/D)' }
        ]
      },
      {
        id: 'DATA_INT',
        label: 'Data & Integrations',
        defaultModId: 'mod_db_conn',
        dotClass: 'bg-purple-400 shadow-[0_0_6px_#c084fc]',
        activeClass: 'bg-purple-500/15 border-purple-400 text-white font-extrabold shadow-[0_0_10px_rgba(192,132,252,0.2)]',
        items: [
          { key: 'databases', modId: 'mod_db_conn', label: 'Database Connectors' },
          { key: 'apis', modId: 'mod_web_fleet_api', label: 'Web APIs' }
        ]
      },
      {
        id: 'SYS_SEC',
        label: 'Appliance & System',
        defaultModId: 'mod_field_devs',
        dotClass: 'bg-amber-400 shadow-[0_0_6px_#fbbf24]',
        activeClass: 'bg-amber-500/15 border-amber-400 text-white font-extrabold shadow-[0_0_10px_rgba(251,191,36,0.2)]',
        items: [
          { key: 'devices', modId: 'mod_field_devs', label: 'Snap-On Modules' },
          { key: 'cartridge', modId: 'mod_cart', label: 'Cartridge / Backup' },
          { key: 'terminal', modId: 'mod_term', label: 'Web Terminal' },
          { key: 'users', modId: 'mod_rbac', label: 'Users & Access' }
        ]
      }
    ],
    currentContainerGroup() {
      if (this.activeTab === 'home') return null;
      const curId = this.currentModuleId ? this.currentModuleId() : '';
      return (this.domainContainers || []).find(g => g.items.some(i => i.modId === curId)) || null;
    },
    isDomainActive(domainId) {
      if (this.activeTab === 'home') return false;
      const grp = this.currentContainerGroup();
      return Boolean(grp && grp.id === domainId);
    },
    selectTopDomain(domainId) {
      const grp = (this.domainContainers || []).find(g => g.id === domainId);
      if (!grp || !grp.items.length) return;
      const targetModId = (this.lastActiveByDomain && this.lastActiveByDomain[domainId]) || grp.defaultModId || grp.items[0].modId;
      const validItem = grp.items.find(i => i.modId === targetModId) || grp.items[0];
      this.openApplianceModule(validItem.modId);
    },
    currentContainerSiblings() {
      const grp = this.currentContainerGroup();
      if (!grp) return [];
      return grp.items;
    },
    isSiblingActive(sib) {
      if (!sib) return false;
      const curId = this.currentModuleId ? this.currentModuleId() : '';
      return sib.modId === curId;
    },
    openSiblingModule(sib) {
      if (!sib) return;
      const grp = this.currentContainerGroup();
      if (grp && this.lastActiveByDomain) {
        this.lastActiveByDomain[grp.id] = sib.modId;
      }
      this.openApplianceModule(sib.modId || sib.key);
    },
    openCartridgeModal() {
      const ci = this.state.cartridge_info || {};
      this.cartDirInput = ci.custom_dir || '';
      this.cartNewName = '';
      this.cartCollision = null;
      this.cartMsg = '';
      this.cartModalOpen = true;
    },
    async saveCartridgeDir() {
      const r = await this.apiPost('/api/cartridge/dir', { dir_path: this.cartDirInput });
      if (r && r.ok) { this.state.cartridge_info = r.cartridge_info; this.cartMsg = 'Lookup directory updated & scanned.'; }
      else if (r && r.error) this.showToast(r.error, 'error');
    },
    async mountCartridgeFile(path) {
      const r = await this.apiPost('/api/cartridge/mount', { path });
      if (r && r.ok) { await this.fetchFullState(); this.refreshActiveEditorsAfterMount(); this.cartMsg = `⚡ Loaded & pinned '${r.cartridge_info.active_name}' as durable boot instance!`; }
      else if (r && r.error) this.showToast(r.error, 'error');
    },
    async createOrCloneCartridge() {
      if (!this.cartNewName) return;
      const r = await this.apiPost('/api/cartridge/create', { name: this.cartNewName, mode: this.cartNewMode });
      if (r && r.ok) { this.cartNewName = ''; await this.fetchFullState(); this.refreshActiveEditorsAfterMount(); this.cartMsg = `⚡ Created & mounted '${r.cartridge_info.active_name}' as active instance!`; }
      else if (r && r.error) this.showToast(r.error, 'error');
    },
    async onPickCartridgeFile(e) {
      const file = e.target.files && e.target.files[0];
      if (!file) return;
      this.cartUploadName = file.name;
      this.cartUploadBytes = await file.arrayBuffer();
      this.cartCollision = null;
      e.target.value = '';
      await this.submitCartridgeUpload(false);
    },
    async submitCartridgeUpload(overwrite = false) {
      if (!this.cartUploadBytes) return;
      const baseHdrs = typeof this.authHeaders === 'function'
        ? this.authHeaders()
        : (this.authToken ? { 'X-Mech-Token': this.authToken } : {});
      const r = await fetch('/api/cartridge/upload', {
        method: 'POST',
        headers: {
          ...baseHdrs,
          'X-Cartridge-Name': this.cartUploadName || 'machine.sqlite',
          'X-Cartridge-Overwrite': overwrite ? '1' : '0',
          'X-Cartridge-Mount': this.cartUploadMount ? '1' : '0',
          'Content-Type': 'application/octet-stream'
        },
        body: this.cartUploadBytes
      });
      const res = await r.json();
      if (res.exists && !overwrite) {
        this.cartCollision = res;
        return;
      }
      if (res.ok) {
        this.cartCollision = null;
        this.cartUploadBytes = null;
        await this.fetchFullState();
        this.cartMsg = `Uploaded '${this.cartUploadName}' successfully!`;
      } else {
        this.showToast(res.error || 'Upload failed', 'error');
      }
    },
    async downloadCartridgeFile(path, fallbackName = 'cartridge.sqlite') {
      try {
        const hdrs = typeof this.authHeaders === 'function' ? this.authHeaders() : {};
        const r = await fetch(`/api/cartridge/download?path=${encodeURIComponent(path || '')}`, { headers: hdrs });
        if (!r.ok) {
          let errMsg = `Download failed (HTTP ${r.status})`;
          try { const j = await r.json(); if (j && j.error) errMsg = j.error; } catch (_) {}
          return this.showToast(errMsg, 'error');
        }
        const blob = await r.blob();
        const objUrl = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = objUrl;
        a.download = fallbackName || 'cartridge.sqlite';
        document.body.appendChild(a);
        a.click();
        document.body.removeChild(a);
        setTimeout(() => URL.revokeObjectURL(objUrl), 3000);
      } catch (e) {
        this.showToast('Cartridge download failed', 'error');
      }
    },
    async exportCartridgeJson() {
      try {
        const hdrs = typeof this.authHeaders === 'function' ? this.authHeaders() : {};
        const r = await fetch('/api/cartridge/export_json', { headers: hdrs });
        if (!r.ok) {
          return this.showToast(`Snapshot export failed (HTTP ${r.status})`, 'error');
        }
        const blob = await r.blob();
        const objUrl = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = objUrl;
        const host = (this.state && this.state.hostname ? String(this.state.hostname).toLowerCase() : 'controller');
        a.download = `${host}.mech_cartridge.json`;
        document.body.appendChild(a);
        a.click();
        document.body.removeChild(a);
        setTimeout(() => URL.revokeObjectURL(objUrl), 3000);
        this.cartMsg = 'Exported .mech_cartridge.json snapshot.';
      } catch (e) {
        this.showToast('Snapshot export failed', 'error');
      }
    },
    async onImportCartridgeJson(e) {
      const file = e && e.target && e.target.files && e.target.files[0];
      if (!file) return;
      const fname = file.name;
      e.target.value = '';
      try {
        const text = await file.text();
        const payload = JSON.parse(text);
        this.askConfirm(`Restore appliance snapshot '${fname}' into the active cartridge? (Existing blocks, tasks, globals, watchers, HAL & HMI layout will be updated)`, async () => {
          const res = await this.apiPost('/api/cartridge/import_json', payload);
          if (res && res.ok) {
            await this.fetchFullState(false);
            this.refreshActiveEditorsAfterMount();
            const c = res.counts || res.imported || {};
            this.cartMsg = `Restored '${fname}' (${c.sys_globals || c.globals || 0} globals, ${c.logic_blocks || c.blocks || 0} blocks, ${c.plc_tasks || c.tasks || 0} tasks, ${c.hal_primitives || c.hal || 0} HAL drivers, HMI=${(c.sys_hmi || c.hmi) ? 'YES' : 'NO'})!`;
          } else {
            this.showToast((res && res.error) || 'Cartridge JSON import failed', 'error');
          }
        }, 'RESTORE CARTRIDGE SNAPSHOT', 'Restore Snapshot');
      } catch (err) {
        this.showToast('Invalid .mech_cartridge.json file: ' + (err && err.message ? err.message : err), 'error');
      }
    },
    provisionThermostatAppliance() {
      this.askConfirm('Provision / reset the Thermostat Hysteresis Control Loop (thermostat_ctrl) and 3-Tab Touchscreen HMI layout?', async () => {
        const res = await this.apiPost('/api/cartridge/provision_thermostat', { force: true, apply_hmi: true });
        if (res && res.ok) {
          await this.fetchFullState(false);
          this.refreshActiveEditorsAfterMount();
          this.cartMsg = 'Thermostat Appliance & 3-Tab Touchscreen HMI provisioned!';
        } else if (res && res.error) {
          this.showToast(res.error, 'error');
        }
      }, 'PROVISION THERMOSTAT APPLIANCE', 'Provision');
    },
    pkgIconSvg(item) {
      const k = ((item.pip || item.pkg || '') + ' ' + (item.cat || '')).toLowerCase();
      if (k.includes('raylib') || k.includes('graphics')) return '<svg class="w-7 h-7 text-gh-purple" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><polygon points="12 2 21 7 21 17 12 22 3 17 3 7"/><polyline points="3 7 12 12 21 7"/><line x1="12" y1="22" x2="12" y2="12"/></svg>';
      if (k.includes('modbus')) return '<svg class="w-7 h-7 text-gh-green" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="2 12 6 12 9 4 15 20 18 12 22 12"/><circle cx="4" cy="12" r="1.5"/><circle cx="20" cy="12" r="1.5"/></svg>';
      if (k.includes('can')) return '<svg class="w-7 h-7 text-gh-amber" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="6" width="7" height="5" rx="1"/><rect x="14" y="6" width="7" height="5" rx="1"/><rect x="8.5" y="14" width="7" height="5" rx="1"/><path d="M6.5 11v3h11v-3"/></svg>';
      if (k.includes('hardware') || k.includes('serial') || k.includes('gpiod') || k.includes('i2c') || k.includes('spi')) return '<svg class="w-7 h-7 text-gh-green" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="6" y="6" width="12" height="12" rx="2"/><rect x="9" y="9" width="6" height="6"/><path d="M9 2v4M15 2v4M9 18v4M15 18v4M2 9h4M2 15h4M18 9h4M18 15h4"/></svg>';
      if (k.includes('valkey') || k.includes('redis')) return '<svg class="w-7 h-7 text-gh-coral" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></svg>';
      if (k.includes('database') || k.includes('maria') || k.includes('sql') || k.includes('duck')) return '<svg class="w-7 h-7 text-gh-cyan" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 5v14c0 1.66 3.58 3 8 3s8-1.34 8-3V5"/><path d="M4 12c0 1.66 3.58 3 8 3s8-1.34 8-3"/></svg>';
      if (k.includes('ai_ml') || k.includes('learn') || k.includes('xgb') || k.includes('vosk') || k.includes('ollama')) return '<svg class="w-7 h-7 text-gh-purple" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="6" cy="6" r="2.5"/><circle cx="6" cy="18" r="2.5"/><circle cx="18" cy="12" r="2.5"/><line x1="8.2" y1="7.2" x2="15.8" y2="10.8"/><line x1="8.2" y1="16.8" x2="15.8" y2="13.2"/><line x1="6" y1="8.5" x2="6" y2="15.5"/></svg>';
      if (k.includes('finance') || k.includes('fred') || k.includes('yfinance') || k.includes('sec')) return '<svg class="w-7 h-7 text-gh-amber" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 7 13.5 15.5 8.5 10.5 2 17"/><polyline points="16 7 22 7 22 13"/></svg>';
      if (k.includes('toolchain')) return '<svg class="w-7 h-7 text-gh-purple" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><polyline points="16 18 22 12 16 6"/><polyline points="8 6 2 12 8 18"/><line x1="14" y1="4" x2="10" y2="20"/></svg>';
      if (k.includes('network')) return '<svg class="w-7 h-7 text-gh-cyan" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="9"/><line x1="3" y1="12" x2="21" y2="12"/><path d="M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/></svg>';
      return '<svg class="w-7 h-7 text-gh-cyan" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/></svg>';
    },
    ...window.MechModHmi
  }));
});

function _resolveMechApp() {
  if (window.__mechApp) return window.__mechApp;
  try {
    if (window.Alpine && typeof window.Alpine.$data === 'function' && document.body) {
      const d = window.Alpine.$data(document.body);
      if (d) {
        window.__mechApp = d;
        return d;
      }
    }
  } catch (e) {}
  return null;
}

window.openApplianceSettingsModal = function() {
  const app = _resolveMechApp();
  if (app && typeof app.openApplianceSettingsModal === 'function') {
    return app.openApplianceSettingsModal();
  }
  const el = document.getElementById('mech-appliance-settings-modal');
  if (el) {
    el.removeAttribute('x-cloak');
    el.style.display = 'flex';
  }
};

window.openSystemSettingsModal = window.openApplianceSettingsModal;
window.openHalBoardManager = window.openApplianceSettingsModal;

window.toggleSettingsMenu = function() {
  const app = _resolveMechApp();
  if (app && typeof app.toggleSettingsMenu === 'function') {
    return app.toggleSettingsMenu();
  }
  const el = document.getElementById('top-right-settings-dropdown');
  if (el) {
    el.removeAttribute('x-cloak');
    el.style.display = (el.style.display === 'none' || !el.style.display) ? 'block' : 'none';
  }
};

window.openSystemUpdateModal = function() {
  const app = _resolveMechApp();
  if (app && typeof app.openSystemUpdateModal === 'function') {
    return app.openSystemUpdateModal();
  }
};

window.openArchIntentionsModal = function() {
  const app = _resolveMechApp();
  if (app && typeof app.openArchIntentionsModal === 'function') {
    return app.openArchIntentionsModal();
  }
};
