let hmiCM = null;

function drawFitText(ctx, text, x, y, maxW, baseFontPx, fontFam = 'monospace', align = 'center') {
  if (text === undefined || text === null) return;
  const str = String(text);
  let fs = baseFontPx;
  ctx.font = `bold ${fs}px ${fontFam}`;
  while (ctx.measureText(str).width > maxW && fs > 9) {
    fs -= 1;
    ctx.font = `bold ${fs}px ${fontFam}`;
  }
  let t = str;
  if (ctx.measureText(t).width > maxW) {
    while (t.length > 2 && ctx.measureText(t + '…').width > maxW) {
      t = t.slice(0, -1);
    }
    t += '…';
  }
  ctx.textAlign = align;
  ctx.textBaseline = 'middle';
  ctx.fillText(t, x, y);
}

window.MechModHmi = {
  hmiSubView: 'canvas',
  hmiActiveTab: 0,
  hmiEditingTabIdx: -1,
  hmiEditingTabText: '',
  hmiDirty: false,
  hmiForm: null,
  webAppDirty: false,
  webAppEditorTab: 'html',
  webAppPreviewHtml: '',
  webAppPreviewUrl: '/app',
  webAppBundleModalOpen: false,
  webAppBundleText: '',
  hmiZoom: 1.0,
  hmiPanX: 0,
  hmiPanY: 0,
  hmiPanning: false,
  hmiUndoStack: [],
  hmiRedoStack: [],
  hmiGuides: [],
  hmiDragBadge: { visible: false, text: '', x: 0, y: 0 },
  _hmiCodeSyncTimer: null,
  _hmiCodeSyncSeq: 0,
  _hmiLoaded: false,
  _hmiLoadSeq: 0,
  peerCatalogs: [],
  _hmiQueueRev: 0,
  hmiBarcodeInput: 'JOB-101',
  hmiCutListModalOpen: false,
  hmiCutForm: {
    job_code: 'JOB-101',
    title: 'Custom Shop Cut-List',
    part_name: 'Frame Upright',
    target_pos: 64.0625,
    qty_req: 4
  },
  hmiQueueData: {
    job_code: '',
    has_active: false,
    active_id: 0,
    target_pos: 0,
    summary: { total: 0, pending: 0, active: 0, done: 0, qty_req_total: 0, qty_done_total: 0 },
    items: [],
    presets: []
  },

  formatHmiCutPos(val) {
    const n = Number(val ?? 0);
    if (!isFinite(n)) return '0';
    return n.toFixed(4).replace(/\.?0+$/, '');
  },

  openHmiCutListModal() {
    this.hmiCutListModalOpen = true;
    this.fetchHmiQueue();
  },

  async loadSampleHmiQueue() {
    const data = await this.hmiPostQuiet('/api/queue/sample', { job_code: 'SAMPLE-CUTS' });
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      this.hmiCutForm.job_code = data.job_code || 'SAMPLE-CUTS';
      if (typeof this.showToast === 'function') {
        this.showToast(`Loaded sample cut-list (${(data.items || []).length} precision cuts)`, 'success');
      }
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    } else if (data && data.error && typeof this.showToast === 'function') {
      this.showToast(data.error, 'error');
    }
  },

  async appendHmiCutRow() {
    const jobCode = String(this.hmiCutForm.job_code || this.hmiQueueData.job_code || 'MANUAL').trim() || 'MANUAL';
    const partName = String(this.hmiCutForm.part_name || '').trim() || 'Cut Part';
    const targetPos = Number(Number(this.hmiCutForm.target_pos ?? 0).toFixed(4));
    const qtyReq = Math.max(1, Math.round(Number(this.hmiCutForm.qty_req || 1)));
    const data = await this.hmiPostQuiet('/api/queue/append', {
      job_code: jobCode,
      part_name: partName,
      target_pos: isFinite(targetPos) ? targetPos : 0,
      qty_req: qtyReq
    });
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      if (typeof this.showToast === 'function') {
        this.showToast(`Added "${partName}" @ ${this.formatHmiCutPos(targetPos)} × ${qtyReq}`, 'success');
      }
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    } else if (data && data.error && typeof this.showToast === 'function') {
      this.showToast(data.error, 'error');
    }
  },

  async deleteHmiQueueRow(rowId) {
    if (!rowId) return;
    const data = await this.hmiPostQuiet('/api/queue/delete', { id: Number(rowId) });
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    }
  },

  async saveActiveQueueAsPreset() {
    const code = String(this.hmiCutForm.job_code || this.hmiQueueData.job_code || '').trim().toUpperCase();
    if (!code) {
      if (typeof this.showToast === 'function') this.showToast('Enter a Job Code (e.g. JOB-105) to save preset', 'error');
      return;
    }
    const liveItems = Array.isArray(this.hmiQueueData.items) ? this.hmiQueueData.items : [];
    const items = liveItems.length > 0
      ? liveItems.map(it => ({
          part_name: String(it.part_name || 'Part'),
          target_pos: Number(Number(it.target_pos || 0).toFixed(4)),
          qty_req: Math.max(1, Number(it.qty_req || 1))
        }))
      : [{
          part_name: String(this.hmiCutForm.part_name || 'Cut Part').trim() || 'Cut Part',
          target_pos: Number(Number(this.hmiCutForm.target_pos || 0).toFixed(4)),
          qty_req: Math.max(1, Number(this.hmiCutForm.qty_req || 1))
        }];
    const data = await this.hmiPostQuiet('/api/queue/preset/save', {
      job_code: code,
      title: String(this.hmiCutForm.title || `${code} Cut-List`).trim(),
      items
    });
    if (data && data.ok) {
      await this.fetchHmiQueue();
      if (typeof this.showToast === 'function') {
        this.showToast(`Saved barcode preset ${code} (${items.length} cuts)`, 'success');
      }
    } else if (data && data.error && typeof this.showToast === 'function') {
      this.showToast(data.error, 'error');
    }
  },

  async fetchHmiQueue() {
    try {
      const res = await fetch('/api/queue', { headers: this.authHeaders() });
      if (!res.ok) return null;
      const data = await res.json();
      if (data && data.ok) {
        this.hmiQueueData = data;
        this._hmiQueueRev = Number(data.queue_rev || 0);
        if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
        return data;
      }
    } catch (e) {}
    return null;
  },

  hmiQueueDisplayRows() {
    if (this.hmiQueueData && Array.isArray(this.hmiQueueData.items) && this.hmiQueueData.items.length > 0) {
      return this.hmiQueueData.items;
    }
    return [
      { id: 0, seq_order: 1, part_name: 'Frame Upright (Preview)', target_pos: 64.0625, qty_req: 4, qty_done: 1, status: 'ACTIVE' },
      { id: 0, seq_order: 2, part_name: 'Top Crossbar', target_pos: 36.1875, qty_req: 2, qty_done: 0, status: 'PENDING' },
      { id: 0, seq_order: 3, part_name: 'Gusset Brace', target_pos: 12.4375, qty_req: 8, qty_done: 8, status: 'DONE' }
    ];
  },

  async scanHmiQueueBarcode(code) {
    const clean = String(code || '').trim();
    if (!clean) return;
    const data = await this.hmiPostQuiet('/api/queue/scan', { barcode: clean });
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      if (typeof this.showToast === 'function') this.showToast(`Loaded queue ${data.job_code} (${(data.items||[]).length} cuts)`, 'success');
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    } else if (data && data.error && typeof this.showToast === 'function') {
      this.showToast(data.error, 'error');
    }
  },

  async selectHmiQueueRow(rowId) {
    if (!rowId) return;
    const data = await this.hmiPostQuiet('/api/queue/select', { id: Number(rowId) });
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    }
  },

  async completeHmiQueueCut(w = null) {
    const data = await this.hmiPostQuiet('/api/queue/complete', { delta: 1 });
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      if (w && w.target_block) {
        this.hmiPostQuiet('/api/block/run', { name: w.target_block });
      }
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    }
  },

  async nextHmiQueueRow() {
    const data = await this.hmiPostQuiet('/api/queue/next', {});
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    }
  },

  async clearHmiQueue(mode = 'all') {
    const data = await this.hmiPostQuiet('/api/queue/clear', { mode });
    if (data && data.ok) {
      this.hmiQueueData = data;
      this._hmiQueueRev = Number(data.queue_rev || 0);
      if (this.hmiPreviewOpen) this.drawHmiPreviewCanvas();
    }
  },

  async refreshPeerCatalogs() {
    try {
      const res = await fetch('/api/devices/peer_catalogs', { headers: this.authHeaders() });
      if (!res.ok) return;
      const data = await res.json();
      if (data && data.ok && Array.isArray(data.peers)) {
        this.peerCatalogs = data.peers;
        window._mechPeerCatalogs = data.peers;
      }
    } catch (e) {}
  },

  drawHmiCanvas() {
    const cfg = this.hmiCfg();
    this.hmiForm = cfg;
    if (Array.isArray(cfg.widgets) && cfg.widgets.length > 0) {
      this._hmiLoaded = true;
      const tabWidgets = cfg.widgets.filter(w => Number(w.tab_index || 0) === Number(this.hmiActiveTab || 0));
      if (!this.selHmiWidgetId || !cfg.widgets.some(w => w.id === this.selHmiWidgetId)) {
        this.selHmiWidgetId = (tabWidgets[0] || cfg.widgets[0]).id || '';
      }
    }
    this.drawHmiRulers();
  },

  _hasHmiWidgets(h) {
    const src = h || (this.state && this.state.hmi);
    return Boolean(src && Array.isArray(src.widgets) && src.widgets.length > 0);
  },

  // GET /api/hmi returns the COMPLETE HMI record (incl. full_code, which /api/state omits to stay fast).
  async fetchHmiRecord() {
    try {
      const res = await fetch('/api/hmi', { headers: this.authHeaders() });
      if (!res.ok) return null;
      const data = await res.json();
      return (data && data.ok && data.hmi && Array.isArray(data.hmi.widgets) && Array.isArray(data.hmi.tabs)) ? data.hmi : null;
    } catch (e) {
      return null;
    }
  },

  _applyHmiRecord(hmi) {
    if (!this.state) this.state = {};
    this.state.hmi = hmi;
    this.hmiForm = hmi;
    this._hmiLoaded = Boolean(hmi && Array.isArray(hmi.tabs));
  },

  // Public: replaces the local HMI config with the stored record (widgets + full_code), discarding unsaved
  // edits. Used after cartridge mount/import/provision (app.js) and by "Reset changes".
  async reloadHmiFromServer() {
    clearTimeout(this._hmiCodeSyncTimer);
    this._hmiCodeSyncSeq++;
    const seq = ++this._hmiLoadSeq;
    const hmi = await this.fetchHmiRecord();
    if (!hmi || seq !== this._hmiLoadSeq) return false;
    this._applyHmiRecord(hmi);
    this.hmiDirty = false;
    this.hmiUndoStack = [];
    this.hmiRedoStack = [];
    if (hmiCM) { hmiCM.setValue(hmi.full_code || ''); setTimeout(() => hmiCM.refresh(), 20); }
    this.drawHmiCanvas();
    setTimeout(() => this.drawHmiRulers(), 30);
    return true;
  },

  // Makes sure hmiCfg().full_code holds the stored runner script before the code view is shown (unsaved
  // layout edits are kept; only the code is adopted from the server).
  async ensureHmiFullCode() {
    const cfg = this.hmiCfg();
    if (typeof cfg.full_code === 'string' && cfg.full_code.trim() !== '') return true;
    const hmi = await this.fetchHmiRecord();
    if (!hmi) return false;
    if (this.hmiDirty && this._hasHmiWidgets()) {
      const cur = this.hmiCfg();
      cur.full_code = hmi.full_code || '';
      if (!cur.custom_code) cur.custom_code = hmi.custom_code || '';
    } else {
      this._applyHmiRecord(hmi);
      this.drawHmiCanvas();
    }
    return true;
  },

  async initHmiCanvas() {
    // 1) Render whatever layout is already in memory immediately (no blank canvas while requests are in flight).
    const haveLocal = this._hasHmiWidgets();
    if (haveLocal) {
      this.hmiForm = this.state.hmi;
      this._hmiLoaded = true;
      this.drawHmiCanvas();
    }
    // 2) Never clobber unsaved canvas edits.
    if (this.hmiDirty && haveLocal) {
      setTimeout(() => this.drawHmiRulers(), 30);
      return;
    }
    // 3) Load the complete record (widgets + full_code) from GET /api/hmi, independent of /api/state.
    const seq = ++this._hmiLoadSeq;
    const hmi = await this.fetchHmiRecord();
    if (hmi && seq === this._hmiLoadSeq && !(this.hmiDirty && this._hasHmiWidgets())) {
      if (hmi.widgets.length > 0 || !this._hasHmiWidgets()) {
        this._applyHmiRecord(hmi);
        if (hmiCM && this.hmiSubView === 'code' && !this.hmiDirty) hmiCM.setValue(hmi.full_code || '');
      }
    }
    this.drawHmiCanvas();
    this.fetchHmiQueue();
    setTimeout(() => this.drawHmiRulers(), 30);
  },

  // Read/write global binding with explicit Unbound ("") support.
  hmiReadGlobal(w) {
    if (!w) return '';
    if (w.watch_global !== undefined) return String(w.watch_global || '').trim();
    return String(w.bind_global || w.bound_global || w.global || w.write_global || '').trim();
  },
  hmiWriteGlobal(w) {
    if (!w) return '';
    const wr = String(w.write_global ?? w.target_global ?? '').trim();
    if (wr) return wr;
    return this.hmiReadGlobal(w);
  },

  onHmiWatchGlobalChange(w, val) {
    if (!w) return;
    const prevWatch = String(w.watch_global || '').trim();
    const v = String(val || '').trim();
    w.watch_global = v;
    w.bind_global = v;
    w.bound_global = v;
    w.global = v;
    if (!v && prevWatch && String(w.write_global || '').trim() === prevWatch) {
      w.write_global = '';
      w.target_global = '';
    }
    this.syncHmiCodeFromLayout();
  },

  onHmiWriteGlobalChange(w, val) {
    if (!w) return;
    const v = String(val || '').trim();
    w.write_global = v;
    w.target_global = v;
    this.syncHmiCodeFromLayout();
  },

  hmiFindGlobal(gname) {
    if (!gname) return null;
    let s = String(gname).trim();
    if (s.toLowerCase().startsWith('peer:')) {
      const parts = s.slice(5).split(':');
      if (parts.length >= 2) {
        const peerName = parts[0].trim().toLowerCase();
        const varPath = parts.slice(1).join(':').trim();
        const dotIdx = varPath.lastIndexOf('.');
        const varShort = dotIdx >= 0 ? varPath.slice(dotIdx + 1) : varPath;
        const peers = this.peerCatalogs || window._mechPeerCatalogs || [];
        const pObj = peers.find(p => String(p.name || '').toLowerCase() === peerName || p.ip === peerName || p.wg_ip === peerName);
        if (pObj && Array.isArray(pObj.globals)) {
          const gMatch = pObj.globals.find(g => g.name === varShort || g.name === varPath);
          if (gMatch) return gMatch;
        }
      }
    }
    const pIdx = s.indexOf('(');
    if (pIdx >= 0) s = s.slice(0, pIdx).trim();
    if (s.toLowerCase().startsWith('g.')) s = s.slice(2).trim();
    const dotIdx = s.indexOf('.');
    const fam = dotIdx > 0 ? s.slice(0, dotIdx).trim().toUpperCase() : '';
    const nm = dotIdx > 0 ? s.slice(dotIdx + 1).trim() : s;
    const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
    if (fam) {
      const m = globs.find(x => String(x.family || 'GENERAL').toUpperCase() === fam && x.name === nm);
      if (m) return m;
      if (fam !== 'GENERAL') return null;
    }
    return globs.find(x => String(x.family || 'GENERAL').toUpperCase() === 'GENERAL' && (x.name === nm || x.name === s))
      || globs.find(x => x.name === nm || x.name === s)
      || null;
  },

  formatHmiGlobalValue(g) {
    if (!g || !g.name) return '';
    const fam = String(g.family || 'GENERAL').trim().toLowerCase();
    return `${fam}.${g.name}`;
  },

  isHmiGlobalSelected(boundVal, g) {
    if (!boundVal || !g || !g.name) return false;
    let s = String(boundVal).trim();
    if (s.toLowerCase().startsWith('peer:')) return false;
    const pIdx = s.indexOf('(');
    if (pIdx >= 0) s = s.slice(0, pIdx).trim();
    if (s.toLowerCase().startsWith('g.')) s = s.slice(2).trim();
    const sLow = s.toLowerCase();
    const fam = String(g.family || 'GENERAL').trim();
    const scopedLow = `${fam.toLowerCase()}.${String(g.name).toLowerCase()}`;
    if (sLow === scopedLow) return true;
    if (!sLow.includes('.') && sLow === String(g.name).toLowerCase()) {
      if (fam.toUpperCase() === 'GENERAL') return true;
      const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      const matches = globs.filter(x => x && String(x.name || '').toLowerCase() === sLow);
      return matches.length === 1;
    }
    return false;
  },

  formatHmiGlobalOption(g) {
    if (!g || !g.name) return '';
    const fam = String(g.family || 'GENERAL').trim().toLowerCase();
    const vt = String(g.var_type || g.type || 'float').trim().toLowerCase();
    return `g.${fam}.${g.name} (${vt})`;
  },

  // Lightweight POST for HMI helpers: unlike apiPost() it does NOT trigger fetchFullState(), which would
  // replace state.hmi and silently discard unsaved canvas edits.
  async hmiPostQuiet(url, payload) {
    try {
      const res = await fetch(url, {
        method: 'POST',
        headers: this.authHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify(payload)
      });
      const data = await res.json();
      if (res.status === 401 || data.auth_required) { this.currentUser = null; return null; }
      return data;
    } catch (err) {
      return null;
    }
  },

  pushHmiUndo() {
    this.hmiDirty = true;
    try {
      const snap = JSON.stringify(this.hmiCfg().widgets);
      this.hmiUndoStack.push(snap);
      if (this.hmiUndoStack.length > 50) this.hmiUndoStack.shift();
      this.hmiRedoStack = [];
    } catch (err) {}
  },

  hmiUndo() {
    if (this.hmiUndoStack.length === 0) return;
    const cur = JSON.stringify(this.hmiCfg().widgets);
    this.hmiRedoStack.push(cur);
    const prev = JSON.parse(this.hmiUndoStack.pop());
    this.hmiCfg().widgets = prev;
    this.syncHmiCodeFromLayout();
    this.drawHmiRulers();
  },

  hmiRedo() {
    if (this.hmiRedoStack.length === 0) return;
    const cur = JSON.stringify(this.hmiCfg().widgets);
    this.hmiUndoStack.push(cur);
    const next = JSON.parse(this.hmiRedoStack.pop());
    this.hmiCfg().widgets = next;
    this.syncHmiCodeFromLayout();
    this.drawHmiRulers();
  },

  duplicateSelHmiWidget() {
    const w = this.selHmiWidget();
    if (!w) return;
    this.pushHmiUndo();
    const cfg = this.hmiCfg();
    const nw = JSON.parse(JSON.stringify(w));
    nw.id = `${w.type.replace('custom_','').replace('gui_','')}_${Date.now().toString().slice(-4)}`;
    nw.x = Math.min((cfg.base_w || 1024) - nw.w, nw.x + 20);
    nw.y = Math.min((cfg.base_h || 600) - nw.h, nw.y + 20);
    cfg.widgets.push(nw);
    this.selHmiWidgetId = nw.id;
    this.syncHmiCodeFromLayout();
  },

  alignHmiWidgets(dir) {
    const w = this.selHmiWidget();
    if (!w) return;
    this.pushHmiUndo();
    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    if (dir === 'left') w.x = 20;
    else if (dir === 'center') w.x = Math.max(0, Math.round((bw - w.w) / 2));
    else if (dir === 'right') w.x = Math.max(0, bw - w.w - 20);
    else if (dir === 'top') w.y = 52;
    else if (dir === 'middle') w.y = Math.max(52, Math.round((bh - 52 - w.h) / 2 + 52));
    else if (dir === 'bottom') w.y = Math.max(52, bh - w.h - 20);
    this.syncHmiCodeFromLayout();
    this.drawHmiRulers();
  },

  reorderHmiWidget(dir) {
    const w = this.selHmiWidget();
    if (!w) return;
    this.pushHmiUndo();
    const list = this.hmiCfg().widgets;
    const idx = list.findIndex(x => x.id === w.id);
    if (idx >= 0) {
      list.splice(idx, 1);
      if (dir === 'front') list.push(w);
      else list.unshift(w);
      this.syncHmiCodeFromLayout();
    }
  },

  startHmiPan(e) {
    // Trigger pan on Left+Right buttons together (buttons === 3), Middle button (button === 1 / buttons === 4), or Right-drag on pasteboard/canvas
    if (e.buttons === 3 || e.button === 1 || e.buttons === 4 || (e.button === 2 && !e.target.closest('.hmi-widget-item'))) {
      e.preventDefault();
      e.stopPropagation();
      this.hmiPanning = true;
      const sx = e.clientX, sy = e.clientY, ox = this.hmiPanX, oy = this.hmiPanY;
      const onMove = (ev) => {
        this.hmiPanX = Math.round(ox + (ev.clientX - sx));
        this.hmiPanY = Math.round(oy + (ev.clientY - sy));
        this.drawHmiRulers();
      };
      const onUp = () => {
        this.hmiPanning = false;
        window.removeEventListener('mousemove', onMove);
        window.removeEventListener('mouseup', onUp);
        this.drawHmiRulers();
      };
      window.addEventListener('mousemove', onMove);
      window.addEventListener('mouseup', onUp);
      return true;
    }
    return false;
  },

  openHmiWidgetModal(w) {
    if (!w) return;
    if (typeof this.refreshPeerCatalogs === 'function') {
      this.refreshPeerCatalogs();
    }
    this.selHmiWidgetId = w.id;
    this.selectedWidgetId = w.id;
    // Ensure defaults exist on the widget object for modal bindings
    if (!Array.isArray(w.zones)) w.zones = [];
    if (w.title_font_size === undefined) w.title_font_size = this.hmiTitleFs(w);
    if (w.value_font_size === undefined) w.value_font_size = this.hmiValueFs(w);
    if (w.sub_font_size === undefined) w.sub_font_size = this.hmiSubFs(w);
    if (w.step_val === undefined) w.step_val = Number(w.set_value) || 1;
    if (w.inc_target_block === undefined) w.inc_target_block = '';
    if (w.inc_action_val === undefined) w.inc_action_val = '+1';
    if (w.dec_target_block === undefined) w.dec_target_block = '';
    if (w.dec_action_val === undefined) w.dec_action_val = '-1';
    if (w.action_mode === undefined) w.action_mode = w.set_mode || 'TOGGLE_BOOL';
    if (w.on_label === undefined) w.on_label = 'ON';
    if (w.off_label === undefined) w.off_label = 'OFF';
    if (w.on_value === undefined) w.on_value = '1';
    if (w.on_color === undefined) w.on_color = w.type === 'gui_latch_btn' ? '#10b981' : (w.color || '#3fb950');
    if (w.on_target_block === undefined) w.on_target_block = '';
    if (w.off_value === undefined) w.off_value = '0';
    if (w.off_color === undefined) w.off_color = w.type === 'gui_latch_btn' ? '#1e293b' : '#48566a';
    if (w.off_target_block === undefined) w.off_target_block = '';
    if (w.hand_val === undefined) w.hand_val = '1';
    if (w.hand_target_block === undefined) w.hand_target_block = '';
    if (w.off_val === undefined) w.off_val = '0';
    if (w.off_target_block === undefined) w.off_target_block = '';
    if (w.auto_val === undefined) w.auto_val = '2';
    if (w.auto_target_block === undefined) w.auto_target_block = '';
    if (w.auto_scale_y === undefined) w.auto_scale_y = true;
    if (w.history_len === undefined) w.history_len = 60;
    if (w.line_width === undefined) w.line_width = 2.5;
    this.hmiModalOpen = true;
  },

  hmiWidgetFontSize(w) {
    if (w && Number(w.title_font_size) > 0) return Number(w.title_font_size);
    if (w && Number(w.font_size) > 0) return Number(w.font_size);
    return Math.max(10, Math.min(22, Math.round(Number(w?.h || 48) * 0.24)));
  },

  hmiTitleFs(w) {
    if (!w) return 12;
    if (Number(w.title_font_size) > 0) return Number(w.title_font_size);
    if (Number(w.font_size) > 0) return Number(w.font_size);
    if (w.type === 'custom_tank_bar') return 11;
    if (w.type === 'gui_spinner') return 10;
    if (w.type === 'custom_readout') return 11;
    return Math.max(10, Math.min(20, Math.round(Number(w.h || 48) * 0.24)));
  },

  hmiValueFs(w) {
    if (!w) return 16;
    if (Number(w.value_font_size) > 0) return Number(w.value_font_size);
    if (w.type === 'custom_readout') return Math.max(16, Math.min(32, Math.round(Number(w.h || 90) * 0.36)));
    if (w.type === 'gui_spinner') return 16;
    if (w.type === 'custom_tank_bar') return 12;
    if (w.type === 'custom_speed_dial') return 14;
    if (w.type === 'custom_hoa_switch') return 12;
    return 13;
  },

  hmiSubFs(w) {
    if (!w) return 10;
    if (Number(w.sub_font_size) > 0) return Number(w.sub_font_size);
    if (w.type === 'custom_tank_bar') return 11;
    return 10;
  },

  hmiActiveZone(w, overrideVal = undefined) {
    if (!w || !Array.isArray(w.zones) || w.zones.length === 0) return null;
    const raw = overrideVal !== undefined ? overrideVal : this.hmiLiveVal(w);
    const num = Number(raw);
    if (isNaN(num)) return null;
    for (let i = 0; i < w.zones.length; i++) {
      const z = w.zones[i];
      const zmin = Number(z.min ?? 0);
      const zmax = Number(z.max ?? 100);
      if (num >= zmin && num <= zmax) {
        return { ...z, _index: i };
      }
    }
    return null;
  },

  hmiEffectiveColor(w, overrideVal = undefined) {
    if (!w) return '#58a6ff';
    const az = this.hmiActiveZone(w, overrideVal);
    if (az && az.color) return az.color;
    if (['gui_toggle', 'gui_toggle_slider', 'gui_check_box'].includes(w.type)) {
      const raw = overrideVal !== undefined ? overrideVal : this.hmiLiveVal(w);
      const num = Number(raw);
      const isOn = !isNaN(num) ? (num > 0 || String(raw) === String(w.on_value ?? '1')) : (String(raw).toLowerCase() === 'true');
      return isOn ? (w.on_color || w.color || '#3fb950') : (w.off_color || '#48566a');
    }
    if (this.hmiIsWarn(w)) return '#ff7b72';
    return w.color || '#58a6ff';
  },

  hmiZoneTicks(w) {
    if (!w || !Array.isArray(w.zones) || w.zones.length === 0) return [];
    const min = (w.min_val !== undefined && w.min_val !== '') ? Number(w.min_val) : 0;
    const max = (w.max_val !== undefined && w.max_val !== '') ? Number(w.max_val) : 100;
    const span = Math.max(max - min, 1e-6);
    return w.zones.map(z => {
      const zmin = Number(z.min ?? min);
      const zmax = Number(z.max ?? max);
      const bottomPct = Math.max(0, Math.min(100, Math.round(((zmin - min) / span) * 100)));
      const topPct = Math.max(0, Math.min(100, Math.round(((zmax - min) / span) * 100)));
      return {
        label: z.label || 'ZONE',
        min: zmin,
        max: zmax,
        color: z.color || '#3fb950',
        bottomPct,
        topPct,
        heightPct: Math.max(2, topPct - bottomPct)
      };
    });
  },

  addHmiWidgetZone(w) {
    if (!w) return;
    this.pushHmiUndo();
    if (!Array.isArray(w.zones)) w.zones = [];
    const min = Number(w.min_val ?? 0);
    const max = Number(w.max_val ?? 100);
    const lastMax = w.zones.length > 0 ? Number(w.zones[w.zones.length - 1].max ?? min) : min;
    const nextMin = lastMax < max ? lastMax : min;
    const nextMax = Math.min(max, Math.round((nextMin + (max - min) * 0.25) * 10) / 10);
    const palette = ['#3fb950', '#d29922', '#f85149', '#58a6ff'];
    w.zones.push({
      label: `ZONE_${w.zones.length + 1}`,
      min: nextMin,
      max: nextMax > nextMin ? nextMax : max,
      color: palette[w.zones.length % palette.length],
      target_block: '',
      action_value: '1'
    });
    this.syncHmiCodeFromLayout();
  },

  removeHmiWidgetZone(w, idx) {
    if (!w || !Array.isArray(w.zones)) return;
    this.pushHmiUndo();
    w.zones.splice(idx, 1);
    this.syncHmiCodeFromLayout();
  },

  seedDefaultHmiZones(w) {
    if (!w) return;
    this.pushHmiUndo();
    const min = Number(w.min_val ?? 0);
    const max = Number(w.max_val ?? 100);
    const span = Math.max(max - min, 1);
    const r = (v) => Math.round(v * 10) / 10;
    w.zones = [
      { label: 'LOW', min: r(min), max: r(min + span * 0.20), color: '#58a6ff', target_block: '', action_value: 'LOW' },
      { label: 'OPTIMAL', min: r(min + span * 0.20), max: r(min + span * 0.70), color: '#3fb950', target_block: '', action_value: 'OPTIMAL' },
      { label: 'WARNING', min: r(min + span * 0.70), max: r(min + span * 0.88), color: '#d29922', target_block: '', action_value: 'WARNING' },
      { label: 'CRITICAL', min: r(min + span * 0.88), max: r(max), color: '#f85149', target_block: w.target_block || '', action_value: 'CRITICAL' }
    ];
    this.syncHmiCodeFromLayout();
  },

  hmiActiveZoneBadgeText() {
    const tabW = (this.hmiCfg().widgets || []).filter(w => Number(w.tab_index || 0) === Number(this.hmiSimState?.tab || 0));
    const badges = [];
    for (const w of tabW) {
      const az = this.hmiActiveZone(w);
      if (az) badges.push(`${w.label}: ${az.label}`);
    }
    return badges.slice(0, 3).join(' | ');
  },

  hmiGridOverlayStyle() {
    const cfg = this.hmiCfg();
    const op = cfg.grid_opacity !== undefined ? Number(cfg.grid_opacity) : 0.45;
    return `background-image: linear-gradient(to right, rgba(88,166,255,${op*0.5}) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,${op*0.5}) 1px, transparent 1px), linear-gradient(to right, rgba(88,166,255,${op*0.2}) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,${op*0.2}) 1px, transparent 1px); background-size: 100px 100px, 100px 100px, 20px 20px, 20px 20px;`;
  },

  async uploadHmiBgImage(ev) {
    const file = ev && ev.target && ev.target.files ? ev.target.files[0] : null;
    if (!file) return;
    const reader = new FileReader();
    reader.onload = async () => {
      try {
        const dataUrl = String(reader.result || '');
        const b64 = dataUrl.includes(',') ? dataUrl.split(',')[1] : dataUrl;
        const res = await this.apiPost('/api/hmi/upload_bg', {
          filename: file.name || 'hmi_bg.png',
          data: b64
        });
        if (res && res.ok && res.url) {
          const cfg = this.hmiCfg();
          cfg.bg_image = res.url;
          if (cfg.bg_style === 'solid') cfg.bg_style = 'image_grid';
          this.syncHmiCodeFromLayout();
          await this.saveHmiScreenConfig();
          if (typeof this.showToast === 'function') {
            this.showToast(`Uploaded HMI background: ${res.url}`, 'info');
          }
        } else if (res && res.error && typeof this.showToast === 'function') {
          this.showToast(res.error, 'error');
        }
      } catch (e) {
        if (typeof this.showToast === 'function') {
          this.showToast('Background upload failed: ' + (e.message || e), 'error');
        }
      }
    };
    reader.readAsDataURL(file);
    ev.target.value = '';
  },

  hmiStageBgStyle() {
    const cfg = this.hmiCfg();
    const col = cfg.bg_color || '#0d1117';
    const style = cfg.bg_style || 'blueprint';
    const op = cfg.grid_opacity !== undefined ? Number(cfg.grid_opacity) : 0.45;
    if (style === 'solid' || style === 'image' || (cfg.bg_image && style !== 'dots')) {
      return `background-color: ${col}; background-image: none;`;
    }
    if (style === 'dots') {
      return `background-color: ${col}; background-image: radial-gradient(circle, rgba(88,166,255,${op}) 1.2px, transparent 1.2px); background-size: 20px 20px;`;
    }
    if (style === 'brushed') {
      return `background-color: ${col}; background-image: repeating-linear-gradient(90deg, rgba(255,255,255,0.015) 0px, rgba(255,255,255,0.015) 1px, transparent 1px, transparent 3px), linear-gradient(180deg, rgba(255,255,255,0.06) 0%, rgba(0,0,0,0.45) 100%), linear-gradient(to right, rgba(88,166,255,${op*0.25}) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,${op*0.25}) 1px, transparent 1px); background-size: auto, auto, 20px 20px, 20px 20px;`;
    }
    if (style === 'carbon') {
      return `background-color: ${col}; background-image: radial-gradient(black 15%, transparent 16%), radial-gradient(black 15%, transparent 16%), linear-gradient(to right, rgba(88,166,255,${op*0.25}) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,${op*0.25}) 1px, transparent 1px); background-size: 14px 14px, 14px 14px, 20px 20px, 20px 20px; background-position: 0 0, 7px 7px, 0 0, 0 0;`;
    }
    // default: blueprint / grid / image_grid
    return `background-color: ${col}; background-image: linear-gradient(to right, rgba(88,166,255,${op*0.5}) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,${op*0.5}) 1px, transparent 1px), linear-gradient(to right, rgba(88,166,255,${op*0.2}) 1px, transparent 1px), linear-gradient(to bottom, rgba(88,166,255,${op*0.2}) 1px, transparent 1px); background-size: 100px 100px, 100px 100px, 20px 20px, 20px 20px;`;
  },

  drawHmiRulers(mouseX = null, mouseY = null) {
    const topCv = document.getElementById('hmi-ruler-top');
    const leftCv = document.getElementById('hmi-ruler-left');
    const wrap = document.getElementById('hmi-viewport-wrap');
    if (!topCv || !leftCv || !wrap) return;

    const dpr = window.devicePixelRatio || 1;
    const w = wrap.clientWidth;
    const h = wrap.clientHeight;
    if (w <= 0 || h <= 0) return;

    // High-DPI backing store scaling
    if (topCv.width !== Math.round(w * dpr) || topCv.height !== Math.round(20 * dpr)) {
      topCv.width = Math.round(w * dpr);
      topCv.height = Math.round(20 * dpr);
    }
    topCv.style.width = w + 'px';
    topCv.style.height = '20px';

    if (leftCv.width !== Math.round(20 * dpr) || leftCv.height !== Math.round(h * dpr)) {
      leftCv.width = Math.round(20 * dpr);
      leftCv.height = Math.round(h * dpr);
    }
    leftCv.style.width = '20px';
    leftCv.style.height = h + 'px';

    const tctx = topCv.getContext('2d');
    const lctx = leftCv.getContext('2d');
    tctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    lctx.setTransform(dpr, 0, 0, dpr, 0, 0);

    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024;
    const bh = cfg.base_h || 600;
    const zoom = this.hmiZoom || 1.0;
    const panX = this.hmiPanX || 0;
    const panY = this.hmiPanY || 0;

    const stageW = bw * zoom;
    const stageH = bh * zoom;
    const stageLeft = (w / 2) + panX - (stageW / 2);
    const stageTop = (h / 2) + panY - (stageH / 2);

    let step = 100;
    if (zoom < 0.6) step = 200;
    else if (zoom > 1.4) step = 50;

    // ---- TOP RULER ----
    tctx.fillStyle = '#07090d';
    tctx.fillRect(0, 0, w, 20);

    // Active screen extent
    const visScreenL = Math.max(0, Math.min(w, stageLeft));
    const visScreenR = Math.max(0, Math.min(w, stageLeft + stageW));
    if (visScreenR > visScreenL) {
      tctx.fillStyle = '#161b22';
      tctx.fillRect(visScreenL, 0, visScreenR - visScreenL, 20);
    }

    tctx.fillStyle = '#21262d';
    tctx.fillRect(0, 19, w, 1);

    tctx.font = 'bold 9px monospace';
    tctx.textAlign = 'center';
    tctx.textBaseline = 'top';

    const startX = Math.floor((-stageLeft / zoom) / step) * step - step;
    const endX = Math.ceil(((w - stageLeft) / zoom) / step) * step + step;

    for (let x = startX; x <= endX; x += step) {
      const px = Math.round(stageLeft + x * zoom);
      if (px >= 0 && px <= w) {
        const isScreenEdge = (x === 0 || x === bw);
        tctx.fillStyle = isScreenEdge ? '#58a6ff' : '#48566a';
        tctx.fillRect(px, isScreenEdge ? 8 : 12, 1, isScreenEdge ? 12 : 8);
        tctx.fillStyle = isScreenEdge ? '#79c0ff' : '#8b949e';
        tctx.fillText(String(x), px, 2);
      }
      const subStep = step / 5;
      for (let s = 1; s < 5; s++) {
        const smx = x + s * subStep;
        const spx = Math.round(stageLeft + smx * zoom);
        if (spx >= 0 && spx <= w) {
          tctx.fillStyle = '#30363d';
          tctx.fillRect(spx, 15, 1, 5);
        }
      }
    }

    // Cursor hairline on top ruler
    if (mouseX !== null && mouseX >= 0 && mouseX <= w) {
      const coordX = Math.round((mouseX - stageLeft) / zoom);
      tctx.fillStyle = '#58a6ff';
      tctx.fillRect(mouseX, 0, 1, 20);
      const badgeW = 38;
      const bx = Math.max(2, Math.min(w - badgeW - 2, mouseX - badgeW / 2));
      tctx.fillStyle = '#0d1117';
      tctx.fillRect(bx, 1, badgeW, 14);
      tctx.strokeStyle = '#58a6ff';
      tctx.lineWidth = 1;
      tctx.strokeRect(bx, 1, badgeW, 14);
      tctx.fillStyle = '#79c0ff';
      tctx.font = 'bold 8.5px monospace';
      tctx.fillText(String(coordX), bx + badgeW / 2, 3);
    }

    // ---- LEFT RULER ----
    lctx.fillStyle = '#07090d';
    lctx.fillRect(0, 0, 20, h);

    const visScreenT = Math.max(0, Math.min(h, stageTop));
    const visScreenB = Math.max(0, Math.min(h, stageTop + stageH));
    if (visScreenB > visScreenT) {
      lctx.fillStyle = '#161b22';
      lctx.fillRect(0, visScreenT, 20, visScreenB - visScreenT);
    }

    lctx.fillStyle = '#21262d';
    lctx.fillRect(19, 0, 1, h);

    const startY = Math.floor((-stageTop / zoom) / step) * step - step;
    const endY = Math.ceil(((h - stageTop) / zoom) / step) * step + step;

    for (let y = startY; y <= endY; y += step) {
      const py = Math.round(stageTop + y * zoom);
      if (py >= 0 && py <= h) {
        const isScreenEdge = (y === 0 || y === bh);
        lctx.fillStyle = isScreenEdge ? '#58a6ff' : '#48566a';
        lctx.fillRect(isScreenEdge ? 8 : 12, py, isScreenEdge ? 12 : 8, 1);
        lctx.save();
        lctx.translate(2, py);
        lctx.rotate(-Math.PI / 2);
        lctx.fillStyle = isScreenEdge ? '#79c0ff' : '#8b949e';
        lctx.font = 'bold 8px monospace';
        lctx.textAlign = 'center';
        lctx.textBaseline = 'bottom';
        lctx.fillText(String(y), 0, 0);
        lctx.restore();
      }
      const subStep = step / 5;
      for (let s = 1; s < 5; s++) {
        const smy = y + s * subStep;
        const spy = Math.round(stageTop + smy * zoom);
        if (spy >= 0 && spy <= h) {
          lctx.fillStyle = '#30363d';
          lctx.fillRect(15, spy, 5, 1);
        }
      }
    }

    // Cursor hairline on left ruler
    if (mouseY !== null && mouseY >= 0 && mouseY <= h) {
      const coordY = Math.round((mouseY - stageTop) / zoom);
      lctx.fillStyle = '#58a6ff';
      lctx.fillRect(0, mouseY, 20, 1);
      const badgeH = 14;
      const by = Math.max(2, Math.min(h - badgeH - 2, mouseY - badgeH / 2));
      lctx.fillStyle = '#0d1117';
      lctx.fillRect(1, by, 18, badgeH);
      lctx.strokeStyle = '#58a6ff';
      lctx.lineWidth = 1;
      lctx.strokeRect(1, by, 18, badgeH);
      lctx.fillStyle = '#79c0ff';
      lctx.font = 'bold 7.5px monospace';
      lctx.textAlign = 'center';
      lctx.textBaseline = 'middle';
      lctx.fillText(String(coordY), 10, by + badgeH / 2);
    }
  },

  onHmiPasteboardMouseMove(e) {
    const wrap = document.getElementById('hmi-viewport-wrap');
    if (!wrap) return;
    const r = wrap.getBoundingClientRect();
    const mx = Math.round(e.clientX - r.left);
    const my = Math.round(e.clientY - r.top);
    this.drawHmiRulers(mx, my);
  },

  onHmiPasteboardMouseLeave() {
    this.drawHmiRulers(null, null);
  },

  hmiPreviewOpen: false,
  hmiPreviewMode: 'sim',
  hmiPreviewZoomMode: 'fit',
  hmiPreviewScale: 1.0,
  hmiFrameUrl: '',
  hmiFrameAvailable: false,
  _hmiFrameTimer: null,
  hmiSimState: { tab: 0, local: {}, armed: {}, zoneIdx: {} },

  setHmiPreviewZoomMode(mode) {
    this.hmiPreviewZoomMode = (mode === '100') ? '100' : 'fit';
    if (this.hmiPreviewZoomMode === '100') this.hmiPreviewScale = 1.0;
    this.updateHmiPreviewScale();
  },

  stepHmiPreviewZoom(delta) {
    if (this.hmiPreviewZoomMode === 'fit') {
      this.updateHmiPreviewScale();
    }
    this.hmiPreviewZoomMode = 'manual';
    this.hmiPreviewScale = Math.max(0.25, Math.min(2.5, Math.round((this.hmiPreviewScale + delta) * 20) / 20));
    this.updateHmiPreviewScale();
  },

  updateHmiPreviewScale() {
    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    const vp = document.getElementById('hmi-preview-viewport');
    if (this.hmiPreviewZoomMode === 'fit') {
      const availW = Math.max(200, (vp && vp.clientWidth > 100 ? vp.clientWidth : (window.innerWidth * 0.90)) - 24);
      const availH = Math.max(200, (vp && vp.clientHeight > 100 ? vp.clientHeight : (window.innerHeight * 0.80)) - 36);
      this.hmiPreviewScale = Math.max(0.2, Math.min(2.5, Math.min(availW / bw, availH / bh)));
    } else if (this.hmiPreviewZoomMode === '100') {
      this.hmiPreviewScale = 1.0;
    }
    if (vp) {
      vp.style.overflow = (this.hmiPreviewZoomMode === 'fit') ? 'hidden' : 'auto';
    }
    return this.hmiPreviewScale;
  },

  hmiPreviewSizerStyle() {
    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    const s = this.hmiPreviewScale || 1.0;
    return `width:${Math.round(bw * s)}px; height:${Math.round(bh * s)}px;`;
  },

  hmiPreviewTransformStyle() {
    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    const s = this.hmiPreviewScale || 1.0;
    return `width:${bw}px; height:${bh}px; transform: scale(${s.toFixed(4)}); transform-origin: top center;`;
  },

  setHmiPreviewMode(mode) {
    this.hmiPreviewMode = mode === 'live' ? 'live' : 'sim';
    this.updateHmiPreviewScale();
    if (this.hmiPreviewMode === 'live') {
      this._refreshHmiLiveFrame();
    } else {
      setTimeout(() => this.drawHmiPreviewCanvas(), 20);
    }
  },

  _refreshHmiLiveFrame() {
    if (!this.hmiPreviewOpen) return;
    const isRunning = Boolean(this.state.hmi_telemetry?.running || this.hmiCfg().running);
    if (!isRunning) {
      this.hmiFrameAvailable = false;
      return;
    }
    const url = `/api/hmi/frame.png?t=${Date.now()}`;
    const img = new Image();
    img.onload = () => {
      this.hmiFrameUrl = url;
      this.hmiFrameAvailable = true;
    };
    img.onerror = () => {
      this.hmiFrameAvailable = false;
    };
    img.src = url;
  },

  openHmiPreview() {
    this.hmiPreviewOpen = true;
    this.hmiPreviewZoomMode = 'fit';
    this.hmiSimState.tab = this.hmiActiveTab || 0;
    const isRunning = Boolean(this.state.hmi_telemetry?.running || this.hmiCfg().running);
    this.hmiPreviewMode = isRunning ? 'live' : 'sim';
    this.fetchHmiQueue();
    (this.hmiCfg().widgets || []).forEach(w => {
      if (this.hmiSimState.local[w.id] === undefined) this.hmiSimState.local[w.id] = Number(w.set_value) || 0;
    });
    setTimeout(() => this.updateHmiPreviewScale(), 20);
    if (this._hmiFrameTimer) clearInterval(this._hmiFrameTimer);
    if (isRunning) this._refreshHmiLiveFrame();
    this._hmiFrameTimer = setInterval(() => {
      if (!this.hmiPreviewOpen) {
        clearInterval(this._hmiFrameTimer);
        this._hmiFrameTimer = null;
        return;
      }
      if (this.hmiPreviewMode === 'live') this._refreshHmiLiveFrame();
    }, 450);

    const loop = () => {
      if (!this.hmiPreviewOpen) return;
      if (this.hmiPreviewZoomMode === 'fit') this.updateHmiPreviewScale();
      this.drawHmiPreviewCanvas();
      requestAnimationFrame(loop);
    };
    setTimeout(loop, 30);
  },

  closeHmiPreview() {
    this.hmiPreviewOpen = false;
    if (this._hmiFrameTimer) {
      clearInterval(this._hmiFrameTimer);
      this._hmiFrameTimer = null;
    }
  },

  onHmiLiveFrameClick(e, isDrag = false) {
    const img = e.currentTarget;
    if (!img) return;
    const r = img.getBoundingClientRect();
    const cfg = this.hmiCfg(), bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    const mx = (e.clientX - r.left) * (bw / Math.max(1, r.width));
    const my = (e.clientY - r.top) * (bh / Math.max(1, r.height));
    this._dispatchHmiCoordClick(mx, my, isDrag);
  },

  onHmiPreviewClick(e, isDrag = false) {
    const cv = document.getElementById('hmi-sim-canvas');
    if (!cv) return;
    const r = cv.getBoundingClientRect();
    const cfg = this.hmiCfg(), bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    let mx = (e.clientX - r.left) * (bw / Math.max(1, r.width));
    let my = (e.clientY - r.top) * (bh / Math.max(1, r.height));
    const ori = String(cfg.orientation || '').trim().toUpperCase();
    if (ori === 'INVERTED' || ori === '90' || ori === 'RIGHT' || ori === '270') {
      mx = bw - mx;
      my = bh - my;
    }
    this._dispatchHmiCoordClick(mx, my, isDrag);
  },

  _dispatchHmiCoordClick(mx, my, isDrag = false) {
    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024;
    if (!isDrag && my <= 64) {
      const tabs = cfg.tabs || [];
      const nTabs = Math.max(1, tabs.length);
      const pad = 8, gap = 8;
      const tw = (bw - pad * 2 - gap * (nTabs - 1)) / nTabs;
      tabs.forEach((_, idx) => {
        const tx = pad + idx * (tw + gap);
        if (mx >= tx && mx <= tx + tw) this.hmiSimState.tab = idx;
      });
      return;
    }
    const tabW = (cfg.widgets || []).filter(w => Number(w.tab_index || 0) === this.hmiSimState.tab);
    tabW.forEach(w => {
      if (mx < w.x || mx > w.x + w.w || my < w.y || my > w.y + w.h) return;
      const wid = w.id, wtype = w.type;
      if (wtype === 'gui_slider_bar') {
        const pct = Math.max(0, Math.min(1, (mx - (w.x + 14)) / Math.max(w.w - 28, 1)));
        const nv = Math.round((Number(w.min_val||0) + pct * (Number(w.max_val||100) - Number(w.min_val||0))) * 10) / 10;
        this.hmiSimState.local[wid] = nv;
        this.hmiPostQuiet('/api/hmi/action', { widget: w, value: nv });
      } else if (!isDrag && (wtype === 'job_table' || wtype === 'custom_job_table' || wtype === 'table')) {
        const wy = Math.max(66, Number(w.y || 66));
        const showCtrl = (w.show_controls !== false && w.show_controls !== 0 && w.show_controls !== '0');
        const footerH = showCtrl ? 36 : 0;
        const hdrTop = wy + 34;
        const bodyTop = hdrTop + 22;
        const bodyBot = wy + w.h - footerH - 4;
        if (showCtrl && my >= wy + w.h - footerH) {
          if (mx >= w.x + w.w - 78) {
            this.nextHmiQueueRow();
          } else if (mx >= w.x + w.w - 208) {
            this.completeHmiQueueCut(w);
          }
          return;
        }
        const items = Array.isArray(this.hmiQueueData?.items) ? this.hmiQueueData.items : [];
        if (items.length > 0 && my >= bodyTop && my <= bodyBot) {
          const rowH = 26;
          const rIdx = Math.floor((my - bodyTop) / rowH);
          if (rIdx >= 0 && rIdx < items.length && items[rIdx].id) {
            this.selectHmiQueueRow(items[rIdx].id);
          }
        }
      } else if (!isDrag && wtype === 'custom_hoa_switch') {
        const idx = Math.max(0, Math.min(2, Math.floor(((mx - w.x) / w.w) * 3)));
        const posNames = ['HAND', 'OFF', 'AUTO'];
        const vals = [w.hand_val ?? 1, w.off_val ?? 0, w.auto_val ?? 2];
        const nv = vals[idx];
        this.hmiSimState.local[wid] = nv;
        this.hmiPostQuiet('/api/hmi/action', { widget: w, value: nv, hoa_pos: posNames[idx] });
      } else if (!isDrag && wtype === 'gui_spinner') {
        const step = Number(w.step_val ?? w.set_value) || 1;
        const minV = (w.min_val !== undefined && w.min_val !== '') ? Number(w.min_val) : 0;
        const maxV = (w.max_val !== undefined && w.max_val !== '') ? Number(w.max_val) : 100;
        const cur = Number(this.hmiReadGlobal(w) ? this.hmiLiveVal(w) : (this.hmiSimState.local[wid] ?? this.hmiLiveVal(w))) || 0;
        const isDec = mx < w.x + w.w * 0.32;
        const isInc = mx > w.x + w.w * 0.68;
        if (!isDec && !isInc) return;
        const rawNv = isDec ? (cur - step) : (cur + step);
        const qDec = Math.max(6, Math.max(0, this.hmiInferDecimals(w)));
        const qPow = Math.pow(10, qDec);
        const nv = Math.max(minV, Math.min(maxV, Math.round(rawNv * qPow) / qPow));
        this.hmiSimState.local[wid] = nv;
        this.hmiPostQuiet('/api/hmi/action', { widget: w, value: nv, direction: isInc ? 'inc' : 'dec' });
      } else if (!isDrag && wtype === 'custom_commit_btn') {
        const now = Date.now();
        if ((this.hmiSimState.armed[wid] || 0) > now) {
          this.hmiSimState.armed[wid] = 0;
          const setVal = w.set_value ?? 1;
          this.hmiPostQuiet('/api/hmi/action', { widget: w, value: setVal });
          const pulseMs = Number(w.pulse_ms || 0);
          if (pulseMs > 0) {
            if (!this._hmiPulseTimers) this._hmiPulseTimers = {};
            if (this._hmiPulseTimers[wid]) clearTimeout(this._hmiPulseTimers[wid]);
            const relVal = w.release_value ?? w.off_value ?? '0';
            this._hmiPulseTimers[wid] = setTimeout(() => {
              delete this._hmiPulseTimers[wid];
              this.hmiSimState.local[wid] = relVal;
              this.drawHmiPreviewCanvas();
              this.hmiPostQuiet('/api/hmi/action', { id: wid, widget: w, value: relVal, skip_block: true });
            }, Math.max(150, pulseMs));
          }
        } else {
          this.hmiSimState.armed[wid] = now + 3000;
        }
      } else if (!isDrag && wtype === 'gui_dropdown_box') {
        const rawOpts = Array.isArray(w.options)
          ? w.options.map(x => String(x).trim()).filter(Boolean)
          : String(w.options || w.options_csv || w.items || 'OFF;HAND;AUTO').split(/[;,]/).map(x => x.trim()).filter(Boolean);
        const opts = rawOpts.length ? rawOpts : ['OFF', 'HAND', 'AUTO'];
        const curRaw = String(this.hmiReadGlobal(w) ? this.hmiLiveVal(w) : (this.hmiSimState.local[wid] ?? opts[0]));
        const curIdx = opts.findIndex(o => o.toLowerCase() === curRaw.toLowerCase());
        const nextIdx = (curIdx + 1) % opts.length;
        const nv = opts[nextIdx];
        this.hmiSimState.local[wid] = nv;
        this.drawHmiPreviewCanvas();
        this.hmiPostQuiet('/api/hmi/action', { widget: w, value: nv, option_index: nextIdx });
      } else if (!isDrag && (wtype.includes('toggle') || wtype.includes('check') || wtype === 'gui_latch_btn')) {
        const nextOn = !this.hmiIsToggleOn(w);
        const nv = nextOn ? (w.on_value ?? w.on_val ?? '1') : (w.off_value ?? w.off_val ?? '0');
        const blk = nextOn
          ? (w.on_target_block || w.on_block || w.target_block || '')
          : (w.off_target_block || w.off_block || w.target_block || '');
        this.hmiSimState.local[wid] = nextOn ? 1 : 0;
        w.state = this.hmiSimState.local[wid];
        this.drawHmiPreviewCanvas();
        this.hmiPostQuiet('/api/hmi/action', { id: wid, widget: w, value: nv, toggle_state: nextOn ? 'ON' : 'OFF', skip_block: Boolean(blk) });
        if (blk) {
          this.hmiPostQuiet('/api/block/run', { name: blk }).then(() => {
            if (typeof this.showToast === 'function') {
              this.showToast(`⚡ ${nextOn ? 'ON' : 'OFF'} → ${blk}()`, 'info');
            }
          });
        }
      } else if (!isDrag) {
        const cur = Number(this.hmiSimState.local[wid] || 0);
        const nv = wtype.includes('led') ? (cur > 0 ? 0 : 1) : (w.set_value ?? (cur + 1));
        this.hmiSimState.local[wid] = nv;
        const blk = w.target_block || w.on_target_block || w.on_block || '';
        this.hmiPostQuiet('/api/hmi/action', { id: wid, widget: w, value: nv, skip_block: Boolean(blk) });
        if (blk) {
          this.hmiPostQuiet('/api/block/run', { name: blk });
        }
        const pulseMs = Number(w.pulse_ms || 0);
        if (pulseMs > 0 && !wtype.includes('led')) {
          if (!this._hmiPulseTimers) this._hmiPulseTimers = {};
          if (this._hmiPulseTimers[wid]) clearTimeout(this._hmiPulseTimers[wid]);
          const relVal = w.release_value ?? w.off_value ?? '0';
          this._hmiPulseTimers[wid] = setTimeout(() => {
            delete this._hmiPulseTimers[wid];
            this.hmiSimState.local[wid] = relVal;
            this.drawHmiPreviewCanvas();
            this.hmiPostQuiet('/api/hmi/action', { id: wid, widget: w, value: relVal, skip_block: true });
          }, Math.max(150, pulseMs));
        }
      }
    });
  },

  drawHmiPreviewCanvas() {
    const cv = document.getElementById('hmi-sim-canvas');
    if (!cv) return;
    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    const dpr = window.devicePixelRatio || 1;

    // High-DPI Razor-Sharp Canvas Backing Store Scaling
    if (cv.width !== Math.round(bw * dpr) || cv.height !== Math.round(bh * dpr)) {
      cv.width = Math.round(bw * dpr);
      cv.height = Math.round(bh * dpr);
    }
    cv.style.width = bw + 'px';
    cv.style.height = bh + 'px';

    const ctx = cv.getContext('2d');
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    const ori = String(cfg.orientation || '').trim().toUpperCase();
    if (ori === 'INVERTED' || ori === '90' || ori === 'RIGHT' || ori === '270') {
      ctx.translate(bw, bh);
      ctx.rotate(Math.PI);
    }

    // 1. Draw Background
    const bgColor = cfg.bg_color || '#0d1117';
    const bgStyle = cfg.bg_style || 'blueprint';
    const bgImage = String(cfg.bg_image || '').trim();
    const bgOpacity = Math.max(0, Math.min(1, Number(cfg.bg_opacity ?? 100) / 100));
    const gridOp = cfg.grid_opacity !== undefined ? Number(cfg.grid_opacity) : 0.45;

    ctx.fillStyle = bgColor;
    ctx.fillRect(0, 0, bw, bh);

    if (bgImage && bgStyle !== 'solid') {
      if (!this._hmiBgImg || this._hmiBgImgUrl !== bgImage) {
        this._hmiBgImgUrl = bgImage;
        const img = new Image();
        img.src = bgImage;
        this._hmiBgImg = img;
      }
      if (this._hmiBgImg && this._hmiBgImg.complete && this._hmiBgImg.naturalWidth > 0) {
        ctx.save();
        ctx.globalAlpha = bgOpacity;
        ctx.drawImage(this._hmiBgImg, 0, 0, bw, bh);
        ctx.restore();
      }
    }

    if (bgStyle === 'blueprint' || bgStyle === 'grid' || bgStyle === 'image_grid') {
      ctx.lineWidth = 1;
      ctx.strokeStyle = `rgba(88,166,255,${gridOp * 0.2})`;
      ctx.beginPath();
      for (let x = 0; x <= bw; x += 20) { ctx.moveTo(x + 0.5, 0); ctx.lineTo(x + 0.5, bh); }
      for (let y = 0; y <= bh; y += 20) { ctx.moveTo(0, y + 0.5); ctx.lineTo(bw, y + 0.5); }
      ctx.stroke();

      ctx.strokeStyle = `rgba(88,166,255,${gridOp * 0.5})`;
      ctx.beginPath();
      for (let x = 0; x <= bw; x += 100) { ctx.moveTo(x + 0.5, 0); ctx.lineTo(x + 0.5, bh); }
      for (let y = 0; y <= bh; y += 100) { ctx.moveTo(0, y + 0.5); ctx.lineTo(bw, y + 0.5); }
      ctx.stroke();
    } else if (bgStyle === 'dots') {
      ctx.fillStyle = `rgba(88,166,255,${gridOp})`;
      for (let x = 10; x < bw; x += 20) {
        for (let y = 10; y < bh; y += 20) {
          ctx.beginPath(); ctx.arc(x, y, 1.2, 0, Math.PI * 2); ctx.fill();
        }
      }
    } else if (bgStyle === 'brushed') {
      const grad = ctx.createLinearGradient(0, 0, 0, bh);
      grad.addColorStop(0, 'rgba(255,255,255,0.06)');
      grad.addColorStop(1, 'rgba(0,0,0,0.45)');
      ctx.fillStyle = grad;
      ctx.fillRect(0, 0, bw, bh);
      ctx.strokeStyle = `rgba(88,166,255,${gridOp * 0.25})`;
      ctx.lineWidth = 1;
      ctx.beginPath();
      for (let x = 0; x <= bw; x += 20) { ctx.moveTo(x + 0.5, 0); ctx.lineTo(x + 0.5, bh); }
      for (let y = 0; y <= bh; y += 20) { ctx.moveTo(0, y + 0.5); ctx.lineTo(bw, y + 0.5); }
      ctx.stroke();
    } else if (bgStyle === 'carbon') {
      ctx.fillStyle = 'rgba(0,0,0,0.35)';
      for (let x = 0; x < bw; x += 14) {
        for (let y = 0; y < bh; y += 14) {
          ctx.fillRect(x, y, 7, 7);
          ctx.fillRect(x + 7, y + 7, 7, 7);
        }
      }
      ctx.strokeStyle = `rgba(88,166,255,${gridOp * 0.25})`;
      ctx.lineWidth = 1;
      ctx.beginPath();
      for (let x = 0; x <= bw; x += 20) { ctx.moveTo(x + 0.5, 0); ctx.lineTo(x + 0.5, bh); }
      for (let y = 0; y <= bh; y += 20) { ctx.moveTo(0, y + 0.5); ctx.lineTo(bw, y + 0.5); }
      ctx.stroke();
    }

    // Top Full-Width Equal-Width Touch Tab Bar (64px height, 52px button height, 17px bold font)
    ctx.fillStyle = '#161b22';
    ctx.fillRect(0, 0, bw, 64);
    ctx.fillStyle = '#30363d';
    ctx.fillRect(0, 62, bw, 2);

    const tabsList = cfg.tabs || [];
    const nTabs = Math.max(1, tabsList.length);
    const tabPad = 8, tabGap = 8, tabH = 52, tabY = 6;
    const tabWEach = (bw - tabPad * 2 - tabGap * (nTabs - 1)) / nTabs;
    tabsList.forEach((rawT, idx) => {
      const t = this.cleanHmiTabTitle(rawT, idx);
      const tx = tabPad + idx * (tabWEach + tabGap);
      const act = (idx === this.hmiSimState.tab);
      ctx.save();
      if (act) {
        ctx.shadowColor = 'rgba(88,166,255,0.45)';
        ctx.shadowBlur = 12;
      }
      ctx.fillStyle = act ? '#242c38' : '#0d1117';
      ctx.fillRect(tx, tabY, tabWEach, tabH);
      ctx.strokeStyle = act ? '#58a6ff' : '#30363d';
      ctx.lineWidth = act ? 2.5 : 1.2;
      ctx.strokeRect(tx, tabY, tabWEach, tabH);
      ctx.restore();
      ctx.fillStyle = act ? '#ffffff' : '#8b949e';
      drawFitText(ctx, t, tx + tabWEach / 2, tabY + tabH / 2, tabWEach - 16, 17, 'sans-serif', 'center');
    });

    // 2. Draw Widgets
    const tabW = (cfg.widgets || []).filter(w => Number(w.tab_index || 0) === this.hmiSimState.tab);
    tabW.sort((a, b) => (['gui_group_box','gui_panel'].includes(a.type) ? 0 : 1) - (['gui_group_box','gui_panel'].includes(b.type) ? 0 : 1));

    tabW.forEach(w => {
      const wx = Number(w.x), wy = Math.max(66, Number(w.y)), ww = Number(w.w), wh = Number(w.h);
      const wLabel = w.label || w.title || w.id;
      const rawV = this.hmiReadGlobal(w) ? this.hmiLiveVal(w) : (this.hmiSimState.local[w.id] ?? 50);
      const numV = Number(rawV) || 0;
      const col = this.hmiEffectiveColor(w, numV);
      const titleFs = this.hmiTitleFs(w);
      const valFs = this.hmiValueFs(w);
      const subFs = this.hmiSubFs(w);
      const pct = Math.max(0, Math.min(1, (numV - Number(w.min_val||0)) / Math.max(Number(w.max_val||100) - Number(w.min_val||0), 1e-6)));

      if (w.type === 'gui_group_box' || w.type === 'gui_panel') {
        ctx.fillStyle = 'rgba(22,27,34,0.2)';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = w.color || '#3b4b66';
        ctx.lineWidth = 1.5;
        ctx.setLineDash([5, 4]);
        ctx.strokeRect(wx, wy, ww, wh);
        ctx.setLineDash([]);

        const labelW = Math.min(ww - 24, ctx.measureText(wLabel).width + 24);
        ctx.fillStyle = '#0d1117';
        ctx.fillRect(wx + 10, wy - 9, labelW, 18);
        ctx.strokeStyle = w.color || '#3b4b66';
        ctx.strokeRect(wx + 10, wy - 9, labelW, 18);
        ctx.fillStyle = '#79c0ff';
        drawFitText(ctx, wLabel, wx + 10 + labelW / 2, wy, labelW - 8, titleFs, 'monospace', 'center');
      } else if (w.type === 'gui_label') {
        ctx.fillStyle = col;
        ctx.fillRect(wx, wy + 4, 3, wh - 8);
        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, wLabel, wx + 10, wy + wh / 2, ww - 14, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = col;
        ctx.fillRect(wx, wy + wh - 2, ww, 1.5);
      } else if (w.type === 'gui_button') {
        const grad = ctx.createLinearGradient(wx, wy, wx, wy + wh);
        grad.addColorStop(0, '#2b3544');
        grad.addColorStop(1, '#1a212b');
        ctx.fillStyle = grad;
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#3b4b66';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = w.color || '#58a6ff';
        ctx.fillRect(wx + ww * 0.25, wy + 2, ww * 0.5, 2.5);

        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, wLabel, wx + ww / 2, wy + wh / 2 - 2, ww - 16, titleFs, 'sans-serif', 'center');
        ctx.fillStyle = '#79c0ff';
        const sub = w.target_block ? `▶ ${w.target_block}` : (this.hmiReadGlobal(w) ? `g.${this.hmiReadGlobal(w)}` : 'PUSHBUTTON');
        drawFitText(ctx, sub, wx + ww / 2, wy + wh * 0.78, ww - 16, subFs, 'monospace', 'center');
      } else if (w.type === 'gui_toggle' || w.type === 'gui_toggle_slider') {
        const on = this.hmiIsToggleOn(w);
        const swCol = on ? (w.on_color || w.color || '#3fb950') : (w.off_color || '#48566a');
        ctx.fillStyle = '#161b22';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = on ? swCol : '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = '#e6edf3';
        const pw = Math.max(54, Math.min(84, ww * 0.35));
        drawFitText(ctx, wLabel, wx + 12, wy + wh * 0.38, ww - pw - 24, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#79c0ff';
        drawFitText(ctx, this.hmiToggleSubText(w), wx + 12, wy + wh * 0.68, ww - pw - 24, subFs, 'monospace', 'left');

        const ph = Math.max(24, Math.min(38, wh * 0.58));
        const px = wx + ww - pw - 10, py = wy + (wh - ph) / 2;
        ctx.fillStyle = '#07090d';
        ctx.fillRect(px, py, pw, ph);
        ctx.strokeStyle = '#3b4b66';
        ctx.strokeRect(px, py, pw, ph);

        const knW = ph - 4;
        const knX = on ? (px + pw - knW - 2) : (px + 2);
        ctx.fillStyle = swCol;
        ctx.fillRect(knX, py + 2, knW, knW);
        ctx.fillStyle = on ? '#ffffff' : '#8b949e';
        drawFitText(ctx, on ? (w.on_label || 'ON') : (w.off_label || 'OFF'), on ? px + (pw - knW) / 2 : px + knW + (pw - knW) / 2, py + ph / 2, 28, subFs, 'monospace', 'center');
      } else if (w.type === 'gui_check_box') {
        const on = this.hmiIsToggleOn(w);
        const swCol = on ? (w.on_color || w.color || '#3fb950') : (w.off_color || '#48566a');
        ctx.fillStyle = '#161b22';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = on ? swCol : '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        const boxSz = Math.max(18, Math.min(28, wh * 0.56));
        const bx = wx + 12, by = wy + (wh - boxSz) / 2;
        ctx.fillStyle = on ? swCol + '2b' : '#07090d';
        ctx.fillRect(bx, by, boxSz, boxSz);
        ctx.strokeStyle = swCol;
        ctx.lineWidth = 2;
        ctx.strokeRect(bx, by, boxSz, boxSz);
        if (on) {
          ctx.beginPath();
          ctx.moveTo(bx + boxSz * 0.2, by + boxSz * 0.52);
          ctx.lineTo(bx + boxSz * 0.42, by + boxSz * 0.76);
          ctx.lineTo(bx + boxSz * 0.82, by + boxSz * 0.24);
          ctx.strokeStyle = swCol;
          ctx.lineWidth = 2.5;
          ctx.stroke();
        }
        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, wLabel, bx + boxSz + 10, wy + wh * 0.38, ww - boxSz - 30, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#79c0ff';
        drawFitText(ctx, this.hmiToggleSubText(w), bx + boxSz + 10, wy + wh * 0.70, ww - boxSz - 30, subFs, 'monospace', 'left');
      } else if (w.type === 'gui_dropdown_box') {
        const rawOpts = Array.isArray(w.options)
          ? w.options.map(x => String(x).trim()).filter(Boolean)
          : String(w.options || w.options_csv || w.items || 'OFF;HAND;AUTO').split(/[;,]/).map(x => x.trim()).filter(Boolean);
        const opts = rawOpts.length ? rawOpts : ['OFF', 'HAND', 'AUTO'];
        const curSel = String(this.hmiReadGlobal(w) ? rawV : (this.hmiSimState.local[w.id] ?? opts[0]));
        ctx.fillStyle = '#11151c';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = col;
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);
        ctx.fillStyle = '#8b949e';
        drawFitText(ctx, wLabel, wx + 10, wy + wh * 0.30, ww - 36, Math.max(8, subFs - 1), 'sans-serif', 'left');
        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, curSel, wx + 10, wy + wh * 0.68, ww - 36, valFs, 'monospace', 'left');
        ctx.fillStyle = col;
        drawFitText(ctx, '▾', wx + ww - 16, wy + wh / 2, 16, valFs, 'monospace', 'center');
      } else if (w.type === 'gui_latch_btn') {
        const on = this.hmiIsToggleOn(w);
        const onCol = w.on_color || '#10b981';
        const offCol = w.off_color || '#1e293b';
        const faceCol = on ? onCol : offCol;
        const faceLbl = on ? (w.on_label || 'ON') : (w.off_label || 'OFF');

        // Outer Card Frame
        ctx.fillStyle = '#0d1117';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = on ? onCol : '#30363d';
        ctx.lineWidth = on ? 2 : 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        // Top Header Band
        const hdrH = Math.max(18, Math.min(24, Math.round(wh * 0.24)));
        ctx.fillStyle = '#080b10';
        ctx.fillRect(wx + 5, wy + 5, ww - 10, hdrH);
        ctx.strokeStyle = '#21262d';
        ctx.lineWidth = 1;
        ctx.strokeRect(wx + 5, wy + 5, ww - 10, hdrH);

        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, wLabel, wx + 10, wy + 5 + hdrH / 2, ww * 0.56, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#79c0ff';
        drawFitText(ctx, this.hmiToggleSubText(w), wx + ww - 10, wy + 5 + hdrH / 2, ww * 0.38, Math.max(8, subFs - 2), 'monospace', 'right');

        // Full-Width Beveled Illuminated Pushbutton Face
        const fx = wx + 5, fy = wy + hdrH + 9, fw = ww - 10, fh = Math.max(24, wh - hdrH - 14);
        ctx.fillStyle = faceCol;
        ctx.fillRect(fx, fy, fw, fh);
        ctx.strokeStyle = on ? 'rgba(255,255,255,0.55)' : '#48566a';
        ctx.lineWidth = 2;
        ctx.strokeRect(fx, fy, fw, fh);

        // Top Bevel Highlight
        ctx.fillStyle = on ? 'rgba(255,255,255,0.28)' : 'rgba(255,255,255,0.08)';
        ctx.fillRect(fx + 2, fy + 2, fw - 4, 3);

        ctx.fillStyle = on ? '#04130d' : '#e6edf3';
        drawFitText(ctx, faceLbl, fx + fw / 2, fy + fh / 2, fw - 14, Math.max(14, valFs), 'monospace', 'center');
      } else if (w.type === 'gui_slider_bar' || w.type === 'gui_slider') {
        ctx.fillStyle = '#161b22';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = '#e6edf3';
        const valBadge = `${rawV}${w.unit ? ' ' + w.unit : ''}`;
        drawFitText(ctx, wLabel, wx + 12, wy + 14, ww - 90, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = col;
        drawFitText(ctx, valBadge, wx + ww - 12, wy + 14, 70, valFs, 'monospace', 'right');

        const th = Math.max(8, wh * 0.18), ty = wy + wh * 0.65;
        ctx.fillStyle = '#07090d';
        ctx.fillRect(wx + 14, ty, ww - 28, th);
        ctx.fillStyle = col;
        ctx.fillRect(wx + 14, ty, (ww - 28) * pct, th);

        ctx.beginPath();
        ctx.arc(wx + 14 + (ww - 28) * pct, ty + th / 2, Math.max(8, th * 0.95), 0, Math.PI * 2);
        ctx.fillStyle = '#e6edf3';
        ctx.fill();
        ctx.strokeStyle = col;
        ctx.lineWidth = 2;
        ctx.stroke();
      } else if (w.type === 'gui_progress_bar') {
        ctx.fillStyle = '#0d1117';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = col;
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = col + '88';
        ctx.fillRect(wx + 2, wy + 2, (ww - 4) * pct, wh - 4);
        ctx.fillStyle = '#ffffff';
        drawFitText(ctx, wLabel, wx + 12, wy + wh * 0.34, ww - 24, titleFs, 'sans-serif', 'left');
        const subLbl = this.hmiSubLabelText(w);
        if (subLbl) {
          ctx.fillStyle = '#79c0ff';
          drawFitText(ctx, subLbl, wx + 12, wy + wh * 0.74, ww * 0.48, subFs, 'monospace', 'left');
        }
        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, `${rawV} ${w.unit||''}`.trim(), wx + ww - 12, wy + wh * 0.74, ww * 0.48, valFs, 'monospace', 'right');
      } else if (w.type === 'gui_spinner') {
        ctx.fillStyle = '#11151c';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#3b4b66';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        const hdrH = Math.max(14, Math.min(18, Math.round(wh * 0.28)));
        ctx.fillStyle = '#0d1117';
        ctx.fillRect(wx + 1, wy + 1, ww - 2, hdrH);
        ctx.fillStyle = '#8b949e';
        const spTag = this.hmiWriteGlobal(w) ? `g.${this.hmiWriteGlobal(w)}` : (this.hmiReadGlobal(w) ? `g.${this.hmiReadGlobal(w)}` : 'SETPOINT');
        drawFitText(ctx, wLabel, wx + 8, wy + hdrH / 2 + 1, ww * 0.58, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#79c0ff';
        drawFitText(ctx, spTag, wx + ww - 8, wy + hdrH / 2 + 1, ww * 0.38, Math.max(8, subFs - 2), 'monospace', 'right');

        const bodyY = wy + hdrH + 2;
        const bodyH = Math.max(18, wh - hdrH - 6);
        const bw2 = Math.max(36, Math.min(50, ww * 0.22));

        ctx.fillStyle = '#242d3a';
        ctx.fillRect(wx + 3, bodyY, bw2 - 4, bodyH);
        ctx.fillRect(wx + ww - bw2 + 1, bodyY, bw2 - 4, bodyH);
        ctx.strokeStyle = '#48566a';
        ctx.lineWidth = 1;
        ctx.strokeRect(wx + 3, bodyY, bw2 - 4, bodyH);
        ctx.strokeRect(wx + ww - bw2 + 1, bodyY, bw2 - 4, bodyH);

        const wellX = wx + bw2 + 2, wellW = ww - bw2 * 2 - 4;
        ctx.fillStyle = '#07090d';
        ctx.fillRect(wellX, bodyY, wellW, bodyH);
        ctx.strokeStyle = '#21262d';
        ctx.strokeRect(wellX, bodyY, wellW, bodyH);

        ctx.fillStyle = '#79c0ff';
        drawFitText(ctx, '−', wx + 3 + (bw2 - 4) / 2, bodyY + bodyH / 2, bw2 - 6, valFs + 2, 'monospace', 'center');
        drawFitText(ctx, '+', wx + ww - bw2 + 1 + (bw2 - 4) / 2, bodyY + bodyH / 2, bw2 - 6, valFs + 2, 'monospace', 'center');

        ctx.fillStyle = w.color || '#58a6ff';
        const spDisp = (!isNaN(Number(rawV)) && String(rawV).trim() !== '') ? this.hmiFormatWidgetNum(Number(rawV), w) : String(rawV);
        drawFitText(ctx, `${spDisp}${w.unit ? ' ' + w.unit : ''}`, wx + ww / 2, bodyY + bodyH / 2, wellW - 6, valFs, 'monospace', 'center');

        ctx.fillStyle = '#07090d';
        ctx.fillRect(wx + 1, wy + wh - 4, ww - 2, 3);
        ctx.fillStyle = w.color || '#58a6ff';
        ctx.fillRect(wx + 1, wy + wh - 4, Math.round((ww - 2) * pct), 3);
      } else if (['custom_tank_bar', 'gui_tank', 'gui_level', 'gui_bar'].includes(w.type)) {
        const effCol = col;
        const az = this.hmiActiveZone(w, numV);
        ctx.fillStyle = '#0d1117';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = effCol;
        ctx.lineWidth = 2;
        ctx.strokeRect(wx, wy, ww, wh);

        // Dark Header Band
        ctx.fillStyle = '#080b10';
        ctx.fillRect(wx + 6, wy + 6, ww - 12, 22);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1;
        ctx.strokeRect(wx + 6, wy + 6, ww - 12, 22);
        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, wLabel, wx + 12, wy + 17, ww - (az ? 58 : 24), titleFs, 'sans-serif', 'left');
        if (az) {
          ctx.fillStyle = az.color;
          drawFitText(ctx, az.label || 'ZONE', wx + ww - 12, wy + 17, 44, Math.max(8, subFs - 2), 'monospace', 'right');
        }

        // Liquid Level Fill
        const wellX = wx + 6, wellY = wy + 32, wellW = ww - 12, wellH = Math.max(30, wh - 64);
        const scaleW = 34;
        const tankLeft = wellX + scaleW, tankTop = wellY, tankW = Math.max(20, wellW - scaleW), tankH = wellH;
        const fillH = Math.max(2, tankH * pct);
        const fillY = tankTop + tankH - fillH;

        ctx.fillStyle = '#07090d';
        ctx.fillRect(wellX, wellY, wellW, wellH);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1;
        ctx.strokeRect(wellX, wellY, wellW, wellH);

        // Left scale column background & divider
        ctx.fillStyle = '#0d1117';
        ctx.fillRect(wellX + 1, wellY + 1, scaleW - 1, wellH - 2);
        ctx.strokeStyle = '#21262d';
        ctx.beginPath();
        ctx.moveTo(tankLeft, wellY);
        ctx.lineTo(tankLeft, wellY + wellH);
        ctx.stroke();

        const liquidGrad = ctx.createLinearGradient(0, fillY, 0, tankTop + tankH);
        liquidGrad.addColorStop(0, effCol + 'cc');
        liquidGrad.addColorStop(1, effCol + '38');
        ctx.fillStyle = liquidGrad;
        ctx.fillRect(tankLeft + 1, fillY, tankW - 2, fillH);

        // Bright 2px Top Meniscus Line
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(tankLeft + 1, fillY, tankW - 2, 2);

        // Colored Zone Boundary Ticks & Side Scale Bars
        const zTicks = this.hmiZoneTicks(w);
        if (zTicks.length > 0) {
          zTicks.forEach(zt => {
            const zTopY = Math.round(tankTop + tankH * (1 - zt.topPct / 100));
            const zBotY = Math.round(tankTop + tankH * (1 - zt.bottomPct / 100));
            ctx.fillStyle = zt.color;
            ctx.fillRect(tankLeft - 4, zTopY, 4, Math.max(2, zBotY - zTopY));
            ctx.save();
            ctx.setLineDash([3, 3]);
            ctx.strokeStyle = zt.color + 'aa';
            ctx.lineWidth = 1;
            ctx.beginPath();
            ctx.moveTo(tankLeft, zTopY);
            ctx.lineTo(tankLeft + tankW, zTopY);
            ctx.stroke();
            ctx.restore();
            ctx.fillStyle = zt.color;
            ctx.font = 'bold 7px monospace';
            ctx.textAlign = 'left';
            ctx.textBaseline = 'bottom';
            ctx.fillText(`${zt.label}:${zt.max}`, tankLeft + 4, Math.max(tankTop + 8, zTopY - 1));
          });
        } else if (this.hmiHasWarn(w)) {
          const wyLine = Math.round(tankTop + tankH * (1 - this.hmiWarnPct(w)));
          ctx.save();
          ctx.setLineDash([4, 3]);
          ctx.strokeStyle = '#ff7b72';
          ctx.lineWidth = 1.5;
          ctx.beginPath();
          ctx.moveTo(tankLeft, wyLine);
          ctx.lineTo(tankLeft + tankW, wyLine);
          ctx.stroke();
          ctx.restore();
        }

        // Graduated Scale Tick Marks (25%, 50%, 75%) Along Inner Right Edge
        [0.75, 0.5, 0.25].forEach(tp => {
          const rty = Math.round(tankTop + tankH * (1 - tp));
          const tickW = tp === 0.5 ? 10 : 7;
          ctx.fillStyle = '#8b949e';
          ctx.fillRect(tankLeft + tankW - tickW, rty, tickW, 1);
          ctx.font = '7px monospace';
          ctx.textAlign = 'right';
          ctx.textBaseline = 'middle';
          ctx.fillText(`${Math.round(tp * 100)}%`, tankLeft + tankW - tickW - 2, rty);
        });

        // Left Side Value Ticks (min_val to max_val)
        const tkLabels = this.hmiScaleTicks(w);
        [1, 0.75, 0.5, 0.25, 0].forEach((t, ti) => {
          const ty = Math.max(tankTop + 6, Math.min(tankTop + tankH - 6, tankTop + tankH * (1 - t)));
          ctx.fillStyle = '#8b949e';
          ctx.font = '8px monospace';
          ctx.textAlign = 'left';
          ctx.textBaseline = 'middle';
          ctx.fillText(`- ${tkLabels[ti]}`, wellX + 3, ty);
        });

        // Recessed Bottom Readout Pill
        ctx.fillStyle = '#06080c';
        ctx.fillRect(wx + 6, wy + wh - 26, ww - 12, 20);
        ctx.strokeStyle = '#21262d';
        ctx.lineWidth = 1;
        ctx.strokeRect(wx + 6, wy + wh - 26, ww - 12, 20);
        const subLbl = this.hmiSubLabelText(w);
        if (subLbl && (w.sub_label_mode || 'PCT') !== 'HIDE') {
          ctx.fillStyle = effCol;
          drawFitText(ctx, subLbl, wx + 12, wy + wh - 16, ww * 0.42, subFs, 'monospace', 'left');
        }
        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, `${rawV}${w.unit ? ' ' + w.unit : ''}`, wx + ww - 12, wy + wh - 16, ww * 0.52, valFs, 'monospace', 'right');
      } else if (w.type === 'custom_led' || w.type === 'gui_led') {
        const on = this.hmiIsLedOn(w);
        ctx.fillStyle = '#161b22';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        const lrad = Math.max(10, Math.min(ww, wh) * 0.22);
        const lcx = wx + lrad + 16, lcy = wy + wh / 2;

        if (on) {
          ctx.beginPath();
          ctx.arc(lcx, lcy, lrad + 7, 0, Math.PI * 2);
          ctx.fillStyle = col + '33';
          ctx.fill();
        }

        ctx.beginPath();
        ctx.arc(lcx, lcy, lrad + 4, 0, Math.PI * 2);
        ctx.fillStyle = '#48566a';
        ctx.fill();
        ctx.strokeStyle = '#8b949e';
        ctx.lineWidth = 1.2;
        ctx.stroke();

        ctx.beginPath();
        ctx.arc(lcx, lcy, lrad + 1.5, 0, Math.PI * 2);
        ctx.fillStyle = '#0d1117';
        ctx.fill();

        ctx.beginPath();
        ctx.arc(lcx, lcy, lrad, 0, Math.PI * 2);
        if (on) {
          const ledGrad = ctx.createRadialGradient(lcx - lrad * 0.2, lcy - lrad * 0.2, 1, lcx, lcy, lrad);
          ledGrad.addColorStop(0, '#ffffff');
          ledGrad.addColorStop(0.45, col);
          ledGrad.addColorStop(1, '#0e2b14');
          ctx.fillStyle = ledGrad;
        } else {
          ctx.fillStyle = '#1f242c';
        }
        ctx.fill();

        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, wLabel, wx + lrad * 2 + 26, wy + wh * 0.38, ww - lrad * 2 - 34, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#79c0ff';
        const ledSub = this.hmiReadGlobal(w) ? `g.${this.hmiReadGlobal(w)}` : (on ? 'STATUS OK' : 'INACTIVE');
        drawFitText(ctx, ledSub, wx + lrad * 2 + 26, wy + wh * 0.70, ww - lrad * 2 - 34, subFs, 'monospace', 'left');
      } else if (['custom_readout', 'gui_readout', 'gui_status_readout'].includes(w.type)) {
        ctx.fillStyle = '#07090d';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = col;
        ctx.fillRect(wx, wy, 4, wh);

        // Header row
        const hdrH = Math.max(22, titleFs + 8);
        ctx.fillStyle = '#8b949e';
        drawFitText(ctx, wLabel, wx + 10, wy + hdrH / 2 + 1, ww * 0.56, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#38bdf8';
        const rdTag = this.hmiReadGlobal(w) ? `g.${this.hmiReadGlobal(w)}` : 'TELEMETRY';
        drawFitText(ctx, rdTag, wx + ww - 8, wy + hdrH / 2 + 1, ww * 0.42, 10, 'monospace', 'right');
        ctx.fillStyle = '#21262d';
        ctx.fillRect(wx + 8, wy + hdrH, ww - 14, 1);

        // Centered Dark Inset Readout Well (#06090e)
        const subH = 14;
        const wellX = wx + 8, wellY = wy + hdrH + 4;
        const wellW = ww - 14, wellH = Math.max(22, wh - hdrH - subH - 8);
        ctx.fillStyle = '#06090e';
        ctx.fillRect(wellX, wellY, wellW, wellH);
        ctx.strokeStyle = '#21262d';
        ctx.lineWidth = 1;
        ctx.strokeRect(wellX, wellY, wellW, wellH);

        ctx.fillStyle = col;
        const isTextReadout = (typeof rawV === 'string' && rawV.trim() !== '' && isNaN(Number(rawV)));
        const rdFmt = (!isTextReadout && String(rawV).trim() !== '' && !isNaN(Number(rawV)))
          ? this.hmiFormatWidgetNum(Number(rawV), w)
          : String(rawV).trim();
        const rdTxt = isTextReadout ? rawV.trim() : `${rdFmt}${w.unit ? ' ' + w.unit : ''}`.trim();
        drawFitText(ctx, rdTxt, wellX + wellW / 2, wellY + wellH / 2, wellW - 10, valFs, 'monospace', 'center');

        // Bottom Sub-label
        const subTxt = w.sub_label_text || ((w.sub_label_mode || 'PCT') !== 'HIDE' ? this.hmiSubLabelText(w) : '');
        if (subTxt) {
          ctx.fillStyle = '#8b949e';
          drawFitText(ctx, subTxt, wx + 10, wy + wh - 8, ww * 0.65, Math.max(8, subFs - 1), 'monospace', 'left');
        }
        if (w.unit) {
          ctx.fillStyle = '#79c0ff';
          drawFitText(ctx, w.unit, wx + ww - 8, wy + wh - 8, ww * 0.3, Math.max(8, subFs - 1), 'monospace', 'right');
        }
      } else if (w.type === 'custom_speed_dial' || w.type === 'gui_gauge') {
        ctx.fillStyle = '#07090d';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        const cx = wx + ww / 2, cy = wy + wh * 0.50, rad = Math.min(ww, wh) * 0.36;
        ctx.beginPath();
        ctx.arc(cx, cy, rad, 0.75 * Math.PI, 2.25 * Math.PI);
        ctx.strokeStyle = '#1c222b';
        ctx.lineWidth = 9;
        ctx.stroke();

        ctx.beginPath();
        ctx.arc(cx, cy, rad, 1.85 * Math.PI, 2.08 * Math.PI);
        ctx.strokeStyle = 'rgba(210,153,34,0.45)';
        ctx.stroke();
        ctx.beginPath();
        ctx.arc(cx, cy, rad, 2.08 * Math.PI, 2.25 * Math.PI);
        ctx.strokeStyle = 'rgba(255,123,114,0.65)';
        ctx.stroke();

        ctx.beginPath();
        ctx.arc(cx, cy, rad, 0.75 * Math.PI, (0.75 + 1.5 * pct) * Math.PI);
        ctx.strokeStyle = col;
        ctx.stroke();

        ctx.strokeStyle = '#8b949e';
        ctx.lineWidth = 1.5;
        for (let ti = 0; ti <= 10; ti++) {
          const tang = (0.75 + 1.5 * (ti / 10)) * Math.PI;
          const r1 = rad + 6, r2 = rad + (ti % 5 === 0 ? 12 : 9);
          ctx.beginPath();
          ctx.moveTo(cx + Math.cos(tang) * r1, cy + Math.sin(tang) * r1);
          ctx.lineTo(cx + Math.cos(tang) * r2, cy + Math.sin(tang) * r2);
          ctx.stroke();
        }

        ctx.fillStyle = '#8b949e';
        drawFitText(ctx, String(w.min_val ?? 0), cx - rad * 0.72, cy + rad * 0.85, 36, subFs, 'monospace', 'center');
        drawFitText(ctx, String(w.max_val ?? 100), cx + rad * 0.72, cy + rad * 0.85, 36, subFs, 'monospace', 'center');

        const ang = (0.75 + 1.5 * pct) * Math.PI;
        ctx.beginPath();
        ctx.moveTo(cx, cy);
        ctx.lineTo(cx + Math.cos(ang) * (rad - 4), cy + Math.sin(ang) * (rad - 4));
        ctx.strokeStyle = '#ff7b72';
        ctx.lineWidth = 2.5;
        ctx.stroke();

        ctx.beginPath();
        ctx.arc(cx, cy, 5, 0, Math.PI * 2);
        ctx.fillStyle = '#e6edf3';
        ctx.fill();

        ctx.fillStyle = col;
        drawFitText(ctx, `${Math.round(numV * 10) / 10} ${w.unit||'%'}`, cx, cy + rad * 0.56, ww - 24, valFs, 'monospace', 'center');
        ctx.fillStyle = '#8b949e';
        drawFitText(ctx, w.label, cx, wy + wh - 10, ww - 16, titleFs, 'sans-serif', 'center');
      } else if (w.type === 'custom_alarm_banner') {
        const st = this.hmiAlarmState(w);
        const tone = st.tone || (st.active ? 'fault' : 'ok');
        ctx.fillStyle = tone === 'fault' ? '#2d0f13' : (tone === 'warn' ? '#271d09' : (tone === 'idle' ? '#0b1626' : '#091912'));
        ctx.fillRect(wx, wy, ww, wh);
        const bdCol = tone === 'fault' ? '#ff7b72' : (tone === 'warn' ? '#f0b429' : (tone === 'idle' ? '#58a6ff' : '#3fb950'));
        const txtCol = tone === 'fault' ? '#ffffff' : (tone === 'warn' ? '#fbbf24' : (tone === 'idle' ? '#79c0ff' : '#7ee787'));
        ctx.strokeStyle = bdCol;
        ctx.lineWidth = 2;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = bdCol;
        const icon = tone === 'fault' ? '▲' : (tone === 'warn' ? '⚠' : '●');
        drawFitText(ctx, `${icon} ${w.label || 'ALARM BANNER'}`, wx + 12, wy + wh * 0.34, ww - 110, titleFs, 'monospace', 'left');
        ctx.fillStyle = txtCol;
        drawFitText(ctx, st.text, wx + 12, wy + wh * 0.70, ww - 110, valFs, 'monospace', 'left');
        ctx.fillStyle = bdCol;
        drawFitText(ctx, st.badge || (st.active ? 'FAULT' : 'NOMINAL'), wx + ww - 12, wy + wh * 0.50, 92, Math.max(9, subFs), 'monospace', 'right');
        ctx.fillStyle = st.active ? '#ff7b72' : '#3fb950';
        drawFitText(ctx, st.active ? 'FAULT' : 'NOMINAL', wx + ww - 12, wy + wh / 2, 70, subFs, 'monospace', 'right');
      } else if (w.type === 'custom_sparkline') {
        ctx.fillStyle = '#07090d';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = '#d2a8ff';
        drawFitText(ctx, w.label, wx + 10, wy + 14, ww - 70, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#79c0ff';
        drawFitText(ctx, `${rawV} ${w.unit||''}`.trim(), wx + ww - 10, wy + 14, 60, valFs, 'monospace', 'right');

        ctx.strokeStyle = 'rgba(88,166,255,0.15)';
        ctx.lineWidth = 1;
        [0.3, 0.6, 0.85].forEach(gr => {
          const gy = wy + wh * gr;
          ctx.beginPath(); ctx.moveTo(wx + 8, gy); ctx.lineTo(wx + ww - 8, gy); ctx.stroke();
        });

        const pts = [0.22, 0.42, 0.35, 0.65, 0.52, 0.80, 0.60, pct];
        ctx.beginPath();
        pts.forEach((p, i) => {
          const px = wx + 10 + (i / (pts.length - 1)) * (ww - 20);
          const py = wy + wh - 12 - p * Math.max(16, wh - 38);
          if (i === 0) ctx.moveTo(px, py); else ctx.lineTo(px, py);
        });
        ctx.strokeStyle = col;
        ctx.lineWidth = Number(w.line_width) || 2.5;
        ctx.stroke();
      } else if (w.type === 'custom_hoa_switch') {
        ctx.fillStyle = '#161b22';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = '#30363d';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = '#8b949e';
        drawFitText(ctx, w.label, wx + 10, wy + 12, ww - 20, titleFs, 'sans-serif', 'left');

        const modes = [['HAND', Number(w.hand_val ?? 1), '#d29922'], ['OFF', Number(w.off_val ?? 0), '#ff7b72'], ['AUTO', Number(w.auto_val ?? 2), '#3fb950']];
        const pad = 6, by = wy + 24, bh2 = Math.max(22, wh - 32), bw2 = (ww - pad * 4) / 3;
        const curM = Number(this.hmiReadGlobal(w) ? numV : (this.hmiSimState.local[w.id] ?? numV));

        modes.forEach(([ml, mv, mc], mi) => {
          const bx = wx + pad + mi * (bw2 + pad), sel = (curM === mv);
          ctx.fillStyle = sel ? mc : '#0d1117';
          ctx.fillRect(bx, by, bw2, bh2);
          ctx.strokeStyle = mc;
          ctx.strokeRect(bx, by, bw2, bh2);
          ctx.fillStyle = sel ? '#07090d' : mc;
          drawFitText(ctx, ml, bx + bw2 / 2, by + bh2 / 2, bw2 - 4, valFs, 'monospace', 'center');
        });
      } else if (w.type === 'custom_commit_btn') {
        const armed = (this.hmiSimState.armed[w.id] || 0) > Date.now();
        ctx.fillStyle = armed ? '#d29922' : '#1c150c';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = armed ? '#ff7b72' : '#d29922';
        ctx.lineWidth = 2;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = '#d29922';
        ctx.fillRect(wx, wy, ww, 4);

        ctx.fillStyle = armed ? '#07090d' : '#e6edf3';
        const bt = armed ? 'ARMED — TAP TO FIRE' : `⚠ ${w.label}`;
        drawFitText(ctx, bt, wx + ww / 2, wy + wh * 0.44, ww - 16, titleFs, 'sans-serif', 'center');
        ctx.fillStyle = armed ? '#07090d' : '#8b949e';
        drawFitText(ctx, armed ? 'CONFIRM' : '2-STEP ARM & CONFIRM', wx + ww / 2, wy + wh * 0.74, ww - 16, subFs, 'monospace', 'center');
      } else if (w.type === 'job_table' || w.type === 'custom_job_table' || w.type === 'table') {
        const borderCol = w.color || '#38bdf8';
        const showCtrl = (w.show_controls !== false && w.show_controls !== 0 && w.show_controls !== '0');
        const qItems = (this.hmiQueueData && Array.isArray(this.hmiQueueData.items)) ? this.hmiQueueData.items : [];
        const rows = qItems.length ? qItems : this.hmiQueueDisplayRows();
        const jobCode = (this.hmiQueueData && this.hmiQueueData.job_code) ? this.hmiQueueData.job_code : (qItems.length ? 'BATCH' : 'DEMO');

        ctx.fillStyle = '#090d14';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = borderCol;
        ctx.lineWidth = 2;
        ctx.strokeRect(wx, wy, ww, wh);

        // Header bar
        ctx.fillStyle = '#111824';
        ctx.fillRect(wx + 4, wy + 4, ww - 8, 26);
        ctx.fillStyle = '#3fb950';
        ctx.beginPath(); ctx.arc(wx + 14, wy + 17, 4, 0, Math.PI * 2); ctx.fill();
        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, wLabel, wx + 24, wy + 17, ww * 0.56, titleFs, 'sans-serif', 'left');
        ctx.fillStyle = '#d29922';
        drawFitText(ctx, jobCode, wx + ww - 10, wy + 17, ww * 0.34, 11, 'monospace', 'right');

        // Column header strip
        const colY = wy + 34;
        ctx.fillStyle = '#131b26';
        ctx.fillRect(wx + 4, colY, ww - 8, 22);
        ctx.fillStyle = '#8b949e';
        drawFitText(ctx, '#', wx + 14, colY + 11, 24, 10, 'monospace', 'left');
        drawFitText(ctx, 'PART', wx + 40, colY + 11, ww * 0.38, 10, 'monospace', 'left');
        drawFitText(ctx, 'TARGET', wx + ww * 0.58, colY + 11, ww * 0.16, 10, 'monospace', 'right');
        drawFitText(ctx, 'QTY', wx + ww * 0.73, colY + 11, ww * 0.12, 10, 'monospace', 'center');
        drawFitText(ctx, 'STATUS', wx + ww - 10, colY + 11, ww * 0.16, 10, 'monospace', 'right');

        const footerH = showCtrl ? 36 : 4;
        const bodyTop = colY + 23;
        const maxRows = Math.max(1, Math.floor((wh - (bodyTop - wy) - footerH) / 26));
        rows.slice(0, maxRows).forEach((qr, ri) => {
          const ry2 = bodyTop + ri * 26;
          const st = String(qr.status || 'PENDING').toUpperCase();
          if (st === 'ACTIVE') {
            ctx.fillStyle = 'rgba(56,189,248,0.22)';
            ctx.fillRect(wx + 4, ry2, ww - 8, 25);
            ctx.fillStyle = '#38bdf8';
            ctx.fillRect(wx + 4, ry2, 4, 25);
          } else if (st === 'DONE') {
            ctx.fillStyle = 'rgba(63,185,80,0.08)';
            ctx.fillRect(wx + 4, ry2, ww - 8, 25);
          } else if (ri % 2 === 1) {
            ctx.fillStyle = 'rgba(255,255,255,0.02)';
            ctx.fillRect(wx + 4, ry2, ww - 8, 25);
          }
          ctx.fillStyle = st === 'DONE' ? '#6e7681' : (st === 'ACTIVE' ? '#ffffff' : '#e6edf3');
          drawFitText(ctx, String(qr.seq_order || (ri + 1)), wx + 14, ry2 + 12.5, 22, 11, 'monospace', 'left');
          drawFitText(ctx, String(qr.part_name || ''), wx + 40, ry2 + 12.5, ww * 0.36, 11, 'sans-serif', 'left');
          if (st === 'DONE') {
            ctx.strokeStyle = '#6e7681';
            ctx.lineWidth = 1;
            ctx.beginPath();
            ctx.moveTo(wx + 40, ry2 + 12.5);
            ctx.lineTo(wx + 40 + Math.min(ww * 0.32, String(qr.part_name || '').length * 6.5), ry2 + 12.5);
            ctx.stroke();
          }
          const tStr = `${Number(qr.target_pos || 0).toFixed(4).replace(/\.?0+$/, '')}${w.unit ? ' ' + w.unit : ''}`;
          ctx.fillStyle = st === 'DONE' ? '#6e7681' : '#79c0ff';
          drawFitText(ctx, tStr, wx + ww * 0.58, ry2 + 12.5, ww * 0.16, 11, 'monospace', 'right');
          ctx.fillStyle = st === 'ACTIVE' ? '#f0b429' : '#8b949e';
          drawFitText(ctx, `${qr.qty_done || 0}/${qr.qty_req || 1}`, wx + ww * 0.73, ry2 + 12.5, ww * 0.12, 11, 'monospace', 'center');
          ctx.fillStyle = st === 'ACTIVE' ? '#38bdf8' : (st === 'DONE' ? '#3fb950' : '#8b949e');
          drawFitText(ctx, st, wx + ww - 10, ry2 + 12.5, ww * 0.16, 10, 'monospace', 'right');
        });

        if (showCtrl) {
          const fy = wy + wh - 32;
          ctx.fillStyle = '#0d131d';
          ctx.fillRect(wx + 6, fy, Math.max(70, ww - 222), 26);
          ctx.strokeStyle = '#243247';
          ctx.lineWidth = 1;
          ctx.strokeRect(wx + 6, fy, Math.max(70, ww - 222), 26);
          const actPos = Number(this.hmiQueueData?.target_pos || 0).toFixed(4).replace(/\.?0+$/, '');
          ctx.fillStyle = '#79c0ff';
          drawFitText(ctx, `TARGET: ${actPos}${w.unit ? ' ' + w.unit : ''}`, wx + 14, fy + 13, Math.max(60, ww - 236), 11, 'monospace', 'left');

          // COMPLETE CUT button
          ctx.fillStyle = '#238636';
          ctx.fillRect(wx + ww - 208, fy, 124, 26);
          ctx.strokeStyle = '#3fb950';
          ctx.strokeRect(wx + ww - 208, fy, 124, 26);
          ctx.fillStyle = '#ffffff';
          drawFitText(ctx, '✓ COMPLETE CUT', wx + ww - 146, fy + 13, 116, 11, 'sans-serif', 'center');

          // NEXT button
          ctx.fillStyle = '#1b2432';
          ctx.fillRect(wx + ww - 78, fy, 72, 26);
          ctx.strokeStyle = '#3b4b66';
          ctx.strokeRect(wx + ww - 78, fy, 72, 26);
          ctx.fillStyle = '#79c0ff';
          drawFitText(ctx, 'NEXT ▶', wx + ww - 42, fy + 13, 64, 11, 'sans-serif', 'center');
        }
      } else {
        ctx.fillStyle = '#161b22';
        ctx.fillRect(wx, wy, ww, wh);
        ctx.strokeStyle = col;
        ctx.lineWidth = 1.5;
        ctx.strokeRect(wx, wy, ww, wh);

        ctx.fillStyle = '#e6edf3';
        drawFitText(ctx, w.label, wx + ww / 2, wy + wh / 2, ww - 16, titleFs, 'sans-serif', 'center');
      }
    });
  },

  hmiModalOpen: false,
  selHmiWidgetId: 'dial_speed',
  hmiDragCtx: null,
  hmiHandles: ['nw', 'n', 'ne', 'e', 'se', 's', 'sw', 'w'],
  hmiPaletteCat: 'ALL',
  _draggedHmiPaletteItem: null,

  hmiPalette: [
    // Gauges & Indicators (GAUGES)
    { type: 'custom_tank_bar', cat: 'GAUGES', group: 'CUSTOM', title: 'Tank / Level Bar', sub: 'vertical level bar', w: 170, h: 260, color: '#79c0ff' },
    { type: 'custom_speed_dial', cat: 'GAUGES', group: 'CUSTOM', title: 'Radial Dial Gauge', sub: 'multi-zone radial gauge', w: 240, h: 240, color: '#58a6ff' },
    { type: 'custom_readout', cat: 'GAUGES', group: 'CUSTOM', title: 'Digital Readout Card', sub: 'telemetry display', w: 220, h: 90, color: '#3fb950' },
    { type: 'custom_led', cat: 'GAUGES', group: 'CUSTOM', title: 'Pilot Light / LED', sub: 'industrial lamp', w: 220, h: 64, color: '#3fb950' },
    { type: 'gui_progress_bar', cat: 'GAUGES', group: 'RAYGUI', title: 'Horizontal Bar', sub: 'gui_progress_bar', w: 240, h: 48, color: '#3fb950' },
    // Operator Controls (CONTROLS)
    { type: 'job_table', cat: 'CONTROLS', group: 'CUSTOM', title: 'Job / Cut-List Table', sub: 'job_table • /api/queue', w: 480, h: 280, color: '#38bdf8' },
    { type: 'gui_spinner', cat: 'CONTROLS', group: 'RAYGUI', title: 'Setpoint Spinner (-/+)', sub: 'gui_spinner', w: 220, h: 56, color: '#79c0ff' },
    { type: 'custom_hoa_switch', cat: 'CONTROLS', group: 'CUSTOM', title: 'H-O-A Mode Selector', sub: 'HAND / OFF / AUTO', w: 240, h: 90, color: '#58a6ff' },
    { type: 'gui_toggle', cat: 'CONTROLS', group: 'RAYGUI', title: 'Latch / Toggle Switch', sub: 'gui_toggle', w: 200, h: 52, color: '#3fb950' },
    { type: 'gui_latch_btn', cat: 'CONTROLS', group: 'RAYGUI', title: 'Maintained Pushbutton', sub: 'gui_latch_btn', w: 180, h: 110, color: '#10b981' },
    { type: 'gui_slider_bar', cat: 'CONTROLS', group: 'RAYGUI', title: 'Analog Slider', sub: 'gui_slider_bar', w: 240, h: 58, color: '#79c0ff' },
    { type: 'custom_commit_btn', cat: 'CONTROLS', group: 'CUSTOM', title: '2-Step Armed Button', sub: 'armed confirm button', w: 220, h: 60, color: '#d29922' },
    { type: 'gui_button', cat: 'CONTROLS', group: 'RAYGUI', title: 'Momentary Pushbutton', sub: 'gui_button', w: 180, h: 52, color: '#58a6ff' },
    { type: 'gui_check_box', cat: 'CONTROLS', group: 'RAYGUI', title: 'Checkbox', sub: 'gui_check_box', w: 180, h: 44, color: '#58a6ff' },
    { type: 'gui_dropdown_box', cat: 'CONTROLS', group: 'RAYGUI', title: 'Mode Selector', sub: 'gui_dropdown_box', w: 200, h: 48, color: '#58a6ff' },
    // Trends & Diagnostics (TRENDS)
    { type: 'custom_sparkline', cat: 'TRENDS', group: 'CUSTOM', title: 'Live Trend Chart', sub: '60-sample scope', w: 260, h: 120, color: '#d2a8ff' },
    { type: 'custom_alarm_banner', cat: 'TRENDS', group: 'CUSTOM', title: 'Fault / Alarm Banner', sub: 'status & fault annunciator', w: 460, h: 64, color: '#ff7b72' },
    // Layout & Chrome (LAYOUT)
    { type: 'gui_group_box', cat: 'LAYOUT', group: 'RAYGUI', title: 'Section Frame', sub: 'gui_group_box', w: 320, h: 200, color: '#3b4b66' },
    { type: 'gui_label', cat: 'LAYOUT', group: 'RAYGUI', title: 'Static Text Label', sub: 'gui_label', w: 220, h: 36, color: '#e6edf3' }
  ],

  hmiPaletteSvg(type, c = '#58a6ff') {
    const map = {
      gui_button: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="3" width="60" height="22" rx="4" fill="#1f2937" stroke="${c}" stroke-width="1.8"/><line x1="16" y1="7" x2="48" y2="7" stroke="${c}" stroke-width="2"/><text x="32" y="18" text-anchor="middle" fill="#e6edf3" font-size="7" font-weight="bold">PUSH</text></svg>`,
      gui_latch_btn: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="2" width="60" height="24" rx="4" fill="#0d1117" stroke="${c}" stroke-width="1.5"/><rect x="5" y="9" width="54" height="14" rx="3" fill="${c}" stroke="#ffffff88" stroke-width="1"/><text x="32" y="7" text-anchor="middle" fill="#8b949e" font-size="5" font-weight="bold">LATCH BTN</text><text x="32" y="18.5" text-anchor="middle" fill="#04130d" font-size="7.5" font-weight="bold">ON / OFF</text></svg>`,
      gui_toggle: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="4" width="60" height="20" rx="10" fill="#0d1117" stroke="${c}" stroke-width="1.5"/><circle cx="48" cy="14" r="7" fill="${c}"/><text x="22" y="17" text-anchor="middle" fill="${c}" font-size="7" font-weight="bold">ON</text></svg>`,
      gui_toggle_slider: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="4" width="60" height="20" rx="4" fill="#0d1117" stroke="${c}" stroke-width="1.5"/><rect x="32" y="6" width="28" height="16" rx="3" fill="${c}"/><text x="17" y="16" text-anchor="middle" fill="#8b949e" font-size="6.5">POS 1</text><text x="46" y="16" text-anchor="middle" fill="#0d1117" font-size="6.5" font-weight="bold">POS 2</text></svg>`,
      gui_slider_bar: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="4" y="12" width="56" height="5" rx="2.5" fill="#21262d"/><rect x="4" y="12" width="36" height="5" rx="2.5" fill="${c}"/><circle cx="40" cy="14.5" r="6" fill="#fff" stroke="${c}" stroke-width="2"/></svg>`,
      gui_progress_bar: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="3" y="6" width="58" height="16" rx="3" fill="#0d1117" stroke="#30363d"/><rect x="5" y="8" width="40" height="12" rx="2" fill="${c}" fill-opacity="0.7"/><text x="32" y="17" text-anchor="middle" fill="#fff" font-size="7" font-weight="bold">68%</text></svg>`,
      gui_spinner: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="4" width="60" height="20" rx="4" fill="#0d1117" stroke="${c}" stroke-width="1.5"/><text x="11" y="17" fill="${c}" font-size="10" font-weight="bold">-</text><text x="32" y="17" text-anchor="middle" fill="#e6edf3" font-size="7.5" font-weight="bold">120</text><text x="51" y="17" fill="${c}" font-size="10" font-weight="bold">+</text></svg>`,
      gui_check_box: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="6" y="6" width="16" height="16" rx="3" fill="#0d1117" stroke="${c}" stroke-width="1.8"/><polyline points="9,14 13,18 19,10" fill="none" stroke="${c}" stroke-width="2"/><text x="28" y="17" fill="#e6edf3" font-size="7" font-weight="bold">ENABLE</text></svg>`,
      gui_dropdown_box: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="4" width="60" height="20" rx="4" fill="#0d1117" stroke="${c}" stroke-width="1.5"/><text x="10" y="17" fill="#e6edf3" font-size="7" font-weight="bold">SELECT</text><polygon points="49,11 57,11 53,17" fill="${c}"/></svg>`,
      gui_group_box: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="3" y="6" width="58" height="19" rx="3" fill="none" stroke="${c}" stroke-width="1.5" stroke-dasharray="3 2"/><text x="8" y="8" fill="${c}" font-size="6.5" font-weight="bold">GROUP</text></svg>`,
      gui_label: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="4" y="8" width="4" height="12" rx="1" fill="${c}"/><line x1="4" y1="22" x2="60" y2="22" stroke="${c}" stroke-width="1.5"/><text x="12" y="17" fill="#e6edf3" font-size="7.5" font-weight="bold">HEADER</text></svg>`,
      custom_speed_dial: `<svg viewBox="0 0 64 28" class="w-16 h-7"><path d="M 18 24 A 14 14 0 1 1 46 24" fill="none" stroke="#30363d" stroke-width="3.5"/><path d="M 18 24 A 14 14 0 0 1 38 11" fill="none" stroke="${c}" stroke-width="3.5"/><line x1="32" y1="22" x2="40" y2="12" stroke="#ff7b72" stroke-width="2"/><circle cx="32" cy="22" r="2.5" fill="#fff"/></svg>`,
      custom_readout: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="3" width="60" height="22" rx="3" fill="#0d1117" stroke="#30363d"/><line x1="3" y1="3" x2="3" y2="25" stroke="${c}" stroke-width="3"/><text x="12" y="19" fill="${c}" font-size="11" font-weight="bold">48.5 V</text></svg>`,
      custom_led: `<svg viewBox="0 0 64 28" class="w-16 h-7"><circle cx="16" cy="14" r="7" fill="${c}"/><circle cx="16" cy="14" r="10" fill="none" stroke="${c}" stroke-opacity="0.5" stroke-width="2"/><text x="30" y="17" fill="#e6edf3" font-size="7.5" font-weight="bold">OK</text></svg>`,
      custom_tank_bar: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="20" y="2" width="24" height="24" rx="3" fill="#0d1117" stroke="#30363d" stroke-width="1.5"/><rect x="22" y="11" width="20" height="13" fill="${c}" fill-opacity="0.65"/><line x1="22" y1="11" x2="42" y2="11" stroke="#fff" stroke-width="1.5"/></svg>`,
      custom_hoa_switch: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="5" width="18" height="18" rx="2" fill="#d29922" fill-opacity="0.3"/><rect x="23" y="5" width="18" height="18" rx="2" fill="#21262d"/><rect x="44" y="5" width="18" height="18" rx="2" fill="#3fb950"/><text x="11" y="17" text-anchor="middle" fill="#d29922" font-size="7" font-weight="bold">H</text><text x="32" y="17" text-anchor="middle" fill="#8b949e" font-size="7">O</text><text x="53" y="17" text-anchor="middle" fill="#0d1117" font-size="7" font-weight="bold">A</text></svg>`,
      custom_sparkline: `<svg viewBox="0 0 64 28" class="w-16 h-7"><polyline fill="none" stroke="${c}" stroke-width="2" points="2,22 14,16 26,19 38,8 50,12 62,5"/></svg>`,
      custom_alarm_banner: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="4" width="60" height="20" rx="3" fill="#2d0f13" stroke="${c}" stroke-width="1.5"/><text x="32" y="17" text-anchor="middle" fill="${c}" font-size="7" font-weight="bold">▲ ALARM</text></svg>`,
      custom_commit_btn: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="3" width="60" height="22" rx="4" fill="#d29922" fill-opacity="0.18" stroke="${c}" stroke-width="1.5" stroke-dasharray="4 2"/><text x="32" y="17" text-anchor="middle" fill="${c}" font-size="7" font-weight="bold">ARM / FIRE</text></svg>`,
      job_table: `<svg viewBox="0 0 64 28" class="w-16 h-7"><rect x="2" y="2" width="60" height="24" rx="3" fill="#090d14" stroke="${c}" stroke-width="1.5"/><rect x="3" y="3" width="58" height="6" fill="#162235"/><rect x="3" y="9.5" width="58" height="6" fill="${c}" fill-opacity="0.28"/><line x1="14" y1="3" x2="14" y2="25" stroke="#30363d" stroke-width="1"/><line x1="40" y1="3" x2="40" y2="25" stroke="#30363d" stroke-width="1"/><text x="27" y="14" text-anchor="middle" fill="#fff" font-size="5.5" font-weight="bold">CUT 1</text><rect x="42" y="17" width="17" height="6.5" rx="1.5" fill="#238636"/><text x="50.5" y="21.8" text-anchor="middle" fill="#fff" font-size="4.8" font-weight="bold">DONE</text></svg>`
    };
    return map[type] || map.gui_button;
  },

  focusHmiInspector() {
    this.rightDrawerOpen = true;
    this.showRightSidebar = true;
  },

  gvlList() {
    return Array.isArray(this.state?.globals) ? this.state.globals : [];
  },

  hmiHasWarn(w) {
    if (!w || w.warn_val === undefined || w.warn_val === '' || w.warn_val === null) return false;
    const min = (w.min_val !== undefined && w.min_val !== '') ? Number(w.min_val) : 0;
    const max = (w.max_val !== undefined && w.max_val !== '') ? Number(w.max_val) : 100;
    const warn = Number(w.warn_val);
    return !isNaN(warn) && warn > min && warn < max;
  },

  hmiWarnPct(w) {
    if (!this.hmiHasWarn(w)) return 0.8;
    const min = (w.min_val !== undefined && w.min_val !== '') ? Number(w.min_val) : 0;
    const max = (w.max_val !== undefined && w.max_val !== '') ? Number(w.max_val) : 100;
    const warn = Number(w.warn_val);
    return Math.max(0.02, Math.min(0.98, (warn - min) / Math.max(max - min, 1e-6)));
  },

  hmiIsWarn(w) {
    if (!this.hmiHasWarn(w)) return false;
    const num = Number(this.hmiLiveVal(w));
    return !isNaN(num) && num >= Number(w.warn_val);
  },

  hmiIsLedOn(w) {
    if (!w) return true;
    const gname = this.hmiReadGlobal(w);
    if (!gname) return true;
    const g = this.hmiFindGlobal(gname);
    if (!g || g.live_value === undefined) return true;
    const raw = g.live_value;
    if (typeof raw === 'boolean') return raw;
    const s = String(raw).trim().toLowerCase();
    if (s === 'false' || s === '0' || s === '' || s === 'off' || s === 'none') return false;
    const n = Number(raw);
    return isNaN(n) ? true : n > 0;
  },

  hmiAlarmState(w) {
    if (!w) return { active: false, tone: 'ok', badge: 'NOMINAL', text: 'SYSTEM NOMINAL' };
    const gname = this.hmiReadGlobal(w);
    const cleanBind = String(gname || '').replace(/^[gG]\./, '').trim();
    let axName = String(w.axis_name || '').trim().toUpperCase();
    if (!axName && cleanBind.toUpperCase().startsWith('AXIS.')) {
      const rest = cleanBind.slice(5);
      const dot = rest.indexOf('.');
      if (dot > 0) axName = rest.slice(0, dot).toUpperCase();
    }

    if (axName) {
      const readTag = (tag, defVal = 0) => {
        const g = this.hmiFindGlobal(tag);
        return (g && g.live_value !== undefined && g.live_value !== null) ? g.live_value : defVal;
      };
      const boolTag = (tag, defVal = false) => {
        const v = readTag(tag, defVal);
        if (typeof v === 'boolean') return v;
        const s = String(v).trim().toLowerCase();
        return s === 'true' || s === '1';
      };
      const pfx = `AXIS.${axName}.`;
      const motIdx = (w.motion_axis_idx !== undefined && w.motion_axis_idx !== '') ? Number(w.motion_axis_idx) : 0;
      const busUp = motIdx < 0 ? false : boolTag('MOTION.ECAT.BusUp', true);
      const isEn = boolTag(pfx + 'IsEnabled');
      const isFlt = boolTag(pfx + 'IsFaulted');
      const fltCode = Number(readTag(pfx + 'FaultCode', 0) || 0);
      const swVal = motIdx >= 0 ? Number(readTag(`MOTION.AXIS${motIdx}.Statusword`, 0) || 0) : 0;
      const isHomed = boolTag(pfx + 'IsHomed');
      const reqHome = Boolean(w.require_homing);
      const actPos = Number(readTag(pfx + 'ActualPos', 0) || 0);
      const sMin = Number(w.soft_min ?? w.min_val ?? 0);
      const sMax = Number(w.soft_max ?? w.max_val ?? 96);
      const atTgt = boolTag(pfx + 'AtTarget');
      const isBusy = boolTag(pfx + 'IsBusy');
      const limNeg = boolTag(pfx + 'LimNeg');
      const limPos = boolTag(pfx + 'LimPos');
      const estop = boolTag(pfx + 'EStop');
      const uCode = fltCode & 0xFFFF;

      if (estop || fltCode === -2) {
        return { active: true, tone: 'fault', badge: 'E-STOP', text: 'E-STOP ACTIVE — Release E-Stop & press Fault Reset' };
      }
      if (isFlt || fltCode !== 0) {
        if (uCode === 0xFF01) {
          return { active: true, tone: 'fault', badge: '0xFF01', text: 'BUS LOSS / DISARMED — Check cable & press Fault Reset' };
        }
        const hex = '0x' + uCode.toString(16).toUpperCase().padStart(4, '0');
        const sw16 = swVal & 0xFFFF;
        const swSt = ((sw16 & 0x004F) === 0x000F) ? 'CiA 402 Fault Reaction Active' : (((sw16 & 0x004F) === 0x0008) ? 'CiA 402 Fault Latched' : 'CiA 402 Drive Fault');
        return { active: true, tone: 'fault', badge: hex, text: `0x603F=${hex} (${swSt}) — Clear fault & press Fault Reset` };
      }
      if (motIdx < 0) {
        return { active: false, tone: 'warn', badge: 'UNWIRED', text: 'UNWIRED — Connect Drive IN on Patchbay to enable motion' };
      }
      if (limNeg) {
        return { active: false, tone: 'warn', badge: 'HW LIMIT −', text: 'HARDWARE LIMIT MIN — Negative switch active; jog + away' };
      }
      if (limPos) {
        return { active: false, tone: 'warn', badge: 'HW LIMIT +', text: 'HARDWARE LIMIT MAX — Positive switch active; jog − away' };
      }
      if (reqHome && !isHomed) {
        return { active: false, tone: 'warn', badge: 'UNHOMED', text: 'UNHOMED — Home required before move' };
      }
      if ((sMax - sMin) > 1e-6 && (!reqHome || isHomed) && isEn && actPos <= sMin + 1e-6) {
        return { active: false, tone: 'warn', badge: 'SOFT MIN', text: `SOFT LIMIT MIN — At lower travel bound (${sMin})` };
      }
      if ((sMax - sMin) > 1e-6 && (!reqHome || isHomed) && isEn && actPos >= sMax - 1e-6) {
        return { active: false, tone: 'warn', badge: 'SOFT MAX', text: `SOFT LIMIT MAX — At upper travel bound (${sMax})` };
      }
      if (isEn) {
        const detail = atTgt ? 'At target position' : (isBusy ? 'Motion active' : 'Holding torque active');
        return { active: false, tone: 'ok', badge: 'READY / ARMED', text: `READY / ARMED — ${detail}` };
      }
      if (!busUp) {
        return { active: false, tone: 'warn', badge: 'STANDBY', text: 'BUS STANDBY — Waiting for EtherCAT OP before arming' };
      }
      return { active: false, tone: 'idle', badge: 'SAFE', text: 'SAFE / DISARMED — Toggle Torque ARMED to enable' };
    }

    const customMsg = String(w.sub_label_text || '').trim();
    if (gname) {
      const g = this.hmiFindGlobal(gname);
      if (g && g.live_value !== undefined) {
        const raw = g.live_value;
        const s = String(raw ?? '').trim();
        const sl = s.toLowerCase();
        const isClear = (raw === false || raw === 0 || sl === '0' || sl === 'false' || sl === '' || sl === 'none' || sl === 'ok' || sl === 'nominal');
        if (!isClear) {
          return {
            active: true,
            tone: 'fault',
            badge: 'FAULT ACTIVE',
            text: customMsg || (isNaN(Number(s)) ? s : `${w.label || gname}: ${s}${w.unit ? ' ' + w.unit : ''}`)
          };
        }
        return { active: false, tone: 'ok', badge: 'NOMINAL', text: 'SYSTEM NOMINAL' };
      }
    }
    if (customMsg) {
      return { active: true, tone: 'fault', badge: 'FAULT ACTIVE', text: customMsg };
    }
    return { active: false, tone: 'ok', badge: 'NOMINAL', text: 'SYSTEM NOMINAL — NO ACTIVE FAULTS' };
  },

  cleanHmiTabTitle(t, idx = 0) {
    if (t && typeof t === 'object') {
      t = t.title || t.name || t.label || `SCREEN ${idx + 1}`;
    }
    let s = String(t ?? '').trim();
    if (!s || s.includes('[object Object]')) return `SCREEN ${idx + 1}`;
    s = s.replace(/^\s*\d+\s*:\s*/, '').trim();
    return s || `SCREEN ${idx + 1}`;
  },

  hmiCfg() {
    if (!this.state.hmi || !Array.isArray(this.state.hmi.tabs)) {
      this.state.hmi = {
        title: 'MECH STUDIO // LOCAL HMI',
        base_w: 800, base_h: 480,
        auto_scale: 1, snap_grid: 1,
        tabs: ['MAIN OPS', 'I/O & RELAYS', 'DEVICE DIAG'],
        widgets: [],
        custom_code: '', full_code: '',
        task_name: 'NONE', running: false, status_badge: 'STOPPED',
        bg_color: '#0d1117', bg_style: 'blueprint', grid_opacity: 0.45,
        orientation: 'NORMAL', target_monitor: 0, auto_start: 1, was_running: 1
      };
    }
    const h = this.state.hmi;
    if (!Array.isArray(h.widgets)) h.widgets = [];
    if (Array.isArray(h.tabs)) {
      h.tabs = h.tabs.map((t, idx) => {
        if (t && typeof t === 'object') {
          if (Array.isArray(t.widgets)) {
            t.widgets.forEach(w => {
              if (w && typeof w === 'object') {
                w.tab_index = idx;
                if (!w.label || String(w.label).includes('[object Object]')) w.label = w.title || w.id || 'WIDGET';
                w.title = w.label;
                if (w.watch_global === undefined && w.bind_global) w.watch_global = w.bind_global;
                h.widgets.push(w);
              }
            });
          }
          return this.cleanHmiTabTitle(t, idx);
        }
        return this.cleanHmiTabTitle(t, idx);
      });
    }
    h.widgets.forEach((w, idx) => {
      if (!w || typeof w !== 'object') return;
      if (!w.id) w.id = `w_${idx + 1}`;
      if (Number(w.y || 0) < 66) w.y = 66;
      if (!w.label || typeof w.label === 'object' || String(w.label).includes('[object Object]')) {
        w.label = (typeof w.title === 'string' && w.title) ? w.title : w.id;
      }
      w.title = w.label;
      if (typeof w.watch_global === 'object') w.watch_global = '';
      if (w.watch_global === undefined && typeof w.bind_global === 'string') w.watch_global = w.bind_global;
      if (typeof w.write_global === 'object') w.write_global = '';
      if (!w.on_target_block && w.on_block) w.on_target_block = w.on_block;
      if (!w.on_block && w.on_target_block) w.on_block = w.on_target_block;
      if (!w.off_target_block && w.off_block) w.off_target_block = w.off_block;
      if (!w.off_block && w.off_target_block) w.off_block = w.off_target_block;
      if (w.on_value === undefined && w.on_val !== undefined) w.on_value = String(w.on_val);
      if (w.off_value === undefined && w.off_val !== undefined) w.off_value = String(w.off_val);
      if (!w.on_label) w.on_label = 'ON';
      if (!w.off_label) w.off_label = 'OFF';
      if (w.type === 'gui_latch_btn') {
        if (!w.on_color) w.on_color = '#10b981';
        if (!w.off_color) w.off_color = '#1e293b';
      }
      if (w.type === 'job_table' || w.type === 'custom_job_table' || w.type === 'table') {
        if (w.show_controls === undefined) w.show_controls = true;
        if (w.barcode_scan === undefined) w.barcode_scan = true;
      }
    });
    if (!h.bg_color) h.bg_color = '#0d1117';
    if (!h.bg_style) h.bg_style = 'blueprint';
    if (h.bg_image === undefined) h.bg_image = '';
    if (h.bg_opacity === undefined) h.bg_opacity = 100;
    if (h.grid_opacity === undefined) h.grid_opacity = 0.45;
    if (!h.orientation) {
      if (Number(h.rotation) === 90) h.orientation = 'INVERTED';
      else if (Number(h.rotation) === 180) h.orientation = 'LEFT';
      else if (Number(h.rotation) === 270) h.orientation = 'RIGHT';
      else h.orientation = 'NORMAL';
    }
    h.rotation = this.hmiOrientationToDeg(h.orientation);
    const isVert = this.isHmiVerticalOrientation(h.orientation);
    const curW = Number(h.base_w || 1024), curH = Number(h.base_h || 600);
    if (isVert && curW > curH) {
      h.base_w = curH;
      h.base_h = curW;
    } else if (!isVert && curW < curH) {
      h.base_w = curH;
      h.base_h = curW;
    }
    if (h.target_monitor === undefined) h.target_monitor = 0;
    if (h.auto_start === undefined) h.auto_start = 1;
    if (this.hmiForm !== h) this.hmiForm = h;
    return h;
  },

  isHmiVerticalOrientation(ori) {
    const s = String(ori || '').trim().toUpperCase();
    return s === 'LEFT' || s === 'RIGHT' || s === '180' || s === '270' || s === 'PORTRAIT' || s === 'PORTRAIT_INVERTED';
  },

  hmiOrientationToDeg(ori) {
    const s = String(ori || '').trim().toUpperCase();
    if (s === 'INVERTED' || s === '90' || s === 'UPSIDE_DOWN') return 90;
    if (s === 'LEFT' || s === '180' || s === 'PORTRAIT') return 180;
    if (s === 'RIGHT' || s === '270' || s === 'PORTRAIT_INVERTED') return 270;
    return 0;
  },

  async saveHmiScreenConfig() {
    this._hmiLoaded = true;
    await this.saveHmi({ allow_empty: true });
  },

  async onHmiOrientationChange(val) {
    const cfg = this.hmiCfg();
    const deg = this.hmiOrientationToDeg(val);
    cfg.orientation = deg === 90 ? 'INVERTED' : (deg === 180 ? 'LEFT' : (deg === 270 ? 'RIGHT' : 'NORMAL'));
    cfg.rotation = deg;
    const wantVert = this.isHmiVerticalOrientation(cfg.orientation);
    const bw = Number(cfg.base_w || 1024), bh = Number(cfg.base_h || 600);
    if ((wantVert && bw > bh) || (!wantVert && bw < bh)) {
      cfg.base_w = bh;
      cfg.base_h = bw;
    }
    this.fitHmiZoom();
    this.drawHmiRulers();
    this.syncHmiToCode();
    await this.saveHmiScreenConfig();
    if (this.hmiPreviewOpen) {
      this.drawHmiPreviewCanvas();
    }
  },

  hmiMonitorList() {
    const mons = this.state.hmi_monitors || this.state.hmi_telemetry?.hmi_monitors || this.hmiCfg().hmi_monitors;
    if (Array.isArray(mons) && mons.length > 0) return mons;
    return [{ index: 0, name: 'Primary :0', res: 'Auto', x: 0, y: 0 }];
  },

  onHmiWheelZoom(e) {
    const wrap = document.getElementById('hmi-viewport-wrap');
    const oldZ = this.hmiZoom || 1.0;
    const step = e.deltaY < 0 ? 0.12 : -0.12;
    const newZ = Math.round(Math.max(0.25, Math.min(2.0, oldZ + step)) * 100) / 100;
    if (wrap && newZ !== oldZ) {
      const r = wrap.getBoundingClientRect();
      const mx = e.clientX - (r.left + r.width / 2);
      const my = e.clientY - (r.top + r.height / 2);
      const ratio = newZ / oldZ;
      this.hmiPanX = Math.round(mx - (mx - this.hmiPanX) * ratio);
      this.hmiPanY = Math.round(my - (my - this.hmiPanY) * ratio);
    }
    this.hmiZoom = newZ;
    this.drawHmiRulers();
  },

  fitHmiZoom() {
    const wrap = document.getElementById('hmi-viewport-wrap');
    if (!wrap) { this.hmiZoom = 1.0; return; }
    const bw = this.hmiCfg().base_w || 1024, bh = this.hmiCfg().base_h || 600;
    this.hmiPanX = 0;
    this.hmiPanY = 0;
    this.hmiZoom = Math.round(Math.max(0.25, Math.min(1.5, Math.min((wrap.clientWidth - 48) / bw, (wrap.clientHeight - 48) / bh))) * 100) / 100;
    setTimeout(() => this.drawHmiRulers(), 30);
  },

  setHmiResolution(val) {
    let [w, h] = (val || '1024x600').split('x').map(Number);
    const cfg = this.hmiCfg();
    if (this.isHmiVerticalOrientation(cfg.orientation) && w > h) {
      [w, h] = [h, w];
    } else if (!this.isHmiVerticalOrientation(cfg.orientation) && w < h) {
      [w, h] = [h, w];
    }
    const oldW = Number(cfg.base_w || 1024), oldH = Number(cfg.base_h || 600);
    if (w && h && (w !== oldW || h !== oldH)) {
      this.pushHmiUndo();
      const rx = w / oldW, ry = h / oldH;
      (cfg.widgets || []).forEach(wg => {
        wg.x = Math.round(wg.x * rx);
        wg.y = Math.max(44, Math.round(wg.y * ry));
        wg.w = Math.max(40, Math.round(wg.w * rx));
        wg.h = Math.max(28, Math.round(wg.h * ry));
      });
      cfg.base_w = w; cfg.base_h = h;
      this.fitHmiZoom();
      this.syncHmiCodeFromLayout();
      this.saveHmiScreenConfig();
    }
  },

  onHmiCanvasKey(e) {
    if (this.activeTab !== 'hmi') return;

    // Ctrl+S / Cmd+S: Save HMI layout immediately from anywhere inside HMI Builder
    if ((e.ctrlKey || e.metaKey) && (e.key === 's' || e.key === 'S')) {
      e.preventDefault();
      if (typeof this.canEdit !== 'function' || this.canEdit()) {
        this.saveHmi({ toast: true });
      }
      return;
    }

    if (this.hmiSubView !== 'canvas' || this.hmiModalOpen || this.hmiPreviewOpen || this.hmiCutListModalOpen) return;
    const tag = (e.target && e.target.tagName) || '';
    if (['INPUT', 'TEXTAREA', 'SELECT'].includes(tag) || (e.target && e.target.isContentEditable)) return;

    // Ctrl+Z: Undo, Ctrl+Y or Ctrl+Shift+Z: Redo (works even when no widget is selected)
    if ((e.ctrlKey || e.metaKey) && (e.key === 'z' || e.key === 'Z')) {
      e.preventDefault();
      if (e.shiftKey) this.hmiRedo();
      else this.hmiUndo();
      return;
    }
    if ((e.ctrlKey || e.metaKey) && (e.key === 'y' || e.key === 'Y')) {
      e.preventDefault();
      this.hmiRedo();
      return;
    }

    const sel = this.selHmiWidget();
    if (!sel) return;

    // Delete / Backspace: Delete selected widget
    if (e.key === 'Delete' || e.key === 'Backspace') {
      e.preventDefault();
      this.pushHmiUndo();
      this.deleteHmiWidget(sel.id);
      return;
    }

    // Ctrl+D / Cmd+D: Duplicate selected widget
    if ((e.ctrlKey || e.metaKey) && (e.key === 'd' || e.key === 'D')) {
      e.preventDefault();
      this.duplicateSelHmiWidget();
      return;
    }

    // Arrow keys: Nudge 1px (or grid size 10px if Shift held)
    if (['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'].includes(e.key)) {
      e.preventDefault();
      this.pushHmiUndo();
      const cfg = this.hmiCfg();
      const step = e.shiftKey ? (cfg.snap_grid ? 10 : 10) : 1;
      const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
      if (e.key === 'ArrowLeft') sel.x = Math.max(0, sel.x - step);
      if (e.key === 'ArrowRight') sel.x = Math.min(bw - sel.w, sel.x + step);
      if (e.key === 'ArrowUp') sel.y = Math.max(66, sel.y - step);
      if (e.key === 'ArrowDown') sel.y = Math.min(bh - sel.h, sel.y + step);
      this.syncHmiCodeFromLayout();
      this.drawHmiRulers();
      return;
    }
  },

  selHmiWidget() { return (this.hmiCfg().widgets || []).find(w => w.id === this.selHmiWidgetId) || null; },
  hmiTabWidgets() { return (this.hmiCfg().widgets || []).filter(w => Number(w.tab_index || 0) === Number(this.hmiActiveTab || 0)); },

  renameSelectedWidget(newId) {
    const w = this.selHmiWidget();
    if (!w) return;
    w.id = newId;
    this.selHmiWidgetId = newId;
    this.selectedWidgetId = newId;
    this.syncHmiCodeFromLayout();
  },

  syncHmiToCode() {
    this.syncHmiCodeFromLayout();
  },

  hmiActiveTabName() {
    const tabs = this.hmiCfg().tabs || [];
    const idx = Math.max(0, Math.min(tabs.length - 1, Number(this.hmiActiveTab || 0)));
    return this.cleanHmiTabTitle(tabs[idx], idx);
  },

  onActiveHmiTabNameInput(val) {
    const cfg = this.hmiCfg();
    if (!Array.isArray(cfg.tabs) || cfg.tabs.length === 0) return;
    const idx = Math.max(0, Math.min(cfg.tabs.length - 1, Number(this.hmiActiveTab || 0)));
    const cleaned = String(val ?? '').replace(/^\s*\d+\s*:\s*/, '');
    cfg.tabs[idx] = cleaned;
    this.syncHmiCodeFromLayout();
  },

  async commitActiveHmiTabRename(val, openPrompt = false) {
    const cfg = this.hmiCfg();
    if (!Array.isArray(cfg.tabs) || cfg.tabs.length === 0) return;
    const idx = Math.max(0, Math.min(cfg.tabs.length - 1, Number(this.hmiActiveTab || 0)));
    let nextName = String(val ?? cfg.tabs[idx] ?? '').trim();
    if (openPrompt) {
      const asked = prompt('Rename Active HMI Screen Tab:', this.cleanHmiTabTitle(cfg.tabs[idx], idx));
      if (asked === null) return;
      nextName = asked.trim();
    }
    const clean = this.cleanHmiTabTitle(nextName, idx);
    cfg.tabs[idx] = clean;
    this.syncHmiCodeFromLayout();
    await this.saveHmiScreenConfig();
    if (typeof this.showToast === 'function') {
      this.showToast(`Screen tab renamed to "${clean}"`, 'info');
    }
  },

  startInlineRenameHmiTab(idx) {
    if (typeof this.canEdit === 'function' && !this.canEdit()) return;
    const tabs = this.hmiCfg().tabs || [];
    if (idx < 0 || idx >= tabs.length) return;
    this.hmiActiveTab = idx;
    this.hmiEditingTabIdx = idx;
    this.hmiEditingTabText = this.cleanHmiTabTitle(tabs[idx], idx);
  },

  async finishInlineRenameHmiTab(idx) {
    if (this.hmiEditingTabIdx !== idx) return;
    const nextText = this.hmiEditingTabText;
    this.hmiEditingTabIdx = -1;
    const cfg = this.hmiCfg();
    if (!Array.isArray(cfg.tabs) || idx < 0 || idx >= cfg.tabs.length) return;
    const clean = this.cleanHmiTabTitle(nextText, idx);
    if (clean !== cfg.tabs[idx]) {
      cfg.tabs[idx] = clean;
      this.syncHmiCodeFromLayout();
      await this.saveHmiScreenConfig();
    }
  },

  cancelInlineRenameHmiTab() {
    this.hmiEditingTabIdx = -1;
    this.hmiEditingTabText = '';
  },

  async addHmiTab() {
    const tabs = this.hmiCfg().tabs, idx = tabs.length;
    const name = prompt('New HMI Screen Tab Title:', `SCREEN ${idx + 1}`);
    if (!name) return;
    const clean = this.cleanHmiTabTitle(name.toUpperCase(), idx);
    tabs.push(clean);
    this.hmiActiveTab = idx;
    this.syncHmiCodeFromLayout();
    await this.saveHmiScreenConfig();
  },

  async renameHmiTab(idx) {
    const cfg = this.hmiCfg();
    const cur = this.cleanHmiTabTitle(cfg.tabs[idx], idx);
    const next = prompt('Rename HMI Screen Tab:', cur);
    if (next && next.trim()) {
      cfg.tabs[idx] = this.cleanHmiTabTitle(next.trim(), idx);
      this.syncHmiCodeFromLayout();
      await this.saveHmiScreenConfig();
    }
  },

  deleteHmiTab(idx, skipConfirm = false) {
    const cfg = this.hmiCfg();
    if (!cfg || !Array.isArray(cfg.tabs) || cfg.tabs.length <= 1) return;
    const tabLabel = cfg.tabs[idx] || `Tab ${idx}`;
    const performDelete = async () => {
      this.pushHmiUndo();
      cfg.tabs.splice(idx, 1);
      cfg.widgets = (cfg.widgets || [])
        .filter(w => Number(w.tab_index ?? w.tab_idx ?? 0) !== idx)
        .map(w => {
          const ti = Number(w.tab_index ?? w.tab_idx ?? 0);
          if (ti > idx) {
            w.tab_index = ti - 1;
            if (w.tab_idx !== undefined) w.tab_idx = ti - 1;
          }
          return w;
        });
      if (this.hmiActiveTab >= cfg.tabs.length) {
        this.hmiActiveTab = Math.max(0, cfg.tabs.length - 1);
      } else if (this.hmiActiveTab > idx) {
        this.hmiActiveTab = Math.max(0, this.hmiActiveTab - 1);
      }
      this._hmiLoaded = true;
      this.syncHmiCodeFromLayout();
      await this.saveHmi({ allow_empty: true });
      this.drawHmiCanvas();
    };
    if (!skipConfirm && typeof this.askConfirm === 'function') {
      this.askConfirm(`Delete screen tab "${tabLabel}" and its widgets?`, performDelete);
    } else {
      performDelete();
    }
  },

  addHmiWidget(pal, x = null, y = null) {
    this.pushHmiUndo();
    const cfg = this.hmiCfg(), snap = cfg.snap_grid ? 10 : 1;
    const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;
    const idx = (cfg.widgets || []).length;
    const rawX = (x === null || x === undefined) ? (Math.round((bw - pal.w) / 2) + (idx % 5) * 20) : Number(x);
    const rawY = (y === null || y === undefined) ? (Math.max(70, Math.round((bh - pal.h) / 2) + (idx % 5) * 20)) : Number(y);
    const clampedX = Math.max(0, Math.min(bw - pal.w, Math.round(rawX / snap) * snap));
    const clampedY = Math.max(66, Math.min(bh - pal.h, Math.round(rawY / snap) * snap));
    const id = `${pal.type.replace('custom_','').replace('gui_','')}_${Date.now().toString().slice(-3)}`;
    const titleFs = pal.type === 'custom_tank_bar' ? 12 : (pal.type === 'job_table' ? 13 : (pal.type === 'gui_spinner' || pal.type === 'gui_latch_btn' ? 11 : Math.max(11, Math.min(20, Math.round(pal.h * 0.24)))));
    const valFs = pal.type === 'custom_readout' ? 24 : (pal.type === 'job_table' ? 13 : (pal.type === 'gui_spinner' || pal.type === 'gui_latch_btn' ? 18 : 14));
    const subFs = pal.type === 'custom_tank_bar' ? 11 : 10;
    const nw = {
      id, type: pal.type, tab_index: this.hmiActiveTab, label: pal.type === 'job_table' ? 'CUT-LIST / JOB QUEUE' : pal.title.toUpperCase(), unit: pal.type==='custom_speed_dial' ? '%' : (pal.type==='job_table' ? 'in' : ''),
      x: clampedX, y: clampedY, w: pal.w, h: pal.h,
      font_size: titleFs,
      title_font_size: titleFs,
      value_font_size: valFs,
      sub_font_size: subFs,
      min_val: 0, max_val: 100, warn_val: pal.type === 'custom_tank_bar' ? 80 : 75,
      step_val: 1,
      zones: [],
      show_controls: true,
      barcode_scan: true,
      inc_target_block: '', inc_action_val: '+1',
      dec_target_block: '', dec_action_val: '-1',
      action_mode: pal.type.includes('slider') ? 'SLIDER_SYNC' : 'TOGGLE_BOOL',
      on_label: 'ON', off_label: 'OFF',
      on_value: '1', on_color: pal.type === 'gui_latch_btn' ? '#10b981' : (pal.color || '#3fb950'), on_target_block: '',
      off_value: '0', off_color: pal.type === 'gui_latch_btn' ? '#1e293b' : '#48566a', off_target_block: '',
      hand_val: '1', hand_target_block: '',
      off_val: '0', off_target_block: '',
      auto_val: '2', auto_target_block: '',
      auto_scale_y: true, history_len: 60, line_width: 2.5,
      sub_label_mode: 'PCT', sub_label_text: '', color: pal.color || '#58a6ff',
      watch_global: pal.type === 'job_table' ? 'QUEUE.target_pos' : '', write_global: '',
      set_mode: pal.type.includes('slider') ? 'SLIDER_SYNC' : 'TOGGLE_BOOL', set_value: '1', target_block: ''
    };
    if (pal.type === 'custom_tank_bar') {
      nw.zones = [
        { label: 'LOW', min: 0, max: 20, color: '#58a6ff', target_block: '', action_value: 'LOW' },
        { label: 'OPTIMAL', min: 20, max: 70, color: '#3fb950', target_block: '', action_value: 'OPTIMAL' },
        { label: 'WARNING', min: 70, max: 88, color: '#d29922', target_block: '', action_value: 'WARNING' },
        { label: 'CRITICAL', min: 88, max: 100, color: '#f85149', target_block: '', action_value: 'CRITICAL' }
      ];
    }
    cfg.widgets.push(nw);
    this.selHmiWidgetId = nw.id;
    this.focusHmiInspector();
    this.syncHmiCodeFromLayout();
    this.drawHmiRulers();
  },

  deleteHmiWidget(id) {
    this.pushHmiUndo();
    const cfg = this.hmiCfg(), target = id || this.selHmiWidgetId;
    cfg.widgets = (cfg.widgets || []).filter(w => w.id !== target);
    if (this.selHmiWidgetId === target) this.selHmiWidgetId = (cfg.widgets[0] || {}).id || '';
    this.syncHmiCodeFromLayout();
    this.drawHmiRulers();
  },

  onHmiPaletteDragStart(e, item) {
    this._draggedHmiPaletteItem = item;
    if (e.dataTransfer) {
      e.dataTransfer.effectAllowed = 'copy';
      e.dataTransfer.setData('text/hmi-widget', JSON.stringify(item));
      e.dataTransfer.setData('text/plain', JSON.stringify(item));
    }
  },
  onHmiGlobalDragStart(e, gname) { e.dataTransfer.setData('text/hmi-global', gname); },

  onHmiCanvasDrop(e) {
    let raw = e.dataTransfer ? (e.dataTransfer.getData('text/hmi-widget') || e.dataTransfer.getData('text/plain')) : '';
    let item = null;
    if (raw) {
      try { item = JSON.parse(raw); } catch (_err) { item = null; }
    }
    if (!item || !item.type) item = this._draggedHmiPaletteItem;
    this._draggedHmiPaletteItem = null;
    if (!item || !item.type) return;
    const stage = document.getElementById('hmi-canvas-stage') || e.currentTarget;
    const rect = stage.getBoundingClientRect(), cfg = this.hmiCfg();
    const sx = (cfg.base_w || 1024) / Math.max(1, rect.width), sy = (cfg.base_h || 600) / Math.max(1, rect.height);
    const dropX = (e.clientX - rect.left) * sx - (item.w || 160) / 2;
    const dropY = (e.clientY - rect.top) * sy - (item.h || 50) / 2;
    this.addHmiWidget(item, dropX, dropY);
  },

  onHmiWidgetDropGlobal(e, w) {
    const gname = e.dataTransfer.getData('text/hmi-global');
    if (gname) { e.stopPropagation(); w.watch_global = gname; this.selHmiWidgetId = w.id; this.focusHmiInspector(); this.syncHmiCodeFromLayout(); }
  },

  startHmiMouseDrag(e, w, mode, handle = '') {
    if (this.startHmiPan(e)) return;
    if (e.button !== 0) return;
    e.stopPropagation();
    this.selHmiWidgetId = w.id;
    this.focusHmiInspector();

    if (this._activeHmiDragMove) {
      window.removeEventListener('mousemove', this._activeHmiDragMove);
      window.removeEventListener('mouseup', this._activeHmiDragUp);
    }

    this.pushHmiUndo();

    const canvas = document.getElementById('hmi-canvas-stage');
    const rect = canvas ? canvas.getBoundingClientRect() : { width: 1024, height: 600 };
    const cfg = this.hmiCfg();
    const bw = cfg.base_w || 1024, bh = cfg.base_h || 600;

    this.hmiDragCtx = {
      w, mode, handle, startX: e.clientX, startY: e.clientY,
      origX: Number(w.x), origY: Number(w.y), origW: Number(w.w), origH: Number(w.h),
      sx: bw / rect.width, sy: bh / rect.height, snap: cfg.snap_grid ? 10 : 1
    };

    document.body.style.cursor = mode === 'move' ? 'move' : `${handle}-resize`;
    document.body.style.userSelect = 'none';

    const onMove = (ev) => {
      if (!this.hmiDragCtx) return;
      const c = this.hmiDragCtx;
      const dx = (ev.clientX - c.startX) * c.sx;
      const dy = (ev.clientY - c.startY) * c.sy;
      const sn = (v) => Math.round(v / c.snap) * c.snap;

      const otherWidgets = this.hmiTabWidgets().filter(x => x.id !== c.w.id);
      const cvCX = Math.round(bw / 2);
      const cvCY = Math.round((bh - 42) / 2 + 42);
      const SNAP_DIST = 5;
      const guides = [];

      if (c.mode === 'move') {
        let nx = sn(c.origX + dx);
        let ny = sn(c.origY + dy);

        // Smart guides for X (horizontal alignment)
        let bestDiffX = SNAP_DIST + 1;
        let snapDeltaX = 0;
        let snapGuideX = null;
        let snapCenterlineX = false;

        const wL = nx, wR = nx + c.w.w, wCX = nx + c.w.w / 2;

        // Check canvas centerline
        const cxDiff = Math.abs(wCX - cvCX);
        if (cxDiff <= SNAP_DIST) {
          bestDiffX = cxDiff;
          snapDeltaX = cvCX - wCX;
          snapGuideX = cvCX;
          snapCenterlineX = true;
        }

        // Check against other widgets
        for (const w2 of otherWidgets) {
          const targets = [
            { pos: w2.x, cur: wL },
            { pos: w2.x + w2.w / 2, cur: wCX },
            { pos: w2.x + w2.w, cur: wR },
            { pos: w2.x, cur: wR },
            { pos: w2.x + w2.w, cur: wL }
          ];
          for (const t of targets) {
            const diff = Math.abs(t.cur - t.pos);
            if (diff < bestDiffX) {
              bestDiffX = diff;
              snapDeltaX = t.pos - t.cur;
              snapGuideX = t.pos;
              snapCenterlineX = false;
            }
          }
        }
        if (snapGuideX !== null) {
          nx += snapDeltaX;
          guides.push({ type: 'v', x: snapGuideX, isCenter: snapCenterlineX });
        }

        // Smart guides for Y (vertical alignment)
        let bestDiffY = SNAP_DIST + 1;
        let snapDeltaY = 0;
        let snapGuideY = null;
        let snapCenterlineY = false;

        const wT = ny, wB = ny + c.w.h, wCY = ny + c.w.h / 2;

        const cyDiff = Math.abs(wCY - cvCY);
        if (cyDiff <= SNAP_DIST) {
          bestDiffY = cyDiff;
          snapDeltaY = cvCY - wCY;
          snapGuideY = cvCY;
          snapCenterlineY = true;
        }

        for (const w2 of otherWidgets) {
          const targets = [
            { pos: w2.y, cur: wT },
            { pos: w2.y + w2.h / 2, cur: wCY },
            { pos: w2.y + w2.h, cur: wB },
            { pos: w2.y, cur: wB },
            { pos: w2.y + w2.h, cur: wT }
          ];
          for (const t of targets) {
            const diff = Math.abs(t.cur - t.pos);
            if (diff < bestDiffY) {
              bestDiffY = diff;
              snapDeltaY = t.pos - t.cur;
              snapGuideY = t.pos;
              snapCenterlineY = false;
            }
          }
        }
        if (snapGuideY !== null) {
          ny += snapDeltaY;
          guides.push({ type: 'h', y: snapGuideY, isCenter: snapCenterlineY });
        }

        c.w.x = Math.max(0, Math.min(bw - c.w.w, nx));
        c.w.y = Math.max(66, Math.min(bh - c.w.h, ny));
      } else {
        // RESIZE MODE
        let nx = c.origX, ny = c.origY, nw = c.origW, nh = c.origH;
        if (c.handle.includes('e')) nw = Math.max(30, sn(c.origW + dx));
        if (c.handle.includes('s')) nh = Math.max(24, sn(c.origH + dy));
        if (c.handle.includes('w')) {
          const d = Math.min(dx, c.origW - 30);
          nx = sn(c.origX + d);
          nw = sn(c.origW - d);
        }
        if (c.handle.includes('n')) {
          const d = Math.min(dy, c.origH - 24);
          ny = sn(c.origY + d);
          nh = sn(c.origH - d);
        }
        c.w.x = Math.max(0, nx);
        c.w.y = Math.max(66, ny);
        c.w.w = Math.max(30, Math.min(bw - c.w.x, nw));
        c.w.h = Math.max(24, Math.min(bh - c.w.y, nh));
      }

      this.hmiGuides = guides;

      // Update Floating CAD Coordinate Badge
      this.hmiDragBadge = {
        visible: true,
        text: `X: ${c.w.x}, Y: ${c.w.y} | W: ${c.w.w} × H: ${c.w.h}`,
        x: Math.max(10, Math.min(bw - 220, c.w.x)),
        y: Math.max(66, c.w.y - 28)
      };

      // Live hairlines on rulers
      const wrap = document.getElementById('hmi-viewport-wrap');
      if (wrap) {
        const wr = wrap.getBoundingClientRect();
        this.drawHmiRulers(Math.round(ev.clientX - wr.left), Math.round(ev.clientY - wr.top));
      }
    };

    const onUp = () => {
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
      this._activeHmiDragMove = null;
      this._activeHmiDragUp = null;
      this.hmiDragCtx = null;
      this.hmiGuides = [];
      if (this.hmiDragBadge) this.hmiDragBadge.visible = false;
      document.body.style.cursor = '';
      document.body.style.userSelect = '';
      this.syncHmiCodeFromLayout();
      this.drawHmiRulers();
    };

    this._activeHmiDragMove = onMove;
    this._activeHmiDragUp = onUp;
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
  },

  async openHmiCodeView() {
    this.hmiSubView = 'code';
    clearTimeout(this._hmiCodeSyncTimer);
    // /api/state no longer carries full_code: load it from GET /api/hmi before the editor is populated.
    await this.ensureHmiFullCode();
    if (this.hmiSubView !== 'code') return;
    this._hmiCodeSyncTimer = setTimeout(() => this.fetchCanonicalHmiCode(), 60);
    setTimeout(() => {
      const ta = document.getElementById('hmi-code-editor');
      if (ta && !hmiCM) {
        hmiCM = CodeMirror.fromTextArea(ta, { mode: 'text/x-d', theme: 'github-dark', lineNumbers: true, indentUnit: 4 });
        hmiCM.on('change', (_cm, chg) => {
          this.hmiCfg().full_code = hmiCM.getValue();
          if (chg && chg.origin !== 'setValue') this.hmiDirty = true;
        });
      }
      if (hmiCM) { hmiCM.setValue(this.hmiCfg().full_code || ''); setTimeout(() => hmiCM.refresh(), 20); }
    }, 20);
  },

  syncHmiCodeFromLayout() {
    // The HMI source preview is generated canonically by the native Dlang server (single source of truth).
    // The editor preview requests that canonical code (debounced) so preview == saved layout == mech_hmi runtime.
    this.hmiDirty = true;
    clearTimeout(this._hmiCodeSyncTimer);
    this._hmiCodeSyncTimer = setTimeout(() => this.fetchCanonicalHmiCode(), 180);
  },

  async fetchCanonicalHmiCode() {
    const cfg = this.hmiCfg();
    const editorLive = () => Boolean(hmiCM && this.hmiSubView === 'code');
    if (editorLive()) cfg.full_code = hmiCM.getValue();
    const sentCode = cfg.full_code || '';
    const seq = ++this._hmiCodeSyncSeq;
    const res = await this.hmiPostQuiet('/api/hmi/preview_code', cfg);
    if (!res || !res.ok || typeof res.full_code !== 'string' || seq !== this._hmiCodeSyncSeq) return;
    // Drop the response if the user typed into the editor while the request was in flight.
    const curCode = editorLive() ? hmiCM.getValue() : (this.hmiCfg().full_code || '');
    if (curCode !== sentCode) return;
    this.hmiCfg().full_code = res.full_code;
    if (editorLive() && hmiCM.getValue() !== res.full_code) {
      const cur = hmiCM.getCursor(), scroll = hmiCM.getScrollInfo();
      hmiCM.setValue(res.full_code);
      hmiCM.setCursor(cur);
      hmiCM.scrollTo(scroll.left, scroll.top);
    }
  },

  async saveHmi(opts = {}) {
    clearTimeout(this._hmiCodeSyncTimer);
    this._hmiCodeSyncSeq++;
    const optObj = (opts && typeof opts === 'object') ? opts : { toast: Boolean(opts) };
    const cfg = this.hmiCfg();
    const nWidgets = Array.isArray(cfg.widgets) ? cfg.widgets.length : 0;
    const allowEmpty = Boolean(optObj.allow_empty);
    const silent = Boolean(optObj.silent);
    // Guard: an uninitialised (still loading) or empty widget array must never overwrite sys_hmi unless allow_empty.
    if (!this._hmiLoaded || (nWidgets === 0 && !allowEmpty)) {
      if (!this._hmiLoaded) await this.initHmiCanvas();
      if (typeof this.showToast === 'function') {
        this.showToast(nWidgets === 0
          ? 'HMI save blocked: the layout has no widgets (use Reset to reload the saved layout)'
          : 'HMI save blocked: layout was still loading — reloaded from server, please retry', 'error');
      }
      return false;
    }
    if (hmiCM && this.hmiSubView === 'code') cfg.full_code = hmiCM.getValue();
    cfg.rotation = this.hmiOrientationToDeg(cfg.orientation);
    const payload = Object.assign({}, cfg);
    if (Array.isArray(payload.widgets)) {
      payload.widgets.forEach(w => {
        if (!w || typeof w !== 'object') return;
        w.label = String(w.label || w.title || w.id || 'WIDGET');
        w.title = w.label;
        w.watch_global = String(w.watch_global ?? '').trim();
        w.write_global = String(w.write_global ?? '').trim();
        w.bind_global = w.watch_global;
        w.bound_global = w.watch_global;
        w.global = w.watch_global;
        w.target_global = w.write_global;
        if (w.on_target_block && !w.on_block) w.on_block = w.on_target_block;
        if (w.on_block && !w.on_target_block) w.on_target_block = w.on_block;
        if (w.off_target_block && !w.off_block) w.off_block = w.off_target_block;
        if (w.off_block && !w.off_target_block) w.off_target_block = w.off_block;
      });
    }
    if (allowEmpty) payload.allow_empty = true;
    // Never send a missing/empty full_code (state.hmi from /api/state has none); the server then keeps the
    // stored USER CUSTOM HMI LOGIC. Runtime telemetry fields are not part of the layout.
    if (typeof payload.full_code !== 'string' || payload.full_code.trim() === '') delete payload.full_code;
    ['running', 'pid', 'status_badge', 'display_ok', 'display_msg', 'hmi_monitors'].forEach(k => delete payload[k]);
    // hmiDirty stays true until the server confirms, so the fetchFullState() inside apiPost() can never
    // replace (and lose) the local edits if the save is rejected.
    const res = await this.apiPost('/api/hmi/save', payload);
    if (res && res.ok && res.hmi) {
      this._applyHmiRecord(res.hmi);
      this.hmiDirty = false;
      if (hmiCM && this.hmiSubView === 'code') hmiCM.setValue(res.hmi.full_code || '');
      this.drawHmiCanvas();
      if (!silent && typeof this.showToast === 'function') {
        this.showToast('Saved HMI Layout', 'success');
      }
      return true;
    } else if (res && res.error) {
      this.hmiDirty = true;
      this.showToast(res.error, 'error');
    }
    return false;
  },

  async resetHmiChanges() {
    clearTimeout(this._hmiCodeSyncTimer);
    this._hmiCodeSyncSeq++;
    this.hmiDirty = false;
    this.hmiUndoStack = [];
    this.hmiRedoStack = [];
    if (!(await this.reloadHmiFromServer())) {
      await this.fetchFullState(false);
      await this.initHmiCanvas();
    }
    this.drawHmiCanvas();
  },

  hmiIsToggleOn(w) {
    if (!w) return false;
    const onVal = String(w.on_value ?? w.on_val ?? '1').trim().toLowerCase();
    const parseOn = (v) => {
      if (v === undefined || v === null || v === '--' || v === '') return false;
      if (typeof v === 'boolean') return v;
      if (typeof v === 'number') return v > 0;
      const s = String(v).trim().toLowerCase();
      if (s === onVal) return true;
      return s === '1' || s === 'true' || s === 'on' || s === 'high' || Number(s) > 0;
    };
    if (this.hmiSimState && this.hmiSimState.local && this.hmiSimState.local[w.id] !== undefined) {
      return parseOn(this.hmiSimState.local[w.id]);
    }
    const gname = this.hmiReadGlobal(w);
    if (gname) {
      return parseOn(this.hmiLiveVal(w));
    }
    if (w.state !== undefined) return parseOn(w.state);
    return false;
  },

  hmiToggleSubText(w) {
    if (!w) return '';
    const gname = this.hmiReadGlobal(w);
    const onB = w.on_target_block || w.on_block || w.target_block || '';
    const offB = w.off_target_block || w.off_block || '';
    if (gname && (onB || offB)) return `${gname} • ${onB || offB}()`;
    if (gname) return gname;
    if (onB && offB) return `ON:${onB} OFF:${offB}`;
    if (onB) return `ON: ${onB}()`;
    if (offB) return `OFF: ${offB}()`;
    return 'Local Toggle';
  },

  async launchRaylibHmi() {
    return this.toggleHmiRun('launch');
  },

  async toggleHmiRun(action = 'toggle') {
    const cfg = this.hmiCfg();
    if ((typeof this.canEdit !== 'function' || this.canEdit()) && this.hmiDirty && Array.isArray(cfg.widgets) && cfg.widgets.length > 0) {
      await this.saveHmi();
    }
    const isRun = Boolean(this.state.hmi_telemetry?.running || cfg.running);
    const act = action === 'toggle' ? (isRun ? 'stop' : 'start') : action;
    const endpoint = (act === 'start' || act === 'launch') ? '/api/hmi/launch' : '/api/hmi/toggle';
    const r = await this.apiPost(endpoint, { action: act });
    if (r) {
      if (!this.state.hmi_telemetry) this.state.hmi_telemetry = {};
      const running = Boolean(r.running || r.launched_native || r.status === 'ALREADY_RUNNING');
      this.state.hmi_telemetry.running = (act === 'stop') ? false : running;
      this.state.hmi_telemetry.pid = r.pid || 0;
      this.state.hmi_telemetry.status_badge = r.status_badge || (this.state.hmi_telemetry.running ? `RUNNING [PID ${r.pid || 0}]` : 'STOPPED');
      if (r.ok === false && r.error) {
        this.showToast(`HMI: ${r.error}`, 'error');
      } else if (act === 'stop') {
        this.showToast('Stopped Native Raylib HMI', 'info');
      } else if (r.launched_native) {
        this.showToast(`Launched Native Raylib HMI on ${r.display || ':0'} [PID ${r.pid}]`, 'info');
      } else if (r.display_attached && !r.launched_native && r.log) {
        this.showToast(`HMI display error: ${r.log}`, 'error');
      } else {
        this.showToast(`Headless node: Web HMI active on :${r.port || 12001}`, 'info');
      }
    }
  },

  hmiInferDecimals(w) {
    if (!w) return -1;
    const explicitDec = (w.decimals !== undefined && w.decimals !== '' && !isNaN(Number(w.decimals)))
      ? Number(w.decimals)
      : ((w.precision !== undefined && w.precision !== '' && !isNaN(Number(w.precision))) ? Number(w.precision) : NaN);
    if (!isNaN(explicitDec)) {
      return Math.max(0, Math.min(6, Math.round(explicitDec)));
    }
    const st = Math.abs(Number(w.step_val || w.step || w.set_value || 0));
    if (st > 0 && isFinite(st)) {
      for (let d = 0; d <= 6; d++) {
        const p10 = Math.pow(10, d);
        if (Math.abs(st * p10 - Math.round(st * p10)) < 1e-6) return d;
      }
      return 6;
    }
    return -1;
  },

  hmiFormatWidgetNum(nv, w) {
    if (!isFinite(nv)) return '--';
    const expDec = this.hmiInferDecimals(w);
    const maxDec = expDec >= 0 ? Math.max(expDec, 6) : 6;
    const p10 = Math.pow(10, maxDec);
    let q = Math.round(nv * p10) / p10;
    if (Math.abs(q) < 1e-12) q = 0;
    let s = q.toFixed(maxDec);
    const minKeep = expDec > 0 ? expDec : 0;
    const dot = s.indexOf('.');
    if (dot >= 0) {
      let end = s.length;
      while (end > dot + 1 + minKeep && s[end - 1] === '0') end--;
      if (end === dot + 1) end = dot;
      s = s.slice(0, end);
    }
    return s === '-0' ? '0' : s;
  },

  hmiDisplayVal(w) {
    const raw = this.hmiLiveVal(w);
    if (typeof raw === 'number' && isFinite(raw)) {
      return this.hmiFormatWidgetNum(raw, w);
    }
    if (typeof raw === 'string' && raw.trim() !== '' && raw.trim() !== '--' && !isNaN(Number(raw))) {
      return this.hmiFormatWidgetNum(Number(raw), w);
    }
    return raw;
  },

  hmiLiveVal(w) {
    if (!w) return 0;
    const gname = this.hmiReadGlobal(w);
    if (gname) {
      const g = this.hmiFindGlobal(gname);
      if (g && g.live_value !== undefined && g.live_value !== null) {
        const raw = g.live_value;
        const s = String(raw).trim();
        const n = (s !== '' && !Array.isArray(raw) && typeof raw !== 'boolean') ? Number(s) : NaN;
        if (!isNaN(n)) return n;
        if (w.type === 'custom_readout' || w.type === 'custom_alarm_banner' || w.type === 'gui_label') {
          return s !== '' ? s : '--';
        }
        return w.set_value || 0;
      }
    }
    if (w.type === 'custom_readout' && w.set_value !== undefined && w.set_value !== '' && isNaN(Number(w.set_value))) {
      return String(w.set_value);
    }
    // A bound text readout whose global has no live value yet shows '--' (not the numeric set_value default '1')
    if (w.type === 'custom_readout' && gname) return '--';
    return w.set_value || 50;
  },

  hmiWidgetPct(w) {
    if (!w) return 0;
    const raw = this.hmiLiveVal(w), num = Number(raw);
    const v = isNaN(num) ? (String(raw).toLowerCase() === 'true' ? 1 : 0) : num;
    const min = (w.min_val !== undefined && w.min_val !== '') ? Number(w.min_val) : 0;
    const max = (w.max_val !== undefined && w.max_val !== '') ? Number(w.max_val) : 100;
    return Math.max(0, Math.min(1, (v - min) / Math.max(max - min, 1e-6)));
  },

  hmiSubLabelText(w) {
    if (!w) return '';
    const mode = String(w.sub_label_mode || 'PCT').toUpperCase();
    if (mode === 'HIDE') return '';
    if (mode === 'CUSTOM') return String(w.sub_label_text || '');
    if (mode === 'MIN_MAX') {
      const min = (w.min_val !== undefined && w.min_val !== '') ? w.min_val : 0;
      const max = (w.max_val !== undefined && w.max_val !== '') ? w.max_val : 100;
      return `${min} - ${max}`;
    }
    return `${Math.round(this.hmiWidgetPct(w) * 100)}%`;
  },

  hmiScaleTicks(w) {
    const min = (w && w.min_val !== undefined && w.min_val !== '') ? Number(w.min_val) : 0;
    const max = (w && w.max_val !== undefined && w.max_val !== '') ? Number(w.max_val) : 100;
    return [1, 0.75, 0.5, 0.25, 0].map(t => {
      const val = min + (max - min) * t;
      return Number.isInteger(val) ? String(val) : val.toFixed(1).replace(/\.0$/, '');
    });
  },

  // --- PHASE 3: 🌐 WEB HMI & CUSTOM HTML/CSS/JS WEB SERVER ENGINE STUDIO ---
  webAppCfg() {
    if (!this.state.webapp) {
      this.state.webapp = {
        app_id: 'default_portal',
        title: 'Mech Studio Operator Web Portal',
        serve_mode: 'CANVAS_WEB_HMI',
        port: 12001,
        auto_start: 1,
        poll_ms: 500,
        html_code: '',
        css_code: '',
        js_code: '',
        files_json: '{}',
        running: false,
        status_badge: 'STOPPED'
      };
    }
    return this.state.webapp;
  },

  webAppRunning() {
    return Boolean(this.state.webapp_telemetry?.running ?? this.webAppCfg().running);
  },

  webAppStatusBadge() {
    return this.state.webapp_telemetry?.status_badge || this.webAppCfg().status_badge || (this.webAppRunning() ? `ONLINE (:${this.webAppCfg().port || 12001})` : 'STOPPED');
  },

  webAppExternalUrl(screenIdx = null) {
    const port = Number(this.webAppCfg().port) || 12001;
    const host = window.location.hostname || '127.0.0.1';
    const hasIdx = screenIdx !== null && screenIdx !== undefined && screenIdx !== '';
    const idx = hasIdx ? Number(screenIdx) : Number(this.hmiActiveTab || 0);
    const q = (!isNaN(idx) && idx >= 0) ? `?screen=${encodeURIComponent(idx)}` : '';
    return `${window.location.protocol}//${host}:${port}/${q}`;
  },

  async openWebHmiBrowser(screenIdx = null) {
    const hasIdx = screenIdx !== null && screenIdx !== undefined && screenIdx !== '';
    const idx = hasIdx ? Number(screenIdx) : Number(this.hmiActiveTab || 0);
    const q = (!isNaN(idx) && idx >= 0) ? `?screen=${encodeURIComponent(idx)}` : '';
    const targetUrl = () => (this.webAppRunning() ? this.webAppExternalUrl(idx) : `/app${q}`);
    if ((typeof this.canEdit !== 'function' || this.canEdit()) && this.hmiDirty && Array.isArray(this.hmiCfg().widgets) && this.hmiCfg().widgets.length > 0) {
      const win = window.open('about:blank', '_blank');
      await this.saveHmi({ toast: true });
      if (win) win.location.href = targetUrl();
      return;
    }
    window.open(targetUrl(), '_blank');
  },

  async openWebAppStudio() {
    this.hmiSubView = 'webapp';
    try {
      const res = await fetch('/api/webapp/state', { headers: this.authHeaders() });
      if (res.ok) {
        const data = await res.json();
        if (data && data.ok && data.webapp && !this.webAppDirty) {
          this.state.webapp = data.webapp;
        }
      }
    } catch (e) {}
    if (this.webAppEditorTab === 'preview') {
      await this.refreshWebAppPreview();
    }
  },

  async switchWebAppEditorTab(tab) {
    this.webAppEditorTab = tab;
    if (tab === 'preview') {
      await this.refreshWebAppPreview();
    }
  },

  async onWebAppModeChange() {
    this.webAppDirty = true;
    await this.saveWebAppConfig();
    if (this.webAppEditorTab === 'preview') {
      await this.refreshWebAppPreview();
    }
  },

  async saveWebAppConfig() {
    const cfg = this.webAppCfg();
    const res = await this.apiPost('/api/webapp/save', cfg);
    if (res && res.ok && res.webapp) {
      this.state.webapp = res.webapp;
      this.webAppDirty = false;
      this.showToast(`Saved Web HMI Server (: ${res.webapp.port} • ${res.webapp.serve_mode})`, 'info');
      if (this.webAppEditorTab === 'preview') {
        await this.refreshWebAppPreview();
      }
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },

  async controlWebAppServer(action = 'restart') {
    const cfg = this.webAppCfg();
    const payload = Object.assign({}, cfg, { action });
    const res = await this.apiPost('/api/webapp/control', payload);
    if (res && res.ok) {
      if (res.webapp) {
        this.state.webapp = res.webapp;
        this.state.webapp_telemetry = res.webapp;
      }
      this.webAppDirty = false;
      this.showToast(action === 'stop' ? 'Stopped Web HMI Server' : `Web HMI Server online on :${cfg.port || 12001}`, 'info');
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },

  async refreshWebAppPreview() {
    const cfg = this.webAppCfg();
    this.webAppPreviewUrl = `/app?mode=${encodeURIComponent(cfg.serve_mode || 'CANVAS_WEB_HMI')}&_t=${Date.now()}`;
    try {
      const res = await fetch('/api/webapp/preview_html', {
        method: 'POST',
        headers: this.authHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify({ app_id: cfg.app_id || 'default_portal', hmi: this.hmiCfg() })
      });
      if (res.ok) {
        const data = await res.json();
        if (data && data.ok) {
          this.webAppPreviewHtml = data.preview_html || '';
        }
      }
    } catch (e) {}
    const ifr = document.getElementById('webapp-live-preview-iframe');
    if (ifr) ifr.src = this.webAppPreviewUrl;
  },

  copyWebAppPreviewHtml() {
    if (!this.webAppPreviewHtml) return;
    navigator.clipboard.writeText(this.webAppPreviewHtml);
    this.showToast('Copied Generated Web HMI HTML to clipboard', 'info');
  },

  copySdkSnippet(code) {
    if (!code) return;
    navigator.clipboard.writeText(code);
    this.showToast('Copied window.mech snippet to clipboard', 'info');
  },

  openWebAppBundleModal() {
    this.webAppBundleText = '';
    this.webAppBundleModalOpen = true;
  },

  async exportWebAppBundle(mode = 'CUSTOM_HTML_APP') {
    if (this.webAppDirty) {
      await this.saveWebAppConfig();
    }
    try {
      const res = await fetch(`/api/webapp/export_bundle?mode=${encodeURIComponent(mode)}`, {
        headers: this.authHeaders()
      });
      const data = await res.json();
      if (data && data.ok && data.bundle_html) {
        const blob = new Blob([data.bundle_html], { type: 'text/html;charset=utf-8' });
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        a.download = data.filename || 'mech_webapp_bundle.html';
        document.body.appendChild(a);
        a.click();
        document.body.removeChild(a);
        URL.revokeObjectURL(url);
        this.showToast(`Exported ${data.filename}`, 'info');
      }
    } catch (e) {
      this.showToast('Export failed: ' + (e.message || e), 'error');
    }
  },

  async onPickWebAppBundleFile(ev) {
    const file = ev && ev.target && ev.target.files && ev.target.files[0];
    if (!file) return;
    this.webAppBundleText = await file.text();
    ev.target.value = '';
  },

  async importWebAppBundleFromModal() {
    const raw = (this.webAppBundleText || '').trim();
    if (!raw) {
      this.showToast('Paste or load an HTML file first', 'error');
      return;
    }
    const cfg = this.webAppCfg();
    const res = await this.apiPost('/api/webapp/import_bundle', {
      app_id: cfg.app_id || 'default_portal',
      bundle_html: raw,
      serve_mode: 'CUSTOM_HTML_APP',
      port: cfg.port || 12001
    });
    if (res && res.ok && res.webapp) {
      this.state.webapp = res.webapp;
      this.webAppDirty = false;
      this.webAppBundleModalOpen = false;
      this.showToast('Imported HTML Bundle & activated Custom HTML Web App mode!', 'info');
      if (this.webAppEditorTab === 'preview') {
        await this.refreshWebAppPreview();
      }
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  }
};
