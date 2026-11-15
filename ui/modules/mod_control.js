window.MechModControl = {
  ctrlCategoryFilter: 'ALL',
  ctrlSearchQuery: '',
  ctrlSelectedId: '',
  ctrlCurveModalOpen: false,
  ctrlTuneModalOpen: false,
  ctrlNewModalOpen: false,
  ctrlActiveCurveId: '',
  ctrlActiveTuneId: '',
  ctrlCurveDraft: {
    card_id: '',
    name: '',
    description: '',
    unit: '°F',
    time_unit: 'DAYS',
    pv_global: 'temp_f',
    sp_global: 'target_temp_f',
    assurance_max_dev: 5.0,
    seek_t: 0.0,
    waypoints: []
  },
  ctrlTuneDraft: {
    card_id: '',
    name: '',
    card_type: 'PID',
    description: '',
    unit: '%',
    pv_global: 'temp_f',
    sp_global: 'target_temp_f',
    out_global: 'heater_active',
    kp: 4.5,
    ki: 0.25,
    kd: 0.8,
    direction: 'REVERSE',
    out_min: 0.0,
    out_max: 100.0,
    deadband: 0.3,
    rise_rate_per_sec: 1.0,
    fall_rate_per_sec: 1.0,
    curve_mode: 'LINEAR',
    window_sec: 10.0,
    min_on_sec: 2.0,
    min_off_sec: 2.0,
    min_dwell_sec: 2.0
  },
  ctrlNewForm: {
    card_id: '',
    original_id: '',
    name: '',
    card_type: 'PROFILE_CURVE',
    description: '',
    unit: '°F',
    pv_global: 'temp_f',
    sp_global: 'target_temp_f',
    out_global: 'heater_active',
    time_unit: 'HOURS',
    assurance_max_dev: 5.0,
    kp: 3.5,
    ki: 0.2,
    kd: 0.5,
    direction: 'REVERSE',
    out_min: 0.0,
    out_max: 100.0,
    deadband: 0.5,
    rise_rate_per_sec: 1.5,
    fall_rate_per_sec: 1.5,
    curve_mode: 'LINEAR',
    window_sec: 10.0,
    min_on_sec: 2.0,
    min_off_sec: 2.0,
    min_dwell_sec: 2.0
  },
  _ctrlDragWaypointIdx: -1,
  _ctrlHoverWaypointIdx: -1,
  _ctrlLockedBounds: null,
  _ctrlRafPending: false,
  _ctrlCanvasBound: false,
  // True for a short moment after a waypoint drag ends: the browser fires a synthetic 'click' on the common
  // ancestor (the modal backdrop) when the pointer is released outside the dialog, which must not close it.
  _ctrlSuppressOutsideClick: false,
  // When true the curve playhead follows the live runtime position; scrubbing/clicking the plot pins it.
  _ctrlPlayheadFollow: true,

  ctrlCloseCurveModalFromOutside() {
    if (this._ctrlDragWaypointIdx >= 0 || this._ctrlSuppressOutsideClick) return;
    this.ctrlCurveModalOpen = false;
  },

  controllersList() {
    return (this.state && Array.isArray(this.state.controllers)) ? this.state.controllers : [];
  },

  ctrlCountByCategory(cat) {
    const all = this.controllersList();
    if (!cat || cat === 'ALL') return all.length;
    if (cat === 'DRIVERS') {
      return all.filter(c => c.card_type === 'SSR_PWM' || c.card_type === 'HYSTERESIS').length;
    }
    return all.filter(c => c.card_type === cat).length;
  },

  filteredControlCards() {
    const all = this.controllersList();
    const cat = (this.ctrlCategoryFilter || 'ALL').toUpperCase();
    const q = (this.ctrlSearchQuery || '').trim().toLowerCase();
    return all.filter(c => {
      const ct = (c.card_type || '').toUpperCase();
      if (cat === 'PROFILE_CURVE' && ct !== 'PROFILE_CURVE') return false;
      if (cat === 'PID' && ct !== 'PID') return false;
      if (cat === 'RAMP' && ct !== 'RAMP') return false;
      if (cat === 'DRIVERS' && ct !== 'SSR_PWM' && ct !== 'HYSTERESIS') return false;
      if (q) {
        const hay = `${c.card_id || ''} ${c.name || ''} ${c.card_type || ''} ${c.description || ''} ${c.snippet || ''}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });
  },

  ctrlRuntime(c) {
    if (!c) return {};
    const telMap = (this.state && this.state.controllers_telemetry) || {};
    return telMap[c.card_id] || c.runtime || {};
  },

  ctrlStatusDotClass(c) {
    if (!c) return 'bg-gh-muted';
    const rt = this.ctrlRuntime(c);
    const ct = (c.card_type || '').toUpperCase();
    if (ct === 'PROFILE_CURVE') {
      if (rt.deviation_hold) return 'bg-gh-amber shadow-[0_0_8px_#d29922] animate-pulse';
      const st = (rt.run_state || c.run_state || 'STOPPED').toUpperCase();
      if (st === 'RUNNING') return 'bg-gh-green shadow-[0_0_8px_#3fb950]';
      if (st === 'PAUSED') return 'bg-gh-amber shadow-[0_0_8px_#d29922]';
      if (st === 'COMPLETED') return 'bg-gh-cyan shadow-[0_0_8px_#58a6ff]';
      return 'bg-gh-muted';
    }
    return 'bg-gh-green shadow-[0_0_8px_#3fb950]';
  },

  formatCtrlCardTypeBadge(ctype) {
    const ct = (ctype || 'PID').toUpperCase();
    if (ct === 'PROFILE_CURVE') return { label: 'TARGET CURVE', cls: 'bg-cyan-500/15 border-cyan-500/40 text-gh-cyan' };
    if (ct === 'PID') return { label: 'PID LOOP', cls: 'bg-emerald-500/15 border-emerald-500/40 text-gh-green' };
    if (ct === 'RAMP') return { label: 'RAMP LIMITER', cls: 'bg-purple-500/15 border-purple-500/40 text-gh-purple' };
    if (ct === 'SSR_PWM') return { label: 'SSR DRIVER', cls: 'bg-amber-500/15 border-amber-500/40 text-gh-amber' };
    return { label: 'HYSTERESIS', cls: 'bg-amber-500/15 border-amber-500/40 text-gh-amber' };
  },

  formatCtrlModePill(c) {
    if (!c) return { label: 'CALLABLE', cls: 'bg-gh-inset border-gh-border text-gh-muted' };
    const ct = (c.card_type || '').toUpperCase();
    const rt = this.ctrlRuntime(c);
    if (ct === 'PROFILE_CURVE') {
      const st = (rt.run_state || c.run_state || 'STOPPED').toUpperCase();
      if (st === 'RUNNING') return { label: 'AUTO • RUNNING', cls: 'bg-emerald-500/10 border-emerald-500/30 text-gh-green' };
      return { label: `CALLABLE • ${c.time_unit || 'HOURS'}`, cls: 'bg-gh-inset border-gh-border text-gh-muted' };
    }
    if (ct === 'PID') {
      return { label: `CALLABLE • ${c.direction || 'REVERSE'}`, cls: 'bg-blue-500/10 border-blue-500/30 text-gh-cyan' };
    }
    if (ct === 'RAMP') {
      return { label: `CALLABLE • ${c.curve_mode || 'LINEAR'}`, cls: 'bg-purple-500/10 border-purple-500/30 text-gh-purple' };
    }
    return { label: 'CALLABLE • AUTO', cls: 'bg-gh-inset border-gh-border text-gh-muted' };
  },

  ctrlSanitizeTag(raw, fallback = '') {
    let s = String(raw || '').trim();
    if (!s) return fallback;
    const pIdx = s.indexOf('(');
    if (pIdx >= 0) s = s.slice(0, pIdx).trim();
    while (s.toLowerCase().startsWith('g.')) s = s.slice(2).trim();
    return s || fallback;
  },

  ctrlCallSignature(c) {
    if (!c) return '';
    const cid = c.card_id || 'loop_id';
    const ct = (c.card_type || 'PID').toUpperCase();
    const pv = this.ctrlSanitizeTag(c.pv_global, 'temp_f');
    const sp = this.ctrlSanitizeTag(c.sp_global, 'target_temp_f');
    if (ct === 'PROFILE_CURVE') return `ctrl.profile("${cid}", g.${pv})`;
    if (ct === 'PID') return `ctrl.pid("${cid}", g.${pv}, g.${sp})`;
    if (ct === 'RAMP') return `ctrl.ramp("${cid}", 165.0, g.${pv})`;
    if (ct === 'SSR_PWM') return `ctrl.ssr("${cid}", duty)`;
    return `ctrl.hysteresis("${cid}", g.${pv}, g.${sp})`;
  },

  // Ready-to-paste Dlang Function Block line that stores the result in the card's configured Output Tag
  ctrlAssignSnippet(c) {
    if (!c) return '';
    const call = this.ctrlCallSignature(c);
    const out = this.ctrlSanitizeTag(c.out_global, '');
    const ct = (c.card_type || 'PID').toUpperCase();
    const lhs = ct === 'PROFILE_CURVE' ? 'double sp' : (ct === 'PID' ? 'double duty' : 'double outVal');
    return /^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$/.test(out) ? `g.${out} = ${call};` : `${lhs} = ${call};`;
  },

  ctrlLiveReadout(c) {
    if (!c) return '--';
    const ct = (c.card_type || 'PID').toUpperCase();
    const rt = this.ctrlRuntime(c);
    if (ct === 'PROFILE_CURVE') {
      const tgt = Number(rt.current_target ?? c.last_output ?? 0).toFixed(1);
      const pct = Number(rt.pct_complete || 0).toFixed(1);
      return `Target: ${tgt}${c.unit || '°F'} | ${pct}%`;
    }
    if (ct === 'PID') {
      const out = Number(rt.last_output ?? c.last_output ?? 0).toFixed(1);
      const pv = Number(rt.last_pv ?? c.last_pv ?? 0);
      const sp = Number(rt.last_sp ?? c.last_sp ?? 0);
      const err = (c.direction || 'REVERSE').toUpperCase() === 'REVERSE' ? (sp - pv) : (pv - sp);
      const errStr = (err >= 0 ? '+' : '') + err.toFixed(1);
      return `Out: ${out}% | Err: ${errStr}`;
    }
    if (ct === 'RAMP') {
      const out = Number(rt.last_output ?? c.last_output ?? 0).toFixed(1);
      return `Out: ${out}${c.unit || '°F'} | Rate: ${c.rise_rate_per_sec || 1.0}/s`;
    }
    const coil = Number(rt.coil_state ?? rt.last_output ?? c.last_output ?? 0) >= 1 ? 'ON (1)' : 'OFF (0)';
    if (ct === 'SSR_PWM') {
      const duty = Number(rt.duty_pct ?? rt.last_pv ?? c.last_pv ?? 0).toFixed(0);
      return `Coil: ${coil} | Duty: ${duty}%`;
    }
    return `Coil: ${coil} | DB: ±${c.deadband ?? 0.5}`;
  },

  formatCtrlStateBadge(c) {
    if (!c) return { label: 'READY', cls: 'bg-gh-inset border-gh-border text-gh-muted' };
    const ct = (c.card_type || '').toUpperCase();
    const rt = this.ctrlRuntime(c);
    if (ct === 'PROFILE_CURVE') {
      if (rt.deviation_hold) {
        return {
          label: `SOAK HOLD (Δ > ±${c.assurance_max_dev || 0}${c.unit || '°F'})`,
          cls: 'bg-amber-500/20 border-amber-500/50 text-gh-amber animate-pulse'
        };
      }
      const st = (rt.run_state || c.run_state || 'STOPPED').toUpperCase();
      const uName = this.formatTimeUnitSingular(c.time_unit);
      const curT = Number(rt.current_t_unit || 0).toFixed(1);
      const totT = Number(rt.total_t_unit || 0).toFixed(1);
      if (st === 'RUNNING') {
        return {
          label: `RUNNING • ${uName} ${curT}/${totT}`,
          cls: 'bg-emerald-500/15 border-emerald-500/40 text-gh-green'
        };
      }
      if (st === 'PAUSED') {
        return {
          label: `PAUSED • ${uName} ${curT}/${totT}`,
          cls: 'bg-amber-500/15 border-amber-500/40 text-gh-amber'
        };
      }
      if (st === 'COMPLETED') {
        return {
          label: `COMPLETED • ${totT} ${uName}s`,
          cls: 'bg-blue-500/15 border-blue-500/40 text-gh-cyan'
        };
      }
      return {
        label: `STOPPED • ${uName} ${curT}/${totT}`,
        cls: 'bg-gh-inset border-gh-border text-gh-muted'
      };
    }
    if (ct === 'PID') {
      return {
        label: `Kp=${c.kp ?? 2.5} Ki=${c.ki ?? 0.15} Kd=${c.kd ?? 0.4}`,
        cls: 'bg-blue-500/15 border-blue-500/40 text-gh-cyan'
      };
    }
    if (ct === 'RAMP') {
      return {
        label: `${c.curve_mode || 'LINEAR'} SLEW`,
        cls: 'bg-purple-500/15 border-purple-500/40 text-gh-purple'
      };
    }
    if (ct === 'SSR_PWM') {
      const coil = Number(rt.coil_state ?? rt.last_output ?? 0) >= 1;
      return {
        label: coil ? `ENERGIZED (${c.window_sec || 10}s WIN)` : `DE-ENERGIZED (${c.window_sec || 10}s WIN)`,
        cls: coil ? 'bg-emerald-500/15 border-emerald-500/40 text-gh-green' : 'bg-gh-inset border-gh-border text-gh-muted'
      };
    }
    const hCoil = Number(rt.coil_state ?? rt.last_output ?? 0) >= 1;
    return {
      label: hCoil ? 'COIL ENERGIZED' : 'COIL DE-ENERGIZED',
      cls: hCoil ? 'bg-emerald-500/15 border-emerald-500/40 text-gh-green' : 'bg-gh-inset border-gh-border text-gh-muted'
    };
  },

  formatTimeUnitSingular(tUnit) {
    const u = (tUnit || 'HOURS').toUpperCase();
    if (u === 'DAYS') return 'Day';
    if (u === 'HOURS') return 'Hour';
    if (u === 'MINUTES') return 'Min';
    return 'Sec';
  },

  copyCtrlSnippet(snippetStr) {
    if (!snippetStr) return;
    try {
      navigator.clipboard.writeText(snippetStr);
    } catch (e) {}
    if (this.showToast) this.showToast(`Copied: ${snippetStr}`, 'cyan');
  },

  openCtrlTuneOrCurveModal(card) {
    if (!card) return;
    this.ctrlSelectedId = card.card_id;
    if ((card.card_type || '').toUpperCase() === 'PROFILE_CURVE') {
      this.openCurveDesignerModal(card);
    } else {
      this.openTuneModal(card);
    }
  },

  openTuneModal(card) {
    if (!card) return;
    this.ctrlActiveTuneId = card.card_id;
    this.ctrlTuneDraft = JSON.parse(JSON.stringify(card));
    this.ctrlTuneModalOpen = true;
  },

  activeTuneCard() {
    return this.controllersList().find(c => c.card_id === this.ctrlActiveTuneId) || null;
  },

  async saveTuneModalChanges() {
    const d = this.ctrlTuneDraft;
    if (!d || !d.card_id) return;
    // Send only configuration fields: the draft is a snapshot taken when the modal opened, so echoing its
    // runtime / retentive fields (run_state, elapsed_sec, last_*) back would rewind live controller state.
    const payload = { ...d };
    ['runtime', 'waypoints', 'snippet', 'call_signature', 'unit_short', 'run_state', 'elapsed_sec',
      'last_pv', 'last_sp', 'last_output', 'updated_at'].forEach(k => { delete payload[k]; });
    const res = await this.apiPost('/api/control/save', payload);
    if (res && res.ok) {
      this.ctrlTuneModalOpen = false;
      if (this.showToast) this.showToast(`Saved parameters for '${d.card_id}'`, 'green');
    } else if (res && res.error && this.showToast) {
      this.showToast(res.error, 'error');
    }
  },

  // Directory-row ↺ Reset: a retentive profile reset wipes (possibly multi-day) progress, so confirm in-app first
  ctrlConfirmReset(card) {
    if (!card || !card.card_id) return;
    const isProfile = (card.card_type || '').toUpperCase() === 'PROFILE_CURVE';
    const rt = this.ctrlRuntime(card);
    if (isProfile && Number(rt.elapsed_sec || 0) > 0) {
      this.askConfirm(
        `Reset profile '${card.card_id}' to t=0? Retentive progress (${Number(rt.current_t_unit || 0).toFixed(2)} ${(card.time_unit || 'HOURS').toLowerCase()}) will be lost.`,
        () => this.sendProfileCmd(card, 'RESET'),
        'RESET PROFILE PROGRESS',
        'Reset'
      );
      return;
    }
    this.sendProfileCmd(card, 'RESET');
  },

  async sendProfileCmd(card, cmd, seekVal = null) {
    if (!card || !card.card_id) return;
    let seek_t = 0.0;
    if (cmd === 'SEEK') {
      if (seekVal !== null && seekVal !== undefined) {
        seek_t = Number(seekVal) || 0.0;
      } else {
        const inp = document.getElementById(`ctrl-seek-inp-${card.card_id}`);
        seek_t = inp ? (Number(inp.value) || 0.0) : Number(this.ctrlRuntime(card).current_t_unit || 0.0);
      }
    }
    const res = await this.apiPost('/api/control/cmd', {
      card_id: card.card_id,
      cmd,
      seek_t
    });
    if (res && res.ok) {
      if (this.ctrlCurveModalOpen && this.ctrlActiveCurveId === card.card_id) {
        this._ctrlPlayheadFollow = true;
        this.ctrlCurveDraft.seek_t = res.current_t_unit;
        this.$nextTick(() => this.drawTargetCurveCanvas());
      }
      if (this.showToast) this.showToast(`${card.card_id}: ${cmd} → ${res.current_target}${card.unit || ''}`, 'green');
    } else if (res && res.error && this.showToast) {
      this.showToast(res.error, 'error');
    }
  },

  async saveInlineControlCard(card) {
    if (!card || !card.card_id) return;
    const res = await this.apiPost('/api/control/save', card);
    if (res && res.ok) {
      if (this.showToast) this.showToast(`Saved control card '${card.card_id}'`, 'green');
    } else if (res && res.error && this.showToast) {
      this.showToast(res.error, 'error');
    }
  },

  async testEvalControlCard(card) {
    if (!card || !card.card_id) return;
    const res = await this.apiPost('/api/control/eval', { card_id: card.card_id });
    if (res && res.ok) {
      if (this.showToast) this.showToast(`Evaluated ${card.card_id} → Output: ${res.output}`, 'cyan');
    } else if (res && res.error && this.showToast) {
      this.showToast(res.error, 'error');
    }
  },

  deleteControlCard(card) {
    if (!card || !card.card_id) return;
    this.askConfirm(`Delete control card '${card.card_id}' (${card.name})?`, async () => {
      const res = await this.apiPost('/api/control/delete', { card_id: card.card_id });
      if (res && res.ok) {
        if (this.showToast) this.showToast(`Deleted '${card.card_id}'`, 'cyan');
      } else if (res && res.error && this.showToast) {
        this.showToast(res.error, 'error');
      }
    }, 'DELETE CONTROL CARD', 'Delete Card');
  },

  openNewControlCardModal(presetType = null) {
    const defType = (presetType && presetType !== 'ALL' && presetType !== 'DRIVERS')
      ? presetType
      : (presetType === 'DRIVERS' ? 'SSR_PWM' : 'PROFILE_CURVE');
    this.ctrlNewForm = {
      card_id: '',
      original_id: '',
      name: '',
      card_type: defType,
      description: '',
      unit: defType === 'PID' ? '%' : (defType === 'SSR_PWM' || defType === 'HYSTERESIS' ? 'STATE' : '°F'),
      pv_global: 'temp_f',
      sp_global: 'target_temp_f',
      out_global: defType === 'PROFILE_CURVE' || defType === 'RAMP' ? 'target_temp_f' : 'heater_active',
      time_unit: 'HOURS',
      assurance_max_dev: 5.0,
      kp: 3.5,
      ki: 0.2,
      kd: 0.5,
      direction: 'REVERSE',
      out_min: 0.0,
      out_max: 100.0,
      deadband: 0.5,
      rise_rate_per_sec: 1.5,
      fall_rate_per_sec: 1.5,
      curve_mode: 'LINEAR',
      window_sec: 10.0,
      min_on_sec: 2.0,
      min_off_sec: 2.0,
      min_dwell_sec: 2.0
    };
    this.ctrlNewModalOpen = true;
  },

  async submitNewControlCard() {
    if (!this.ctrlNewForm.card_id && this.ctrlNewForm.name) {
      this.ctrlNewForm.card_id = this.ctrlNewForm.name.toLowerCase().trim().replace(/[^a-z0-9]+/g, '_');
    }
    // create:true -> the backend rejects an ID that already exists instead of silently overwriting it
    const payload = { ...this.ctrlNewForm, create: true };
    if (payload.card_type === 'PROFILE_CURVE') {
      payload.waypoints = [
        { t: 0, y: 75.0, curve: 'POLY_IN', exp: 2.0, label: 'Stage 1: Initial Warmup' },
        { t: 4, y: 165.0, curve: 'S_CURVE', exp: 2.0, label: 'Stage 2: Primary Ramp' },
        { t: 10, y: 165.0, curve: 'STEP', exp: 2.0, label: 'Stage 3: Equalizing Soak' }
      ];
    }
    const res = await this.apiPost('/api/control/save', payload);
    if (res && res.ok) {
      this.ctrlNewModalOpen = false;
      if (this.showToast) this.showToast(`Created control card '${res.card_id}'`, 'green');
      if (payload.card_type === 'PROFILE_CURVE' && res.card) {
        this.openCurveDesignerModal(res.card);
      } else if (res.card) {
        this.openTuneModal(res.card);
      }
    } else if (res && res.error && this.showToast) {
      this.showToast(res.error, 'error');
    }
  },

  // =========================================================================
  // INTERACTIVE VISUAL TARGET GRAPH & CURVE EDITOR MODAL
  // =========================================================================
  openCurveDesignerModal(card) {
    if (!card) return;
    this.ctrlActiveCurveId = card.card_id;
    this._ctrlDragWaypointIdx = -1;
    this._ctrlHoverWaypointIdx = -1;
    this._ctrlLockedBounds = null;
    this._ctrlPlayheadFollow = true;
    const rt = this.ctrlRuntime(card);
    let wps = [];
    try {
      wps = Array.isArray(card.waypoints) ? JSON.parse(JSON.stringify(card.waypoints)) : JSON.parse(card.waypoints_json || '[]');
    } catch (e) {
      wps = [];
    }
    if (!wps.length) {
      wps = [
        { t: 0, y: 80.0, curve: 'LINEAR', exp: 2.0, label: 'Start' },
        { t: 10, y: 160.0, curve: 'LINEAR', exp: 2.0, label: 'Target' }
      ];
    }
    wps.sort((a, b) => (Number(a.t) || 0) - (Number(b.t) || 0));
    this.ctrlCurveDraft = {
      card_id: card.card_id,
      name: card.name || card.card_id,
      description: card.description || '',
      unit: card.unit || '°F',
      time_unit: (card.time_unit || 'DAYS').toUpperCase(),
      pv_global: card.pv_global || 'temp_f',
      sp_global: card.sp_global || 'target_temp_f',
      assurance_max_dev: Number(card.assurance_max_dev ?? 5.0),
      seek_t: Number(rt.current_t_unit || 0.0),
      waypoints: wps
    };
    this.ctrlCurveModalOpen = true;
    this.$nextTick(() => {
      this.bindCurveCanvasEvents();
      this.drawTargetCurveCanvas();
    });
  },

  activeCurveCard() {
    return this.controllersList().find(c => c.card_id === this.ctrlActiveCurveId) || null;
  },

  curveTotalDuration() {
    if (this._ctrlLockedBounds && this._ctrlLockedBounds.maxT) {
      return this._ctrlLockedBounds.maxT;
    }
    const wps = (this.ctrlCurveDraft && Array.isArray(this.ctrlCurveDraft.waypoints)) ? this.ctrlCurveDraft.waypoints : [];
    if (!wps.length) return 10.0;
    return Math.max(0.1, ...wps.map(w => Number(w.t) || 0));
  },

  evalSegmentMath(y0, y1, u, curveType = 'LINEAR', exp = 2.0) {
    const uc = Math.max(0.0, Math.min(1.0, Number(u) || 0.0));
    const ct = (curveType || 'LINEAR').toUpperCase();
    const k = Math.max(0.1, Math.min(10.0, Number(exp) || 2.0));
    const a = Number(y0) || 0.0;
    const b = Number(y1) || 0.0;
    if (ct === 'STEP') return uc >= 1.0 ? b : a;
    if (ct === 'POLY_IN') return a + (b - a) * Math.pow(uc, k);
    if (ct === 'POLY_OUT') return a + (b - a) * (1.0 - Math.pow(1.0 - uc, k));
    if (ct === 'S_CURVE') return a + (b - a) * (3.0 * uc * uc - 2.0 * uc * uc * uc);
    return a + (b - a) * uc;
  },

  evalDraftCurveAt(tVal) {
    const rawWps = (this.ctrlCurveDraft && Array.isArray(this.ctrlCurveDraft.waypoints)) ? this.ctrlCurveDraft.waypoints : [];
    if (!rawWps.length) return { y: 0, label: 'Ready', curve: 'LINEAR', pct: 0 };
    // Avoid sorting in-place during drag;waypoints are kept ordered by neighbor clamping
    const wps = this._ctrlDragWaypointIdx >= 0
      ? rawWps
      : [...rawWps].sort((a, b) => (Number(a.t) || 0) - (Number(b.t) || 0));
    const first = wps[0];
    const last = wps[wps.length - 1];
    const totalT = Math.max(1e-6, Number(last.t) || 1.0);
    const t = Math.max(0.0, Math.min(totalT, Number(tVal) || 0.0));
    const pct = Math.max(0.0, Math.min(100.0, (t / totalT) * 100.0));

    if (wps.length === 1 || t <= Number(first.t)) {
      return { y: Number(first.y) || 0, label: first.label || 'Stage 1', curve: first.curve || 'LINEAR', pct };
    }
    if (t >= Number(last.t)) {
      return { y: Number(last.y) || 0, label: last.label || 'Final Stage', curve: last.curve || 'LINEAR', pct };
    }
    for (let i = 0; i < wps.length - 1; i++) {
      const w0 = wps[i];
      const w1 = wps[i + 1];
      const t0 = Number(w0.t) || 0;
      const t1 = Number(w1.t) || 0;
      if (t <= t1 || i === wps.length - 2) {
        const span = t1 - t0;
        const u = span > 1e-9 ? (t - t0) / span : 1.0;
        let segCurve = (w0.curve || 'LINEAR').toUpperCase();
        let segExp = Number(w0.exp || 2.0);
        if (segCurve === 'LINEAR' && wps.length === 2 && (w1.curve || 'LINEAR').toUpperCase() !== 'LINEAR') {
          segCurve = (w1.curve || 'LINEAR').toUpperCase();
          segExp = Number(w1.exp || 2.0);
        }
        const y = this.evalSegmentMath(w0.y, w1.y, u, segCurve, segExp);
        return { y, label: w0.label || w1.label || `Stage ${i + 1}`, curve: segCurve, pct };
      }
    }
    return { y: Number(last.y) || 0, label: last.label || 'Done', curve: 'LINEAR', pct: 100 };
  },

  addCurveWaypoint() {
    const wps = this.ctrlCurveDraft.waypoints || [];
    const last = wps.length ? wps[wps.length - 1] : { t: 0, y: 80.0 };
    const stepT = this.ctrlCurveDraft.time_unit === 'DAYS' ? 3.0 : (this.ctrlCurveDraft.time_unit === 'HOURS' ? 2.0 : 10.0);
    wps.push({
      t: Number((Number(last.t || 0) + stepT).toFixed(2)),
      y: Number(last.y || 120.0),
      curve: 'LINEAR',
      exp: 2.0,
      label: `Stage ${wps.length + 1}`
    });
    this.ctrlCurveDraft.waypoints = wps;
    this.$nextTick(() => this.drawTargetCurveCanvas());
  },

  removeCurveWaypoint(idx) {
    if (!this.ctrlCurveDraft.waypoints || this.ctrlCurveDraft.waypoints.length <= 2) {
      if (this.showToast) this.showToast('A profile curve requires at least 2 waypoints.', 'coral');
      return;
    }
    this.ctrlCurveDraft.waypoints.splice(idx, 1);
    this.$nextTick(() => this.drawTargetCurveCanvas());
  },

  applyCurvePreset(presetKey) {
    if (presetKey === 'LINEAR_RAMP_SOAK') {
      this.ctrlCurveDraft.time_unit = 'DAYS';
      this.ctrlCurveDraft.assurance_max_dev = 5.0;
      this.ctrlCurveDraft.waypoints = [
        { t: 0.0, y: 80.0, curve: 'POLY_IN', exp: 2.2, label: 'Stage 1: Initial Warm-Up' },
        { t: 3.0, y: 110.0, curve: 'LINEAR', exp: 2.0, label: 'Stage 2: Primary Linear Ramp' },
        { t: 10.0, y: 125.0, curve: 'POLY_IN', exp: 2.4, label: 'Stage 3: Intermediate Transition' },
        { t: 18.0, y: 148.0, curve: 'S_CURVE', exp: 2.0, label: 'Stage 4: S-Curve Ramp' },
        { t: 25.0, y: 165.0, curve: 'POLY_OUT', exp: 2.2, label: 'Stage 5: Peak Setpoint Approach' },
        { t: 28.0, y: 165.0, curve: 'STEP', exp: 2.0, label: 'Stage 6: Equalizing & Soak Hold' },
        { t: 30.0, y: 115.0, curve: 'LINEAR', exp: 2.0, label: 'Stage 7: Controlled Cool-Down' }
      ];
    } else if (presetKey === 'SCURVE_PROFILE') {
      this.ctrlCurveDraft.time_unit = 'HOURS';
      this.ctrlCurveDraft.assurance_max_dev = 8.0;
      this.ctrlCurveDraft.waypoints = [
        { t: 0.0, y: 72.0, curve: 'S_CURVE', exp: 2.0, label: 'Stage 1: Soft-Start Pre-Heat' },
        { t: 1.5, y: 205.0, curve: 'POLY_OUT', exp: 2.0, label: 'Stage 2: Polynomial Peak Hold' },
        { t: 6.5, y: 195.0, curve: 'S_CURVE', exp: 2.0, label: 'Stage 3: Extended Soak Plateau' },
        { t: 8.0, y: 155.0, curve: 'STEP', exp: 2.0, label: 'Stage 4: Step-Down Standby' },
        { t: 10.0, y: 155.0, curve: 'LINEAR', exp: 2.0, label: 'Stage 5: Cycle Complete Hold' }
      ];
    } else if (presetKey === 'POLY_EASE') {
      this.ctrlCurveDraft.time_unit = 'MINUTES';
      this.ctrlCurveDraft.assurance_max_dev = 3.0;
      this.ctrlCurveDraft.waypoints = [
        { t: 0.0, y: 70.0, curve: 'POLY_IN', exp: 2.5, label: 'Stage 1: Polynomial Ease-In (u^k)' },
        { t: 20.0, y: 145.0, curve: 'S_CURVE', exp: 2.0, label: 'Stage 2: S-Curve Acceleration' },
        { t: 45.0, y: 210.0, curve: 'POLY_OUT', exp: 2.2, label: 'Stage 3: Polynomial Ease-Out' },
        { t: 60.0, y: 210.0, curve: 'STEP', exp: 2.0, label: 'Stage 4: Final Dwell Hold' }
      ];
    } else if (presetKey === 'STEP_HOLD') {
      this.ctrlCurveDraft.time_unit = 'HOURS';
      this.ctrlCurveDraft.assurance_max_dev = 4.0;
      this.ctrlCurveDraft.waypoints = [
        { t: 0.0, y: 80.0, curve: 'STEP', exp: 2.0, label: 'Step 1: Baseline Hold (80°)' },
        { t: 2.0, y: 120.0, curve: 'STEP', exp: 2.0, label: 'Step 2: Intermediate Plateau (120°)' },
        { t: 5.0, y: 165.0, curve: 'STEP', exp: 2.0, label: 'Step 3: High Soak Plateau (165°)' },
        { t: 8.0, y: 100.0, curve: 'STEP', exp: 2.0, label: 'Step 4: Cool-Down Hold (100°)' },
        { t: 10.0, y: 100.0, curve: 'LINEAR', exp: 2.0, label: 'Step 5: End of Sequence' }
      ];
    }
    this._ctrlLockedBounds = null;
    this._ctrlPlayheadFollow = false;
    this.ctrlCurveDraft.seek_t = 0.0;
    this.$nextTick(() => this.drawTargetCurveCanvas());
    const presetLabels = {
      LINEAR_RAMP_SOAK: 'Linear Ramp & Soak',
      SCURVE_PROFILE: 'S-Curve Setpoint Profile',
      POLY_EASE: 'Polynomial Ease-In/Out',
      STEP_HOLD: 'Multi-Stage Step Hold'
    };
    if (this.showToast) this.showToast(`Loaded preset: ${presetLabels[presetKey] || presetKey} (unsaved draft)`, 'cyan');
  },

  async saveCurveDesignerChanges() {
    const d = this.ctrlCurveDraft;
    if (!d || !d.card_id) return;
    const sorted = [...(d.waypoints || [])].sort((a, b) => (Number(a.t) || 0) - (Number(b.t) || 0));
    d.waypoints = sorted;
    const res = await this.apiPost('/api/control/save', {
      card_id: d.card_id,
      name: d.name,
      card_type: 'PROFILE_CURVE',
      description: d.description,
      unit: d.unit,
      time_unit: d.time_unit,
      pv_global: d.pv_global,
      sp_global: d.sp_global,
      assurance_max_dev: Number(d.assurance_max_dev || 0),
      waypoints: sorted
    });
    if (res && res.ok) {
      this.$nextTick(() => this.drawTargetCurveCanvas());
      if (this.showToast) this.showToast(`Saved curve '${d.card_id}' (${sorted.length} waypoints)`, 'green');
    } else if (res && res.error && this.showToast) {
      this.showToast(res.error, 'error');
    }
  },

  async scrubCurvePlayhead(newT) {
    this._ctrlPlayheadFollow = false;
    this.ctrlCurveDraft.seek_t = Number(newT) || 0.0;
    this.drawTargetCurveCanvas();
    if (this.ctrlActiveCurveId) {
      const res = await this.apiPost('/api/control/cmd', {
        card_id: this.ctrlActiveCurveId,
        cmd: 'SEEK',
        seek_t: this.ctrlCurveDraft.seek_t
      });
      // Runtime now sits at the sought position -> resume following the live playhead
      if (res && res.ok) this._ctrlPlayheadFollow = true;
    }
  },

  scheduleCurveCanvasRedraw() {
    if (this._ctrlRafPending) return;
    this._ctrlRafPending = true;
    requestAnimationFrame(() => {
      this._ctrlRafPending = false;
      this.drawTargetCurveCanvas();
    });
  },

  bindCurveCanvasEvents() {
    const canvas = document.getElementById('ctrl-target-curve-canvas');
    if (!canvas || canvas._mechBound) return;
    canvas._mechBound = true;

    const getCanvasCoords = (ev) => {
      const rect = canvas.getBoundingClientRect();
      return {
        x: ev.clientX - rect.left,
        y: ev.clientY - rect.top,
        w: rect.width,
        h: rect.height
      };
    };

    const findNearestWaypoint = (pt, geom) => {
      const wps = this.ctrlCurveDraft.waypoints || [];
      let hitIdx = -1;
      let bestDist = 18; // 18px hit-test radius for effortless grabbing
      wps.forEach((w, idx) => {
        const px = geom.tToX(Number(w.t) || 0);
        const py = geom.yToPx(Number(w.y) || 0);
        const dist = Math.hypot(pt.x - px, pt.y - py);
        if (dist <= bestDist) {
          bestDist = dist;
          hitIdx = idx;
        }
      });
      return hitIdx;
    };

    canvas.addEventListener('mousedown', (ev) => {
      if (ev.button !== undefined && ev.button !== 0) return;
      const geom = this._lastCurveGeom;
      if (!geom) return;
      const pt = getCanvasCoords(ev);
      let hitIdx = findNearestWaypoint(pt, geom);
      if (hitIdx >= 0) {
        ev.preventDefault();
        // Neighbour clamping during the drag relies on index order == time order. Rows typed into the
        // segment table may be out of order, so normalise ONCE here (never during mousemove).
        const wps = this.ctrlCurveDraft.waypoints || [];
        const isSorted = wps.every((w, i) => i === 0 || (Number(wps[i - 1].t) || 0) <= (Number(w.t) || 0));
        if (!isSorted) {
          const grabbed = wps[hitIdx];
          wps.sort((a, b) => (Number(a.t) || 0) - (Number(b.t) || 0));
          hitIdx = wps.indexOf(grabbed);
        }
        this._ctrlDragWaypointIdx = hitIdx;
        this._ctrlHoverWaypointIdx = hitIdx;
        // Lock Axis Bounds (minT, maxT, minY, maxY) on mousedown so scale never jumps mid-drag!
        this._ctrlLockedBounds = {
          minT: 0,
          maxT: geom.maxT,
          minY: geom.minY,
          maxY: geom.maxY
        };
        canvas.style.cursor = 'grabbing';
        this.scheduleCurveCanvasRedraw();
      } else if (pt.x >= geom.padL && pt.x <= geom.w - geom.padR && pt.y >= geom.padT && pt.y <= geom.h - geom.padB) {
        // Clicking elsewhere on the plot scrubs (and pins) the playhead cursor
        const clickedT = Math.max(0, Math.min(geom.maxT, geom.xToT(pt.x)));
        this._ctrlPlayheadFollow = false;
        this.ctrlCurveDraft.seek_t = Number(clickedT.toFixed(2));
        this.scheduleCurveCanvasRedraw();
      }
    });

    window.addEventListener('mousemove', (ev) => {
      const geom = this._lastCurveGeom;
      if (!geom) return;
      if (this._ctrlDragWaypointIdx < 0) {
        // Update hover ring & cursor when moving over the canvas
        if (ev.target === canvas) {
          const pt = getCanvasCoords(ev);
          const hov = findNearestWaypoint(pt, geom);
          if (hov !== this._ctrlHoverWaypointIdx) {
            this._ctrlHoverWaypointIdx = hov;
            canvas.style.cursor = hov >= 0 ? 'grab' : 'crosshair';
            this.scheduleCurveCanvasRedraw();
          }
        }
        return;
      }

      ev.preventDefault();
      const pt = getCanvasCoords(ev);
      const wps = this.ctrlCurveDraft.waypoints || [];
      const idx = this._ctrlDragWaypointIdx;
      const wp = wps[idx];
      if (!wp) return;
      // Map pixels through the LOCKED bounds captured on mousedown (never the live geometry)
      const lb = this._ctrlLockedBounds || geom;
      const span = Math.max(1e-6, lb.maxY - lb.minY);
      const tAt = (px) => ((px - geom.padL) / geom.plotW) * lb.maxT;
      const yAt = (py) => lb.minY + ((geom.padT + geom.plotH - py) / geom.plotH) * span;

      // Do NOT sort waypoints array during mousemove! Clamp between left & right neighbors.
      if (idx === 0) {
        wp.t = 0;
      } else {
        const rawT = tAt(pt.x);
        const minT = Number(wps[idx - 1].t) + 0.01;
        const maxT = idx < wps.length - 1 ? (Number(wps[idx + 1].t) - 0.01) : lb.maxT;
        wp.t = Number(Math.max(minT, Math.min(maxT, rawT)).toFixed(2));
      }
      const rawY = yAt(pt.y);
      wp.y = Number(Math.max(lb.minY, Math.min(lb.maxY, rawY)).toFixed(1));
      this.scheduleCurveCanvasRedraw();
    });

    const endDrag = () => {
      if (this._ctrlDragWaypointIdx >= 0) {
        this._ctrlDragWaypointIdx = -1;
        this._ctrlLockedBounds = null;
        if (Array.isArray(this.ctrlCurveDraft.waypoints)) {
          // Sort only once the drag is complete
          this.ctrlCurveDraft.waypoints.sort((a, b) => (Number(a.t) || 0) - (Number(b.t) || 0));
          if (this.ctrlCurveDraft.waypoints.length > 0) {
            this.ctrlCurveDraft.waypoints[0].t = 0;
          }
        }
        canvas.style.cursor = this._ctrlHoverWaypointIdx >= 0 ? 'grab' : 'crosshair';
        // Swallow the synthetic backdrop 'click' that follows a release outside the dialog
        this._ctrlSuppressOutsideClick = true;
        setTimeout(() => { this._ctrlSuppressOutsideClick = false; }, 60);
        this.scheduleCurveCanvasRedraw();
      }
    };
    window.addEventListener('mouseup', endDrag);
    window.addEventListener('blur', endDrag);
  },

  drawTargetCurveCanvas() {
    const canvas = document.getElementById('ctrl-target-curve-canvas');
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const w = Math.max(480, rect.width || 780);
    const h = Math.max(250, rect.height || 290);
    const dpr = window.devicePixelRatio || 1;
    if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
      canvas.width = Math.round(w * dpr);
      canvas.height = Math.round(h * dpr);
    }
    const ctx = canvas.getContext('2d');
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);

    // Background
    ctx.fillStyle = '#05080d';
    ctx.fillRect(0, 0, w, h);

    const wps = (this.ctrlCurveDraft && Array.isArray(this.ctrlCurveDraft.waypoints))
      ? this.ctrlCurveDraft.waypoints
      : [];
    if (!wps.length) return;

    const padL = 58;
    const padR = 28;
    const padT = 28;
    const padB = 38;
    const plotW = Math.max(100, w - padL - padR);
    const plotH = Math.max(100, h - padT - padB);

    let maxT, minY, maxY;
    if (this._ctrlLockedBounds) {
      maxT = this._ctrlLockedBounds.maxT;
      minY = this._ctrlLockedBounds.minY;
      maxY = this._ctrlLockedBounds.maxY;
    } else {
      maxT = Math.max(1.0, ...wps.map(p => Number(p.t) || 0));
      const yVals = wps.map(p => Number(p.y) || 0);
      const rawMinY = Math.min(...yVals);
      const rawMaxY = Math.max(...yVals);
      const spanY = Math.max(20.0, rawMaxY - rawMinY);
      minY = Math.floor((rawMinY - spanY * 0.15) / 5) * 5;
      maxY = Math.ceil((rawMaxY + spanY * 0.18) / 5) * 5;
    }

    const tToX = (t) => padL + ((Number(t) || 0) / maxT) * plotW;
    const xToT = (px) => ((px - padL) / plotW) * maxT;
    const yToPx = (y) => padT + plotH - (((Number(y) || 0) - minY) / Math.max(1e-6, maxY - minY)) * plotH;
    const pxToY = (py) => minY + ((padT + plotH - py) / plotH) * (maxY - minY);

    this._lastCurveGeom = { w, h, padL, padR, padT, padB, plotW, plotH, maxT, minY, maxY, tToX, xToT, yToPx, pxToY };

    // Grid lines
    ctx.strokeStyle = 'rgba(38, 50, 68, 0.55)';
    ctx.lineWidth = 1;
    ctx.font = '10px "JetBrains Mono", monospace';
    ctx.fillStyle = '#7d8998';

    const ySteps = 5;
    for (let i = 0; i <= ySteps; i++) {
      const yv = minY + ((maxY - minY) * i) / ySteps;
      const py = yToPx(yv);
      ctx.beginPath();
      ctx.moveTo(padL, py);
      ctx.lineTo(w - padR, py);
      ctx.stroke();
      ctx.textAlign = 'right';
      ctx.fillText(`${yv.toFixed(0)}${this.ctrlCurveDraft.unit || ''}`, padL - 7, py + 3);
    }

    const xSteps = 6;
    const uShort = TIME_UNIT_SHORT_MAP[this.ctrlCurveDraft.time_unit] || 'd';
    for (let i = 0; i <= xSteps; i++) {
      const tv = (maxT * i) / xSteps;
      const px = tToX(tv);
      ctx.beginPath();
      ctx.moveTo(px, padT);
      ctx.lineTo(px, h - padB);
      ctx.stroke();
      ctx.textAlign = 'center';
      ctx.fillText(`${tv.toFixed(maxT >= 10 ? 1 : 2)}${uShort}`, px, h - padB + 16);
    }

    // Sample continuous interpolated curve
    const sampleCount = 240;
    const pts = [];
    for (let s = 0; s <= sampleCount; s++) {
      const t = (maxT * s) / sampleCount;
      const ev = this.evalDraftCurveAt(t);
      pts.push({ x: tToX(t), y: yToPx(ev.y), t, val: ev.y });
    }

    // Glowing gradient fill under curve
    const grad = ctx.createLinearGradient(0, padT, 0, h - padB);
    grad.addColorStop(0, 'rgba(56, 189, 248, 0.30)');
    grad.addColorStop(0.65, 'rgba(16, 185, 129, 0.10)');
    grad.addColorStop(1, 'rgba(16, 185, 129, 0.01)');

    ctx.beginPath();
    ctx.moveTo(pts[0].x, h - padB);
    pts.forEach(p => ctx.lineTo(p.x, p.y));
    ctx.lineTo(pts[pts.length - 1].x, h - padB);
    ctx.closePath();
    ctx.fillStyle = grad;
    ctx.fill();

    // Continuous curve stroke
    ctx.save();
    ctx.beginPath();
    pts.forEach((p, idx) => {
      if (idx === 0) ctx.moveTo(p.x, p.y);
      else ctx.lineTo(p.x, p.y);
    });
    ctx.strokeStyle = '#38bdf8';
    ctx.lineWidth = 2.6;
    ctx.shadowColor = 'rgba(56, 189, 248, 0.55)';
    ctx.shadowBlur = 10;
    ctx.stroke();
    ctx.restore();

    // Draw NOW Playhead Cursor
    const activeCard = this.activeCurveCard();
    const rt = activeCard ? this.ctrlRuntime(activeCard) : {};
    // Follow the live retentive position (telemetry redraws every 1 s) unless the operator pinned/scrubbed it
    if (this._ctrlPlayheadFollow && this._ctrlDragWaypointIdx < 0 && rt && rt.current_t_unit !== undefined && rt.current_t_unit !== null) {
      const liveT = Number(rt.current_t_unit);
      if (Number.isFinite(liveT) && liveT !== Number(this.ctrlCurveDraft.seek_t)) this.ctrlCurveDraft.seek_t = liveT;
    }
    const playheadT = Number(this.ctrlCurveDraft.seek_t ?? rt.current_t_unit ?? 0.0);
    const clampedPlayT = Math.max(0.0, Math.min(maxT, playheadT));
    const playX = tToX(clampedPlayT);
    const playEval = this.evalDraftCurveAt(clampedPlayT);
    const playY = yToPx(playEval.y);

    ctx.save();
    ctx.strokeStyle = '#3fb950';
    ctx.lineWidth = 2;
    ctx.setLineDash([5, 4]);
    ctx.beginPath();
    ctx.moveTo(playX, padT);
    ctx.lineTo(playX, h - padB);
    ctx.stroke();
    ctx.setLineDash([]);

    // Playhead intersection glow dot
    ctx.fillStyle = '#3fb950';
    ctx.beginPath();
    ctx.arc(playX, playY, 6.5, 0, Math.PI * 2);
    ctx.fill();
    ctx.strokeStyle = '#05080d';
    ctx.lineWidth = 2;
    ctx.stroke();

    // Playhead top pill badge
    const pillText = `NOW: ${clampedPlayT.toFixed(2)}${uShort} → ${playEval.y.toFixed(1)}${this.ctrlCurveDraft.unit || '°F'} (${playEval.pct.toFixed(0)}%)`;
    ctx.font = 'bold 10.5px "JetBrains Mono", monospace';
    const tw = ctx.measureText(pillText).width + 16;
    const pillX = Math.max(padL, Math.min(w - padR - tw, playX - tw / 2));
    ctx.fillStyle = '#071a12';
    ctx.strokeStyle = '#3fb950';
    ctx.lineWidth = 1.2;
    ctx.beginPath();
    ctx.roundRect(pillX, 5, tw, 19, 6);
    ctx.fill();
    ctx.stroke();
    ctx.fillStyle = '#3fb950';
    ctx.textAlign = 'left';
    ctx.fillText(pillText, pillX + 8, 18);
    ctx.restore();

    // Draw draggable waypoint nodes with 18px hover ring
    wps.forEach((wp, idx) => {
      const wx = tToX(wp.t);
      const wy = yToPx(wp.y);
      const isDragging = idx === this._ctrlDragWaypointIdx;
      const isHovered = idx === this._ctrlHoverWaypointIdx;
      ctx.save();
      if (isDragging || isHovered) {
        ctx.beginPath();
        ctx.arc(wx, wy, 13, 0, Math.PI * 2);
        ctx.fillStyle = isDragging ? 'rgba(251, 191, 36, 0.22)' : 'rgba(121, 192, 255, 0.18)';
        ctx.strokeStyle = isDragging ? '#fbbf24' : '#79c0ff';
        ctx.lineWidth = 1.5;
        ctx.fill();
        ctx.stroke();
      }
      ctx.fillStyle = isDragging ? '#fbbf24' : (isHovered ? '#38bdf8' : '#0b1017');
      ctx.strokeStyle = isDragging ? '#fef08a' : '#79c0ff';
      ctx.lineWidth = 2.6;
      ctx.beginPath();
      ctx.arc(wx, wy, 6.5, 0, Math.PI * 2);
      ctx.fill();
      ctx.stroke();

      ctx.fillStyle = '#e6edf3';
      ctx.font = 'bold 9.5px "JetBrains Mono", monospace';
      ctx.textAlign = 'center';
      ctx.fillText(`${Number(wp.y).toFixed(0)}°`, wx, wy - 12);
      ctx.restore();
    });
  },

  // Helper for Pop-Out Code Studio right-hand sidebar
  ctrlBridgeSnippets() {
    const cards = this.controllersList();
    const pidCard = cards.find(c => (c.card_type || 'PID').toUpperCase() === 'PID');
    const pidId = (pidCard && pidCard.card_id) ? pidCard.card_id : 'primary_heater_pid';
    const baseList = cards.length ? cards.map(c => ({
      key: 'ctrl_ref_' + c.card_id,
      card_id: c.card_id,
      label: this.ctrlCallSignature(c),
      code: this.ctrlAssignSnippet(c),
      badge: c.card_type || 'CTRL'
    })) : [
      {
        key: 'ctrl_step_soak',
        card_id: 'profile_step_soak',
        label: 'ctrl.profile("profile_step_soak", g.temp_f)',
        code: 'g.target_temp_f = ctrl.profile("profile_step_soak", g.temp_f);',
        badge: 'PROFILE_CURVE'
      },
      {
        key: 'ctrl_pid',
        card_id: 'primary_heater_pid',
        label: 'ctrl.pid("primary_heater_pid", g.temp_f, g.target_temp_f)',
        code: 'double duty = ctrl.pid("primary_heater_pid", g.temp_f, g.target_temp_f);',
        badge: 'PID'
      },
      {
        key: 'ctrl_ssr',
        card_id: 'contactor_ssr_guard',
        label: 'ctrl.ssr("contactor_ssr_guard", duty)',
        code: 'g.heater_active = ctrl.ssr("contactor_ssr_guard", duty);',
        badge: 'SSR_PWM'
      }
    ];
    baseList.push(
      {
        key: 'ctrl_pid_tunings_' + pidId,
        card_id: pidId,
        label: `ctrl.pidTunings("${pidId}", 1.5, 0.5, 0.1);`,
        code: `ctrl.pidTunings("${pidId}", 1.5, 0.5, 0.1);`,
        badge: 'TUNE PID'
      },
      {
        key: 'ctrl_pid_set_kp_' + pidId,
        card_id: pidId,
        label: `ctrl.pidSetKp("${pidId}", 2.0);`,
        code: `ctrl.pidSetKp("${pidId}", 2.0);`,
        badge: 'SET KP'
      }
    );
    return baseList;
  }
};

const TIME_UNIT_SHORT_MAP = {
  SECONDS: 's',
  MINUTES: 'm',
  HOURS: 'hr',
  DAYS: 'd'
};
