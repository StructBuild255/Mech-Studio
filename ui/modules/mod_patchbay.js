const PB_SVG_NS = 'http://www.w3.org/2000/svg';

window.MechModPatchbay = {
  pbLoaded: false,
  pbBusy: false,
  pbScanning: false,
  pbSheets: ['Main Sheet'],
  pbActiveSheet: 'Main Sheet',
  pbRenamingSheetIdx: -1,
  pbRenamingSheetDraft: '',
  pbUndoStack: [],
  pbEthDraft: {
    configured_iface: 'auto',
    active_iface: 'auto',
    cycle_us: 1000,
    motor_current_ma: 0,
    steps_per_rev: 10000,
    bus_up: false,
    heartbeat: 0,
    slave_count: 0,
    wkc_actual: 0,
    wkc_expected: 0,
    cycle_jitter_us: 0,
    candidate_ifaces: [],
    ecat_installed: false
  },
  pbDrives: [],
  pbDioBlocks: [],
  pbMechLinkRacks: [],
  pbMechMiniNodes: [],
  pbLocalIoNodes: [],
  pbParportNodes: [],
  pbComediNodes: [],
  pbMechDriverEdgeNodes: [],
  pbDiscoveredParports: [],
  pbDiscoveredComedi: [],
  pbDiscoveredEdgeNodes: [],
  pbHostPorts: [],
  pbAxes: [],
  pbEquipmentBundles: [],
  pbRemoteDevices: [],
  pbCustomIoWires: [],
  pbDeletedAxes: [],
  pbDeletedBundles: [],
  pbDeletedNodes: [],
  pbNodeCoords: {},
  pbBaselineSig: '',
  pbPanX: 28,
  pbPanY: 24,
  pbZoom: 1.0,
  pbDragState: null,
  pbWireSession: null,
  pbSelectedWireId: '',
  pbHoveredWireId: '',
  pbSelectedNodeId: '',
  pbInspectorOpen: false,
  pbInspectorKind: '',
  pbAxisNameDraft: '',
  pbBundleNameDraft: '',
  pbNewPinDraft: { name: 'DI_0', io_type: 'DI', addr: '0' },
  pbAdoptAliasDraft: '',
  pbStageModalOpen: false,
  pbStageLoading: false,
  pbDeploying: false,
  pbDisarmArmedConfirm: false,
  pbStageResult: {
    valid: true,
    errors: [],
    warnings: [],
    armed_axes: [],
    armed_bundles: [],
    requires_ecat_restart: false,
    diff: []
  },
  pbPollTimer: null,
  pbResizeObserver: null,
  pbRafPending: false,
  pbListenTarget: null,
  pbListenTimer: null,
  pbListenTickTimer: null,
  pbListenSecondsLeft: 0,
  pbListenCursorEdgeId: 0,
  pbRecentBlipTag: '',
  pbRecentBlipUntil: 0,

  onEnterPatchbayTab() {
    this.ensurePatchbayResizeObserver();
    if (typeof requestAnimationFrame === 'function') {
      requestAnimationFrame(() => this.renderWires());
    }
    this.loadPatchbayState(!this.pbLoaded).then(() => {
      if (typeof requestAnimationFrame === 'function') {
        requestAnimationFrame(() => this.renderWires());
      } else {
        this.scheduleRenderWires();
      }
      setTimeout(() => this.renderWires(), 45);
      setTimeout(() => this.renderWires(), 140);
    });
    this.scheduleRenderWires();
    setTimeout(() => this.renderWires(), 35);
    this.startPatchbayLivePoll();
  },

  onLeavePatchbayTab() {
    this.stopPatchbayLivePoll();
    this.stopPatchbayFlickListen();
    this.disconnectPatchbayResizeObserver();
    this.pbDragState = null;
    this.pbRenamingSheetIdx = -1;
    this.pbCancelWireSession();
  },

  ensurePatchbayResizeObserver() {
    if (this.pbResizeObserver || typeof ResizeObserver === 'undefined') return;
    const vp = document.getElementById('patchbay-canvas-viewport');
    if (!vp) {
      setTimeout(() => {
        if (this.activeTab === 'patchbay') this.ensurePatchbayResizeObserver();
      }, 40);
      return;
    }
    this.pbResizeObserver = new ResizeObserver(() => {
      if (this.activeTab === 'patchbay') {
        this.scheduleRenderWires();
      }
    });
    this.pbResizeObserver.observe(vp);
  },

  disconnectPatchbayResizeObserver() {
    if (this.pbResizeObserver) {
      try { this.pbResizeObserver.disconnect(); } catch (e) {}
      this.pbResizeObserver = null;
    }
  },

  startPatchbayLivePoll() {
    this.stopPatchbayLivePoll();
    this.pbPollTimer = setInterval(() => {
      if (this.activeTab !== 'patchbay' || document.hidden) return;
      this.pollPatchbayLiveTelemetry();
    }, 650);
  },

  stopPatchbayLivePoll() {
    if (this.pbPollTimer) {
      clearInterval(this.pbPollTimer);
      this.pbPollTimer = null;
    }
  },

  pbSnap16(v) {
    return Math.round((Number(v) || 0) / 16) * 16;
  },

  pbClone(obj) {
    return JSON.parse(JSON.stringify(obj));
  },

  pbSvgEl(tag, attrs = {}) {
    const el = document.createElementNS(PB_SVG_NS, tag);
    const keys = Object.keys(attrs);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      if (attrs[k] != null) {
        el.setAttribute(k, String(attrs[k]));
      }
    }
    return el;
  },

  // --------------------------------------------------------------------------
  // Undo History & Multi-Sheet Management
  // --------------------------------------------------------------------------

  pbPushUndoSnapshot() {
    try {
      const snap = {
        pbSheets: this.pbClone(this.pbSheets || ['Main Sheet']),
        pbActiveSheet: this.pbActiveSheet || 'Main Sheet',
        pbAxes: this.pbClone(this.pbAxes || []),
        pbEquipmentBundles: this.pbClone(this.pbEquipmentBundles || []),
        pbDrives: this.pbClone(this.pbDrives || []),
        pbDioBlocks: this.pbClone(this.pbDioBlocks || []),
        pbMechLinkRacks: this.pbClone(this.pbMechLinkRacks || []),
        pbMechMiniNodes: this.pbClone(this.pbMechMiniNodes || []),
        pbLocalIoNodes: this.pbClone(this.pbLocalIoNodes || []),
        pbParportNodes: this.pbClone(this.pbParportNodes || []),
        pbComediNodes: this.pbClone(this.pbComediNodes || []),
        pbMechDriverEdgeNodes: this.pbClone(this.pbMechDriverEdgeNodes || []),
        pbRemoteDevices: this.pbClone(this.pbRemoteDevices || []),
        pbCustomIoWires: this.pbClone(this.pbCustomIoWires || []),
        pbDeletedAxes: this.pbClone(this.pbDeletedAxes || []),
        pbDeletedBundles: this.pbClone(this.pbDeletedBundles || []),
        pbDeletedNodes: this.pbClone(this.pbDeletedNodes || []),
        pbNodeCoords: this.pbClone(this.pbNodeCoords || {})
      };
      this.pbUndoStack.push(snap);
      if (this.pbUndoStack.length > 20) {
        this.pbUndoStack.shift();
      }
    } catch (e) {}
  },

  pbUndoLastAction() {
    if (!Array.isArray(this.pbUndoStack) || this.pbUndoStack.length === 0) return;
    const snap = this.pbUndoStack.pop();
    if (!snap) return;
    this.pbSheets = snap.pbSheets || ['Main Sheet'];
    this.pbActiveSheet = snap.pbActiveSheet || this.pbSheets[0] || 'Main Sheet';
    this.pbAxes = snap.pbAxes || [];
    this.pbEquipmentBundles = snap.pbEquipmentBundles || [];
    this.pbDrives = snap.pbDrives || [];
    this.pbDioBlocks = snap.pbDioBlocks || [];
    this.pbMechLinkRacks = snap.pbMechLinkRacks || [];
    this.pbMechMiniNodes = snap.pbMechMiniNodes || [];
    this.pbLocalIoNodes = snap.pbLocalIoNodes || [];
    this.pbParportNodes = snap.pbParportNodes || [];
    this.pbComediNodes = snap.pbComediNodes || [];
    this.pbMechDriverEdgeNodes = snap.pbMechDriverEdgeNodes || [];
    this.pbRemoteDevices = snap.pbRemoteDevices || [];
    this.pbCustomIoWires = snap.pbCustomIoWires || [];
    this.pbDeletedAxes = snap.pbDeletedAxes || [];
    this.pbDeletedBundles = snap.pbDeletedBundles || [];
    this.pbDeletedNodes = snap.pbDeletedNodes || [];
    this.pbNodeCoords = snap.pbNodeCoords || {};
    this.pbSelectedWireId = '';
    this.pbSelectedNodeId = '';
    this.pbInspectorOpen = false;
    this.scheduleNextTickWireRender();
    this.showToast('Restored previous Patchbay edit', 'cyan');
  },

  pbSanitizeSheetName(raw) {
    const s = String(raw || '').replace(/[\x00-\x1f\x7f]/g, '').trim().slice(0, 48);
    return s || 'Main Sheet';
  },

  pbNodeSheet(nodeId) {
    const c = this.pbNodeCoords && this.pbNodeCoords[nodeId];
    if (c && c.sheet_name) return c.sheet_name;
    return (this.pbSheets && this.pbSheets[0]) ? this.pbSheets[0] : 'Main Sheet';
  },

  pbSetNodeSheet(nodeId, sheetName) {
    if (!nodeId) return;
    const clean = this.pbSanitizeSheetName(sheetName);
    if (!this.pbSheets.includes(clean)) {
      this.pbSheets.push(clean);
    }
    if (!this.pbNodeCoords[nodeId]) {
      this.pbNodeCoords[nodeId] = { x: 80, y: 80, node_type: 'canvas_node', sheet_name: clean };
    } else {
      this.pbNodeCoords[nodeId].sheet_name = clean;
    }
    const collections = [
      this.pbDrives, this.pbDioBlocks, this.pbMechLinkRacks,
      this.pbMechMiniNodes, this.pbLocalIoNodes, this.pbParportNodes,
      this.pbComediNodes, this.pbMechDriverEdgeNodes, this.pbRemoteDevices
    ];
    collections.forEach(arr => {
      (arr || []).forEach(n => {
        if (n && n.node_id === nodeId) n.sheet_name = clean;
      });
    });
    (this.pbAxes || []).forEach(ax => {
      if (`axis_${ax.name}` === nodeId) ax.sheet_name = clean;
    });
    (this.pbEquipmentBundles || []).forEach(eb => {
      if (`bundle_${eb.bundle_name}` === nodeId) eb.sheet_name = clean;
    });
    this.scheduleNextTickWireRender();
  },

  pbIsNodeOnActiveSheet(nodeId) {
    return this.pbNodeSheet(nodeId) === (this.pbActiveSheet || 'Main Sheet');
  },

  pbAllCanvasNodeIds() {
    const ids = [];
    (this.pbDrives || []).forEach(n => ids.push(n.node_id));
    (this.pbDioBlocks || []).forEach(n => ids.push(n.node_id));
    (this.pbMechLinkRacks || []).forEach(n => ids.push(n.node_id));
    (this.pbMechMiniNodes || []).forEach(n => ids.push(n.node_id));
    (this.pbLocalIoNodes || []).forEach(n => ids.push(n.node_id));
    (this.pbParportNodes || []).forEach(n => ids.push(n.node_id));
    (this.pbComediNodes || []).forEach(n => ids.push(n.node_id));
    (this.pbMechDriverEdgeNodes || []).forEach(n => ids.push(n.node_id));
    (this.pbRemoteDevices || []).forEach(n => ids.push(n.node_id));
    (this.pbAxes || []).forEach(ax => ids.push(`axis_${ax.name}`));
    (this.pbEquipmentBundles || []).forEach(eb => ids.push(`bundle_${eb.bundle_name}`));
    return ids;
  },

  pbCountNodesOnSheet(sheetName) {
    const target = this.pbSanitizeSheetName(sheetName);
    let cnt = 0;
    this.pbAllCanvasNodeIds().forEach(nid => {
      if (this.pbNodeSheet(nid) === target) cnt++;
    });
    return cnt;
  },

  pbSelectSheet(sheetName) {
    const clean = this.pbSanitizeSheetName(sheetName);
    if (!this.pbSheets.includes(clean)) return;
    this.pbCancelWireSession();
    this.pbSelectedWireId = '';
    this.pbSelectedNodeId = '';
    this.pbInspectorOpen = false;
    this.pbRenamingSheetIdx = -1;
    this.pbActiveSheet = clean;
    this.scheduleNextTickWireRender();
  },

  pbAddSheet() {
    if (this.canEdit && !this.canEdit()) return;
    let idx = (this.pbSheets || []).length + 1;
    let candidate = `Sheet ${idx}`;
    while ((this.pbSheets || []).includes(candidate)) {
      idx++;
      candidate = `Sheet ${idx}`;
    }
    this.pbSheets.push(candidate);
    this.pbSelectSheet(candidate);
    this.pbStartRenameSheet(this.pbSheets.length - 1);
  },

  pbStartRenameSheet(idx) {
    if (this.canEdit && !this.canEdit()) return;
    if (idx < 0 || idx >= (this.pbSheets || []).length) return;
    this.pbRenamingSheetIdx = idx;
    this.pbRenamingSheetDraft = this.pbSheets[idx];
    setTimeout(() => {
      const inp = document.getElementById('pb-sheet-rename-input');
      if (inp) {
        inp.focus();
        inp.select();
      }
    }, 20);
  },

  pbCommitRenameSheet() {
    const idx = this.pbRenamingSheetIdx;
    if (idx < 0 || idx >= (this.pbSheets || []).length) {
      this.pbRenamingSheetIdx = -1;
      return;
    }
    const oldName = this.pbSheets[idx];
    const nextName = this.pbSanitizeSheetName(this.pbRenamingSheetDraft);
    this.pbRenamingSheetIdx = -1;
    if (!nextName || nextName === oldName) return;
    if (this.pbSheets.some((s, i) => i !== idx && s.toLowerCase() === nextName.toLowerCase())) {
      this.showToast(`Sheet '${nextName}' already exists`, 'coral');
      return;
    }
    this.pbSheets.splice(idx, 1, nextName);
    Object.keys(this.pbNodeCoords || {}).forEach(nid => {
      if (this.pbNodeCoords[nid] && this.pbNodeCoords[nid].sheet_name === oldName) {
        this.pbNodeCoords[nid].sheet_name = nextName;
      }
    });
    if (this.pbActiveSheet === oldName) {
      this.pbActiveSheet = nextName;
    }
    this.scheduleNextTickWireRender();
  },

  pbDeleteSheet(sheetName) {
    if (this.canEdit && !this.canEdit()) return;
    if ((this.pbSheets || []).length <= 1) {
      this.showToast('Cannot delete the only Patchbay sheet', 'coral');
      return;
    }
    const nodeCnt = this.pbCountNodesOnSheet(sheetName);
    if (nodeCnt > 0) {
      this.showToast(`Move or delete the ${nodeCnt} node(s) on '${sheetName}' before removing this sheet`, 'amber');
      return;
    }
    this.pbSheets = (this.pbSheets || []).filter(s => s !== sheetName);
    if (!this.pbSheets.length) this.pbSheets = ['Main Sheet'];
    if (this.pbActiveSheet === sheetName) {
      this.pbActiveSheet = this.pbSheets[0];
    }
    this.scheduleNextTickWireRender();
  },

  // --------------------------------------------------------------------------
  // Canonical Dirty-State & Stage/Deploy Snapshot Compiler
  // --------------------------------------------------------------------------

  pbCanonicalSnapshot() {
    const eth = {
      configured_iface: String((this.pbEthDraft && this.pbEthDraft.configured_iface) || 'auto').trim() || 'auto',
      motor_current_ma: Math.round(Number((this.pbEthDraft && this.pbEthDraft.motor_current_ma) || 0)),
      steps_per_rev: Math.round(Number((this.pbEthDraft && this.pbEthDraft.steps_per_rev) || 10000))
    };
    const axes = (this.pbAxes || []).map(a => ({
      name: String(a.name || '').trim().toUpperCase(),
      enabled_cfg: a.enabled_cfg ? 1 : 0,
      bus_id: String(a.bus_id || 'ECAT').trim().toUpperCase() || 'ECAT',
      motion_axis_idx: a._drive_unwired ? -1 : Math.round(Number(a.motion_axis_idx || 0)),
      units: String(a.units || 'in').trim() || 'in',
      pulses_per_unit: Number(Number(a.pulses_per_unit || 10000).toFixed(6)),
      invert_dir: a.invert_dir ? 1 : 0,
      in_pos_deadband: Number(Number(a.in_pos_deadband || 0.002).toFixed(6)),
      pull_in_dir: Math.round(Number(a.pull_in_dir || 0)),
      pull_in_dist: Number(Number(a.pull_in_dist || 0.25).toFixed(6)),
      soft_min: Number(Number(a.soft_min || 0).toFixed(6)),
      soft_max: Number(Number(a.soft_max || 96).toFixed(6)),
      default_vel: Number(Number(a.default_vel || 2).toFixed(6)),
      max_vel: Number(Number(a.max_vel || 10).toFixed(6)),
      default_accel: Number(Number(a.default_accel || 10).toFixed(6)),
      max_accel: Number(Number(a.max_accel || 50).toFixed(6)),
      default_decel: Number(Number(a.default_decel || 10).toFixed(6)),
      max_decel: Number(Number(a.max_decel || 50).toFixed(6)),
      pin_home_tag: String(a.pin_home_tag || '').trim(),
      pin_home_invert: a.pin_home_invert ? 1 : 0,
      pin_lim_neg_tag: String(a.pin_lim_neg_tag || '').trim(),
      pin_lim_neg_invert: a.pin_lim_neg_invert ? 1 : 0,
      pin_lim_pos_tag: String(a.pin_lim_pos_tag || '').trim(),
      pin_lim_pos_invert: a.pin_lim_pos_invert ? 1 : 0,
      pin_estop_tag: String(a.pin_estop_tag || '').trim(),
      pin_estop_invert: a.pin_estop_invert ? 1 : 0,
      require_homing: a.require_homing ? 1 : 0,
      home_dir: Number(a.home_dir) >= 0 ? 1 : -1,
      home_search_vel: Number(Number(a.home_search_vel || 0.75).toFixed(6)),
      home_latch_vel: Number(Number(a.home_latch_vel || 0.15).toFixed(6)),
      home_offset: Number(Number(a.home_offset || 0).toFixed(6)),
      drive_steps_per_rev: Number(Number(a.drive_steps_per_rev || 10000).toFixed(6)),
      gear_ratio_num: Number(Number(a.gear_ratio_num || 1).toFixed(6)),
      gear_ratio_den: Number(Number(a.gear_ratio_den || 1).toFixed(6)),
      lead_per_rev: Number(Number(a.lead_per_rev || 1).toFixed(6)),
      motor_current_ma: Math.round(Number(a.motor_current_ma || 0)),
      mech_calc_enabled: a.mech_calc_enabled ? 1 : 0,
      follow_master_axis: String(a.follow_master_axis || '').trim().toUpperCase(),
      follow_ratio_num: Number(Number(a.follow_ratio_num || 1).toFixed(6)),
      follow_ratio_den: Number(Number(a.follow_ratio_den || 1).toFixed(6)),
      drive_mode: String(a.drive_mode || 'CIA402').trim().toUpperCase() || 'CIA402',
      owner_block: String(a.owner_block || '').trim(),
      pos_feedback_tag: String(a.pos_feedback_tag || '').trim(),
      pos_feedback_scale: Number(Number(a.pos_feedback_scale ?? 1).toFixed(6)),
      pos_feedback_offset: Number(Number(a.pos_feedback_offset ?? 0).toFixed(6)),
      extend_out_tag: String(a.extend_out_tag || '').trim(),
      retract_out_tag: String(a.retract_out_tag || '').trim(),
      fast_out_tag: String(a.fast_out_tag || '').trim(),
      prop_out_tag: String(a.prop_out_tag || '').trim(),
      in_pos_band: Number(Number(a.in_pos_band ?? 0.015).toFixed(6)),
      approach_window: Number(Number(a.approach_window ?? 0.25).toFixed(6)),
      stall_timeout_ms: Math.round(Number(a.stall_timeout_ms ?? 2000)),
      prop_kp: Number(Number(a.prop_kp ?? 25).toFixed(6)),
      pwm_out_tag: String(a.pwm_out_tag || '').trim(),
      fwd_out_tag: String(a.fwd_out_tag || '').trim(),
      rev_out_tag: String(a.rev_out_tag || '').trim(),
      brake_out_tag: String(a.brake_out_tag || '').trim(),
      min_pwm_pct: Number(Number(a.min_pwm_pct ?? 12).toFixed(4)),
      max_pwm_pct: Number(Number(a.max_pwm_pct ?? 100).toFixed(4)),
      dir_deadtime_ms: Math.round(Number(a.dir_deadtime_ms ?? 25))
    }));
    const bundles = (this.pbEquipmentBundles || []).map(b => ({
      bundle_name: String(b.bundle_name || '').trim(),
      bundle_kind: String(b.bundle_kind || 'CYLINDER').trim().toUpperCase(),
      sub_mode: String(b.sub_mode || '').trim().toUpperCase(),
      owner_block: String(b.owner_block || '').trim(),
      enabled: b.enabled ? 1 : 0,
      pins: b.pins || {},
      params: b.params || {}
    }));
    const remotes = (this.pbRemoteDevices || []).map(r => ({
      node_id: r.node_id,
      name: String(r.name || '').trim(),
      port_binding: String(r.port_binding || 'IP:Port'),
      ip: String(r.ip || '').trim(),
      port: Math.round(Number(r.port || 502)),
      protocol: String(r.protocol || 'MODBUS_TCP'),
      notes: String(r.notes || ''),
      pins: (r.pins || []).map(p => ({
        name: String(p.name || p.short_name || ''),
        io_type: String(p.io_type || 'DI'),
        addr: String(p.addr || ''),
        tag: String(p.tag || '')
      }))
    }));
    const mlRacks = (this.pbMechLinkRacks || []).filter(m => !m.adopted && !m.online).map(m => ({
      node_id: m.node_id,
      alias_name: String(m.alias_name || ''),
      endpoint: String(m.endpoint || ''),
      io_ifname: String(m.io_ifname || ''),
      node_model: String(m.node_model || 'P1AM-200')
    }));
    const mmNodes = (this.pbMechMiniNodes || []).filter(m => !m.adopted && !m.online).map(m => ({
      node_id: m.node_id,
      alias_name: String(m.alias_name || ''),
      endpoint: String(m.endpoint || ''),
      board_name: String(m.board_name || '')
    }));
    const hwCards = [
      ...(this.pbParportNodes || []).map(n => ({ id: n.node_id, m: n.meta || {} })),
      ...(this.pbComediNodes || []).map(n => ({ id: n.node_id, m: n.meta || {} })),
      ...(this.pbMechDriverEdgeNodes || []).map(n => ({ id: n.node_id, m: n.meta || {} }))
    ];
    const coords = {};
    Object.keys(this.pbNodeCoords || {}).sort().forEach(k => {
      const c = this.pbNodeCoords[k];
      if (c) coords[k] = [Math.round(c.x || 0), Math.round(c.y || 0), String(c.sheet_name || 'Main Sheet')];
    });
    return JSON.stringify({
      sheets: (this.pbSheets || ['Main Sheet']).slice(),
      eth,
      axes,
      bundles,
      remotes,
      mlRacks,
      mmNodes,
      hwCards,
      ioWires: (this.pbCustomIoWires || []).slice(),
      deletedAxes: (this.pbDeletedAxes || []).slice().sort(),
      deletedBundles: (this.pbDeletedBundles || []).slice().sort(),
      deletedNodes: (this.pbDeletedNodes || []).slice().sort(),
      coords
    });
  },

  pbChangeCount() {
    if (!this.pbLoaded || !this.pbBaselineSig) return 0;
    const curStr = this.pbCanonicalSnapshot();
    if (curStr === this.pbBaselineSig) return 0;
    try {
      const base = JSON.parse(this.pbBaselineSig);
      const cur = JSON.parse(curStr);
      let n = 0;
      if (JSON.stringify(base.sheets) !== JSON.stringify(cur.sheets)) n++;
      if (base.eth.configured_iface !== cur.eth.configured_iface) n++;
      if (base.eth.motor_current_ma !== cur.eth.motor_current_ma) n++;
      if (base.eth.steps_per_rev !== cur.eth.steps_per_rev) n++;
      n += cur.deletedAxes.length + (cur.deletedBundles || []).length + cur.deletedNodes.length;
      const baseAxMap = {};
      base.axes.forEach(a => { baseAxMap[a.name] = a; });
      cur.axes.forEach(a => {
        const ba = baseAxMap[a.name];
        if (!ba) { n++; return; }
        Object.keys(a).forEach(k => {
          if (a[k] !== ba[k]) n++;
        });
      });
      const baseBunMap = {};
      (base.bundles || []).forEach(b => { baseBunMap[b.bundle_name] = JSON.stringify(b); });
      (cur.bundles || []).forEach(b => {
        if (baseBunMap[b.bundle_name] !== JSON.stringify(b)) n++;
      });
      const baseRemMap = {};
      base.remotes.forEach(r => { baseRemMap[r.node_id] = JSON.stringify(r); });
      cur.remotes.forEach(r => {
        if (baseRemMap[r.node_id] !== JSON.stringify(r)) n++;
      });
      if (JSON.stringify(base.mlRacks) !== JSON.stringify(cur.mlRacks)) n++;
      if (JSON.stringify(base.mmNodes) !== JSON.stringify(cur.mmNodes)) n++;
      if (JSON.stringify(base.hwCards) !== JSON.stringify(cur.hwCards)) n++;
      if (JSON.stringify(base.ioWires) !== JSON.stringify(cur.ioWires)) n++;
      if (n === 0 && JSON.stringify(base.coords) !== JSON.stringify(cur.coords)) {
        n = 1;
      }
      return n;
    } catch (e) {
      return 1;
    }
  },

  async loadPatchbayState(forceOverwriteDraft = true) {
    this.pbBusy = true;
    try {
      const r = await this.apiGet('/api/patchbay/state');
      if (!r || !r.ok) return;
      this.applyPatchbayServerState(r, forceOverwriteDraft);
    } finally {
      this.pbBusy = false;
    }
  },

  pbEnsureDriveNodeForChannel(chIdx) {
    const ch = Math.max(0, Math.min(7, Math.round(Number(chIdx || 0))));
    const drvId = `ecat_drive_${ch}`;
    if (!(this.pbDrives || []).some(d => d.node_id === drvId)) {
      const sh = this.pbActiveSheet || 'Main Sheet';
      this.pbDrives.push({
        node_id: drvId,
        node_type: 'ecat_drive',
        sheet_name: sh,
        slot: ch + 1,
        motion_axis_idx: ch,
        name: 'ECR60 / CiA 402',
        vendor: 'Rtelligent',
        model: 'ECR60',
        al_state: this.pbEthDraft.bus_up ? 'OP' : 'OFFLINE',
        configured_iface: this.pbEthDraft.configured_iface || 'auto',
        active_iface: this.pbEthDraft.active_iface || 'auto',
        bus_up: Boolean(this.pbEthDraft.bus_up),
        steps_per_rev: Number(this.pbEthDraft.steps_per_rev || 10000),
        motor_current_ma: Number(this.pbEthDraft.motor_current_ma || 0),
        min_current_ma: 500,
        max_current_ma: 6000
      });
      this.pbEnsureCoord(drvId, 'ecat_drive', 64, 64 + ch * 208, sh);
    }
  },

  applyPatchbayServerState(r, overwriteDraft = true) {
    if (!r || !r.ok) return;
    if (Array.isArray(r.host_ports)) {
      this.pbHostPorts = this.pbClone(r.host_ports);
    }
    if (Array.isArray(r.discovered_parports)) this.pbDiscoveredParports = this.pbClone(r.discovered_parports);
    if (Array.isArray(r.discovered_comedi)) this.pbDiscoveredComedi = this.pbClone(r.discovered_comedi);
    if (Array.isArray(r.discovered_edge_nodes)) this.pbDiscoveredEdgeNodes = this.pbClone(r.discovered_edge_nodes);
    if (overwriteDraft || !this.pbLoaded) {
      this.pbSheets = (Array.isArray(r.sheets) && r.sheets.length > 0) ? r.sheets.slice() : ['Main Sheet'];
      if (!this.pbSheets.includes(this.pbActiveSheet)) {
        this.pbActiveSheet = this.pbSheets[0] || 'Main Sheet';
      }
      this.pbEthDraft = Object.assign({}, this.pbEthDraft, r.ethercat || {});
      this.pbDrives = Array.isArray(r.drives) ? this.pbClone(r.drives) : [];
      this.pbDioBlocks = Array.isArray(r.dio_blocks) ? this.pbClone(r.dio_blocks) : [];
      this.pbMechLinkRacks = Array.isArray(r.mechlink_racks) ? this.pbClone(r.mechlink_racks) : [];
      this.pbMechMiniNodes = Array.isArray(r.mech_mini_nodes) ? this.pbClone(r.mech_mini_nodes) : [];
      this.pbLocalIoNodes = Array.isArray(r.local_io_nodes) ? this.pbClone(r.local_io_nodes) : [];
      this.pbParportNodes = Array.isArray(r.parport_nodes) ? this.pbClone(r.parport_nodes) : [];
      this.pbComediNodes = Array.isArray(r.comedi_nodes) ? this.pbClone(r.comedi_nodes) : [];
      this.pbMechDriverEdgeNodes = Array.isArray(r.mech_driver_edge_nodes) ? this.pbClone(r.mech_driver_edge_nodes) : [];
      this.pbAxes = Array.isArray(r.axes) ? this.pbClone(r.axes) : [];
      this.pbEquipmentBundles = Array.isArray(r.equipment_bundles) ? this.pbClone(r.equipment_bundles) : [];
      this.pbRemoteDevices = Array.isArray(r.remote_devices) ? this.pbClone(r.remote_devices) : [];
      this.pbCustomIoWires = [];
      this.pbDeletedAxes = [];
      this.pbDeletedBundles = [];
      this.pbDeletedNodes = [];
      this.pbUndoStack = [];
      this.pbSelectedWireId = '';

      const coords = {};
      const recordCoord = (n) => {
        if (n && n.node_id) {
          const sh = this.pbSanitizeSheetName(n.sheet_name || 'Main Sheet');
          if (!this.pbSheets.includes(sh)) this.pbSheets.push(sh);
          coords[n.node_id] = {
            x: this.pbSnap16(n.pos_x != null ? n.pos_x : 80),
            y: this.pbSnap16(n.pos_y != null ? n.pos_y : 80),
            node_type: n.node_type || 'canvas_node',
            sheet_name: sh
          };
        }
      };
      this.pbDrives.forEach(recordCoord);
      this.pbDioBlocks.forEach(recordCoord);
      this.pbMechLinkRacks.forEach(recordCoord);
      this.pbMechMiniNodes.forEach(recordCoord);
      this.pbLocalIoNodes.forEach(recordCoord);
      this.pbParportNodes.forEach(pn => { this.pbNormalizeParportDraft(pn); recordCoord(pn); });
      this.pbComediNodes.forEach(cn => { this.pbNormalizeComediDraft(cn); recordCoord(cn); });
      this.pbMechDriverEdgeNodes.forEach(en => { this.pbNormalizeEdgeNodeDraft(en); recordCoord(en); });
      this.pbAxes.forEach(recordCoord);
      this.pbEquipmentBundles.forEach(eb => {
        this.pbNormalizeBundleDraft(eb);
        if (!eb.node_id) eb.node_id = `bundle_${eb.bundle_name}`;
        eb.node_type = 'equipment_bundle';
        if (eb.pos_x == null) eb.pos_x = eb.canvas_x != null ? eb.canvas_x : 624;
        if (eb.pos_y == null) eb.pos_y = eb.canvas_y != null ? eb.canvas_y : 144;
        recordCoord(eb);
      });
      this.pbRemoteDevices.forEach(recordCoord);
      if (Array.isArray(r.saved_nodes)) {
        r.saved_nodes.forEach(sn => {
          if (sn && sn.node_id && !coords[sn.node_id]) {
            recordCoord(sn);
          }
          if (sn && sn.meta && Array.isArray(sn.meta.io_wires)) {
            sn.meta.io_wires.forEach(iw => {
              if (iw && iw.id && !this.pbCustomIoWires.some(x => x.id === iw.id)) {
                this.pbCustomIoWires.push(this.pbClone(iw));
              }
            });
          }
        });
      }
      this.pbNodeCoords = coords;

      this.pbAxes.forEach(ax => {
        if (!ax.drive_mode) ax.drive_mode = 'CIA402';
        ax._drive_unwired = (ax.motion_axis_idx == null || Number(ax.motion_axis_idx) < 0);
        if (ax._drive_unwired) {
          ax.motion_axis_idx = -1;
        } else if (ax.drive_mode === 'CIA402' && String(ax.bus_id || 'ECAT').toUpperCase() === 'ECAT') {
          this.pbEnsureDriveNodeForChannel(ax.motion_axis_idx);
        }
        ['pin_home_tag', 'pin_lim_neg_tag', 'pin_lim_pos_tag', 'pin_estop_tag'].forEach(f => {
          if (ax[f] && String(ax[f]).trim()) {
            this.pbEnsurePinAvailable(String(ax[f]).trim(), 'DI');
          }
        });
        if (ax.drive_mode !== 'CIA402') {
          if (ax.pos_feedback_tag && String(ax.pos_feedback_tag).trim()) this.pbEnsurePinAvailable(String(ax.pos_feedback_tag).trim(), 'AI');
          if (ax.extend_out_tag && String(ax.extend_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.extend_out_tag).trim(), 'DO');
          if (ax.retract_out_tag && String(ax.retract_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.retract_out_tag).trim(), 'DO');
          if (ax.fast_out_tag && String(ax.fast_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.fast_out_tag).trim(), 'DO');
          if (ax.prop_out_tag && String(ax.prop_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.prop_out_tag).trim(), 'AO');
          if (ax.pwm_out_tag && String(ax.pwm_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.pwm_out_tag).trim(), 'AO');
          if (ax.fwd_out_tag && String(ax.fwd_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.fwd_out_tag).trim(), 'DO');
          if (ax.rev_out_tag && String(ax.rev_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.rev_out_tag).trim(), 'DO');
          if (ax.brake_out_tag && String(ax.brake_out_tag).trim()) this.pbEnsurePinAvailable(String(ax.brake_out_tag).trim(), 'DO');
        }
      });
      this.pbEquipmentBundles.forEach(eb => {
        this.pbBundlePinDefs(eb).forEach(pd => {
          const tg = this.pbBundlePinTag(eb, pd.key);
          if (tg) this.pbEnsurePinAvailable(tg, pd.badge);
        });
      });

      this.pbLoaded = true;
      this.pbBaselineSig = this.pbCanonicalSnapshot();
      this.scheduleNextTickWireRender();
      return;
    }

    // Live telemetry merge without clobbering user's un-deployed canvas edits!
    if (r.ethercat) {
      this.pbEthDraft.active_iface = r.ethercat.active_iface || this.pbEthDraft.active_iface;
      this.pbEthDraft.bus_up = Boolean(r.ethercat.bus_up);
      this.pbEthDraft.heartbeat = r.ethercat.heartbeat || 0;
      this.pbEthDraft.slave_count = r.ethercat.slave_count || 0;
      this.pbEthDraft.wkc_actual = r.ethercat.wkc_actual || 0;
      this.pbEthDraft.wkc_expected = r.ethercat.wkc_expected || 0;
      this.pbEthDraft.cycle_jitter_us = r.ethercat.cycle_jitter_us || 0;
      if (Array.isArray(r.ethercat.candidate_ifaces)) {
        this.pbEthDraft.candidate_ifaces = r.ethercat.candidate_ifaces;
      }
    }
    if (Array.isArray(r.drives)) {
      const liveDrvMap = {};
      r.drives.forEach(d => { liveDrvMap[d.node_id] = d; });
      this.pbDrives.forEach(d => {
        const ld = liveDrvMap[d.node_id];
        if (ld) {
          d.al_state = ld.al_state;
          d.bus_up = ld.bus_up;
          d.active_iface = ld.active_iface;
          d.live_ready = ld.live_ready;
          d.live_enabled = ld.live_enabled;
          d.live_fault = ld.live_fault;
          d.live_error_code = ld.live_error_code;
          d.live_statusword = ld.live_statusword;
          d.live_actual_pulses = ld.live_actual_pulses;
        }
      });
    }
    const syncPinListTelemetry = (targetCards, liveCards, defaultType) => {
      if (!Array.isArray(liveCards)) return;
      const liveMap = {};
      liveCards.forEach(c => { liveMap[c.node_id] = c; });
      liveCards.forEach(lc => {
        if (!targetCards.some(x => x.node_id === lc.node_id) && !(this.pbDeletedNodes || []).includes(lc.node_id)) {
          targetCards.push(this.pbClone(lc));
          this.pbEnsureCoord(lc.node_id, defaultType, lc.pos_x || 64, lc.pos_y || 280, lc.sheet_name || 'Main Sheet');
        }
      });
      targetCards.forEach(tc => {
        const lc = liveMap[tc.node_id];
        if (!lc) return;
        if (lc.online !== undefined) tc.online = lc.online;
        if (lc.adopted !== undefined) tc.adopted = lc.adopted;
        if (Array.isArray(lc.pins) && Array.isArray(tc.pins)) {
          const pMap = {};
          lc.pins.forEach(lp => { pMap[lp.tag] = lp; });
          tc.pins.forEach(p => {
            if (pMap[p.tag]) {
              p.value = Boolean(pMap[p.tag].value);
              p.num_val = pMap[p.tag].num_val;
              p.quality_good = Boolean(pMap[p.tag].quality_good);
            }
          });
        }
      });
    };
    syncPinListTelemetry(this.pbDioBlocks, r.dio_blocks, 'dio_block');
    syncPinListTelemetry(this.pbMechLinkRacks, r.mechlink_racks, 'mechlink_rack');
    syncPinListTelemetry(this.pbMechMiniNodes, r.mech_mini_nodes, 'mech_mini');
    syncPinListTelemetry(this.pbLocalIoNodes, r.local_io_nodes, 'local_io');
    syncPinListTelemetry(this.pbParportNodes, r.parport_nodes, 'parport_card');
    syncPinListTelemetry(this.pbComediNodes, r.comedi_nodes, 'comedi_card');
    syncPinListTelemetry(this.pbMechDriverEdgeNodes, r.mech_driver_edge_nodes, 'mech_driver_edge');
    if (Array.isArray(r.axes)) {
      const liveAxMap = {};
      r.axes.forEach(a => { liveAxMap[a.name] = a.telemetry || {}; });
      this.pbAxes.forEach(a => {
        if (liveAxMap[a.name]) {
          a.telemetry = liveAxMap[a.name];
        }
      });
    }
    if (Array.isArray(r.equipment_bundles)) {
      const liveBunMap = {};
      r.equipment_bundles.forEach(b => { liveBunMap[b.bundle_name] = b.telemetry || {}; });
      this.pbEquipmentBundles.forEach(b => {
        if (liveBunMap[b.bundle_name]) {
          b.telemetry = liveBunMap[b.bundle_name];
        }
      });
    }
    this.scheduleRenderWires();
  },

  async pollPatchbayLiveTelemetry() {
    try {
      const r = await this.apiGet('/api/patchbay/state');
      if (r && r.ok) {
        this.applyPatchbayServerState(r, false);
      }
    } catch (e) {}
  },

  async scanPatchbayPorts() {
    this.pbScanning = true;
    try {
      const reqIf = (this.pbEthDraft && this.pbEthDraft.configured_iface) || 'auto';
      const r = await this.apiPost('/api/patchbay/scan', { iface: reqIf });
      if (r && r.ok) {
        const hasEdits = this.pbChangeCount() > 0;
        this.applyPatchbayServerState(r, !hasEdits);
        this.showToast(r.scanned_live ? 'Scanned EtherCAT, MechLink & Mech-Mini buses' : 'Hardware state refreshed from backplane', 'cyan');
      }
    } finally {
      this.pbScanning = false;
    }
  },

  discardPatchbayDraft() {
    this.pbInspectorOpen = false;
    this.pbSelectedNodeId = '';
    this.pbSelectedWireId = '';
    this.pbCancelWireSession();
    this.loadPatchbayState(true);
    this.showToast('Reverted canvas to live deployed configuration', 'cyan');
  },

  // --------------------------------------------------------------------------
  // World-Space Port Coordinates & True SVG Namespace Wire Renderer
  // --------------------------------------------------------------------------

  pbNodePos(nodeId, defX = 80, defY = 80) {
    const c = this.pbNodeCoords && this.pbNodeCoords[nodeId];
    if (c) return { x: c.x, y: c.y };
    return { x: defX, y: defY };
  },

  pbEnsureCoord(nodeId, nodeType, x, y, sheetName = '') {
    const sh = this.pbSanitizeSheetName(sheetName || this.pbActiveSheet || 'Main Sheet');
    if (!this.pbSheets.includes(sh)) this.pbSheets.push(sh);
    if (!this.pbNodeCoords[nodeId]) {
      this.pbNodeCoords[nodeId] = {
        x: this.pbSnap16(x),
        y: this.pbSnap16(y),
        node_type: nodeType,
        sheet_name: sh
      };
    } else if (!this.pbNodeCoords[nodeId].sheet_name) {
      this.pbNodeCoords[nodeId].sheet_name = sh;
    }
  },

  pbFindPortDom(nodeId, portKey, dir) {
    const root = document.getElementById('patchbay-world-layer');
    if (!root) return null;
    const ports = root.querySelectorAll('.patchbay-port');
    for (let i = 0; i < ports.length; i++) {
      const el = ports[i];
      if (el.getAttribute('data-node-id') === nodeId &&
          el.getAttribute('data-port-key') === portKey &&
          el.getAttribute('data-port-dir') === dir) {
        return el;
      }
    }
    return null;
  },

  pbFallbackPortAnchor(nodeId, portKey, isInput) {
    const pos = this.pbNodePos(nodeId, isInput ? 576 : 64, 64);
    if (!isInput) {
      if (nodeId.startsWith('ecat_drive_')) {
        return { x: pos.x + 257, y: pos.y + 56 };
      }
      const pinCards = [
        ...(this.pbMechLinkRacks || []),
        ...(this.pbMechMiniNodes || []),
        ...(this.pbLocalIoNodes || []),
        ...(this.pbParportNodes || []),
        ...(this.pbComediNodes || []),
        ...(this.pbMechDriverEdgeNodes || []),
        ...(this.pbRemoteDevices || []),
        ...(this.pbDioBlocks || [])
      ];
      const card = pinCards.find(b => b.node_id === nodeId);
      if (card) {
        let idx = 0;
        if (Array.isArray(card.pins)) {
          const foundIdx = card.pins.findIndex(p => p.tag === portKey);
          if (foundIdx >= 0) idx = foundIdx;
        }
        return { x: pos.x + 273, y: pos.y + 44 + idx * 28 + 14 };
      }
      return { x: pos.x + 257, y: pos.y + 52 };
    }
    const order = { drive_in: 0, home: 1, lim_neg: 2, lim_pos: 3, estop: 4 };
    const row = order[portKey] != null ? order[portKey] : 0;
    return { x: pos.x - 1, y: pos.y + 53 + row * 30 };
  },

  pbGetPortWorldCenter(nodeId, portKey, isInput) {
    const vp = document.getElementById('patchbay-canvas-viewport');
    const portEl = this.pbFindPortDom(nodeId, portKey, isInput ? 'in' : 'out');
    if (vp && portEl) {
      const vpRect = vp.getBoundingClientRect();
      const portRect = portEl.getBoundingClientRect();
      if (vpRect.width > 0 && portRect.width > 0) {
        const z = this.pbZoom || 1;
        return {
          x: (portRect.left + portRect.width * 0.5 - vpRect.left - this.pbPanX) / z,
          y: (portRect.top + portRect.height * 0.5 - vpRect.top - this.pbPanY) / z
        };
      }
    }
    return this.pbFallbackPortAnchor(nodeId, portKey, isInput);
  },

  pbBezierPath(x1, y1, x2, y2) {
    const dx = Math.max(64, Math.abs(x2 - x1) * 0.45);
    return `M ${x1} ${y1} C ${x1 + dx} ${y1}, ${x2 - dx} ${y2}, ${x2} ${y2}`;
  },

  pbFindOwnerCardForTag(tag) {
    const clean = String(tag || '').trim();
    if (!clean) return null;
    const allCards = [
      ...(this.pbMechLinkRacks || []),
      ...(this.pbMechMiniNodes || []),
      ...(this.pbLocalIoNodes || []),
      ...(this.pbParportNodes || []),
      ...(this.pbComediNodes || []),
      ...(this.pbMechDriverEdgeNodes || []),
      ...(this.pbRemoteDevices || []),
      ...(this.pbDioBlocks || [])
    ];
    for (let i = 0; i < allCards.length; i++) {
      const c = allCards[i];
      if (c && Array.isArray(c.pins) && c.pins.some(p => p.tag === clean)) {
        return c;
      }
    }
    return null;
  },

  pbDioNodeForTag(tag) {
    const clean = String(tag || '').trim();
    if (!clean) return '';
    const owner = this.pbFindOwnerCardForTag(clean);
    if (owner) return owner.node_id;
    const dot = clean.indexOf('.');
    if (dot > 0) {
      const fam = clean.slice(0, dot).toUpperCase();
      const rest = clean.slice(dot + 1);
      if (fam === 'MOTION' && rest.toUpperCase().startsWith('AXIS')) {
        const d2 = rest.indexOf('.');
        const idx = d2 > 4 ? rest.slice(4, d2) : '0';
        return `dio_drive_${idx}`;
      }
      return `dio_${fam.toLowerCase()}`;
    }
    return 'dio_io';
  },

  pbIsDioTagLiveHigh(tag) {
    const clean = String(tag || '').trim();
    if (!clean) return false;
    const owner = this.pbFindOwnerCardForTag(clean);
    if (owner && Array.isArray(owner.pins)) {
      const p = owner.pins.find(x => x.tag === clean);
      if (p) return Boolean(p.value);
    }
    return false;
  },

  pbEnsurePinAvailable(tag, ioTypeHint = 'DI') {
    const clean = String(tag || '').trim();
    if (!clean) return;
    if (this.pbFindOwnerCardForTag(clean)) return;
    this.pbEnsurePinInDioBlocks(clean, ioTypeHint);
  },

  pbEnsurePinInDioBlocks(tag, ioTypeHint = 'DI') {
    const clean = String(tag || '').trim();
    if (!clean) return;
    if (this.pbFindOwnerCardForTag(clean)) return;
    const nid = this.pbDioNodeForTag(clean);
    let blk = (this.pbDioBlocks || []).find(b => b.node_id === nid);
    if (!blk) {
      const sh = this.pbActiveSheet || 'Main Sheet';
      blk = {
        node_id: nid,
        node_type: 'dio_block',
        sheet_name: sh,
        title: `Controller I/O (${nid.replace('dio_', '').toUpperCase()})`,
        pos_x: 64,
        pos_y: 288,
        pins: []
      };
      this.pbDioBlocks.push(blk);
      this.pbEnsureCoord(nid, 'dio_block', 64, 288, sh);
    }
    const ioT = String(ioTypeHint || 'DI').toUpperCase();
    const isIn = (ioT === 'DI' || ioT === 'AI');
    if (!blk.pins.some(p => p.tag === clean)) {
      const dot = clean.indexOf('.');
      blk.pins.push({
        tag: clean,
        label: dot >= 0 ? clean.slice(dot + 1) : clean,
        io_type: ioT,
        is_input: isIn,
        value: false,
        num_val: 0,
        quality_good: true
      });
    }
  },

  pbFindDrivePortOwner(busId, chIdx) {
    const bUp = String(busId || 'ECAT').trim().toUpperCase() || 'ECAT';
    const ch = Math.round(Number(chIdx || 0));
    if (bUp === 'ECAT') {
      const fromNode = `ecat_drive_${ch}`;
      if ((this.pbDrives || []).some(d => d.node_id === fromNode)) {
        return { nodeId: fromNode, portKey: `axis_ch_${ch}`, label: `AXIS${ch}` };
      }
      return null;
    }
    const racks = [...(this.pbMechLinkRacks || []), ...(this.pbMechMiniNodes || [])];
    for (let i = 0; i < racks.length; i++) {
      const rk = racks[i];
      if (!rk || !Array.isArray(rk.axis_ports)) continue;
      const ap = rk.axis_ports.find(p => String(p.bus_id || '').toUpperCase() === bUp && Number(p.motion_axis_idx || 0) === ch);
      if (ap) {
        return { nodeId: rk.node_id, portKey: ap.port_key, label: `${bUp}.AXIS${ch}` };
      }
    }
    return null;
  },

  pbDerivedWires(onlyActiveSheet = false) {
    const out = [];
    for (const ax of (this.pbAxes || [])) {
      const toNode = `axis_${ax.name}`;
      const dMode = String(ax.drive_mode || 'CIA402').toUpperCase();
      if (dMode === 'CIA402' && !ax._drive_unwired && ax.motion_axis_idx != null && Number(ax.motion_axis_idx) >= 0) {
        const ch = Math.round(Number(ax.motion_axis_idx));
        const bId = String(ax.bus_id || 'ECAT').trim().toUpperCase() || 'ECAT';
        const drvOwner = this.pbFindDrivePortOwner(bId, ch);
        if (drvOwner) {
          out.push({
            id: `w_drv_${ax.name}`,
            wire_type: 'drive_channel',
            bus_id: bId,
            from_node: drvOwner.nodeId,
            from_port: drvOwner.portKey,
            to_node: toNode,
            to_port: 'drive_in',
            axis_name: ax.name,
            invert: Boolean(ax.invert_dir),
            live_active: Boolean(this.pbEthDraft && this.pbEthDraft.bus_up),
            label: `${drvOwner.label}${ax.invert_dir ? ' · REV' : ''}`
          });
        }
      }
      if (dMode === 'VALVE_2COIL' || dMode === 'VALVE_PROP_AO' || dMode === 'MOTOR_PWM_DIR') {
        const vPins = dMode === 'VALVE_2COIL'
          ? [
              { key: 'pos_feedback', tagField: 'pos_feedback_tag', tagLbl: 'FB' },
              { key: 'extend_out', tagField: 'extend_out_tag', tagLbl: 'EXT' },
              { key: 'retract_out', tagField: 'retract_out_tag', tagLbl: 'RET' },
              { key: 'fast_out', tagField: 'fast_out_tag', tagLbl: 'FAST' }
            ]
          : (dMode === 'VALVE_PROP_AO'
              ? [
                  { key: 'pos_feedback', tagField: 'pos_feedback_tag', tagLbl: 'FB' },
                  { key: 'prop_out', tagField: 'prop_out_tag', tagLbl: 'AO' }
                ]
              : [
                  { key: 'pos_feedback', tagField: 'pos_feedback_tag', tagLbl: 'FB' },
                  { key: 'pwm_out', tagField: 'pwm_out_tag', tagLbl: 'PWM' },
                  { key: 'fwd_out', tagField: 'fwd_out_tag', tagLbl: 'FWD' },
                  { key: 'rev_out', tagField: 'rev_out_tag', tagLbl: 'REV' },
                  { key: 'brake_out', tagField: 'brake_out_tag', tagLbl: 'BRK' }
                ]);
        for (const vp of vPins) {
          const tag = String(ax[vp.tagField] || '').trim();
          if (!tag) continue;
          const ownerCard = this.pbFindOwnerCardForTag(tag);
          if (!ownerCard) continue;
          out.push({
            id: `w_${vp.key}_${ax.name}`,
            wire_type: 'dio_pin',
            from_node: ownerCard.node_id,
            from_port: tag,
            to_node: toNode,
            to_port: vp.key,
            axis_name: ax.name,
            tag,
            invert: false,
            live_active: this.pbIsDioTagLiveHigh(tag),
            label: `${tag} · ${vp.tagLbl}`
          });
        }
      }
      const pinDefs = [
        { key: 'home', tagField: 'pin_home_tag', invField: 'pin_home_invert' },
        { key: 'lim_neg', tagField: 'pin_lim_neg_tag', invField: 'pin_lim_neg_invert' },
        { key: 'lim_pos', tagField: 'pin_lim_pos_tag', invField: 'pin_lim_pos_invert' },
        { key: 'estop', tagField: 'pin_estop_tag', invField: 'pin_estop_invert' }
      ];
      for (const pd of pinDefs) {
        const tag = String(ax[pd.tagField] || '').trim();
        if (!tag) continue;
        const ownerCard = this.pbFindOwnerCardForTag(tag);
        if (!ownerCard) continue;
        const shortTag = tag.startsWith('MOTION.') ? tag.slice(7) : tag;
        out.push({
          id: `w_${pd.key}_${ax.name}`,
          wire_type: 'dio_pin',
          from_node: ownerCard.node_id,
          from_port: tag,
          to_node: toNode,
          to_port: pd.key,
          axis_name: ax.name,
          tag,
          invert: Boolean(ax[pd.invField]),
          live_active: this.pbIsDioTagLiveHigh(tag),
          label: `${shortTag} · ${ax[pd.invField] ? 'NC' : 'NO'}`
        });
      }
    }

    for (const eb of (this.pbEquipmentBundles || [])) {
      const toNode = `bundle_${eb.bundle_name}`;
      for (const pd of this.pbBundlePinDefs(eb)) {
        const tag = this.pbBundlePinTag(eb, pd.key);
        if (!tag) continue;
        const ownerCard = this.pbFindOwnerCardForTag(tag);
        if (!ownerCard) continue;
        const inv = this.pbBundlePinInverted(eb, pd.key);
        out.push({
          id: `w_eb_${eb.bundle_name}_${pd.key}`,
          wire_type: 'dio_pin',
          from_node: ownerCard.node_id,
          from_port: tag,
          to_node: toNode,
          to_port: pd.key,
          bundle_name: eb.bundle_name,
          tag,
          invert: inv,
          live_active: this.pbIsDioTagLiveHigh(tag),
          label: `${tag}${inv ? ' · INV' : ''}`
        });
      }
    }

    for (const cw of (this.pbCustomIoWires || [])) {
      if (!cw || !cw.from_node || !cw.to_node) continue;
      out.push({
        id: cw.id,
        wire_type: 'dio_pin',
        is_custom_io: true,
        from_node: cw.from_node,
        from_port: cw.from_port,
        to_node: cw.to_node,
        to_port: cw.to_port,
        tag: cw.tag || cw.from_port,
        invert: Boolean(cw.invert),
        live_active: this.pbIsDioTagLiveHigh(cw.tag || cw.from_port),
        label: cw.label || `${cw.from_port} -> ${cw.to_port}`
      });
    }

    if (!onlyActiveSheet) return out;
    return out.filter(w => this.pbIsNodeOnActiveSheet(w.from_node) && this.pbIsNodeOnActiveSheet(w.to_node));
  },

  scheduleNextTickWireRender() {
    if (window.Alpine && typeof window.Alpine.nextTick === 'function') {
      window.Alpine.nextTick(() => this.scheduleRenderWires());
    } else {
      this.scheduleRenderWires();
    }
  },

  scheduleRenderWires() {
    if (this.pbRafPending) return;
    this.pbRafPending = true;
    const run = () => {
      this.pbRafPending = false;
      this.renderWires();
      if (this.pbWireSession) {
        this.renderDragCable();
      }
    };
    if (typeof requestAnimationFrame === 'function') {
      requestAnimationFrame(run);
    } else {
      setTimeout(run, 16);
    }
  },

  pbSetSvgAttrs(el, attrs) {
    const keys = Object.keys(attrs);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      const v = attrs[k];
      if (v == null || v === false) {
        el.removeAttribute(k);
      } else {
        const s = String(v);
        if (el.getAttribute(k) !== s) {
          el.setAttribute(k, s);
        }
      }
    }
  },

  pbCreateWireGroupDom(wireId) {
    const g = this.pbSvgEl('g', { 'data-wire-id': wireId });

    const haloPath = this.pbSvgEl('path', {
      'data-role': 'halo',
      fill: 'none',
      stroke: '#090d16',
      'stroke-linecap': 'round',
      style: 'pointer-events: none;'
    });
    const glowPath = this.pbSvgEl('path', {
      'data-role': 'glow',
      fill: 'none',
      'stroke-linecap': 'round',
      style: 'pointer-events: none;'
    });
    const mainPath = this.pbSvgEl('path', {
      'data-role': 'main',
      fill: 'none',
      'stroke-linecap': 'round',
      style: 'pointer-events: none;'
    });
    const cap1 = this.pbSvgEl('circle', {
      'data-role': 'cap1',
      stroke: '#090d16',
      'stroke-width': '1.2',
      style: 'pointer-events: none;'
    });
    const cap2 = this.pbSvgEl('circle', {
      'data-role': 'cap2',
      stroke: '#090d16',
      'stroke-width': '1.2',
      style: 'pointer-events: none;'
    });
    const hitPath = this.pbSvgEl('path', {
      'data-role': 'hit',
      fill: 'none',
      stroke: 'transparent',
      'stroke-width': '14',
      'stroke-linecap': 'round',
      style: 'pointer-events: stroke; cursor: pointer;'
    });

    const pillG = this.pbSvgEl('g', {
      'data-role': 'pill',
      style: 'pointer-events: all; cursor: pointer;'
    });
    const pillBg = this.pbSvgEl('rect', {
      'data-role': 'pill-bg',
      y: -10,
      height: 20,
      rx: 6
    });
    const txtEl = this.pbSvgEl('text', {
      'data-role': 'pill-txt',
      y: 3.5,
      'text-anchor': 'middle',
      'font-size': '9.5',
      'font-weight': 'bold',
      'font-family': 'JetBrains Mono, Fira Code, monospace',
      style: 'user-select: none; pointer-events: none;'
    });
    const delBtn = this.pbSvgEl('g', {
      'data-role': 'del-btn',
      style: 'pointer-events: all; cursor: pointer; display: none;'
    });
    const delBg = this.pbSvgEl('circle', {
      'data-role': 'del-bg',
      cx: 0,
      cy: 0,
      r: 7.5,
      fill: '#f85149',
      stroke: '#090d16',
      'stroke-width': '1.2'
    });
    const delTxt = this.pbSvgEl('text', {
      'data-role': 'del-txt',
      x: 0,
      y: 3.5,
      'text-anchor': 'middle',
      fill: '#ffffff',
      'font-size': '10.5',
      'font-weight': '900',
      'font-family': 'JetBrains Mono, Fira Code, monospace',
      style: 'user-select: none; pointer-events: none;'
    });
    delTxt.textContent = '×';
    delBtn.appendChild(delBg);
    delBtn.appendChild(delTxt);

    pillG.appendChild(pillBg);
    pillG.appendChild(txtEl);
    pillG.appendChild(delBtn);

    const resolveLiveWire = () => this.pbDerivedWires(false).find(item => item.id === wireId);
    const onEnter = () => {
      if (this.pbHoveredWireId !== wireId) {
        this.pbHoveredWireId = wireId;
        this.renderWires();
      }
    };
    const onLeave = () => {
      if (this.pbHoveredWireId === wireId) {
        this.pbHoveredWireId = '';
        this.renderWires();
      }
    };
    const onSelectClick = (ev) => {
      ev.stopPropagation();
      this.pbSelectedNodeId = '';
      this.pbSelectedWireId = (this.pbSelectedWireId === wireId) ? '' : wireId;
      this.renderWires();
    };
    const onDoubleDisconnect = (ev) => {
      ev.stopPropagation();
      const liveW = resolveLiveWire();
      if (liveW) this.pbDisconnectWire(liveW);
    };

    hitPath.addEventListener('pointerdown', (ev) => ev.stopPropagation());
    hitPath.addEventListener('pointerenter', onEnter);
    hitPath.addEventListener('pointerleave', onLeave);
    hitPath.addEventListener('click', onSelectClick);
    hitPath.addEventListener('dblclick', onDoubleDisconnect);

    pillG.addEventListener('pointerdown', (ev) => ev.stopPropagation());
    pillG.addEventListener('pointerenter', onEnter);
    pillG.addEventListener('pointerleave', onLeave);
    pillG.addEventListener('click', onSelectClick);
    pillG.addEventListener('dblclick', onDoubleDisconnect);

    delBtn.addEventListener('pointerdown', (ev) => ev.stopPropagation());
    delBtn.addEventListener('click', (ev) => {
      ev.stopPropagation();
      const liveW = resolveLiveWire();
      if (liveW) this.pbDisconnectWire(liveW);
    });

    g.appendChild(haloPath);
    g.appendChild(glowPath);
    g.appendChild(mainPath);
    g.appendChild(cap1);
    g.appendChild(cap2);
    g.appendChild(hitPath);
    g.appendChild(pillG);
    return g;
  },

  renderWires() {
    const svg = document.getElementById('patchbay-wires-svg');
    if (!svg) return;

    const wires = this.pbDerivedWires(true);
    const activeIds = new Set(wires.map(w => w.id));

    const existingMap = new Map();
    const children = Array.from(svg.children);
    for (let i = 0; i < children.length; i++) {
      const ch = children[i];
      const wid = ch.getAttribute && ch.getAttribute('data-wire-id');
      if (!wid || !activeIds.has(wid)) {
        svg.removeChild(ch);
      } else {
        existingMap.set(wid, ch);
      }
    }

    for (let i = 0; i < wires.length; i++) {
      const w = wires[i];
      let g = existingMap.get(w.id);
      if (!g) {
        g = this.pbCreateWireGroupDom(w.id);
        svg.appendChild(g);
      }

      const p1 = this.pbGetPortWorldCenter(w.from_node, w.from_port, false);
      const p2 = this.pbGetPortWorldCenter(w.to_node, w.to_port, true);
      const d = this.pbBezierPath(p1.x, p1.y, p2.x, p2.y);
      const midX = (p1.x + p2.x) * 0.5;
      const midY = (p1.y + p2.y) * 0.5;

      const isSelected = (this.pbSelectedWireId === w.id);
      const isHovered = (this.pbHoveredWireId === w.id);
      const isEmph = isSelected || isHovered;

      const wireCls = [
        'pb-wire-group',
        w.wire_type === 'drive_channel' ? 'pb-wire-drive' : 'pb-wire-dio'
      ];
      if (w.live_active) wireCls.push('pb-wire-live-active');
      if (isHovered) wireCls.push('pb-wire-hovered');
      if (isSelected) wireCls.push('pb-wire-selected');
      this.pbSetSvgAttrs(g, { class: wireCls.join(' ') });

      let strokeColor = '#06b6d4';
      if (w.wire_type === 'drive_channel') {
        strokeColor = isEmph ? '#fbbf24' : '#f59e0b';
      } else if (w.live_active) {
        strokeColor = '#22c55e';
      } else if (isEmph) {
        strokeColor = '#22d3ee';
      }

      const haloPath = g.querySelector('[data-role="halo"]');
      const glowPath = g.querySelector('[data-role="glow"]');
      const mainPath = g.querySelector('[data-role="main"]');
      const cap1 = g.querySelector('[data-role="cap1"]');
      const cap2 = g.querySelector('[data-role="cap2"]');
      const hitPath = g.querySelector('[data-role="hit"]');
      const pillG = g.querySelector('[data-role="pill"]');
      const pillBg = g.querySelector('[data-role="pill-bg"]');
      const txtEl = g.querySelector('[data-role="pill-txt"]');
      const delBtn = g.querySelector('[data-role="del-btn"]');

      this.pbSetSvgAttrs(haloPath, {
        d,
        'stroke-width': isEmph ? '8' : '6'
      });

      const showGlow = (w.wire_type === 'dio_pin' && w.live_active) || isSelected;
      this.pbSetSvgAttrs(glowPath, {
        d,
        stroke: isSelected ? '#ffffff' : strokeColor,
        'stroke-width': isSelected ? '7.5' : '7',
        'stroke-opacity': isSelected ? '0.32' : '0.26',
        style: showGlow ? 'pointer-events: none;' : 'pointer-events: none; display: none;'
      });

      this.pbSetSvgAttrs(mainPath, {
        d,
        stroke: strokeColor,
        'stroke-width': isEmph ? '3.8' : '3',
        'stroke-dasharray': w.invert ? '8 4' : null
      });

      this.pbSetSvgAttrs(cap1, {
        cx: p1.x,
        cy: p1.y,
        r: isEmph ? '4.2' : '3.4',
        fill: strokeColor
      });
      this.pbSetSvgAttrs(cap2, {
        cx: p2.x,
        cy: p2.y,
        r: isEmph ? '4.2' : '3.4',
        fill: strokeColor
      });

      this.pbSetSvgAttrs(hitPath, { d });

      const baseW = Math.max(76, w.label.length * 6.2 + 18);
      const pillW = isSelected ? (baseW + 22) : baseW;
      this.pbSetSvgAttrs(pillG, {
        transform: `translate(${midX}, ${midY})`
      });
      this.pbSetSvgAttrs(pillBg, {
        x: -pillW * 0.5,
        width: pillW,
        fill: isSelected ? '#131d2e' : '#080c12',
        stroke: isSelected ? '#ffffff' : strokeColor,
        'stroke-width': isEmph ? '1.5' : '1'
      });
      this.pbSetSvgAttrs(txtEl, {
        x: isSelected ? -9 : 0,
        fill: isEmph ? '#ffffff' : '#e6edf3'
      });
      if (txtEl.textContent !== w.label) {
        txtEl.textContent = w.label;
      }
      this.pbSetSvgAttrs(delBtn, {
        transform: `translate(${pillW * 0.5 - 11}, 0)`,
        style: isSelected
          ? 'pointer-events: all; cursor: pointer;'
          : 'pointer-events: none; display: none;'
      });
    }
  },

  renderDragCable() {
    const svg = document.getElementById('patchbay-drag-svg');
    if (!svg) return;
    while (svg.firstChild) svg.removeChild(svg.firstChild);
    const s = this.pbWireSession;
    if (!s) return;

    const src = this.pbGetPortWorldCenter(s.nodeId, s.portKey, s.dir === 'in');
    s.x1 = src.x;
    s.y1 = src.y;

    const d = (s.dir === 'out')
      ? this.pbBezierPath(s.x1, s.y1, s.x2, s.y2)
      : this.pbBezierPath(s.x2, s.y2, s.x1, s.y1);

    const color = s.wireType === 'drive_channel' ? '#f59e0b' : '#22d3ee';
    const tipColor = s.snapTarget ? '#22c55e' : color;

    svg.appendChild(this.pbSvgEl('path', {
      d,
      fill: 'none',
      stroke: '#090d16',
      'stroke-width': '6.5',
      'stroke-linecap': 'round',
      style: 'pointer-events: none;'
    }));

    const cableAttrs = {
      d,
      fill: 'none',
      stroke: tipColor,
      'stroke-width': '3.2',
      'stroke-linecap': 'round',
      style: 'pointer-events: none;'
    };
    if (!s.snapTarget) {
      cableAttrs['stroke-dasharray'] = '7 5';
    }
    svg.appendChild(this.pbSvgEl('path', cableAttrs));

    svg.appendChild(this.pbSvgEl('circle', {
      cx: s.x1,
      cy: s.y1,
      r: '5',
      fill: color,
      stroke: '#ffffff',
      'stroke-width': '1.6',
      style: 'pointer-events: none;'
    }));

    svg.appendChild(this.pbSvgEl('circle', {
      cx: s.x2,
      cy: s.y2,
      r: s.snapTarget ? '6.5' : '4.5',
      fill: tipColor,
      stroke: '#ffffff',
      'stroke-width': '1.8',
      style: 'pointer-events: none;'
    }));
  },

  // --------------------------------------------------------------------------
  // Bulletproof Port-to-Port Cable Drawing (Drag-Release & Click-Move-Click)
  // --------------------------------------------------------------------------

  pbCancelWireSession() {
    if (!this.pbWireSession) return;
    this.pbWireSession = null;
    this.renderDragCable();
  },

  pbArePortsCompatible(a, b) {
    if (!a || !b) return false;
    if (a.dir === b.dir) return false;
    if (a.wireType !== b.wireType) return false;
    if (a.nodeId === b.nodeId) return false;
    if (a.wireType === 'dio_pin') {
      const outP = a.dir === 'out' ? a : b;
      const inP = a.dir === 'in' ? a : b;
      const outRole = outP.ioRole || 'hw_in';
      const inRole = inP.ioRole || 'bundle_in';
      if (inRole === 'bundle_in' && outRole !== 'hw_in') return false;
      if (inRole === 'bundle_out' && outRole !== 'hw_out') return false;
      if (inRole === 'hw_out_sink' && outRole !== 'hw_in') return false;
    }
    return true;
  },

  pbPortVisualClass(dir, wireType, nodeId, portKey, isInverted = false, isLiveHigh = false, ioRole = '') {
    const classes = [];
    if (dir === 'out') {
      if (wireType === 'drive_channel') {
        classes.push('bg-[#f59e0b] border-2 border-[#06090e] shadow-[0_0_8px_#f59e0b]');
      } else if (isLiveHigh) {
        classes.push('bg-[#22c55e] border-2 border-[#06090e] shadow-[0_0_10px_#22c55e]');
      } else if (ioRole === 'hw_out') {
        classes.push('bg-[#10b981] border-2 border-[#06090e] shadow-[0_0_6px_#10b981]');
      } else {
        classes.push('bg-[#06b6d4] border-2 border-[#06090e] shadow-[0_0_6px_#06b6d4]');
      }
    } else {
      if (wireType === 'drive_channel') {
        classes.push(isInverted ? 'bg-[#06090e] border-2 border-[#f59e0b]' : 'bg-[#f59e0b] border-2 border-[#06090e]');
      } else if (ioRole === 'bundle_out') {
        classes.push(isInverted ? 'bg-[#06090e] border-2 border-[#f59e0b]' : 'bg-[#10b981] border-2 border-[#06090e]');
      } else {
        classes.push(isInverted ? 'bg-[#06090e] border-2 border-[#f59e0b]' : 'bg-[#06b6d4] border-2 border-[#06090e]');
      }
    }

    const s = this.pbWireSession;
    if (!s) return classes.join(' ');

    if (s.nodeId === nodeId && s.portKey === portKey && s.dir === dir) {
      classes.push('pb-port-source');
      return classes.join(' ');
    }

    if (s.snapTarget &&
        s.snapTarget.nodeId === nodeId &&
        s.snapTarget.portKey === portKey &&
        s.snapTarget.dir === dir) {
      classes.push('pb-port-snapped');
      return classes.join(' ');
    }

    if (this.pbArePortsCompatible(s, { dir, wireType, nodeId, ioRole })) {
      classes.push(wireType === 'drive_channel' ? 'pb-port-compat-amber' : 'pb-port-compat-cyan');
    } else {
      classes.push('pb-port-dimmed');
    }
    return classes.join(' ');
  },

  pbFindNearestCompatibleTarget(session, clientX, clientY, snapRadiusPx = 20) {
    if (!session) return null;
    const vp = document.getElementById('patchbay-canvas-viewport');
    const root = document.getElementById('patchbay-world-layer');
    if (!vp || !root) return null;

    const vpRect = vp.getBoundingClientRect();
    if (vpRect.width <= 0) return null;
    const z = this.pbZoom || 1;

    const ports = root.querySelectorAll('.patchbay-port');
    let best = null;
    let bestDist = snapRadiusPx + 0.001;

    for (let i = 0; i < ports.length; i++) {
      const el = ports[i];
      const cand = {
        dir: el.getAttribute('data-port-dir') || '',
        wireType: el.getAttribute('data-port-kind') || '',
        ioRole: el.getAttribute('data-io-role') || '',
        nodeId: el.getAttribute('data-node-id') || '',
        portKey: el.getAttribute('data-port-key') || '',
        axisName: el.getAttribute('data-axis-name') || '',
        bundleName: el.getAttribute('data-bundle-name') || '',
        busId: el.getAttribute('data-bus-id') || '',
        payload: el.getAttribute('data-payload') || ''
      };
      if (!this.pbArePortsCompatible(session, cand)) continue;
      const r = el.getBoundingClientRect();
      if (r.width <= 0) continue;
      const cx = r.left + r.width * 0.5;
      const cy = r.top + r.height * 0.5;
      const dist = Math.hypot(clientX - cx, clientY - cy);
      if (dist <= bestDist) {
        bestDist = dist;
        cand.worldX = (cx - vpRect.left - this.pbPanX) / z;
        cand.worldY = (cy - vpRect.top - this.pbPanY) / z;
        best = cand;
      }
    }
    return best;
  },

  pbCommitConnection(endpointA, endpointB) {
    if (!this.pbArePortsCompatible(endpointA, endpointB)) return false;
    this.pbPushUndoSnapshot();
    const outEnd = endpointA.dir === 'out' ? endpointA : endpointB;
    const inEnd = endpointA.dir === 'in' ? endpointA : endpointB;

    const axisName = inEnd.axisName || (inEnd.nodeId.startsWith('axis_') ? inEnd.nodeId.slice(5) : '');
    const ax = axisName ? (this.pbAxes || []).find(a => a.name === axisName) : null;

    if (ax && outEnd.wireType === 'drive_channel' && inEnd.portKey === 'drive_in') {
      const ch = Math.round(Number(outEnd.payload || 0));
      const bId = String(outEnd.busId || 'ECAT').trim().toUpperCase() || 'ECAT';
      ax.drive_mode = 'CIA402';
      ax._drive_unwired = false;
      ax.bus_id = bId;
      ax.motion_axis_idx = ch;
      if (bId === 'ECAT') {
        const drv = (this.pbDrives || []).find(d => Number(d.motion_axis_idx) === ch);
        if (drv && drv.steps_per_rev > 0) {
          ax.drive_steps_per_rev = drv.steps_per_rev;
          this.pbRecomputeAxisCalc(ax);
        }
      }
      this.pbSelectedNodeId = '';
      this.pbSelectedWireId = `w_drv_${ax.name}`;
      this.scheduleRenderWires();
      this.showToast(`Wired ${bId === 'ECAT' ? 'MOTION' : bId}.AXIS${ch} -> g.bundles.${ax.name}`, 'cyan');
      return true;
    }

    if (ax && outEnd.wireType === 'dio_pin') {
      const tag = String(outEnd.payload || outEnd.portKey || '').trim();
      if (!tag) return false;
      if (inEnd.portKey === 'pos_feedback') {
        this.pbEnsurePinAvailable(tag, 'AI');
        ax.pos_feedback_tag = tag;
      } else if (inEnd.portKey === 'extend_out') {
        this.pbEnsurePinAvailable(tag, 'DO');
        ax.extend_out_tag = tag;
      } else if (inEnd.portKey === 'retract_out') {
        this.pbEnsurePinAvailable(tag, 'DO');
        ax.retract_out_tag = tag;
      } else if (inEnd.portKey === 'fast_out') {
        this.pbEnsurePinAvailable(tag, 'DO');
        ax.fast_out_tag = tag;
      } else if (inEnd.portKey === 'prop_out') {
        this.pbEnsurePinAvailable(tag, 'AO');
        ax.prop_out_tag = tag;
      } else if (inEnd.portKey === 'pwm_out') {
        this.pbEnsurePinAvailable(tag, 'AO');
        ax.pwm_out_tag = tag;
      } else if (inEnd.portKey === 'fwd_out') {
        this.pbEnsurePinAvailable(tag, 'DO');
        ax.fwd_out_tag = tag;
      } else if (inEnd.portKey === 'rev_out') {
        this.pbEnsurePinAvailable(tag, 'DO');
        ax.rev_out_tag = tag;
      } else if (inEnd.portKey === 'brake_out') {
        this.pbEnsurePinAvailable(tag, 'DO');
        ax.brake_out_tag = tag;
      } else if (inEnd.portKey === 'home') {
        this.pbEnsurePinAvailable(tag, 'DI');
        ax.pin_home_tag = tag;
      } else if (inEnd.portKey === 'lim_neg') {
        this.pbEnsurePinAvailable(tag, 'DI');
        ax.pin_lim_neg_tag = tag;
      } else if (inEnd.portKey === 'lim_pos') {
        this.pbEnsurePinAvailable(tag, 'DI');
        ax.pin_lim_pos_tag = tag;
      } else if (inEnd.portKey === 'estop') {
        this.pbEnsurePinAvailable(tag, 'DI');
        ax.pin_estop_tag = tag;
      } else {
        return false;
      }
      this.pbSelectedNodeId = '';
      this.pbSelectedWireId = `w_${inEnd.portKey}_${ax.name}`;
      this.scheduleRenderWires();
      this.showToast(`Wired ${tag} -> g.bundles.${ax.name}.${inEnd.portKey}`, 'cyan');
      return true;
    }

    const bundleName = inEnd.bundleName || (inEnd.nodeId.startsWith('bundle_') ? inEnd.nodeId.slice(7) : '');
    const eb = bundleName ? (this.pbEquipmentBundles || []).find(b => b.bundle_name === bundleName) : null;
    if (eb && outEnd.wireType === 'dio_pin') {
      const tag = String(outEnd.payload || outEnd.portKey || '').trim();
      if (!tag) return false;
      const pDef = this.pbBundlePinDefs(eb).find(d => d.key === inEnd.portKey);
      this.pbSetBundlePinTag(eb, inEnd.portKey, tag, pDef ? pDef.badge : 'DI');
      this.pbSelectedNodeId = '';
      this.pbSelectedWireId = `w_eb_${eb.bundle_name}_${inEnd.portKey}`;
      this.scheduleRenderWires();
      this.showToast(`Wired ${tag} -> g.bundles.${eb.bundle_name}.${inEnd.portKey}`, 'cyan');
      return true;
    }

    // Direct I/O pin-to-DO/AO link across Patchbay hardware cards
    if (!ax && !eb && outEnd.wireType === 'dio_pin') {
      const srcTag = String(outEnd.payload || outEnd.portKey || '').trim();
      const dstTag = String(inEnd.portKey || inEnd.payload || '').trim();
      if (!srcTag || !dstTag) return false;
      const wid = `w_io_${outEnd.nodeId}_${srcTag}_${inEnd.nodeId}_${dstTag}`.replace(/[^a-zA-Z0-9_.-]/g, '_');
      this.pbCustomIoWires = (this.pbCustomIoWires || []).filter(w => !(w.to_node === inEnd.nodeId && w.to_port === dstTag));
      this.pbCustomIoWires.push({
        id: wid,
        from_node: outEnd.nodeId,
        from_port: srcTag,
        to_node: inEnd.nodeId,
        to_port: dstTag,
        tag: srcTag,
        invert: false,
        label: `${srcTag} -> ${dstTag}`
      });
      this.pbSelectedNodeId = '';
      this.pbSelectedWireId = wid;
      this.scheduleRenderWires();
      this.showToast(`Wired ${srcTag} -> ${dstTag}`, 'cyan');
      return true;
    }

    return false;
  },

  pbOnPortPointerDown(e, portDesc) {
    if (e.button !== 0) return;
    e.stopPropagation();
    e.preventDefault();
    if (this.canEdit && !this.canEdit()) return;

    if (this.pbWireSession) {
      const cur = this.pbWireSession;
      if (cur.nodeId === portDesc.nodeId && cur.portKey === portDesc.portKey && cur.dir === portDesc.dir) {
        this.pbCancelWireSession();
        return;
      }
      if (this.pbArePortsCompatible(cur, portDesc)) {
        this.pbCommitConnection(cur, portDesc);
        this.pbCancelWireSession();
        return;
      }
      if (cur.dir !== portDesc.dir) {
        this.showToast(
          cur.wireType === 'drive_channel'
            ? 'Amber [AXIS] Drive Channel connects only to Axis Drive IN'
            : 'Match Sensor Inputs (DI/AI) to Input ports and Actuator Outputs (DO/AO) to Output ports',
          'coral'
        );
        return;
      }
    }

    const startWorld = this.pbGetPortWorldCenter(portDesc.nodeId, portDesc.portKey, portDesc.dir === 'in');
    this.pbSelectedWireId = '';
    this.pbSelectedNodeId = '';
    this.pbWireSession = {
      dir: portDesc.dir,
      wireType: portDesc.wireType,
      ioRole: portDesc.ioRole || '',
      nodeId: portDesc.nodeId,
      portKey: portDesc.portKey,
      axisName: portDesc.axisName || '',
      bundleName: portDesc.bundleName || '',
      busId: portDesc.busId || '',
      payload: portDesc.payload != null ? String(portDesc.payload) : '',
      startClientX: e.clientX,
      startClientY: e.clientY,
      x1: startWorld.x,
      y1: startWorld.y,
      x2: startWorld.x,
      y2: startWorld.y,
      mode: 'dragging',
      snapTarget: null,
      maxMovePx: 0
    };
    this.renderDragCable();
    this.renderWires();
  },

  pbSelectedWire() {
    if (!this.pbSelectedWireId) return null;
    return this.pbDerivedWires(false).find(w => w.id === this.pbSelectedWireId) || null;
  },

  pbDisconnectSelectedWire() {
    const w = this.pbSelectedWire();
    if (w) {
      this.pbDisconnectWire(w);
    }
  },

  pbDisconnectWire(wire, pushUndo = true) {
    if (this.canEdit && !this.canEdit()) return;
    if (!wire) return;
    if (pushUndo) this.pbPushUndoSnapshot();
    if (wire.is_custom_io) {
      this.pbCustomIoWires = (this.pbCustomIoWires || []).filter(cw => cw.id !== wire.id);
      if (this.pbSelectedWireId === wire.id) this.pbSelectedWireId = '';
      if (this.pbHoveredWireId === wire.id) this.pbHoveredWireId = '';
      this.scheduleRenderWires();
      this.showToast(`Disconnected ${wire.label} (Ctrl+Z or Undo to restore)`, 'cyan');
      return;
    }
    if (wire.bundle_name) {
      const eb = (this.pbEquipmentBundles || []).find(b => b.bundle_name === wire.bundle_name);
      if (eb) {
        this.pbSetBundlePinTag(eb, wire.to_port, '');
      }
      if (this.pbSelectedWireId === wire.id) this.pbSelectedWireId = '';
      if (this.pbHoveredWireId === wire.id) this.pbHoveredWireId = '';
      this.scheduleRenderWires();
      this.showToast(`Disconnected ${wire.label} from g.bundles.${wire.bundle_name}`, 'cyan');
      return;
    }
    const ax = (this.pbAxes || []).find(a => a.name === wire.axis_name);
    if (!ax) return;
    if (wire.wire_type === 'drive_channel') {
      ax._drive_unwired = true;
      ax.motion_axis_idx = -1;
    } else if (wire.to_port === 'pos_feedback') {
      ax.pos_feedback_tag = '';
    } else if (wire.to_port === 'extend_out') {
      ax.extend_out_tag = '';
    } else if (wire.to_port === 'retract_out') {
      ax.retract_out_tag = '';
    } else if (wire.to_port === 'fast_out') {
      ax.fast_out_tag = '';
    } else if (wire.to_port === 'prop_out') {
      ax.prop_out_tag = '';
    } else if (wire.to_port === 'pwm_out') {
      ax.pwm_out_tag = '';
    } else if (wire.to_port === 'fwd_out') {
      ax.fwd_out_tag = '';
    } else if (wire.to_port === 'rev_out') {
      ax.rev_out_tag = '';
    } else if (wire.to_port === 'brake_out') {
      ax.brake_out_tag = '';
    } else if (wire.to_port === 'home') {
      ax.pin_home_tag = '';
    } else if (wire.to_port === 'lim_neg') {
      ax.pin_lim_neg_tag = '';
    } else if (wire.to_port === 'lim_pos') {
      ax.pin_lim_pos_tag = '';
    } else if (wire.to_port === 'estop') {
      ax.pin_estop_tag = '';
    }
    if (this.pbSelectedWireId === wire.id) this.pbSelectedWireId = '';
    if (this.pbHoveredWireId === wire.id) this.pbHoveredWireId = '';
    this.scheduleRenderWires();
    this.showToast(`Disconnected ${wire.label} from g.bundles.${ax.name}`, 'cyan');
  },

  pbDisconnectAllWiresForNode(nodeId) {
    const attached = this.pbDerivedWires(false).filter(w => w.from_node === nodeId || w.to_node === nodeId);
    attached.forEach(w => {
      this.pbDisconnectWire(w, false);
    });
  },

  pbToggleAxisPortPolarity(axisName, portKey) {
    if (this.canEdit && !this.canEdit()) return;
    const ax = (this.pbAxes || []).find(a => a.name === axisName);
    if (!ax) return;
    if (portKey === 'drive_in') {
      ax.invert_dir = ax.invert_dir ? 0 : 1;
    } else if (portKey === 'home') {
      ax.pin_home_invert = ax.pin_home_invert ? 0 : 1;
    } else if (portKey === 'lim_neg') {
      ax.pin_lim_neg_invert = ax.pin_lim_neg_invert ? 0 : 1;
    } else if (portKey === 'lim_pos') {
      ax.pin_lim_pos_invert = ax.pin_lim_pos_invert ? 0 : 1;
    } else if (portKey === 'estop') {
      ax.pin_estop_invert = ax.pin_estop_invert ? 0 : 1;
    }
    this.scheduleRenderWires();
  },

  // --------------------------------------------------------------------------
  // Canvas Pan, Zoom, Node Drag & Keyboard Delete / Backspace / Escape
  // --------------------------------------------------------------------------

  pbZoomStep(delta) {
    const next = Math.min(1.75, Math.max(0.45, Number((this.pbZoom + delta).toFixed(2))));
    this.pbZoom = next;
    this.scheduleRenderWires();
  },

  pbResetView() {
    this.pbPanX = 28;
    this.pbPanY = 24;
    this.pbZoom = 1.0;
    this.scheduleRenderWires();
  },

  pbOnWheel(e) {
    e.preventDefault();
    const step = e.deltaY < 0 ? 0.08 : -0.08;
    this.pbZoomStep(step);
  },

  pbCanvasPointFromEvent(e) {
    const el = document.getElementById('patchbay-canvas-viewport');
    if (!el) return { x: 0, y: 0 };
    const rect = el.getBoundingClientRect();
    return {
      x: (e.clientX - rect.left - this.pbPanX) / (this.pbZoom || 1),
      y: (e.clientY - rect.top - this.pbPanY) / (this.pbZoom || 1)
    };
  },

  pbSelectPaletteCard(nodeId, kind) {
    const sh = this.pbNodeSheet(nodeId);
    if (sh && sh !== this.pbActiveSheet) {
      this.pbActiveSheet = sh;
    }
    this.pbSelectedWireId = '';
    this.pbSelectedNodeId = nodeId;
    if (kind) this.pbInspectorKind = kind;
    this.scheduleNextTickWireRender();
  },

  pbStartPan(e) {
    if (e.button === 2) {
      if (this.pbWireSession) this.pbCancelWireSession();
      return;
    }
    if (e.button !== 0 && e.button !== 1) return;
    if (e.target && e.target.closest && e.target.closest('[data-pb-node],[data-pb-port],[data-wire-id]')) return;

    if (this.pbWireSession) {
      this.pbCancelWireSession();
      return;
    }
    if (this.pbSelectedWireId || this.pbSelectedNodeId) {
      this.pbSelectedWireId = '';
      this.pbSelectedNodeId = '';
      this.renderWires();
    }

    this.pbDragState = {
      mode: 'pan',
      startClientX: e.clientX,
      startClientY: e.clientY,
      origPanX: this.pbPanX,
      origPanY: this.pbPanY
    };
  },

  pbOnCanvasContextMenu(e) {
    if (this.pbWireSession) {
      e.preventDefault();
      this.pbCancelWireSession();
    }
  },

  pbStartNodeDrag(e, nodeId, nodeType) {
    if (e.button !== 0) return;
    if (e.target && e.target.closest && e.target.closest('[data-pb-port],[data-pb-polarity],button,input,select')) return;
    e.stopPropagation();
    if (this.pbWireSession) {
      this.pbCancelWireSession();
      return;
    }
    this.pbSelectedWireId = '';
    this.pbSelectedNodeId = nodeId;
    const cur = this.pbNodePos(nodeId, 80, 80);
    const curSheet = this.pbNodeSheet(nodeId);
    this.pbDragState = {
      mode: 'node',
      nodeId,
      nodeType,
      sheetName: curSheet,
      startClientX: e.clientX,
      startClientY: e.clientY,
      origX: cur.x,
      origY: cur.y
    };
    this.renderWires();
  },

  pbOnWindowPointerMove(e) {
    if (this.activeTab !== 'patchbay') return;
    if (this.pbWireSession) {
      const s = this.pbWireSession;
      const moved = Math.hypot(e.clientX - s.startClientX, e.clientY - s.startClientY);
      if (moved > s.maxMovePx) s.maxMovePx = moved;

      const snap = this.pbFindNearestCompatibleTarget(s, e.clientX, e.clientY, 20);
      if (snap) {
        s.snapTarget = snap;
        s.x2 = snap.worldX;
        s.y2 = snap.worldY;
      } else {
        const pt = this.pbCanvasPointFromEvent(e);
        s.snapTarget = null;
        s.x2 = pt.x;
        s.y2 = pt.y;
      }
      this.renderDragCable();
      return;
    }
    if (!this.pbDragState) return;
    if (this.pbDragState.mode === 'pan') {
      this.pbPanX = this.pbDragState.origPanX + (e.clientX - this.pbDragState.startClientX);
      this.pbPanY = this.pbDragState.origPanY + (e.clientY - this.pbDragState.startClientY);
      this.scheduleRenderWires();
    } else if (this.pbDragState.mode === 'node') {
      const z = this.pbZoom || 1;
      const nx = this.pbSnap16(this.pbDragState.origX + (e.clientX - this.pbDragState.startClientX) / z);
      const ny = this.pbSnap16(this.pbDragState.origY + (e.clientY - this.pbDragState.startClientY) / z);
      this.pbNodeCoords[this.pbDragState.nodeId] = {
        x: Math.max(16, nx),
        y: Math.max(16, ny),
        node_type: this.pbDragState.nodeType,
        sheet_name: this.pbDragState.sheetName || this.pbActiveSheet || 'Main Sheet'
      };
      this.scheduleRenderWires();
    }
  },

  pbOnWindowPointerUp(e) {
    if (this.pbDragState) {
      this.pbDragState = null;
      this.scheduleRenderWires();
    }
    if (!this.pbWireSession) return;
    const s = this.pbWireSession;
    if (s.mode === 'dragging') {
      const snap = this.pbFindNearestCompatibleTarget(s, e.clientX, e.clientY, 20);
      if (snap) {
        this.pbCommitConnection(s, snap);
        this.pbCancelWireSession();
        return;
      }
      if (s.maxMovePx < 5) {
        s.mode = 'sticky';
        this.renderDragCable();
        return;
      }
      this.pbCancelWireSession();
    }
  },

  pbOnWindowKeydown(e) {
    if (this.activeTab !== 'patchbay' || this.pbStageModalOpen) return;
    if (this.confirmModal && this.confirmModal.open) return;

    const active = document.activeElement;
    const inEditable = Boolean(active && (
      ['INPUT', 'TEXTAREA', 'SELECT'].includes(String(active.tagName || '').toUpperCase()) ||
      active.isContentEditable
    ));

    if ((e.ctrlKey || e.metaKey) && !e.shiftKey && (e.key === 'z' || e.key === 'Z') && !inEditable) {
      if (this.pbUndoStack && this.pbUndoStack.length > 0) {
        e.preventDefault();
        this.pbUndoLastAction();
      }
      return;
    }

    if (e.key === 'Escape') {
      if (this.pbRenamingSheetIdx >= 0) {
        this.pbRenamingSheetIdx = -1;
        return;
      }
      if (this.pbWireSession) {
        e.preventDefault();
        this.pbCancelWireSession();
        return;
      }
      if (this.pbListenTarget) {
        e.preventDefault();
        this.stopPatchbayFlickListen();
        return;
      }
      if (this.pbSelectedWireId || this.pbSelectedNodeId || this.pbInspectorOpen) {
        e.preventDefault();
        this.pbSelectedWireId = '';
        this.pbSelectedNodeId = '';
        this.pbInspectorOpen = false;
        this.renderWires();
      }
      return;
    }

    if ((e.key === 'Delete' || e.key === 'Backspace') && !inEditable) {
      if (this.pbSelectedWireId) {
        const found = this.pbDerivedWires(false).find(w => w.id === this.pbSelectedWireId);
        if (found) {
          e.preventDefault();
          this.pbDisconnectWire(found, true);
        }
        return;
      }
      if (this.pbSelectedNodeId) {
        e.preventDefault();
        this.pbDeleteNodeById(this.pbSelectedNodeId);
      }
    }
  },

  pbDeleteNodeById(nodeId) {
    if (!nodeId) return;
    if (this.canEdit && !this.canEdit()) return;

    if (nodeId.startsWith('ecat_drive_') && (this.pbDrives || []).some(d => d.node_id === nodeId && d.bus_up)) {
      this.showToast('Physical online EtherCAT slave cannot be deleted; disconnecting its wires instead', 'amber');
      this.pbPushUndoSnapshot();
      this.pbDisconnectAllWiresForNode(nodeId);
      return;
    }

    if (nodeId.startsWith('axis_')) {
      this.pbDeleteAxisNode(nodeId.slice(5));
      return;
    }
    if (nodeId.startsWith('bundle_')) {
      this.pbDeleteEquipmentBundleNode(nodeId.slice(7));
      return;
    }
    if ((this.pbRemoteDevices || []).some(r => r.node_id === nodeId)) {
      this.pbDeleteRemoteNode(nodeId);
      return;
    }

    this.pbPushUndoSnapshot();
    this.pbDisconnectAllWiresForNode(nodeId);

    let removedTitle = nodeId;
    const ml = (this.pbMechLinkRacks || []).find(x => x.node_id === nodeId);
    if (ml) {
      removedTitle = ml.title || ml.alias_name || nodeId;
      this.pbMechLinkRacks = (this.pbMechLinkRacks || []).filter(x => x.node_id !== nodeId);
    }
    const mm = (this.pbMechMiniNodes || []).find(x => x.node_id === nodeId);
    if (mm) {
      removedTitle = mm.title || mm.alias_name || nodeId;
      this.pbMechMiniNodes = (this.pbMechMiniNodes || []).filter(x => x.node_id !== nodeId);
    }
    const loc = (this.pbLocalIoNodes || []).find(x => x.node_id === nodeId);
    if (loc) {
      removedTitle = loc.title || nodeId;
      this.pbLocalIoNodes = (this.pbLocalIoNodes || []).filter(x => x.node_id !== nodeId);
    }
    const pp = (this.pbParportNodes || []).find(x => x.node_id === nodeId);
    if (pp) {
      removedTitle = pp.title || nodeId;
      this.pbParportNodes = (this.pbParportNodes || []).filter(x => x.node_id !== nodeId);
    }
    const cm = (this.pbComediNodes || []).find(x => x.node_id === nodeId);
    if (cm) {
      removedTitle = cm.title || nodeId;
      this.pbComediNodes = (this.pbComediNodes || []).filter(x => x.node_id !== nodeId);
    }
    const egw = (this.pbMechDriverEdgeNodes || []).find(x => x.node_id === nodeId);
    if (egw) {
      removedTitle = egw.title || nodeId;
      this.pbMechDriverEdgeNodes = (this.pbMechDriverEdgeNodes || []).filter(x => x.node_id !== nodeId);
    }
    const dio = (this.pbDioBlocks || []).find(x => x.node_id === nodeId);
    if (dio) {
      removedTitle = dio.title || nodeId;
      this.pbDioBlocks = (this.pbDioBlocks || []).filter(x => x.node_id !== nodeId);
    }
    const drv = (this.pbDrives || []).find(x => x.node_id === nodeId);
    if (drv) {
      removedTitle = drv.model || drv.name || nodeId;
      this.pbDrives = (this.pbDrives || []).filter(x => x.node_id !== nodeId);
    }

    delete this.pbNodeCoords[nodeId];
    if (!this.pbDeletedNodes.includes(nodeId)) {
      this.pbDeletedNodes.push(nodeId);
    }
    if (this.pbSelectedNodeId === nodeId) {
      this.pbSelectedNodeId = '';
      this.pbInspectorOpen = false;
    }
    this.scheduleNextTickWireRender();
    this.showToast(`Deleted '${removedTitle}' (Ctrl+Z or Undo to restore)`, 'cyan');
  },

  // --------------------------------------------------------------------------
  // Palette Drag/Add: Axis Supervisor, MechLink Rack, Mech-Mini, Local DIO & Port/Modbus
  // --------------------------------------------------------------------------

  pbOnPaletteDragStart(e, kind) {
    if (e.dataTransfer) {
      e.dataTransfer.setData('text/plain', kind);
      e.dataTransfer.effectAllowed = 'copy';
    }
  },

  pbOnCanvasDrop(e) {
    e.preventDefault();
    if (this.canEdit && !this.canEdit()) return;
    const kind = e.dataTransfer ? e.dataTransfer.getData('text/plain') : '';
    const pt = this.pbCanvasPointFromEvent(e);
    if (kind === 'axis_supervisor') this.pbAddAxisSupervisorNode(pt.x, pt.y);
    else if (kind === 'bundle_cylinder') this.pbAddEquipmentBundleNode('CYLINDER', pt.x, pt.y);
    else if (kind === 'bundle_primemover') this.pbAddEquipmentBundleNode('PRIMEMOVER', pt.x, pt.y);
    else if (kind === 'bundle_loop') this.pbAddEquipmentBundleNode('LOOP', pt.x, pt.y);
    else if (kind === 'mechlink_rack') this.pbAddMechLinkRackNode(pt.x, pt.y);
    else if (kind === 'mech_mini') this.pbAddMechMiniNode(pt.x, pt.y);
    else if (kind === 'local_io') this.pbAddLocalIoNode(pt.x, pt.y);
    else if (kind === 'parport_card') this.pbAddParportCardNode(pt.x, pt.y);
    else if (kind === 'comedi_card') this.pbAddComediCardNode(pt.x, pt.y);
    else if (kind === 'mech_driver_edge') this.pbAddMechDriverEdgeNode(pt.x, pt.y);
    else if (kind === 'remote_ip' || kind === 'port_device') this.pbAddRemoteIpNode(pt.x, pt.y);
  },

  pbAddAxisSupervisorNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    const usedLower = new Set([
      ...(this.pbAxes || []).map(a => String(a.name || '').toLowerCase()),
      ...(this.pbEquipmentBundles || []).map(b => String(b.bundle_name || '').toLowerCase())
    ]);
    const usedChannels = new Set((this.pbAxes || []).filter(a => (!a.drive_mode || a.drive_mode === 'CIA402') && !a._drive_unwired && String(a.bus_id || 'ECAT').toUpperCase() === 'ECAT').map(a => Number(a.motion_axis_idx)));
    let idx = 1;
    let candidate = 'AXIS_1';
    if (!usedLower.has('backstop')) candidate = 'BACKSTOP';
    else if (!usedLower.has('gauge')) candidate = 'GAUGE';
    else {
      while (usedLower.has(`axis_${idx}`)) idx++;
      candidate = `AXIS_${idx}`;
    }
    let ch = 0;
    while (ch < 7 && usedChannels.has(ch)) ch++;

    this.pbEnsureDriveNodeForChannel(ch);

    const sh = this.pbActiveSheet || 'Main Sheet';
    const px = dropX != null ? this.pbSnap16(dropX) : 576;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(64 + (this.pbAxes.length * 256));
    const newAx = {
      name: candidate,
      node_id: `axis_${candidate}`,
      node_type: 'axis_supervisor',
      sheet_name: sh,
      enabled_cfg: 1,
      drive_mode: 'CIA402',
      owner_block: '',
      motion_axis_idx: ch,
      _drive_unwired: false,
      units: 'in',
      pulses_per_unit: Number(this.pbEthDraft.steps_per_rev || 10000),
      invert_dir: 0,
      in_pos_deadband: 0.002,
      pull_in_dir: 0,
      pull_in_dist: 0.25,
      soft_min: 0.0,
      soft_max: 96.0,
      default_vel: 2.0,
      max_vel: 10.0,
      default_accel: 10.0,
      max_accel: 50.0,
      default_decel: 10.0,
      max_decel: 50.0,
      pin_home_tag: '',
      pin_home_invert: 0,
      pin_lim_neg_tag: '',
      pin_lim_neg_invert: 0,
      pin_lim_pos_tag: '',
      pin_lim_pos_invert: 0,
      pin_estop_tag: '',
      pin_estop_invert: 0,
      require_homing: 0,
      home_dir: -1,
      home_search_vel: 0.75,
      home_latch_vel: 0.15,
      home_offset: 0.0,
      drive_steps_per_rev: Number(this.pbEthDraft.steps_per_rev || 10000),
      gear_ratio_num: 1.0,
      gear_ratio_den: 1.0,
      lead_per_rev: 1.0,
      motor_current_ma: Number(this.pbEthDraft.motor_current_ma || 0),
      mech_calc_enabled: 0,
      bus_id: 'ECAT',
      follow_master_axis: '',
      follow_ratio_num: 1.0,
      follow_ratio_den: 1.0,
      pos_feedback_tag: '',
      pos_feedback_scale: 1.0,
      pos_feedback_offset: 0.0,
      extend_out_tag: '',
      retract_out_tag: '',
      fast_out_tag: '',
      prop_out_tag: '',
      in_pos_band: 0.015,
      approach_window: 0.250,
      stall_timeout_ms: 2000,
      prop_kp: 25.0,
      pwm_out_tag: '',
      fwd_out_tag: '',
      rev_out_tag: '',
      brake_out_tag: '',
      min_pwm_pct: 12.0,
      max_pwm_pct: 100.0,
      dir_deadtime_ms: 25,
      telemetry: { IsEnabled: false, IsFaulted: false, FaultCode: 0, IsHomed: false, ActualPos: 0, TargetPos: 0, AtTarget: false, InPos: false }
    };
    this.pbDeletedAxes = (this.pbDeletedAxes || []).filter(n => n !== candidate);
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(n => n !== `axis_${candidate}`);
    this.pbAxes.push(newAx);
    this.pbNodeCoords[`axis_${candidate}`] = { x: px, y: py, node_type: 'axis_supervisor', sheet_name: sh };
    this.pbOpenInspector(`axis_${candidate}`, 'axis_supervisor');
    this.scheduleNextTickWireRender();
  },

  pbAddEquipmentBundleNode(kindRaw = 'CYLINDER', dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    const kind = String(kindRaw || 'CYLINDER').toUpperCase();
    const usedLower = new Set([
      ...(this.pbAxes || []).map(a => String(a.name || '').toLowerCase()),
      ...(this.pbEquipmentBundles || []).map(b => String(b.bundle_name || '').toLowerCase())
    ]);
    let baseStem = kind === 'PRIMEMOVER' ? 'MainPack' : (kind === 'LOOP' ? 'Zone1' : 'Clamp');
    let candidate = baseStem;
    if (usedLower.has(candidate.toLowerCase())) {
      let idx = 2;
      const pfx = kind === 'PRIMEMOVER' ? 'Mover' : (kind === 'LOOP' ? 'Zone' : 'Clamp');
      while (usedLower.has(`${pfx}${idx}`.toLowerCase())) idx++;
      candidate = `${pfx}${idx}`;
    }
    const sh = this.pbActiveSheet || 'Main Sheet';
    const curCount = (this.pbAxes ? this.pbAxes.length : 0) + (this.pbEquipmentBundles ? this.pbEquipmentBundles.length : 0);
    const px = dropX != null ? this.pbSnap16(dropX) : 608;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(96 + curCount * 224);
    const subMode = kind === 'PRIMEMOVER' ? 'IC_ENGINE' : (kind === 'LOOP' ? 'SSR_PWM_DO' : 'SINGLE_SOLENOID');
    const eb = {
      bundle_name: candidate,
      node_id: `bundle_${candidate}`,
      node_type: 'equipment_bundle',
      bundle_kind: kind,
      sub_mode: subMode,
      owner_block: '',
      sheet_name: sh,
      canvas_x: px,
      canvas_y: py,
      pos_x: px,
      pos_y: py,
      enabled: 1,
      pins: {},
      params: {},
      telemetry: {}
    };
    this.pbNormalizeBundleDraft(eb);
    this.pbDeletedBundles = (this.pbDeletedBundles || []).filter(n => n.toLowerCase() !== candidate.toLowerCase());
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(n => n !== `bundle_${candidate}`);
    this.pbEquipmentBundles.push(eb);
    this.pbNodeCoords[`bundle_${candidate}`] = { x: px, y: py, node_type: 'equipment_bundle', sheet_name: sh };
    this.pbOpenInspector(`bundle_${candidate}`, 'equipment_bundle');
    this.scheduleNextTickWireRender();
  },

  pbAddMechLinkRackNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    let n = (this.pbMechLinkRacks || []).length + 1;
    let aliasNm = `P1AM_RACK_${n}`;
    let nid = `mechlink_p1am_rack_${n}`;
    while ((this.pbMechLinkRacks || []).some(r => r.node_id === nid || String(r.alias_name || '').toUpperCase() === aliasNm)) {
      n++;
      aliasNm = `P1AM_RACK_${n}`;
      nid = `mechlink_p1am_rack_${n}`;
    }
    const sh = this.pbActiveSheet || 'Main Sheet';
    const px = dropX != null ? this.pbSnap16(dropX) : 64;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(96 + (n - 1) * 224);
    const pins = [
      { short_name: 'S1_DI1', label: 'S1 P1-08ND3 DI1', io_type: 'DI', is_input: true, tag: `${aliasNm}.S1_DI1`, value: false, quality_good: false },
      { short_name: 'S1_DI2', label: 'S1 P1-08ND3 DI2', io_type: 'DI', is_input: true, tag: `${aliasNm}.S1_DI2`, value: false, quality_good: false },
      { short_name: 'S1_DI3', label: 'S1 P1-08ND3 DI3', io_type: 'DI', is_input: true, tag: `${aliasNm}.S1_DI3`, value: false, quality_good: false },
      { short_name: 'S2_DO1', label: 'S2 P1-08TD2 DO1', io_type: 'DO', is_input: false, tag: `${aliasNm}.S2_DO1`, value: false, quality_good: false },
      { short_name: 'S3_AI1', label: 'S3 P1-04ADL-1 AI1', io_type: 'AI', is_input: true, tag: `${aliasNm}.S3_AI1`, value: false, num_val: 0, quality_good: false }
    ];
    const axisPorts = [
      { port_key: `ml_axis_${aliasNm}_0`, bus_id: aliasNm, motion_axis_idx: 0, slot_idx: 4, label: 'S4 P1-02AM [AXIS]' }
    ];
    const rack = {
      node_id: nid,
      node_type: 'mechlink_rack',
      sheet_name: sh,
      uid_hex: '',
      alias_name: aliasNm,
      family_name: aliasNm,
      node_model: 'P1AM-200',
      endpoint: `10.42.0.${139 + n}`,
      io_ifname: (this.pbEthDraft.candidate_ifaces && this.pbEthDraft.candidate_ifaces[0]) || 'auto',
      adopted: false,
      online: false,
      has_motion: true,
      title: `MechLink · ${aliasNm}`,
      pins,
      axis_ports: axisPorts
    };
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(x => x !== nid);
    this.pbMechLinkRacks.push(rack);
    this.pbNodeCoords[nid] = { x: px, y: py, node_type: 'mechlink_rack', sheet_name: sh };
    this.pbOpenInspector(nid, 'mechlink_rack');
  },

  pbAddMechMiniNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    let n = (this.pbMechMiniNodes || []).length + 1;
    let aliasNm = `MINI_${n}`;
    let nid = `mech_mini_${n}`;
    while ((this.pbMechMiniNodes || []).some(r => r.node_id === nid || String(r.alias_name || '').toUpperCase() === aliasNm)) {
      n++;
      aliasNm = `MINI_${n}`;
      nid = `mech_mini_${n}`;
    }
    const sh = this.pbActiveSheet || 'Main Sheet';
    const px = dropX != null ? this.pbSnap16(dropX) : 64;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(320 + (n - 1) * 192);
    const pins = [
      { short_name: 'DI_0', label: 'DI_0', io_type: 'DI', is_input: true, tag: `${aliasNm}.DI_0`, value: false, quality_good: false },
      { short_name: 'DI_1', label: 'DI_1', io_type: 'DI', is_input: true, tag: `${aliasNm}.DI_1`, value: false, quality_good: false },
      { short_name: 'DO_0', label: 'DO_0', io_type: 'DO', is_input: false, tag: `${aliasNm}.DO_0`, value: false, quality_good: false },
      { short_name: 'PWM_0', label: 'PWM_0', io_type: 'PWM_OUT', is_input: false, tag: `${aliasNm}.PWM_0`, value: false, num_val: 0, quality_good: false },
      { short_name: 'AI_0', label: 'AI_0', io_type: 'AI', is_input: true, tag: `${aliasNm}.AI_0`, value: false, num_val: 0, quality_good: false }
    ];
    const mm = {
      node_id: nid,
      node_type: 'mech_mini',
      sheet_name: sh,
      uid_hex: '',
      alias_name: aliasNm,
      family_name: aliasNm,
      board_name: 'Controllino / Opta / P1AM',
      endpoint: `10.42.0.${119 + n}`,
      adopted: false,
      online: false,
      title: `Mech-Mini · ${aliasNm}`,
      pins,
      axis_ports: []
    };
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(x => x !== nid);
    this.pbMechMiniNodes.push(mm);
    this.pbNodeCoords[nid] = { x: px, y: py, node_type: 'mech_mini', sheet_name: sh };
    this.pbOpenInspector(nid, 'mech_mini');
  },

  pbAddLocalIoNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    const sh = this.pbActiveSheet || 'Main Sheet';
    if ((this.pbLocalIoNodes || []).length > 0) {
      const existing = this.pbLocalIoNodes[0];
      this.pbSetNodeSheet(existing.node_id, sh);
      if (dropX != null && dropY != null) {
        this.pbNodeCoords[existing.node_id].x = this.pbSnap16(dropX);
        this.pbNodeCoords[existing.node_id].y = this.pbSnap16(dropY);
      }
      this.pbOpenInspector(existing.node_id, 'local_io');
      return;
    }
    this.pbPushUndoSnapshot();
    const nid = 'local_dio_0';
    const px = dropX != null ? this.pbSnap16(dropX) : 64;
    const py = dropY != null ? this.pbSnap16(dropY) : 352;
    const halPoints = (this.state && this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    const pins = halPoints.length > 0
      ? halPoints.map(pt => {
          const pUp = String(pt.point || '').toUpperCase();
          const isIn = (String(pt.direction || '').toUpperCase() === 'IN' || pUp.startsWith('DI') || pUp.startsWith('AI')) && !pUp.startsWith('DO') && !pUp.startsWith('AO');
          const ioT = pt.io_type || (isIn ? 'DI' : 'DO');
          const tag = pt.mirror_global || `${ioT}.${pUp}`;
          return { point: pUp, label: pt.description ? `${pUp} · ${pt.description}` : pUp, io_type: ioT, is_input: isIn, tag, value: Boolean(pt.state), quality_good: true };
        })
      : ['DI_0', 'DI_1', 'DI_2', 'DI_3', 'DO_0', 'DO_1', 'DO_2', 'DO_3'].map(pUp => ({
          point: pUp, label: pUp, io_type: pUp.slice(0, 2), is_input: pUp.startsWith('DI'), tag: `${pUp.slice(0, 2)}.${pUp}`, value: false, quality_good: false
        }));
    const prof = (this.state && this.state.hal_io && this.state.hal_io.mode) || 'Local GPIO';
    const node = {
      node_id: nid,
      node_type: 'local_io',
      sheet_name: sh,
      hal_profile: prof,
      title: `Onboard Digital I/O & Relays (${prof})`,
      pins
    };
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(x => x !== nid);
    this.pbLocalIoNodes.push(node);
    this.pbNodeCoords[nid] = { x: px, y: py, node_type: 'local_io', sheet_name: sh };
    this.pbOpenInspector(nid, 'local_io');
  },

  pbAddRemoteIpNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    let n = (this.pbRemoteDevices || []).length + 1;
    let devNm = `MODBUS_IO_${n}`;
    let nid = `remote_ip_${n}`;
    while ((this.pbRemoteDevices || []).some(r => r.node_id === nid)) {
      n++;
      devNm = `MODBUS_IO_${n}`;
      nid = `remote_ip_${n}`;
    }
    const sh = this.pbActiveSheet || 'Main Sheet';
    const px = dropX != null ? this.pbSnap16(dropX) : 64;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(384 + (n - 1) * 192);
    const defaultPort = (this.pbHostPorts && this.pbHostPorts.length > 0) ? this.pbHostPorts[0].port_id : 'IP:Port';
    const node = {
      node_id: nid,
      node_type: 'remote_ip',
      sheet_name: sh,
      name: devNm,
      family_name: devNm,
      port_binding: defaultPort,
      ip: `192.168.1.${50 + n}`,
      port: 502,
      protocol: 'MODBUS_TCP',
      notes: '',
      pins: [
        { name: 'DI_0', label: 'DI_0 (@0)', addr: '0', io_type: 'DI', is_input: true, tag: `${devNm}.DI_0`, value: false, quality_good: false },
        { name: 'DI_1', label: 'DI_1 (@1)', addr: '1', io_type: 'DI', is_input: true, tag: `${devNm}.DI_1`, value: false, quality_good: false },
        { name: 'DO_0', label: 'DO_0 (@100)', addr: '100', io_type: 'DO', is_input: false, tag: `${devNm}.DO_0`, value: false, quality_good: false }
      ]
    };
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(x => x !== nid);
    this.pbRemoteDevices.push(node);
    this.pbNodeCoords[nid] = { x: px, y: py, node_type: 'remote_ip', sheet_name: sh };
    this.pbOpenInspector(nid, 'remote_ip');
  },

  pbAddPinToRemoteNode(rem) {
    if (!rem) return;
    if (!Array.isArray(rem.pins)) rem.pins = [];
    const rawNm = String((this.pbNewPinDraft && this.pbNewPinDraft.name) || '').toUpperCase().replace(/[^A-Z0-9_]/g, '');
    if (!rawNm) return;
    const ioT = String((this.pbNewPinDraft && this.pbNewPinDraft.io_type) || 'DI').toUpperCase();
    const addr = String((this.pbNewPinDraft && this.pbNewPinDraft.addr) || '').trim();
    const fam = String(rem.name || rem.node_id).toUpperCase().replace(/[^A-Z0-9_]/g, '') || 'MODBUS';
    const tag = `${fam}.${rawNm}`;
    if (rem.pins.some(p => p.name === rawNm || p.tag === tag)) {
      this.showToast(`Pin '${rawNm}' already exists on ${rem.name}`, 'coral');
      return;
    }
    rem.pins.push({
      name: rawNm,
      short_name: rawNm,
      label: addr ? `${rawNm} (@${addr})` : rawNm,
      addr,
      io_type: ioT,
      is_input: (ioT === 'DI' || ioT === 'AI'),
      tag,
      value: false,
      quality_good: false
    });
    const nextIdx = rem.pins.length;
    this.pbNewPinDraft = { name: `${ioT}_${nextIdx}`, io_type: ioT, addr: String(Number(addr || 0) + 1) };
    this.scheduleNextTickWireRender();
  },

  pbRemovePinFromRemoteNode(rem, pinTag) {
    if (!rem || !Array.isArray(rem.pins)) return;
    this.pbPushUndoSnapshot();
    (this.pbAxes || []).forEach(ax => {
      if (ax.pin_home_tag === pinTag) ax.pin_home_tag = '';
      if (ax.pin_lim_neg_tag === pinTag) ax.pin_lim_neg_tag = '';
      if (ax.pin_lim_pos_tag === pinTag) ax.pin_lim_pos_tag = '';
      if (ax.pin_estop_tag === pinTag) ax.pin_estop_tag = '';
      if (ax.pos_feedback_tag === pinTag) ax.pos_feedback_tag = '';
      if (ax.extend_out_tag === pinTag) ax.extend_out_tag = '';
      if (ax.retract_out_tag === pinTag) ax.retract_out_tag = '';
      if (ax.fast_out_tag === pinTag) ax.fast_out_tag = '';
      if (ax.prop_out_tag === pinTag) ax.prop_out_tag = '';
    });
    (this.pbEquipmentBundles || []).forEach(eb => {
      this.pbBundlePinDefs(eb).forEach(pd => {
        if (this.pbBundlePinTag(eb, pd.key) === pinTag) {
          this.pbSetBundlePinTag(eb, pd.key, '');
        }
      });
    });
    this.pbCustomIoWires = (this.pbCustomIoWires || []).filter(cw => cw.from_port !== pinTag && cw.to_port !== pinTag);
    rem.pins = rem.pins.filter(p => p.tag !== pinTag);
    this.scheduleNextTickWireRender();
  },

  pbRefreshRemotePinTags(rem) {
    if (!rem || !Array.isArray(rem.pins)) return;
    const fam = String(rem.name || rem.node_id).toUpperCase().replace(/[^A-Z0-9_]/g, '') || 'MODBUS';
    rem.family_name = fam;
    rem.pins.forEach(p => {
      const pnm = String(p.name || p.short_name || 'PIN').toUpperCase().replace(/[^A-Z0-9_]/g, '');
      p.tag = `${fam}.${pnm}`;
      p.label = p.addr ? `${pnm} (@${p.addr})` : pnm;
    });
    this.scheduleNextTickWireRender();
  },

  async pbAdoptMechLinkFromInspector(rk) {
    if (!rk || !rk.uid_hex) {
      this.showToast('Stage & Deploy or Scan Ports on Dedicated Local I/O to discover live MechLink UID', 'cyan');
      return;
    }
    const alias = String(this.pbAdoptAliasDraft || rk.alias_name || 'p1am_rack_1').trim();
    const res = await this.apiPost('/api/mechlink/adopt', { uid_hex: rk.uid_hex, alias_name: alias });
    if (res && res.ok) {
      await this.loadPatchbayState(true);
      this.showToast(`Adopted MechLink rack '${alias}'!`, 'green');
    } else {
      this.showToast((res && res.error) || 'MechLink adopt failed', 'coral');
    }
  },

  async pbAdoptMechMiniFromInspector(mm) {
    if (!mm || !mm.uid_hex) {
      this.showToast('Click Scan Ports to discover live Mech-Mini UID on Dedicated I/O or USB', 'cyan');
      return;
    }
    const alias = String(this.pbAdoptAliasDraft || mm.alias_name || 'mini_1').trim();
    const res = await this.apiPost('/api/mech_mini/adopt', { uid_hex: mm.uid_hex, alias_name: alias });
    if (res && res.ok) {
      await this.loadPatchbayState(true);
      this.showToast(`Adopted Mech-Mini node '${alias}'!`, 'green');
    } else {
      this.showToast((res && res.error) || 'Mech-Mini adopt failed', 'coral');
    }
  },

  pbDeleteAxisNode(axisName) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    const nid = `axis_${axisName}`;
    this.pbDisconnectAllWiresForNode(nid);
    this.pbAxes = (this.pbAxes || []).filter(a => a.name !== axisName);
    if (!this.pbDeletedAxes.includes(axisName)) {
      this.pbDeletedAxes.push(axisName);
    }
    delete this.pbNodeCoords[nid];
    if (!this.pbDeletedNodes.includes(nid)) this.pbDeletedNodes.push(nid);
    if (this.pbSelectedNodeId === nid) {
      this.pbInspectorOpen = false;
      this.pbSelectedNodeId = '';
    }
    this.scheduleNextTickWireRender();
    this.showToast(`Deleted Axis Bundle 'g.bundles.${axisName}' (Ctrl+Z or Undo to restore)`, 'cyan');
  },

  pbDeleteEquipmentBundleNode(bundleName) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    const nid = `bundle_${bundleName}`;
    this.pbDisconnectAllWiresForNode(nid);
    this.pbEquipmentBundles = (this.pbEquipmentBundles || []).filter(b => b.bundle_name !== bundleName);
    if (!this.pbDeletedBundles.includes(bundleName)) {
      this.pbDeletedBundles.push(bundleName);
    }
    delete this.pbNodeCoords[nid];
    if (!this.pbDeletedNodes.includes(nid)) this.pbDeletedNodes.push(nid);
    if (this.pbSelectedNodeId === nid) {
      this.pbInspectorOpen = false;
      this.pbSelectedNodeId = '';
    }
    this.scheduleNextTickWireRender();
    this.showToast(`Deleted Equipment Bundle 'g.bundles.${bundleName}' (Ctrl+Z or Undo to restore)`, 'cyan');
  },

  pbDeleteRemoteNode(nodeId) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    this.pbDisconnectAllWiresForNode(nodeId);
    const rem = (this.pbRemoteDevices || []).find(r => r.node_id === nodeId);
    const label = (rem && rem.name) ? rem.name : nodeId;
    this.pbRemoteDevices = (this.pbRemoteDevices || []).filter(r => r.node_id !== nodeId);
    delete this.pbNodeCoords[nodeId];
    if (!this.pbDeletedNodes.includes(nodeId)) this.pbDeletedNodes.push(nodeId);
    if (this.pbSelectedNodeId === nodeId) {
      this.pbInspectorOpen = false;
      this.pbSelectedNodeId = '';
    }
    this.scheduleNextTickWireRender();
    this.showToast(`Deleted node '${label}' (Ctrl+Z or Undo to restore)`, 'cyan');
  },

  // --------------------------------------------------------------------------
  // Double-Click Inspector Drawer & Mechanical Ratio Calculator
  // --------------------------------------------------------------------------

  pbOpenInspector(nodeId, kind) {
    this.stopPatchbayFlickListen();
    const sh = this.pbNodeSheet(nodeId);
    if (sh && sh !== this.pbActiveSheet) {
      this.pbActiveSheet = sh;
    }
    this.pbSelectedWireId = '';
    this.pbSelectedNodeId = nodeId;
    this.pbInspectorKind = kind;
    this.pbInspectorOpen = true;
    if (kind === 'axis_supervisor') {
      const ax = this.pbSelectedAxis();
      if (ax) {
        if (!ax.drive_mode) ax.drive_mode = 'CIA402';
        this.pbAxisNameDraft = ax.name;
        if (!ax.drive_steps_per_rev || ax.drive_steps_per_rev <= 0) {
          const drv = (this.pbDrives || []).find(d => d.motion_axis_idx === ax.motion_axis_idx);
          ax.drive_steps_per_rev = (drv && drv.steps_per_rev > 0) ? drv.steps_per_rev : (this.pbEthDraft.steps_per_rev || 10000);
        }
      }
    } else if (kind === 'equipment_bundle') {
      const eb = this.pbSelectedBundle();
      if (eb) {
        this.pbNormalizeBundleDraft(eb);
        this.pbBundleNameDraft = eb.bundle_name;
      }
    } else if (kind === 'mechlink_rack') {
      const rk = this.pbSelectedMechLink();
      this.pbAdoptAliasDraft = (rk && rk.alias_name) || 'p1am_rack_1';
    } else if (kind === 'mech_mini') {
      const mm = this.pbSelectedMechMini();
      this.pbAdoptAliasDraft = (mm && mm.alias_name) || 'mini_1';
    }
    this.scheduleNextTickWireRender();
  },

  pbSelectedDrive() {
    return (this.pbDrives || []).find(d => d.node_id === this.pbSelectedNodeId) || null;
  },

  pbSelectedAxis() {
    if (!this.pbSelectedNodeId || !this.pbSelectedNodeId.startsWith('axis_')) return null;
    const nm = this.pbSelectedNodeId.slice(5);
    return (this.pbAxes || []).find(a => a.name === nm) || null;
  },

  pbSelectedBundle() {
    if (!this.pbSelectedNodeId || !this.pbSelectedNodeId.startsWith('bundle_')) return null;
    const nm = this.pbSelectedNodeId.slice(7);
    return (this.pbEquipmentBundles || []).find(b => b.bundle_name === nm) || null;
  },

  pbSelectedRemote() {
    return (this.pbRemoteDevices || []).find(r => r.node_id === this.pbSelectedNodeId) || null;
  },

  pbSelectedMechLink() {
    return (this.pbMechLinkRacks || []).find(r => r.node_id === this.pbSelectedNodeId) || null;
  },

  pbSelectedMechMini() {
    return (this.pbMechMiniNodes || []).find(r => r.node_id === this.pbSelectedNodeId) || null;
  },

  pbSelectedLocalIo() {
    return (this.pbLocalIoNodes || []).find(r => r.node_id === this.pbSelectedNodeId) || null;
  },

  pbSelectedParport() {
    return (this.pbParportNodes || []).find(r => r.node_id === this.pbSelectedNodeId) || null;
  },

  pbSelectedComedi() {
    return (this.pbComediNodes || []).find(r => r.node_id === this.pbSelectedNodeId) || null;
  },

  pbSelectedMechDriverEdge() {
    return (this.pbMechDriverEdgeNodes || []).find(r => r.node_id === this.pbSelectedNodeId) || null;
  },

  pbNormalizeParportDraft(pn) {
    if (!pn) return;
    if (!pn.meta || typeof pn.meta !== 'object') pn.meta = {};
    const m = pn.meta;
    if (m.port_index == null) m.port_index = 0;
    if (!m.tag_prefix) m.tag_prefix = pn.family_name || `LPT${m.port_index}`;
    if (!m.port_mode) m.port_mode = pn.port_mode || 'SPP_OUT';
    if (!m.dev_path) m.dev_path = pn.dev_path || `/dev/parport${m.port_index}`;
    if (!m.enc0 || typeof m.enc0 !== 'object') {
      m.enc0 = { enabled: false, pin_a_di: 0, pin_b_di: 1, pin_z_di: -1, scale_per_count: 1.0 };
    }
    if (!m.enc1 || typeof m.enc1 !== 'object') {
      m.enc1 = { enabled: false, pin_a_di: 2, pin_b_di: 3, pin_z_di: -1, scale_per_count: 1.0 };
    }
    this.pbRebuildParportPins(pn);
  },

  pbRebuildParportPins(pn) {
    if (!pn || !pn.meta) return;
    const m = pn.meta;
    const pfx = String(m.tag_prefix || 'LPT0').trim().toUpperCase().replace(/[^A-Z0-9_]/g, '') || 'LPT0';
    m.tag_prefix = pfx;
    const mode = String(m.port_mode || 'SPP_OUT').toUpperCase();
    m.port_mode = mode;
    pn.family_name = pfx;
    pn.port_mode = mode;
    pn.dev_path = m.dev_path || `/dev/parport${m.port_index || 0}`;
    pn.title = `Parallel Port · ${pfx} (${mode})`;
    const diCnt = mode === 'PS2_BYTE_IN' ? 13 : (mode === 'EPP_BIDIR' ? 8 : 5);
    const doCnt = mode === 'PS2_BYTE_IN' ? 4 : (mode === 'EPP_BIDIR' ? 8 : 12);
    const oldMap = {};
    (pn.pins || []).forEach(p => { oldMap[p.tag] = p; });
    const pins = [];
    for (let i = 0; i < diCnt; i++) {
      const fq = `${pfx}.DI_${i}`;
      const prev = oldMap[fq];
      pins.push({ tag: fq, short_name: `DI_${i}`, label: `DI_${i}`, io_type: 'DI', is_input: true, value: Boolean(prev && prev.value), num_val: Number((prev && prev.num_val) || 0), quality_good: true });
    }
    for (let i = 0; i < doCnt; i++) {
      const fq = `${pfx}.DO_${i}`;
      const prev = oldMap[fq];
      pins.push({ tag: fq, short_name: `DO_${i}`, label: `DO_${i}`, io_type: 'DO', is_input: false, value: Boolean(prev && prev.value), num_val: Number((prev && prev.num_val) || 0), quality_good: true });
    }
    if (m.enc0 && m.enc0.enabled) {
      const fq = `${pfx}.ENC0_POS`;
      const prev = oldMap[fq];
      pins.push({ tag: fq, short_name: 'ENC0_POS', label: 'MPG 0 Pos', io_type: 'AI', is_input: true, value: false, num_val: Number((prev && prev.num_val) || 0), quality_good: true });
    }
    if (m.enc1 && m.enc1.enabled) {
      const fq = `${pfx}.ENC1_POS`;
      const prev = oldMap[fq];
      pins.push({ tag: fq, short_name: 'ENC1_POS', label: 'MPG 1 Pos', io_type: 'AI', is_input: true, value: false, num_val: Number((prev && prev.num_val) || 0), quality_good: true });
    }
    pn.pins = pins;
    this.scheduleNextTickWireRender();
  },

  pbAddParportCardNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    let idx = (this.pbParportNodes || []).length;
    while ((this.pbParportNodes || []).some(n => n.node_id === `parport_lpt${idx}`)) idx++;
    const nid = `parport_lpt${idx}`;
    const sh = this.pbActiveSheet || 'Main Sheet';
    const px = dropX != null ? this.pbSnap16(dropX) : 64;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(128 + idx * 256);
    const pn = {
      node_id: nid,
      node_type: 'parport_card',
      sheet_name: sh,
      pos_x: px,
      pos_y: py,
      meta: {
        port_index: idx,
        tag_prefix: `LPT${idx}`,
        port_mode: 'PS2_BYTE_IN',
        dev_path: `/dev/parport${idx}`,
        enc0: { enabled: true, pin_a_di: 0, pin_b_di: 1, pin_z_di: -1, scale_per_count: 0.03125 },
        enc1: { enabled: false, pin_a_di: 2, pin_b_di: 3, pin_z_di: -1, scale_per_count: 1.0 }
      },
      pins: []
    };
    this.pbNormalizeParportDraft(pn);
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(n => n !== nid);
    this.pbParportNodes.push(pn);
    this.pbNodeCoords[nid] = { x: px, y: py, node_type: 'parport_card', sheet_name: sh };
    this.pbOpenInspector(nid, 'parport_card');
  },

  pbNormalizeComediDraft(cn) {
    if (!cn) return;
    if (!cn.meta || typeof cn.meta !== 'object') cn.meta = {};
    const m = cn.meta;
    if (m.minor_index == null) m.minor_index = 0;
    if (!m.tag_prefix) m.tag_prefix = cn.family_name || `DAQ${m.minor_index}`;
    if (!m.board_name) m.board_name = cn.board_name || 'PCI-1752 (64-ch Isolated DO)';
    if (!m.dev_path) m.dev_path = cn.dev_path || `/dev/comedi${m.minor_index}`;
    if (m.di_count == null) m.di_count = 0;
    if (m.do_count == null) m.do_count = 16;
    if (m.ai_count == null) m.ai_count = 0;
    if (m.ao_count == null) m.ao_count = 0;
    if (m.cnt_count == null) m.cnt_count = 0;
    this.pbRebuildComediPins(cn);
  },

  pbRebuildComediPins(cn) {
    if (!cn || !cn.meta) return;
    const m = cn.meta;
    const pfx = String(m.tag_prefix || 'DAQ0').trim().toUpperCase().replace(/[^A-Z0-9_]/g, '') || 'DAQ0';
    m.tag_prefix = pfx;
    cn.family_name = pfx;
    cn.board_name = m.board_name || 'Comedi PCI/PCIe DAQ';
    cn.dev_path = m.dev_path || `/dev/comedi${m.minor_index || 0}`;
    cn.title = `Comedi · ${pfx} (${cn.board_name})`;
    const oldMap = {};
    (cn.pins || []).forEach(p => { oldMap[p.tag] = p; });
    const pins = [];
    const addRange = (cnt, ioT, isIn, prefixLbl) => {
      const n = Math.min(64, Math.max(0, Math.round(Number(cnt || 0))));
      for (let i = 0; i < n; i++) {
        const sn = ioT === 'CNT' ? `CNT${i}_POS` : `${ioT}_${i}`;
        const fq = `${pfx}.${sn}`;
        const prev = oldMap[fq];
        pins.push({ tag: fq, short_name: sn, label: `${prefixLbl} ${i}`, io_type: ioT === 'CNT' ? 'AI' : ioT, is_input: isIn, value: Boolean(prev && prev.value), num_val: Number((prev && prev.num_val) || 0), quality_good: true });
      }
    };
    addRange(m.di_count, 'DI', true, 'DI');
    addRange(m.do_count, 'DO', false, 'DO');
    addRange(m.ai_count, 'AI', true, 'AI');
    addRange(m.ao_count, 'AO', false, 'AO');
    addRange(m.cnt_count, 'CNT', true, 'CNT');
    cn.pins = pins;
    this.scheduleNextTickWireRender();
  },

  pbAddComediCardNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    let idx = (this.pbComediNodes || []).length;
    while ((this.pbComediNodes || []).some(n => n.node_id === `comedi_daq${idx}`)) idx++;
    const nid = `comedi_daq${idx}`;
    const sh = this.pbActiveSheet || 'Main Sheet';
    const px = dropX != null ? this.pbSnap16(dropX) : 64;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(160 + idx * 256);
    const cn = {
      node_id: nid,
      node_type: 'comedi_card',
      sheet_name: sh,
      pos_x: px,
      pos_y: py,
      meta: {
        minor_index: idx,
        tag_prefix: `DAQ${idx}`,
        board_name: 'Advantech PCI-1752',
        dev_path: `/dev/comedi${idx}`,
        di_count: 0,
        do_count: 16,
        ai_count: 0,
        ao_count: 0,
        cnt_count: 0
      },
      pins: []
    };
    this.pbNormalizeComediDraft(cn);
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(n => n !== nid);
    this.pbComediNodes.push(cn);
    this.pbNodeCoords[nid] = { x: px, y: py, node_type: 'comedi_card', sheet_name: sh };
    this.pbOpenInspector(nid, 'comedi_card');
  },

  pbNormalizeEdgeNodeDraft(en) {
    if (!en) return;
    if (!en.meta || typeof en.meta !== 'object') en.meta = {};
    const m = en.meta;
    if (!m.tag_prefix) m.tag_prefix = en.family_name || 'EGW0';
    if (!m.host_ip) m.host_ip = en.host_ip || '192.0.2.210';
    if (m.port == null) m.port = Number(en.port || 12110);
    if (m.auth_token == null) m.auth_token = '';
    if (m.comms_watchdog_ms == null) m.comms_watchdog_ms = 100;
    if (!Array.isArray(m.pin_modes) || m.pin_modes.length < 8) {
      m.pin_modes = ['DI', 'DI', 'DI', 'DI', 'DO', 'DO', 'DO', 'DO'];
    }
    if (!Array.isArray(m.reflexes)) m.reflexes = [];
    this.pbRebuildEdgeNodePins(en);
  },

  pbRebuildEdgeNodePins(en) {
    if (!en || !en.meta) return;
    const m = en.meta;
    const pfx = String(m.tag_prefix || 'EGW0').trim().toUpperCase().replace(/[^A-Z0-9_]/g, '') || 'EGW0';
    m.tag_prefix = pfx;
    en.family_name = pfx;
    en.host_ip = m.host_ip || '192.0.2.210';
    en.port = Number(m.port || 12110);
    en.title = `EGW-3001 · ${pfx} (${en.host_ip}:${en.port})`;
    const oldMap = {};
    (en.pins || []).forEach(p => { oldMap[p.tag] = p; });
    const pins = [];
    for (let i = 0; i < 8; i++) {
      const ioT = String(m.pin_modes[i] || 'DI').toUpperCase();
      if (ioT === 'UNUSED' || ioT === 'DISABLED') continue;
      const isIn = ioT === 'DI' || ioT === 'AI';
      const fq = `${pfx}.IO_${i}`;
      const prev = oldMap[fq];
      pins.push({ tag: fq, short_name: `IO_${i}`, label: `IO_${i} (${ioT})`, io_type: ioT, is_input: isIn, value: Boolean(prev && prev.value), num_val: Number((prev && prev.num_val) || 0), quality_good: Boolean(prev ? prev.quality_good : en.online) });
    }
    for (let u = 0; u < 2; u++) {
      const fq = `${pfx}.UART${u}_RX`;
      const prev = oldMap[fq];
      pins.push({ tag: fq, short_name: `UART${u}_RX`, label: `UART${u} RX`, io_type: 'AI', is_input: true, value: false, num_val: Number((prev && prev.num_val) || 0), quality_good: Boolean(prev ? prev.quality_good : en.online) });
    }
    en.pins = pins;
    this.scheduleNextTickWireRender();
  },

  pbAddMechDriverEdgeNode(dropX = null, dropY = null) {
    if (this.canEdit && !this.canEdit()) return;
    this.pbPushUndoSnapshot();
    let idx = (this.pbMechDriverEdgeNodes || []).length;
    while ((this.pbMechDriverEdgeNodes || []).some(n => n.node_id === `mech_driver_egw${idx}`)) idx++;
    const nid = `mech_driver_egw${idx}`;
    const sh = this.pbActiveSheet || 'Main Sheet';
    const px = dropX != null ? this.pbSnap16(dropX) : 64;
    const py = dropY != null ? this.pbSnap16(dropY) : this.pbSnap16(192 + idx * 256);
    const disc = (this.pbDiscoveredEdgeNodes || [])[0] || null;
    const en = {
      node_id: nid,
      node_type: 'mech_driver_edge',
      sheet_name: sh,
      pos_x: px,
      pos_y: py,
      online: Boolean(disc),
      meta: {
        tag_prefix: `EGW${idx}`,
        host_ip: (disc && disc.host_ip) ? disc.host_ip : '192.0.2.210',
        port: (disc && disc.port) ? Number(disc.port) : 12110,
        auth_token: '',
        comms_watchdog_ms: 100,
        pin_modes: ['DI', 'DI', 'DI', 'DI', 'DO', 'DO', 'DO', 'DO'],
        reflexes: []
      },
      pins: []
    };
    this.pbNormalizeEdgeNodeDraft(en);
    this.pbDeletedNodes = (this.pbDeletedNodes || []).filter(n => n !== nid);
    this.pbMechDriverEdgeNodes.push(en);
    this.pbNodeCoords[nid] = { x: px, y: py, node_type: 'mech_driver_edge', sheet_name: sh };
    this.pbOpenInspector(nid, 'mech_driver_edge');
  },

  pbAddEdgeReflexRule(en) {
    if (!en || !en.meta) return;
    if (!Array.isArray(en.meta.reflexes)) en.meta.reflexes = [];
    if (en.meta.reflexes.length >= 16) {
      this.showToast('Maximum 16 autonomous edge reflex rules per node', 'amber');
      return;
    }
    en.meta.reflexes.push({
      enabled: true,
      src_pin: 0,
      src_op: 'HIGH',
      threshold: 0.5,
      dst_pin: 4,
      dst_action: 'FORCE_LOW',
      dst_value: 0.0,
      hold_ms: 0
    });
  },

  pbRemoveEdgeReflexRule(en, rIdx) {
    if (!en || !en.meta || !Array.isArray(en.meta.reflexes)) return;
    en.meta.reflexes.splice(rIdx, 1);
  },

  pbOwnerBlockOptions() {
    const opts = [{ value: '', label: 'Any Block (Shared / Legacy RW)' }];
    ((this.state && Array.isArray(this.state.blocks)) ? this.state.blocks : []).forEach(b => {
      if (b && b.name) opts.push({ value: b.name, label: `${b.name} (Single-Writer)` });
    });
    return opts;
  },

  pbAvailableBusIds() {
    const set = new Set(['ECAT', 'CAN0', 'RS485']);
    (this.pbMechLinkRacks || []).forEach(rk => {
      if (rk && rk.family_name) set.add(String(rk.family_name).toUpperCase());
    });
    (this.pbMechMiniNodes || []).forEach(mm => {
      if (mm && mm.family_name) set.add(String(mm.family_name).toUpperCase());
    });
    return Array.from(set);
  },

  pbOnAxisDriveModeChanged(ax) {
    if (!ax) return;
    const dm = String(ax.drive_mode || 'CIA402').toUpperCase();
    ax.drive_mode = dm;
    if (dm !== 'CIA402') {
      if (ax.pos_feedback_scale == null || ax.pos_feedback_scale === 0) ax.pos_feedback_scale = 1.0;
      if (ax.pos_feedback_offset == null) ax.pos_feedback_offset = 0.0;
      if (ax.in_pos_band == null) ax.in_pos_band = dm === 'MOTOR_PWM_DIR' ? 0.03125 : 0.015;
      if (ax.approach_window == null) ax.approach_window = dm === 'MOTOR_PWM_DIR' ? 1.5 : 0.250;
      if (ax.stall_timeout_ms == null) ax.stall_timeout_ms = dm === 'MOTOR_PWM_DIR' ? 1000 : 2000;
      if (ax.prop_kp == null) ax.prop_kp = 25.0;
      if (ax.min_pwm_pct == null) ax.min_pwm_pct = 12.0;
      if (ax.max_pwm_pct == null) ax.max_pwm_pct = 100.0;
      if (ax.dir_deadtime_ms == null) ax.dir_deadtime_ms = 25;
    }
    this.scheduleNextTickWireRender();
  },

  pbCommitAxisRename() {
    const ax = this.pbSelectedAxis();
    if (!ax) return;
    let clean = String(this.pbAxisNameDraft || '').toUpperCase().replace(/[^A-Z0-9_]/g, '');
    if (!clean) {
      this.pbAxisNameDraft = ax.name;
      return;
    }
    if (/^[0-9]/.test(clean)) clean = 'A' + clean;
    clean = clean.slice(0, 28);
    if (clean === ax.name) {
      this.pbAxisNameDraft = ax.name;
      return;
    }
    if ((this.pbAxes || []).some(other => other !== ax && other.name.toLowerCase() === clean.toLowerCase()) ||
        (this.pbEquipmentBundles || []).some(b => b.bundle_name.toLowerCase() === clean.toLowerCase())) {
      this.showToast(`Bundle/Axis '${clean}' already exists`, 'coral');
      this.pbAxisNameDraft = ax.name;
      return;
    }
    const oldName = ax.name;
    const oldNodeId = `axis_${oldName}`;
    const newNodeId = `axis_${clean}`;
    if (!this.pbDeletedAxes.includes(oldName)) this.pbDeletedAxes.push(oldName);
    if (!this.pbDeletedNodes.includes(oldNodeId)) this.pbDeletedNodes.push(oldNodeId);
    const prevCoord = this.pbNodeCoords[oldNodeId] || { x: 576, y: 64, node_type: 'axis_supervisor', sheet_name: this.pbActiveSheet || 'Main Sheet' };
    delete this.pbNodeCoords[oldNodeId];
    this.pbNodeCoords[newNodeId] = prevCoord;
    ax.name = clean;
    ax.node_id = newNodeId;
    this.pbSelectedNodeId = newNodeId;
    this.pbAxisNameDraft = clean;
    this.scheduleNextTickWireRender();
  },

  pbCommitBundleRename() {
    const eb = this.pbSelectedBundle();
    if (!eb) return;
    let clean = String(this.pbBundleNameDraft || '').replace(/[^a-zA-Z0-9_]/g, '');
    if (!clean) {
      this.pbBundleNameDraft = eb.bundle_name;
      return;
    }
    if (/^[0-9]/.test(clean)) clean = 'B' + clean;
    clean = clean.slice(0, 28);
    if (clean === eb.bundle_name) {
      this.pbBundleNameDraft = eb.bundle_name;
      return;
    }
    if ((this.pbEquipmentBundles || []).some(other => other !== eb && other.bundle_name.toLowerCase() === clean.toLowerCase()) ||
        (this.pbAxes || []).some(a => a.name.toLowerCase() === clean.toLowerCase())) {
      this.showToast(`Bundle '${clean}' already exists`, 'coral');
      this.pbBundleNameDraft = eb.bundle_name;
      return;
    }
    const oldName = eb.bundle_name;
    const oldNodeId = `bundle_${oldName}`;
    const newNodeId = `bundle_${clean}`;
    if (!this.pbDeletedBundles.includes(oldName)) this.pbDeletedBundles.push(oldName);
    if (!this.pbDeletedNodes.includes(oldNodeId)) this.pbDeletedNodes.push(oldNodeId);
    const prevCoord = this.pbNodeCoords[oldNodeId] || { x: 608, y: 144, node_type: 'equipment_bundle', sheet_name: this.pbActiveSheet || 'Main Sheet' };
    delete this.pbNodeCoords[oldNodeId];
    this.pbNodeCoords[newNodeId] = prevCoord;
    eb.bundle_name = clean;
    eb.node_id = newNodeId;
    this.pbSelectedNodeId = newNodeId;
    this.pbBundleNameDraft = clean;
    this.scheduleNextTickWireRender();
  },

  pbBundleSubModeOptions(kind) {
    const k = String(kind || 'CYLINDER').toUpperCase();
    if (k === 'PRIMEMOVER') {
      return [
        { value: 'IC_ENGINE', label: 'IC_ENGINE — Gas/Diesel Engine (e.g. Honda iGX800)' },
        { value: 'VFD_MOTOR', label: 'VFD_MOTOR — AC VFD Spindle / Pump Motor' }
      ];
    }
    if (k === 'LOOP') {
      return [
        { value: 'SSR_PWM_DO', label: 'SSR_PWM_DO — Time-Proportioning SSR Heater' },
        { value: 'ANALOG_AO', label: 'ANALOG_AO — Continuous 0..100% Analog Valve/Drive' }
      ];
    }
    return [
      { value: 'SINGLE_SOLENOID', label: 'SINGLE_SOLENOID — Spring-Return 1-Coil' },
      { value: 'DOUBLE_SOLENOID', label: 'DOUBLE_SOLENOID — 2-Coil Hold or Detent Pulse' }
    ];
  },

  pbNormalizeBundleDraft(eb) {
    if (!eb) return;
    const k = String(eb.bundle_kind || 'CYLINDER').toUpperCase();
    eb.bundle_kind = (k === 'PRIMEMOVER' || k === 'LOOP') ? k : 'CYLINDER';
    const opts = this.pbBundleSubModeOptions(eb.bundle_kind);
    if (!opts.some(o => o.value === eb.sub_mode)) {
      eb.sub_mode = opts[0].value;
    }
    if (eb.enabled == null) eb.enabled = 1;
    if (!eb.pins || typeof eb.pins !== 'object') {
      try { eb.pins = eb.pins_json ? JSON.parse(eb.pins_json) : {}; } catch (e) { eb.pins = {}; }
    }
    if (!eb.params || typeof eb.params !== 'object') {
      try { eb.params = eb.params_json ? JSON.parse(eb.params_json) : {}; } catch (e) { eb.params = {}; }
    }
    const p = eb.params;
    if (eb.bundle_kind === 'CYLINDER') {
      if (p.hold_coil === undefined) p.hold_coil = true;
      if (p.pulse_ms == null) p.pulse_ms = 250;
      if (p.stroke_timeout_ms == null) p.stroke_timeout_ms = 3000;
      if (p.confirm_dwell_ms == null) p.confirm_dwell_ms = 250;
      if (!p.safe_state) p.safe_state = eb.sub_mode === 'DOUBLE_SOLENOID' ? 'RELEASE' : 'RETRACT';
      if (p.sim_stroke_ms == null) p.sim_stroke_ms = 250;
      if (!p.alias_pair) p.alias_pair = 'NONE';
      if (p.extend_is_primary === undefined) p.extend_is_primary = true;
    } else if (eb.bundle_kind === 'PRIMEMOVER') {
      const isVfd = eb.sub_mode === 'VFD_MOTOR';
      if (p.crank_disengage_rpm == null) p.crank_disengage_rpm = 650;
      if (p.pre_start_ms == null) p.pre_start_ms = isVfd ? 0 : 300;
      if (p.max_crank_ms == null) p.max_crank_ms = 4000;
      if (p.idle_rpm == null) p.idle_rpm = isVfd ? 600 : 1400;
      if (p.min_rpm == null) p.min_rpm = isVfd ? 0 : 1400;
      if (p.max_rpm == null) p.max_rpm = 3600;
      if (p.warmup_ms == null) p.warmup_ms = isVfd ? 0 : 1000;
      if (p.oil_grace_ms == null) p.oil_grace_ms = isVfd ? 200 : 1500;
      if (p.cooldown_ms == null) p.cooldown_ms = 0;
      if (p.max_temp == null) p.max_temp = 125;
      if (p.rpm_band_tol == null) p.rpm_band_tol = 75;
      if (p.slew_rpm_per_sec == null) p.slew_rpm_per_sec = 2500;
      if (p.run_confirm_ms == null) p.run_confirm_ms = 500;
    } else {
      if (p.sample_ms == null) p.sample_ms = 50;
      if (p.pwm_period_ms == null) p.pwm_period_ms = 1000;
      if (p.band_tol == null) p.band_tol = 1.0;
      if (p.sensor_min_fault == null) p.sensor_min_fault = -50.0;
      if (p.sensor_max_fault == null) p.sensor_max_fault = 600.0;
      if (p.high_limit_trip == null) p.high_limit_trip = 500.0;
      if (p.out_min == null) p.out_min = 0.0;
      if (p.out_max == null) p.out_max = 100.0;
      if (p.default_setpoint == null) p.default_setpoint = 0.0;
      if (p.default_kp == null) p.default_kp = 4.0;
      if (p.default_ki == null) p.default_ki = 0.8;
      if (p.default_kd == null) p.default_kd = 0.0;
      if (p.reverse_acting === undefined) p.reverse_acting = false;
    }
  },

  pbOnBundleKindChanged(eb) {
    if (!eb) return;
    eb.pins = {};
    eb.params = {};
    this.pbNormalizeBundleDraft(eb);
    this.scheduleNextTickWireRender();
  },

  pbOnBundleSubModeChanged(eb) {
    if (!eb) return;
    this.pbNormalizeBundleDraft(eb);
    this.scheduleNextTickWireRender();
  },

  pbBundleSubBadge(eb) {
    if (!eb) return '';
    if (eb.bundle_kind === 'PRIMEMOVER') return eb.sub_mode === 'VFD_MOTOR' ? 'VFD MOTOR' : 'IC ENGINE';
    if (eb.bundle_kind === 'LOOP') return eb.sub_mode === 'ANALOG_AO' ? 'ANALOG AO' : 'SSR PID';
    return eb.sub_mode === 'DOUBLE_SOLENOID' ? '2-COIL CYL' : '1-COIL CYL';
  },

  pbBundleCardTheme(eb) {
    const k = eb ? eb.bundle_kind : 'CYLINDER';
    if (k === 'PRIMEMOVER') {
      return {
        selectedBorder: 'border-gh-amber shadow-[0_0_20px_rgba(245,158,11,0.25)]',
        idleBorder: 'border-gh-steel hover:border-gh-amber/70',
        headerCls: 'bg-[#1b1207] border-amber-500/35',
        dotCls: 'bg-gh-amber',
        titleCls: 'text-gh-amber',
        badgeCls: 'border-amber-500/40 text-gh-amber'
      };
    }
    if (k === 'LOOP') {
      return {
        selectedBorder: 'border-gh-purple shadow-[0_0_20px_rgba(210,168,255,0.25)]',
        idleBorder: 'border-gh-steel hover:border-gh-purple/70',
        headerCls: 'bg-[#170e26] border-purple-500/35',
        dotCls: 'bg-gh-purple',
        titleCls: 'text-gh-purple',
        badgeCls: 'border-purple-500/40 text-gh-purple'
      };
    }
    return {
      selectedBorder: 'border-teal-400 shadow-[0_0_20px_rgba(45,212,191,0.25)]',
      idleBorder: 'border-gh-steel hover:border-teal-400/70',
      headerCls: 'bg-[#081b1d] border-teal-500/35',
      dotCls: 'bg-teal-400',
      titleCls: 'text-teal-300',
      badgeCls: 'border-teal-500/40 text-teal-300'
    };
  },

  pbBundlePinDefs(eb) {
    if (!eb) return [];
    if (eb.bundle_kind === 'PRIMEMOVER') {
      const list = [
        { key: 'run_do', label: eb.sub_mode === 'VFD_MOTOR' ? 'VFD Run DO' : 'Ignition / Run DO', badge: 'DO', isOutput: true, allowInvert: true, placeholder: 'e.g. P1AM.S2_DO1' }
      ];
      if (eb.sub_mode === 'IC_ENGINE' || this.pbBundlePinTag(eb, 'crank_do')) {
        list.push({ key: 'crank_do', label: 'Starter Crank DO', badge: 'DO', isOutput: true, allowInvert: true, placeholder: 'e.g. P1AM.S2_DO2' });
      }
      list.push(
        { key: 'rpm_cmd_out', label: 'Target RPM Out', badge: 'AO', isOutput: true, allowInvert: false, placeholder: 'e.g. CAN0.J1939_RPM_CMD' },
        { key: 'rpm_actual_in', label: 'Actual RPM In', badge: 'AI', isOutput: false, allowInvert: false, placeholder: 'e.g. CAN0.J1939_RPM_ACT' },
        { key: 'oil_ok_di', label: eb.sub_mode === 'VFD_MOTOR' ? 'VFD Ready DI' : 'Oil Pressure OK DI', badge: 'DI', isOutput: false, allowInvert: true, placeholder: 'e.g. P1AM.S1_DI1' },
        { key: 'temp_in', label: 'Coolant / Drive Temp', badge: 'AI', isOutput: false, allowInvert: false, placeholder: 'e.g. P1AM.S3_AI1' },
        { key: 'fault_di', label: 'ECU / VFD Fault DI', badge: 'DI', isOutput: false, allowInvert: true, placeholder: 'Optional fault input' }
      );
      return list;
    }
    if (eb.bundle_kind === 'LOOP') {
      const list = [
        { key: 'pv_in', label: 'Process Variable AI', badge: 'AI', isOutput: false, allowInvert: false, placeholder: 'e.g. P1AM.S3_AI1' }
      ];
      if (eb.sub_mode === 'SSR_PWM_DO' || this.pbBundlePinTag(eb, 'ssr_out_do')) {
        list.push({ key: 'ssr_out_do', label: 'SSR Heater Out DO', badge: 'DO', isOutput: true, allowInvert: true, placeholder: 'e.g. P1AM.S2_DO1' });
      }
      if (eb.sub_mode === 'ANALOG_AO' || this.pbBundlePinTag(eb, 'mv_out_ao')) {
        list.push({ key: 'mv_out_ao', label: 'Modulating Out AO', badge: 'AO', isOutput: true, allowInvert: false, placeholder: 'e.g. P1AM.S4_AO1' });
      }
      list.push({ key: 'enable_di', label: 'HW Permissive DI', badge: 'DI', isOutput: false, allowInvert: true, placeholder: 'Optional safety permissive' });
      return list;
    }
    const cylList = [
      { key: 'extend_do', label: 'Extend Coil DO', badge: 'DO', isOutput: true, allowInvert: true, placeholder: 'e.g. P1AM.S2_DO1' }
    ];
    if (eb.sub_mode === 'DOUBLE_SOLENOID' || this.pbBundlePinTag(eb, 'retract_do')) {
      cylList.push({ key: 'retract_do', label: 'Retract Coil DO', badge: 'DO', isOutput: true, allowInvert: true, placeholder: 'e.g. P1AM.S2_DO2' });
    }
    cylList.push(
      { key: 'extended_di', label: 'Extended Reed DI', badge: 'DI', isOutput: false, allowInvert: true, placeholder: 'e.g. P1AM.S1_DI1' },
      { key: 'retracted_di', label: 'Retracted Reed DI', badge: 'DI', isOutput: false, allowInvert: true, placeholder: 'e.g. P1AM.S1_DI2' },
      { key: 'permissive_di', label: 'Air / Hyd Pressure DI', badge: 'DI', isOutput: false, allowInvert: true, placeholder: 'Optional pressure OK switch' }
    );
    return cylList;
  },

  pbBundlePinTag(eb, key) {
    if (!eb || !eb.pins || !eb.pins[key]) return '';
    const v = eb.pins[key];
    if (typeof v === 'string') return v.trim();
    return String(v.tag || '').trim();
  },

  pbBundlePinInverted(eb, key) {
    if (!eb || !eb.pins || !eb.pins[key]) return false;
    const v = eb.pins[key];
    if (typeof v === 'object') return Boolean(v.invert);
    return false;
  },

  pbSetBundlePinTag(eb, key, rawVal, ioTypeHint = 'DI') {
    if (!eb) return;
    if (!eb.pins || typeof eb.pins !== 'object') eb.pins = {};
    const prevInv = this.pbBundlePinInverted(eb, key);
    const clean = String(rawVal || '').trim();
    eb.pins[key] = { tag: clean, invert: prevInv };
    if (clean) this.pbEnsurePinAvailable(clean, ioTypeHint);
    this.scheduleNextTickWireRender();
  },

  pbToggleBundlePinInvert(bundleName, key) {
    if (this.canEdit && !this.canEdit()) return;
    const eb = (this.pbEquipmentBundles || []).find(b => b.bundle_name === bundleName);
    if (!eb) return;
    if (!eb.pins || typeof eb.pins !== 'object') eb.pins = {};
    const curTag = this.pbBundlePinTag(eb, key);
    const curInv = this.pbBundlePinInverted(eb, key);
    eb.pins[key] = { tag: curTag, invert: !curInv };
    this.scheduleRenderWires();
  },

  async togglePatchbayBundleFlickListen(bundleName, pinKey) {
    if (this.pbListenTarget && this.pbListenTarget.bundleName === bundleName && this.pbListenTarget.portKey === pinKey) {
      this.stopPatchbayFlickListen();
      return;
    }
    this.stopPatchbayFlickListen();
    let cursorId = 0;
    try {
      const snap = await this.apiGet('/api/patchbay/recent-edges?since_ms=100');
      if (snap && snap.ok && snap.latest_edge_id != null) cursorId = Number(snap.latest_edge_id) || 0;
    } catch (e) {}
    this.pbListenCursorEdgeId = cursorId;
    this.pbListenSecondsLeft = 10;
    this.pbListenTarget = { bundleName, portKey: pinKey };
    this.pbListenTickTimer = setInterval(() => {
      if (this.pbListenSecondsLeft <= 1) this.stopPatchbayFlickListen();
      else this.pbListenSecondsLeft -= 1;
    }, 1000);
    this.pbListenTimer = setInterval(async () => {
      if (!this.pbListenTarget || this.activeTab !== 'patchbay') {
        this.stopPatchbayFlickListen();
        return;
      }
      try {
        const res = await this.apiGet(`/api/patchbay/recent-edges?since_edge_id=${this.pbListenCursorEdgeId}`);
        if (!res || !res.ok || !Array.isArray(res.edges) || res.edges.length === 0) return;
        const ev = res.edges[0];
        const target = this.pbListenTarget;
        this.stopPatchbayFlickListen();
        const eb = (this.pbEquipmentBundles || []).find(b => b.bundle_name === target.bundleName);
        if (!eb) return;
        if (!eb.pins || typeof eb.pins !== 'object') eb.pins = {};
        eb.pins[target.portKey] = { tag: ev.tag_name, invert: Boolean(ev.inferred_active_low) };
        this.pbEnsurePinAvailable(ev.tag_name, 'DI');
        this.pbRecentBlipTag = ev.tag_name;
        this.pbRecentBlipUntil = Date.now() + 2600;
        this.scheduleNextTickWireRender();
        this.showToast(`Bound ${ev.tag_name} -> g.bundles.${eb.bundle_name}.${target.portKey}`, 'green');
      } catch (e) {}
    }, 250);
  },

  pbIsBundleListening(bundleName, pinKey) {
    return Boolean(this.pbListenTarget && this.pbListenTarget.bundleName === bundleName && this.pbListenTarget.portKey === pinKey);
  },

  pbBundleDiagnostic(eb) {
    const mk = (tone, badge, text) => {
      const barCls = tone === 'fault'
        ? 'bg-red-500/15 border-red-500/45 text-gh-coral'
        : (tone === 'warn'
          ? 'bg-amber-500/15 border-amber-500/45 text-gh-amber'
          : (tone === 'ok'
            ? 'bg-emerald-500/15 border-emerald-500/40 text-gh-green'
            : 'bg-cyan-500/10 border-cyan-500/30 text-gh-cyan'));
      const dotCls = tone === 'fault'
        ? 'bg-gh-coral animate-pulse'
        : (tone === 'warn' ? 'bg-gh-amber' : (tone === 'ok' ? 'bg-gh-green shadow-[0_0_6px_#3fb950]' : 'bg-gh-cyan'));
      return { tone, badge, text, barCls, dotCls };
    };
    if (!eb) return mk('idle', '○ IDLE', 'IDLE');
    const t = eb.telemetry || {};
    const fc = Number(t.FaultCode || 0);
    if (t.Fault || fc !== 0) {
      const reasons = {
        1: 'DUAL END-SENSOR CONFLICT',
        2: 'EXTEND STROKE TIMEOUT',
        3: 'RETRACT STROKE TIMEOUT',
        4: 'PERMISSIVE / PRESSURE LOST',
        10: 'LOW OIL / DRIVE NOT READY',
        11: 'OVERTEMP TRIP',
        12: 'CRANK NO-START TIMEOUT',
        13: 'ECU / VFD FAULT INPUT',
        14: 'RPM FEEDBACK STALE',
        20: 'BROKEN SENSOR / STALE PV',
        21: 'HIGH-LIMIT SAFETY TRIP'
      };
      return mk('fault', `▲ FAULT #${fc}`, `FAULT #${fc}: ${reasons[fc] || 'SUPERVISION TRIP'} — Reset required`);
    }
    if (eb.bundle_kind === 'PRIMEMOVER') {
      const st = Number(t.State || 0);
      const labels = ['OFF / SAFE', 'PRE-START PRIME', 'CRANKING STARTER', 'WARMUP IDLE', 'RUNNING', 'COOLDOWN IDLE', 'FAULT'];
      if (st === 4) {
        return mk('ok', t.AtSpeed ? '● AT SPEED' : '● SLEWING', `${labels[4]} — ${Math.round(Number(t.ActualRpm || 0))} RPM`);
      }
      if (st >= 1 && st <= 5) {
        return mk('warn', `⚡ ${labels[st]}`, `${labels[st]} — ${Math.round(Number(t.ActualRpm || 0))} RPM`);
      }
      return mk('idle', '○ SAFE OFF', 'SAFE OFF — Rising edge on start() required');
    }
    if (eb.bundle_kind === 'LOOP') {
      if (t.Enable) {
        return mk('ok', t.InBand ? '● IN BAND' : '● CONTROLLING',
          `PV ${Number(t.ActualPv || 0).toFixed(1)} / SP ${Number(t.Setpoint || 0).toFixed(1)} · Out ${Number(t.OutputPct || 0).toFixed(1)}%`);
      }
      return mk('idle', '○ LOOP OFF', `DISABLED — PV ${Number(t.ActualPv || 0).toFixed(1)}`);
    }
    if (t.IsMoving) return mk('warn', '⚡ MOVING', `STROKE IN PROGRESS (${t.StrokeMs || 0} ms)`);
    if (t.IsExtended) return mk('ok', '● EXTENDED', `CONFIRMED EXTENDED (${t.StrokeMs || 0} ms)`);
    if (t.IsRetracted) return mk('idle', '● RETRACTED', `CONFIRMED RETRACTED (${t.StrokeMs || 0} ms)`);
    return mk('idle', '○ READY', 'SUPERVISOR READY');
  },

  pbBundleStatusPill(eb) {
    const d = this.pbBundleDiagnostic(eb);
    const tone = d.tone === 'fault' ? 'text-gh-coral' : (d.tone === 'warn' ? 'text-gh-amber' : (d.tone === 'ok' ? 'text-gh-green' : 'text-gh-muted'));
    return { dot: d.dotCls, tone, text: d.badge };
  },

  pbBundleFooterLeft(eb) {
    if (!eb) return '';
    const p = eb.params || {};
    if (eb.bundle_kind === 'PRIMEMOVER') return `Idle ${p.idle_rpm ?? 1400} · Max ${p.max_rpm ?? 3600} RPM`;
    if (eb.bundle_kind === 'LOOP') return `Kp=${p.default_kp ?? 4} Ki=${p.default_ki ?? 0.8}`;
    return `Timeout ${p.stroke_timeout_ms ?? 3000} ms`;
  },

  pbBundleFooterRight(eb) {
    if (!eb) return '';
    const p = eb.params || {};
    if (eb.bundle_kind === 'PRIMEMOVER') return eb.sub_mode === 'IC_ENGINE' ? `Cutout @${p.crank_disengage_rpm ?? 650} RPM` : 'VFD Ramp';
    if (eb.bundle_kind === 'LOOP') return `Trip ≥${p.high_limit_trip ?? 500}`;
    return `Safe: ${p.safe_state || 'RETRACT'}`;
  },

  pbBundleDlangSnippet(eb) {
    if (!eb) return '';
    const nm = eb.bundle_name || 'Bundle';
    if (eb.bundle_kind === 'PRIMEMOVER') {
      return [
        `// Pure Machine Intent — PrimeMover (${eb.sub_mode})`,
        `g.bundles.${nm}.start();`,
        `g.bundles.${nm}.setRpm(3400.0);`,
        `if (g.bundles.${nm}.atSpeed()) { /* Ready for hydraulic load */ }`
      ].join('\n');
    }
    if (eb.bundle_kind === 'LOOP') {
      return [
        `// Pure Machine Intent — Process PID Loop (${eb.sub_mode})`,
        `g.bundles.${nm}.enable(185.0);`,
        `if (g.bundles.${nm}.inBand()) { /* Zone soaked & ready */ }`
      ].join('\n');
    }
    const ap = String((eb.params && eb.params.alias_pair) || 'NONE').toUpperCase();
    if (ap === 'OPEN_CLOSE') {
      return [
        `// Pure Machine Intent — Cylinder Alias (${eb.sub_mode} · OPEN_CLOSE)`,
        `g.bundles.${nm}.open();`,
        `if (g.bundles.${nm}.isOpen) { /* Gate open confirmed! */ }`
      ].join('\n');
    }
    if (ap === 'LOCK_UNLOCK') {
      return [
        `// Pure Machine Intent — Cylinder Alias (${eb.sub_mode} · LOCK_UNLOCK)`,
        `g.bundles.${nm}.lock();`,
        `if (g.bundles.${nm}.isLocked) { /* Lock confirmed! */ }`
      ].join('\n');
    }
    if (ap === 'CLAMP_UNCLAMP') {
      return [
        `// Pure Machine Intent — Cylinder Alias (${eb.sub_mode} · CLAMP_UNCLAMP)`,
        `g.bundles.${nm}.clamp();`,
        `if (g.bundles.${nm}.isClamped) { /* Clamp confirmed! */ }`
      ].join('\n');
    }
    return [
      `// Pure Machine Intent — Supervised Cylinder (${eb.sub_mode})`,
      `g.bundles.${nm}.extend();`,
      `if (g.bundles.${nm}.isExtended) { /* Reed confirmed! */ }`
    ].join('\n');
  },

  async pbCopyBundleSnippet(eb) {
    const txt = this.pbBundleDlangSnippet(eb);
    if (!txt) return;
    try {
      await navigator.clipboard.writeText(txt);
      this.showToast(`Copied g.bundles.${eb.bundle_name} Dlang snippet`, 'green');
    } catch (e) {
      this.showToast('Clipboard unavailable in this browser context', 'coral');
    }
  },

  pbSyncDriveSettingsToEth(drv) {
    if (!drv) return;
    this.pbEthDraft.steps_per_rev = Math.max(200, Math.round(Number(drv.steps_per_rev || 10000)));
    this.pbEthDraft.motor_current_ma = Math.max(0, Math.min(6000, Math.round(Number(drv.motor_current_ma || 0))));
    (this.pbAxes || []).forEach(ax => {
      if (!ax._drive_unwired && Number(ax.motion_axis_idx) === Number(drv.motion_axis_idx)) {
        ax.drive_steps_per_rev = this.pbEthDraft.steps_per_rev;
        ax.motor_current_ma = this.pbEthDraft.motor_current_ma;
        if (ax.mech_calc_enabled) this.pbRecomputeAxisCalc(ax);
      }
    });
  },

  pbRecomputeAxisCalc(ax) {
    if (!ax || !ax.mech_calc_enabled) return;
    const spr = Number(ax.drive_steps_per_rev || 0);
    const num = Number(ax.gear_ratio_num || 0);
    const den = Number(ax.gear_ratio_den || 0);
    const lead = Number(ax.lead_per_rev || 0);
    if (spr > 0 && num > 0 && den > 0 && lead > 0 && isFinite(spr) && isFinite(num) && isFinite(den) && isFinite(lead)) {
      ax.pulses_per_unit = (spr * (num / den)) / lead;
    }
  },

  pbCalcValidationError(ax) {
    if (!ax || !ax.mech_calc_enabled) return '';
    if (!(Number(ax.drive_steps_per_rev) > 0)) return 'Drive Steps/Rev must be > 0';
    if (!(Number(ax.gear_ratio_num) > 0)) return 'Gearbox numerator must be > 0';
    if (!(Number(ax.gear_ratio_den) > 0)) return 'Gearbox denominator must be > 0';
    if (!(Number(ax.lead_per_rev) > 0)) return 'Travel per output rev must be > 0';
    return '';
  },

  pbAxisDlangSnippet(ax) {
    if (!ax) return '';
    const nm = ax.name || 'BACKSTOP';
    const u = ax.units || 'in';
    return [
      `// Strongly Typed Equipment Bundle (${nm} in ${u}, ${ax.drive_mode || 'CIA402'})`,
      `g.bundles.${nm}.enable();`,
      `g.bundles.${nm}.moveTo(14.250, ${Number(ax.default_vel || 2).toFixed(2)});`,
      `if (g.bundles.${nm}.inPos()) { /* Settled inside deadband */ }`
    ].join('\n');
  },

  async pbCopyAxisSnippet(ax) {
    const txt = this.pbAxisDlangSnippet(ax);
    if (!txt) return;
    try {
      await navigator.clipboard.writeText(txt);
      this.showToast(`Copied g.AXIS.${ax.name} Dlang snippet`, 'green');
    } catch (e) {
      this.showToast('Clipboard unavailable in this browser context', 'coral');
    }
  },

  // --------------------------------------------------------------------------
  // "Flick Switch to Bind" (10s Live Edge Poller)
  // --------------------------------------------------------------------------

  async togglePatchbayFlickListen(axisName, portKey) {
    if (this.pbListenTarget && this.pbListenTarget.axisName === axisName && this.pbListenTarget.portKey === portKey) {
      this.stopPatchbayFlickListen();
      return;
    }
    this.stopPatchbayFlickListen();

    let cursorId = 0;
    try {
      const snap = await this.apiGet('/api/patchbay/recent-edges?since_ms=100');
      if (snap && snap.ok && snap.latest_edge_id != null) {
        cursorId = Number(snap.latest_edge_id) || 0;
      }
    } catch (e) {}

    this.pbListenCursorEdgeId = cursorId;
    this.pbListenSecondsLeft = 10;
    this.pbListenTarget = { axisName, portKey };

    this.pbListenTickTimer = setInterval(() => {
      if (this.pbListenSecondsLeft <= 1) {
        this.stopPatchbayFlickListen();
      } else {
        this.pbListenSecondsLeft -= 1;
      }
    }, 1000);

    this.pbListenTimer = setInterval(async () => {
      if (!this.pbListenTarget || this.activeTab !== 'patchbay') {
        this.stopPatchbayFlickListen();
        return;
      }
      try {
        const res = await this.apiGet(`/api/patchbay/recent-edges?since_edge_id=${this.pbListenCursorEdgeId}`);
        if (!res || !res.ok || !Array.isArray(res.edges) || res.edges.length === 0) return;
        const ev = res.edges[0];
        const target = this.pbListenTarget;
        this.stopPatchbayFlickListen();
        const ax = (this.pbAxes || []).find(a => a.name === target.axisName);
        if (!ax) return;
        const inv = ev.inferred_active_low ? 1 : 0;
        this.pbEnsurePinAvailable(ev.tag_name);
        if (target.portKey === 'home') {
          ax.pin_home_tag = ev.tag_name;
          ax.pin_home_invert = inv;
        } else if (target.portKey === 'lim_neg') {
          ax.pin_lim_neg_tag = ev.tag_name;
          ax.pin_lim_neg_invert = inv;
        } else if (target.portKey === 'lim_pos') {
          ax.pin_lim_pos_tag = ev.tag_name;
          ax.pin_lim_pos_invert = inv;
        } else if (target.portKey === 'estop') {
          ax.pin_estop_tag = ev.tag_name;
          ax.pin_estop_invert = inv;
        }
        this.pbRecentBlipTag = ev.tag_name;
        this.pbRecentBlipUntil = Date.now() + 2600;
        this.scheduleNextTickWireRender();
        this.showToast(`Bound ${ev.tag_name} (${inv ? 'NC Active-Low' : 'NO Active-High'}) -> ${ax.name}.${target.portKey.toUpperCase()}`, 'green');
      } catch (e) {}
    }, 250);
  },

  stopPatchbayFlickListen() {
    if (this.pbListenTimer) {
      clearInterval(this.pbListenTimer);
      this.pbListenTimer = null;
    }
    if (this.pbListenTickTimer) {
      clearInterval(this.pbListenTickTimer);
      this.pbListenTickTimer = null;
    }
    this.pbListenTarget = null;
    this.pbListenSecondsLeft = 0;
  },

  pbIsListening(axisName, portKey) {
    return Boolean(
      this.pbListenTarget &&
      this.pbListenTarget.axisName === axisName &&
      this.pbListenTarget.portKey === portKey
    );
  },

  // --------------------------------------------------------------------------
  // One-Click HMI Card Stamper & Stage / Deploy Modal Workflow
  // --------------------------------------------------------------------------

  async stampPatchbayAxisHmiCard(axisName) {
    if (!axisName) return;
    const res = await this.apiPost('/api/patchbay/stamp-hmi-widget', { name: axisName });
    if (res && res.ok) {
      if (typeof this.reloadHmiFromServer === 'function') this.reloadHmiFromServer();
      this.showToast(`Stamped ${res.widget_count || 13}-widget card onto HMI tab '${res.tab_title}'!`, 'green');
    } else {
      this.showToast((res && res.error) || 'Failed stamping HMI card (deploy new axis first)', 'coral');
    }
  },

  pbBuildDeployPayload(extra = {}) {
    const nodes = [];
    Object.keys(this.pbNodeCoords || {}).forEach(nid => {
      const c = this.pbNodeCoords[nid];
      if (!c) return;
      let meta = {};
      let nodeType = c.node_type || 'canvas_node';

      const rem = (this.pbRemoteDevices || []).find(r => r.node_id === nid);
      const ml = (this.pbMechLinkRacks || []).find(r => r.node_id === nid);
      const mm = (this.pbMechMiniNodes || []).find(r => r.node_id === nid);
      const loc = (this.pbLocalIoNodes || []).find(r => r.node_id === nid);
      const pp = (this.pbParportNodes || []).find(r => r.node_id === nid);
      const cm = (this.pbComediNodes || []).find(r => r.node_id === nid);
      const egw = (this.pbMechDriverEdgeNodes || []).find(r => r.node_id === nid);

      if (rem) {
        nodeType = 'remote_ip';
        meta = {
          name: rem.name || nid,
          port_binding: rem.port_binding || 'IP:Port',
          ip: rem.ip || '192.0.2.50',
          port: Math.round(Number(rem.port || 502)),
          protocol: rem.protocol || 'MODBUS_TCP',
          notes: rem.notes || '',
          pins: (rem.pins || []).map(p => ({
            name: p.name || p.short_name || '',
            io_type: p.io_type || 'DI',
            addr: p.addr || '',
            tag: p.tag || ''
          }))
        };
      } else if (ml) {
        nodeType = 'mechlink_rack';
        meta = {
          uid_hex: ml.uid_hex || '',
          alias_name: ml.alias_name || '',
          node_model: ml.node_model || 'P1AM-200',
          endpoint: ml.endpoint || '',
          io_ifname: ml.io_ifname || '',
          has_motion: Array.isArray(ml.axis_ports) ? ml.axis_ports.length > 0 : true,
          pins: (ml.pins || []).map(p => ({
            name: p.short_name || p.label || '',
            io_type: p.io_type || 'DI',
            tag: p.tag || ''
          }))
        };
      } else if (mm) {
        nodeType = 'mech_mini';
        meta = {
          uid_hex: mm.uid_hex || '',
          alias_name: mm.alias_name || '',
          board_name: mm.board_name || '',
          endpoint: mm.endpoint || ''
        };
      } else if (loc) {
        nodeType = 'local_io';
        meta = { hal_profile: loc.hal_profile || '' };
      } else if (pp) {
        nodeType = 'parport_card';
        meta = this.pbClone(pp.meta || {});
      } else if (cm) {
        nodeType = 'comedi_card';
        meta = this.pbClone(cm.meta || {});
      } else if (egw) {
        nodeType = 'mech_driver_edge';
        meta = this.pbClone(egw.meta || {});
      }

      const outgoingIo = (this.pbCustomIoWires || []).filter(w => w.from_node === nid);
      if (outgoingIo.length > 0) {
        meta.io_wires = outgoingIo;
      }

      nodes.push({
        node_id: nid,
        node_type: nodeType,
        sheet_name: this.pbSanitizeSheetName(c.sheet_name || 'Main Sheet'),
        pos_x: c.x,
        pos_y: c.y,
        meta
      });
    });

    const axesPayload = this.pbClone(this.pbAxes || []).map(a => {
      if (a._drive_unwired) {
        a.motion_axis_idx = -1;
      }
      delete a._drive_unwired;
      return a;
    });

    const bundlesPayload = this.pbClone(this.pbEquipmentBundles || []).map(b => {
      const nid = `bundle_${b.bundle_name}`;
      const c = this.pbNodeCoords && this.pbNodeCoords[nid];
      if (c) {
        b.sheet_name = this.pbSanitizeSheetName(c.sheet_name || b.sheet_name || 'Main Sheet');
        b.canvas_x = c.x;
        b.canvas_y = c.y;
      }
      delete b.telemetry;
      return b;
    });

    return Object.assign({
      sheets: (this.pbSheets || ['Main Sheet']).slice(),
      ethercat: {
        configured_iface: String((this.pbEthDraft && this.pbEthDraft.configured_iface) || 'auto').trim() || 'auto',
        motor_current_ma: Math.round(Number((this.pbEthDraft && this.pbEthDraft.motor_current_ma) || 0)),
        steps_per_rev: Math.round(Number((this.pbEthDraft && this.pbEthDraft.steps_per_rev) || 10000))
      },
      axes: axesPayload,
      deleted_axes: (this.pbDeletedAxes || []).slice(),
      equipment_bundles: bundlesPayload,
      deleted_bundles: (this.pbDeletedBundles || []).slice(),
      nodes,
      deleted_nodes: (this.pbDeletedNodes || []).slice()
    }, extra);
  },

  async openPatchbayStageModal() {
    this.pbCancelWireSession();
    this.pbStageLoading = true;
    this.pbDisarmArmedConfirm = false;
    this.pbStageModalOpen = true;
    try {
      const payload = this.pbBuildDeployPayload();
      const res = await this.apiPost('/api/patchbay/stage', payload);
      if (res) {
        this.pbStageResult = {
          valid: Boolean(res.valid),
          errors: Array.isArray(res.errors) ? res.errors : (res.error ? [res.error] : []),
          warnings: Array.isArray(res.warnings) ? res.warnings : [],
          armed_axes: Array.isArray(res.armed_axes) ? res.armed_axes : [],
          armed_bundles: Array.isArray(res.armed_bundles) ? res.armed_bundles : [],
          requires_ecat_restart: Boolean(res.requires_ecat_restart),
          diff: Array.isArray(res.diff) ? res.diff : []
        };
      }
    } finally {
      this.pbStageLoading = false;
    }
  },

  async confirmPatchbayDeploy() {
    if (!this.pbStageResult || !this.pbStageResult.valid) return;
    this.pbDeploying = true;
    try {
      const payload = this.pbBuildDeployPayload({
        disarm_armed: Boolean(this.pbDisarmArmedConfirm)
      });
      const res = await this.apiPost('/api/patchbay/deploy', payload);
      if (res && res.ok) {
        this.pbStageModalOpen = false;
        if (res.state) {
          this.applyPatchbayServerState(res.state, true);
        } else {
          await this.loadPatchbayState(true);
        }
        await this.fetchFullState(false);
        this.showToast(`Deployed ${res.applied_changes || 0} hardware change(s) bumplessly!`, 'green');
      } else {
        const msg = (res && res.error) || 'Hardware deploy refused';
        if (res && Array.isArray(res.armed_axes) && res.armed_axes.length > 0) {
          this.pbStageResult.armed_axes = res.armed_axes;
        }
        this.showToast(msg, 'coral');
      }
    } finally {
      this.pbDeploying = false;
    }
  },

  // --------------------------------------------------------------------------
  // Plain-English Live Spotlight Diagnostics & Node-RED Status Pills
  // --------------------------------------------------------------------------

  pbDescribeCia402Fault(errCode, statusword = 0) {
    const sw16 = Number(statusword || 0) & 0xFFFF;
    const swState = ((sw16 & 0x004F) === 0x000F)
      ? 'CiA 402 Fault Reaction Active'
      : (((sw16 & 0x004F) === 0x0008) ? 'CiA 402 Fault Latched' : 'CiA 402 Drive Fault');
    const u16 = Number(errCode || 0) & 0xFFFF;
    if (u16 === 0xFF01) return 'BUS LOSS / DISARMED';
    if (u16 === 0xFF11) return 'PP Setpoint Ack Timeout';
    if (u16 === 0xFF12) return 'Homing Error / Timeout';
    if (u16 === 0x2310 || u16 === 0x2320) return `Phase Overcurrent · ${swState}`;
    if (u16 === 0x3210) return `DC Bus Overvoltage · ${swState}`;
    if (u16 === 0x3220) return `DC Bus Undervoltage · ${swState}`;
    if (u16 === 0x4210 || u16 === 0x4310) return `Drive Overtemperature · ${swState}`;
    if (u16 === 0x7300 || u16 === 0x7305) return `Encoder / Feedback Fault · ${swState}`;
    if (u16 === 0x8611) return `Following Error · ${swState}`;
    return swState;
  },

  pbAxisDiagnostic(ax) {
    if (!ax) {
      return {
        code: 'IDLE',
        tone: 'idle',
        badge: '○ IDLE',
        text: 'IDLE',
        barCls: 'bg-cyan-500/10 border-cyan-500/30 text-gh-cyan',
        dotCls: 'bg-gh-cyan'
      };
    }
    const t = ax.telemetry || {};
    const dMode = String(ax.drive_mode || 'CIA402').toUpperCase();
    const unwired = dMode === 'CIA402'
      ? Boolean(ax._drive_unwired || ax.motion_axis_idx == null || Number(ax.motion_axis_idx) < 0)
      : !String(ax.pos_feedback_tag || '').trim();
    const busUp = dMode === 'CIA402' ? Boolean(this.pbEthDraft && this.pbEthDraft.bus_up) : true;
    const fltCode = Number(t.FaultCode || 0);
    const uCode = fltCode & 0xFFFF;
    const swVal = Number(t.Statusword || 0);
    const actPos = Number(t.ActualPos || 0);
    const sMin = Number(ax.soft_min ?? 0);
    const sMax = Number(ax.soft_max ?? 96);
    const lo = Math.min(sMin, sMax);
    const hi = Math.max(sMin, sMax);
    const reqHome = Boolean(ax.require_homing);

    const mk = (code, tone, badge, text) => {
      const barCls = tone === 'fault'
        ? 'bg-red-500/15 border-red-500/45 text-gh-coral'
        : (tone === 'warn'
          ? 'bg-amber-500/15 border-amber-500/45 text-gh-amber'
          : (tone === 'ok'
            ? 'bg-emerald-500/15 border-emerald-500/40 text-gh-green'
            : 'bg-cyan-500/10 border-cyan-500/30 text-gh-cyan'));
      const dotCls = tone === 'fault'
        ? 'bg-gh-coral animate-pulse'
        : (tone === 'warn'
          ? 'bg-gh-amber'
          : (tone === 'ok' ? 'bg-gh-green shadow-[0_0_6px_#3fb950]' : 'bg-gh-cyan'));
      return { code, tone, badge, text, barCls, dotCls };
    };

    if (t.EStop || fltCode === -2) {
      return mk('ESTOP', 'fault', '▲ E-STOP', 'E-STOP ACTIVE — Release E-Stop & press Fault Reset');
    }
    if (t.IsFaulted || fltCode !== 0) {
      if (uCode === 0xFF01) {
        return mk('FAULT_BUS_LOSS', 'fault', '▲ FAULT 0xFF01', 'BUS LOSS / DISARMED — Check cable & press Fault Reset');
      }
      if (uCode === 0xFF30) {
        return mk('FAULT_VALVE_STALL', 'fault', '▲ FAULT 0xFF30', 'VALVE STALL / NO MOTION — Check pressure, coils & scale');
      }
      if (uCode === 0xFF31) {
        return mk('FAULT_FEEDBACK_STALE', 'fault', '▲ FAULT 0xFF31', 'ENCODER / FEEDBACK STALE — Check linear scale wiring');
      }
      if (uCode === 0xFF32) {
        return mk('FAULT_CHAIN_STALL', 'fault', '▲ FAULT 0xFF32', 'MECHANICAL SLIP / CHAIN STALL — Driven outside band with zero progress');
      }
      if (uCode === 0xFF33) {
        return mk('FAULT_RUNAWAY', 'fault', '▲ FAULT 0xFF33', 'RUNAWAY / INVERTED MOTOR OR ENCODER — Moving away from target!');
      }
      const hex = '0x' + uCode.toString(16).toUpperCase().padStart(4, '0');
      return mk(
        'FAULT_DRIVE',
        'fault',
        `▲ FAULT ${hex}`,
        `0x603F=${hex} (${this.pbDescribeCia402Fault(fltCode, swVal)}) — Clear fault & press Fault Reset`
      );
    }
    if (unwired) {
      return mk('UNWIRED', 'warn', '○ UNWIRED', dMode === 'CIA402'
        ? 'UNWIRED — Connect Drive IN on Patchbay to enable motion'
        : 'UNWIRED — Connect Pos Feedback on Patchbay to enable valve positioning');
    }
    if (t.LimNeg) {
      return mk('HW_LIMIT_MIN', 'warn', '⚠ HW LIMIT −', 'HARDWARE LIMIT MIN — Negative switch active; jog + away');
    }
    if (t.LimPos) {
      return mk('HW_LIMIT_MAX', 'warn', '⚠ HW LIMIT +', 'HARDWARE LIMIT MAX — Positive switch active; jog − away');
    }
    if (reqHome && !t.IsHomed) {
      return mk('UNHOMED', 'warn', '⚠ UNHOMED', 'UNHOMED — Home required before move');
    }
    if ((hi - lo) > 1e-6 && (!reqHome || t.IsHomed) && t.IsEnabled) {
      if (actPos <= lo + 1e-6) {
        return mk('SOFT_LIMIT_MIN', 'warn', '⚠ SOFT LIMIT MIN', `SOFT LIMIT MIN — At lower travel bound (${lo})`);
      }
      if (actPos >= hi - 1e-6) {
        return mk('SOFT_LIMIT_MAX', 'warn', '⚠ SOFT LIMIT MAX', `SOFT LIMIT MAX — At upper travel bound (${hi})`);
      }
    }
    if (t.IsEnabled) {
      const detail = t.AtTarget ? 'At target position' : (t.IsBusy ? 'Motion active' : 'Holding torque active');
      return mk('ARMED', 'ok', '● READY / ARMED', `READY / ARMED — ${detail}`);
    }
    if (!busUp) {
      return mk('BUS_STANDBY', 'warn', '○ STANDBY', 'BUS STANDBY — Waiting for EtherCAT OP before arming');
    }
    return mk('DISARMED', 'idle', '○ SAFE', 'SAFE / DISARMED — Toggle Torque ARMED to enable');
  },

  pbDriveStatusPill(drv) {
    if (!drv) return { dot: 'bg-gh-muted', tone: 'text-gh-muted', text: 'OFFLINE' };
    const ma = Number(drv.motor_current_ma || this.pbEthDraft.motor_current_ma || 0);
    const curTxt = ma > 0 ? `${ma} mA` : `${drv.steps_per_rev || 10000} p/rev`;
    const ifTxt = drv.active_iface || drv.configured_iface || 'auto';
    if (drv.live_fault) {
      const u16 = Number(drv.live_error_code || 0) & 0xFFFF;
      const hex = '0x' + u16.toString(16).toUpperCase().padStart(4, '0');
      const reason = this.pbDescribeCia402Fault(u16, drv.live_statusword || 0);
      return { dot: 'bg-gh-coral animate-pulse', tone: 'text-gh-coral', text: `▲ 0x603F=${hex} (${reason})` };
    }
    if (drv.bus_up || this.pbEthDraft.bus_up) {
      return { dot: 'bg-gh-green shadow-[0_0_6px_#3fb950]', tone: 'text-gh-green', text: `● OP · ${ifTxt} · ${curTxt}` };
    }
    return { dot: 'bg-gh-amber', tone: 'text-gh-amber', text: `○ STANDBY · ${ifTxt} · ${curTxt}` };
  },

  pbAxisStatusPill(ax) {
    if (!ax) return { dot: 'bg-gh-muted', tone: 'text-gh-muted', text: 'IDLE' };
    const t = ax.telemetry || {};
    const prec = String(ax.units || 'in').toLowerCase() === 'in' ? 4 : 3;
    const posStr = `${Number(t.ActualPos || 0).toFixed(prec)} ${ax.units || 'in'}`;
    const d = this.pbAxisDiagnostic(ax);
    const toneCls = d.tone === 'fault'
      ? 'text-gh-coral'
      : (d.tone === 'warn' ? 'text-gh-amber' : (d.tone === 'ok' ? 'text-gh-green' : 'text-gh-muted'));
    return {
      dot: d.dotCls,
      tone: toneCls,
      text: `${d.badge} · ${posStr}`
    };
  }
};
