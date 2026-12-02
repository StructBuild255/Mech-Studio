// ============================================================================
// Mech-Studio 1.4.0 — Declarative Safety Interlock Matrix, Tabular FSM Sheet,
// Zero-Mystery Spotlight & Pre-Flight Virtual Backplane (SIM_MODE) Module
// 100% Offline Vanilla JS / Alpine Mixin — Zero External Dependencies
// ============================================================================

window.MechModSequences = {
  seqSubView: 'matrix', // 'matrix' | 'fsm'
  cpLoaded: false,
  cpDirty: false,
  cpBusy: false,
  cpPollTimer: null,

  // Editable draft tables (persisted on Stage & Deploy -> /api/control-plane/deploy)
  cpInterlocks: [],
  cpMachines: [],
  cpStates: [],
  cpTransitions: [],
  cpSelectedMachine: '',

  // Live telemetry merged from GET /api/control-plane/state
  cpSimMode: false,
  cpTripCount: 0,
  cpSpotlights: [],
  cpFlightEvents: [],
  cpLiveInterlockMap: {},
  cpLiveMachineMap: {},

  // Matrix Row/Col Draft Helpers
  cpNewCauseTag: '',
  cpNewCauseOp: '==',
  cpNewCauseVal: 1,
  cpNewEffectCol: '',
  cpExtraCauses: [],
  cpExtraEffects: [],
  cpSelectedCellKey: '',

  // SIM_MODE Quick Signal Injection Bar
  simInjectTag: '',
  simInjectVal: '1',
  simWatchedTags: [],

  // Stage & Deploy Diff Modal
  cpStageModalOpen: false,
  cpStageDiffs: [],
  cpStageWarnings: [],
  cpStageError: '',

  // Entry Action Modal for FSM State Row
  cpActionModalOpen: false,
  cpActionTargetState: null,
  cpActionDraftList: [],

  onEnterSequencesTab() {
    this.fetchControlPlaneState(!this.cpLoaded);
    this.startControlPlanePoll();
  },

  onLeaveSequencesTab() {
    this.stopControlPlanePoll();
  },

  startControlPlanePoll() {
    this.stopControlPlanePoll();
    this.cpPollTimer = setInterval(() => {
      if (document.hidden || this.activeTab !== 'sequences') return;
      this.fetchControlPlaneState(false);
    }, 450);
  },

  stopControlPlanePoll() {
    if (this.cpPollTimer) {
      clearInterval(this.cpPollTimer);
      this.cpPollTimer = null;
    }
  },

  async fetchControlPlaneState(overwriteDraft = false) {
    try {
      const headers = {};
      if (this.authToken) headers['Authorization'] = `Bearer ${this.authToken}`;
      const r = await fetch('/api/control-plane/state', { headers });
      if (!r.ok) return;
      const d = await r.json();
      if (!d || !d.ok) return;

      this.cpSimMode = Boolean(d.sim_mode);
      if (this.state) {
        this.state.sim_mode = this.cpSimMode;
        this.state.interlock_trip_count = Number(d.interlock_trip_count || 0);
      }
      this.cpTripCount = Number(d.interlock_trip_count || 0);
      this.cpSpotlights = Array.isArray(d.spotlights) ? d.spotlights : [];
      this.cpFlightEvents = Array.isArray(d.flight_events) ? d.flight_events : [];

      const ilMap = {};
      (d.safety_interlocks || []).forEach(row => {
        ilMap[row.name] = {
          tripped: Boolean(row.tripped),
          latched: Boolean(row.latched),
          cause_actual: Number(row.cause_actual || 0)
        };
      });
      this.cpLiveInterlockMap = ilMap;

      const mcMap = {};
      (d.fsm_machines || []).forEach(mc => {
        mcMap[mc.name] = {
          active_state_id: Number(mc.active_state_id || 0),
          active_state_name: String(mc.active_state_name || mc.initial_state || 'IDLE'),
          dwell_ms: Number(mc.dwell_ms || 0),
          timeout_ms: Number(mc.timeout_ms || 0),
          fault_code: Number(mc.fault_code || 0)
        };
      });
      this.cpLiveMachineMap = mcMap;

      if (overwriteDraft || (!this.cpLoaded && !this.cpDirty)) {
        this.cpInterlocks = (d.safety_interlocks || []).map((x, idx) => ({
          name: String(x.name || `IL_${idx + 1}`),
          enabled: x.enabled !== false,
          cause_tag: String(x.cause_tag || ''),
          cause_op: String(x.cause_op || '=='),
          cause_val: Number(x.cause_val ?? 1),
          effect_target: String(x.effect_target || ''),
          safe_val: Number(x.safe_val ?? 0),
          latch_on_trip: Boolean(x.latch_on_trip),
          message: String(x.message || ''),
          sort_order: Number(x.sort_order ?? idx)
        }));
        this.cpMachines = (d.fsm_machines || []).map(m => ({
          name: String(m.name || 'MAIN_SEQ'),
          enabled: m.enabled !== false,
          task_name: String(m.task_name || ''),
          initial_state: String(m.initial_state || 'IDLE'),
          fault_state: String(m.fault_state || 'FAULT'),
          reset_tag: String(m.reset_tag || ''),
          start_tag: String(m.start_tag || ''),
          stop_tag: String(m.stop_tag || ''),
          description: String(m.description || '')
        }));
        this.cpStates = (d.fsm_states || []).map(s => {
          let acts = [];
          try {
            acts = Array.isArray(s.entry_actions)
              ? s.entry_actions
              : JSON.parse(s.entry_actions_json || '[]');
          } catch (_) { acts = []; }
          return {
            machine_name: String(s.machine_name || ''),
            state_name: String(s.state_name || ''),
            state_id: Number(s.state_id ?? 0),
            is_fault_state: Boolean(s.is_fault_state),
            entry_actions: Array.isArray(acts) ? acts : [],
            dwell_min_ms: Number(s.dwell_min_ms ?? 0),
            timeout_ms: Number(s.timeout_ms ?? 5000),
            timeout_fault_state: String(s.timeout_fault_state || 'FAULT'),
            timeout_msg: String(s.timeout_msg || '')
          };
        });
        this.cpTransitions = (d.fsm_transitions || []).map((t, idx) => ({
          _uid: `tr_${idx}_${Date.now()}`,
          machine_name: String(t.machine_name || ''),
          from_state: String(t.from_state || ''),
          priority: Number(t.priority ?? 10),
          cond_tag: String(t.cond_tag || 'ALWAYS'),
          cond_op: String(t.cond_op || '=='),
          cond_val: Number(t.cond_val ?? 1),
          cond2_tag: String(t.cond2_tag || ''),
          cond2_op: String(t.cond2_op || '=='),
          cond2_val: Number(t.cond2_val ?? 1),
          to_state: String(t.to_state || ''),
          note: String(t.note || '')
        }));
        if (!this.cpSelectedMachine && this.cpMachines.length > 0) {
          this.cpSelectedMachine = this.cpMachines[0].name;
        }
        this.cpLoaded = true;
        this.cpDirty = false;
        this.syncSimWatchedTags();
      }
    } catch (_) {}
  },

  cpCustomTags: [],

  cpDiscoveredAxisNames() {
    const axes = new Set();
    const axArr = (this.state && (this.state.axis_config || this.state.axes)) || [];
    axArr.forEach(ax => {
      const nm = String((ax && (ax.axis_name || ax.name)) || '').trim().toUpperCase();
      if (nm) axes.add(nm);
    });
    ((this.state && this.state.globals) || []).forEach(g => {
      const fam = String(g.family || 'GENERAL').toUpperCase();
      const nm = String(g.name || '');
      if (fam === 'AXIS' && nm.includes('.')) {
        const ax = nm.split('.')[0].trim().toUpperCase();
        if (ax) axes.add(ax);
      }
    });
    if (axes.size === 0) axes.add('BACKSTOP');
    return Array.from(axes).sort();
  },

  cpAllAvailableTags() {
    const out = new Set(this.cpCustomTags || []);
    ((this.state && this.state.globals) || []).forEach(g => {
      const fam = String(g.family || 'GENERAL').toUpperCase();
      const nm = String(g.name || '');
      if (!nm) return;
      out.add(fam === 'GENERAL' ? nm : `${fam}.${nm}`);
    });
    ((this.state && this.state.io_points) || []).forEach(io => {
      const nm = String((io && (io.mirror_global || io.name || io.pin_name)) || '').trim();
      if (!nm) return;
      if (nm.includes('.')) out.add(nm);
      else {
        const dir = String(io.direction || io.dir || '').toUpperCase();
        out.add(dir.startsWith('OUT') || dir === 'DO' ? `DO.${nm}` : `DI.${nm}`);
      }
    });
    this.cpDiscoveredAxisNames().forEach(ax => {
      out.add(`AXIS.${ax}`);
      out.add(`AXIS.${ax}.Enable`);
      out.add(`AXIS.${ax}.CmdStop`);
      out.add(`AXIS.${ax}.TargetVel`);
      out.add(`AXIS.${ax}.IsFaulted`);
      out.add(`AXIS.${ax}.EStop`);
      out.add(`AXIS.${ax}.LimNeg`);
      out.add(`AXIS.${ax}.LimPos`);
    });
    out.add('DI.EStop');
    out.add('DI.GuardClosed');
    out.add('DI.ClampClosed');
    out.add('MOTION.ECAT.BusUp');
    this.cpInterlocks.forEach(r => {
      if (r.cause_tag && !String(r.cause_tag).startsWith('/')) out.add(r.cause_tag);
      if (r.effect_target && !String(r.effect_target).startsWith('/')) out.add(r.effect_target);
    });
    (this.cpExtraCauses || []).forEach(c => {
      if (c && c.cause_tag && !String(c.cause_tag).startsWith('/')) out.add(c.cause_tag);
    });
    (this.cpExtraEffects || []).forEach(e => {
      if (e && !String(e).startsWith('/')) out.add(e);
    });
    this.cpTransitions.forEach(t => {
      if (t.cond_tag && t.cond_tag !== 'ALWAYS') out.add(t.cond_tag);
      if (t.cond2_tag) out.add(t.cond2_tag);
    });
    return Array.from(out).sort();
  },

  cpCauseTagOptions(extraCurrent = '') {
    const set = new Set(['DI.EStop', 'DI.GuardClosed', 'DI.ClampClosed', 'MOTION.ECAT.BusUp']);
    if (extraCurrent && !String(extraCurrent).startsWith('/')) set.add(extraCurrent);
    this.cpDiscoveredAxisNames().forEach(ax => {
      set.add(`AXIS.${ax}.IsFaulted`);
      set.add(`AXIS.${ax}.EStop`);
      set.add(`AXIS.${ax}.LimNeg`);
      set.add(`AXIS.${ax}.LimPos`);
    });
    this.cpAllAvailableTags().forEach(t => set.add(t));
    return Array.from(set);
  },

  cpEffectTargetOptions(extraCurrent = '') {
    const set = new Set();
    if (extraCurrent && !String(extraCurrent).startsWith('/')) set.add(extraCurrent);
    this.cpDiscoveredAxisNames().forEach(ax => {
      set.add(`AXIS.${ax}.Enable`);
      set.add(`AXIS.${ax}.CmdStop`);
      set.add(`AXIS.${ax}.TargetVel`);
      set.add(`AXIS.${ax}`);
    });
    ((this.state && this.state.globals) || []).forEach(g => {
      const fam = String(g.family || 'GENERAL').toUpperCase();
      const nm = String(g.name || '');
      if (!nm) return;
      const full = fam === 'GENERAL' ? nm : `${fam}.${nm}`;
      if (fam === 'DO' || fam === 'AO' || fam === 'AXIS' || fam === 'GENERAL') {
        set.add(full);
      }
    });
    ((this.state && this.state.io_points) || []).forEach(io => {
      const nm = String((io && (io.mirror_global || io.name || io.pin_name)) || '').trim();
      const dir = String((io && (io.direction || io.dir)) || '').toUpperCase();
      if (nm && (dir.startsWith('OUT') || dir === 'DO' || nm.toUpperCase().startsWith('DO'))) {
        set.add(nm.includes('.') ? nm : `DO.${nm}`);
      }
    });
    set.add('DO.ClampSolenoid');
    set.add('DO.SawMotorContactor');
    (this.cpCustomTags || []).forEach(t => set.add(t));
    this.cpInterlocks.forEach(r => {
      if (r.effect_target && !String(r.effect_target).startsWith('/')) set.add(r.effect_target);
    });
    (this.cpExtraEffects || []).forEach(e => {
      if (e && !String(e).startsWith('/')) set.add(e);
    });
    return Array.from(set);
  },

  cpPromptCustomTag(label, fallbackVal = '') {
    const raw = prompt(`Enter ${label} (e.g. DI.GuardDoor or AXIS.BACKSTOP.Enable):`, fallbackVal || '');
    if (!raw) return null;
    const clean = String(raw).trim();
    if (!clean || clean.startsWith('/') || clean.includes('://')) {
      if (typeof this.showToast === 'function') {
        this.showToast('Tag name must be a valid GVL/Axis identifier (not a URL path)', 'coral');
      }
      return null;
    }
    if (!this.cpCustomTags.includes(clean)) this.cpCustomTags.push(clean);
    return clean;
  },

  cpSelectNewCauseTag(val) {
    if (val === '__CUSTOM__') {
      const c = this.cpPromptCustomTag('Trigger Condition Tag', this.cpNewCauseTag || 'DI.GuardOpen');
      if (c) this.cpNewCauseTag = c;
      return;
    }
    this.cpNewCauseTag = val;
  },

  cpSelectNewEffectCol(val) {
    if (val === '__CUSTOM__') {
      const c = this.cpPromptCustomTag('Forced Safe Output Tag', this.cpNewEffectCol || 'AXIS.BACKSTOP.Enable');
      if (c) this.cpNewEffectCol = c;
      return;
    }
    this.cpNewEffectCol = val;
  },

  cpSelectRuleCauseTag(rl, val) {
    if (!rl) return;
    if (val === '__CUSTOM__') {
      const c = this.cpPromptCustomTag('Trigger Condition Tag', rl.cause_tag || 'DI.EStop');
      if (c) { rl.cause_tag = c; this.cpDirty = true; }
      return;
    }
    rl.cause_tag = val;
    this.cpDirty = true;
  },

  cpSelectRuleEffectTarget(rl, val) {
    if (!rl) return;
    if (val === '__CUSTOM__') {
      const c = this.cpPromptCustomTag('Forced Safe Output Tag', rl.effect_target || 'AXIS.BACKSTOP.Enable');
      if (c) { rl.effect_target = c; this.cpDirty = true; }
      return;
    }
    rl.effect_target = val;
    this.cpDirty = true;
  },

  syncSimWatchedTags() {
    const cands = new Set(this.simWatchedTags || []);
    this.cpInterlocks.forEach(r => {
      if (r.cause_tag && !r.cause_tag.startsWith('AXIS.') && !r.cause_tag.startsWith('MOTION.')) {
        cands.add(r.cause_tag);
      }
    });
    this.cpTransitions.forEach(t => {
      if (t.cond_tag && t.cond_tag !== 'ALWAYS' && !t.cond_tag.startsWith('AXIS.') && !t.cond_tag.startsWith('MOTION.')) {
        cands.add(t.cond_tag);
      }
      if (t.cond2_tag && !t.cond2_tag.startsWith('AXIS.') && !t.cond2_tag.startsWith('MOTION.')) {
        cands.add(t.cond2_tag);
      }
    });
    ((this.state && this.state.globals) || []).forEach(g => {
      const fam = String(g.family || 'GENERAL').toUpperCase();
      const nm = String(g.name || '');
      if ((fam === 'DI' || nm.toLowerCase().startsWith('di_') || nm.toLowerCase().includes('switch') || nm.toLowerCase().includes('estop')) && cands.size < 12) {
        cands.add(fam === 'GENERAL' ? nm : `${fam}.${nm}`);
      }
    });
    this.simWatchedTags = Array.from(cands).slice(0, 12);
  },

  simTagLiveBool(tag) {
    if (!tag || !this.state || !Array.isArray(this.state.globals)) return false;
    const clean = String(tag).trim();
    const found = this.state.globals.find(g => {
      const full = (g.family && g.family !== 'GENERAL') ? `${g.family}.${g.name}` : g.name;
      return full === clean || g.name === clean;
    });
    if (!found) return false;
    const v = String(found.value ?? found.value_str ?? '0').toLowerCase();
    return v === '1' || v === 'true' || parseFloat(v) > 0;
  },

  async toggleSimMode(wantSim) {
    if (this.cpBusy) return;
    this.cpBusy = true;
    try {
      let r = await this.apiPost('/api/sim/mode', { sim_mode: Boolean(wantSim), disarm_first: false });
      if (r && !r.ok && String(r.error || '').toLowerCase().includes('armed')) {
        this.askConfirm(
          `One or more axes are currently armed. Disarm all axes and switch to ${wantSim ? 'SIM DRY-RUN' : 'LIVE HARDWARE'} mode?`,
          async () => {
            const r2 = await this.apiPost('/api/sim/mode', { sim_mode: Boolean(wantSim), disarm_first: true });
            if (r2 && r2.ok) {
              this.cpSimMode = Boolean(r2.sim_mode);
              if (this.state) this.state.sim_mode = this.cpSimMode;
              this.showToast(this.cpSimMode ? 'SIM DRY-RUN Engaged (Physical Outputs Safe-Off)' : 'LIVE HARDWARE Mode Restored', 'cyan');
              this.fetchControlPlaneState(false);
            } else if (r2 && r2.error) {
              this.showToast(r2.error, 'coral');
            }
          }
        );
        return;
      }
      if (r && r.ok) {
        this.cpSimMode = Boolean(r.sim_mode);
        if (this.state) this.state.sim_mode = this.cpSimMode;
        this.showToast(this.cpSimMode ? 'SIM DRY-RUN Engaged (Physical Outputs Safe-Off)' : 'LIVE HARDWARE Mode Active', this.cpSimMode ? 'cyan' : 'green');
        this.syncSimWatchedTags();
        this.fetchControlPlaneState(false);
      } else if (r && r.error) {
        this.showToast(r.error, 'coral');
      }
    } finally {
      this.cpBusy = false;
    }
  },

  async toggleVirtualSignalPill(tag) {
    if (!this.cpSimMode) {
      this.showToast('Enable SIM DRY-RUN first to inject virtual switch signals', 'coral');
      return;
    }
    const nextVal = this.simTagLiveBool(tag) ? 0 : 1;
    const r = await this.apiPost('/api/sim/inject', { tag, value: nextVal });
    if (r && r.ok) {
      if (typeof this.pollTelemetry === 'function') this.pollTelemetry();
      this.fetchControlPlaneState(false);
    } else if (r && r.error) {
      this.showToast(r.error, 'coral');
    }
  },

  async injectCustomSimSignal() {
    const tag = String(this.simInjectTag || '').trim();
    if (!tag) return;
    if (!this.cpSimMode) {
      this.showToast('Switch to SIM DRY-RUN mode before injecting signals', 'coral');
      return;
    }
    let val = this.simInjectVal;
    const raw = String(val).trim().toLowerCase();
    if (raw === 'true') val = true;
    else if (raw === 'false') val = false;
    else if (raw !== '' && !Number.isNaN(Number(raw))) val = Number(raw);

    const r = await this.apiPost('/api/sim/inject', { tag, value: val });
    if (r && r.ok) {
      if (!this.simWatchedTags.includes(tag) && !tag.toUpperCase().startsWith('SIM.')) {
        this.simWatchedTags.push(tag);
      }
      this.showToast(`Injected ${tag} = ${val}`, 'cyan');
      this.fetchControlPlaneState(false);
    } else if (r && r.error) {
      this.showToast(r.error, 'coral');
    }
  },

  // ==========================================================================
  // Sub-view A: 2D Cause-and-Effect Safety Interlock Matrix Helpers
  // ==========================================================================

  cpMatrixCauses() {
    const map = new Map();
    this.cpInterlocks.forEach(r => {
      if (!r.cause_tag) return;
      const key = `${r.cause_tag}|${r.cause_op}|${r.cause_val}`;
      if (!map.has(key)) {
        map.set(key, { key, cause_tag: r.cause_tag, cause_op: r.cause_op, cause_val: r.cause_val });
      }
    });
    (this.cpExtraCauses || []).forEach(c => {
      const key = `${c.cause_tag}|${c.cause_op}|${c.cause_val}`;
      if (!map.has(key)) map.set(key, { ...c, key });
    });
    return Array.from(map.values());
  },

  cpMatrixEffects() {
    const set = new Set();
    this.cpInterlocks.forEach(r => {
      if (r.effect_target) set.add(r.effect_target);
    });
    (this.cpExtraEffects || []).forEach(e => {
      if (e) set.add(e);
    });
    if (set.size === 0) {
      ((this.state && this.state.globals) || []).forEach(g => {
        const fam = String(g.family || 'GENERAL').toUpperCase();
        if (fam === 'AXIS' && (g.name.endsWith('.Enable') || g.name.endsWith('.TargetVel'))) {
          set.add(`AXIS.${g.name}`);
        } else if (fam === 'DO' || g.name.toLowerCase().startsWith('do_')) {
          set.add(fam === 'GENERAL' ? g.name : `${fam}.${g.name}`);
        }
      });
    }
    return Array.from(set);
  },

  cpFindCellRule(causeObj, effectTarget) {
    return this.cpInterlocks.find(
      r => r.cause_tag === causeObj.cause_tag &&
           r.cause_op === causeObj.cause_op &&
           Number(r.cause_val) === Number(causeObj.cause_val) &&
           r.effect_target === effectTarget
    ) || null;
  },

  cpIsRuleTripped(rule) {
    if (!rule) return false;
    const st = this.cpLiveInterlockMap[rule.name];
    return Boolean(st && (st.tripped || st.latched));
  },

  cpIsRuleLatched(rule) {
    if (!rule) return false;
    const st = this.cpLiveInterlockMap[rule.name];
    return Boolean(st && st.latched);
  },

  cpCycleMatrixCell(causeObj, effectTarget) {
    if (!this.canEdit()) return;
    const idx = this.cpInterlocks.findIndex(
      r => r.cause_tag === causeObj.cause_tag &&
           r.cause_op === causeObj.cause_op &&
           Number(r.cause_val) === Number(causeObj.cause_val) &&
           r.effect_target === effectTarget
    );
    if (idx < 0) {
      const cleanName = `IL_${causeObj.cause_tag}_${effectTarget}`.replace(/[^A-Za-z0-9_]/g, '_').slice(0, 44);
      const uniqueName = this.cpInterlocks.some(x => x.name === cleanName)
        ? `${cleanName}_${this.cpInterlocks.length + 1}`
        : cleanName;
      this.cpInterlocks.push({
        name: uniqueName,
        enabled: true,
        cause_tag: causeObj.cause_tag,
        cause_op: causeObj.cause_op,
        cause_val: Number(causeObj.cause_val),
        effect_target: effectTarget,
        safe_val: 0,
        latch_on_trip: false,
        message: `${effectTarget} inhibited because ${causeObj.cause_tag} ${causeObj.cause_op} ${causeObj.cause_val}`,
        sort_order: this.cpInterlocks.length * 10
      });
      this.cpSelectedCellKey = uniqueName;
    } else if (!this.cpInterlocks[idx].latch_on_trip) {
      this.cpInterlocks[idx].latch_on_trip = true;
      this.cpSelectedCellKey = this.cpInterlocks[idx].name;
    } else {
      this.cpExtraCauses.push({
        cause_tag: causeObj.cause_tag,
        cause_op: causeObj.cause_op,
        cause_val: Number(causeObj.cause_val)
      });
      if (!this.cpExtraEffects.includes(effectTarget)) {
        this.cpExtraEffects.push(effectTarget);
      }
      this.cpInterlocks.splice(idx, 1);
      this.cpSelectedCellKey = '';
    }
    this.cpDirty = true;
  },

  cpAddCauseRow() {
    const tag = String(this.cpNewCauseTag || '').trim();
    if (!tag) return;
    this.cpExtraCauses.push({
      cause_tag: tag,
      cause_op: String(this.cpNewCauseOp || '=='),
      cause_val: Number(this.cpNewCauseVal ?? 1)
    });
    this.cpNewCauseTag = '';
    this.cpDirty = true;
  },

  cpAddEffectColumn() {
    const eff = String(this.cpNewEffectCol || '').trim();
    if (!eff) return;
    if (!this.cpExtraEffects.includes(eff)) {
      this.cpExtraEffects.push(eff);
    }
    this.cpNewEffectCol = '';
    this.cpDirty = true;
  },

  cpAddBlankInterlockRule() {
    const n = this.cpInterlocks.length + 1;
    this.cpInterlocks.push({
      name: `INTERLOCK_${n}`,
      enabled: true,
      cause_tag: 'DI.EStop',
      cause_op: '==',
      cause_val: 1,
      effect_target: 'AXIS.BACKSTOP.Enable',
      safe_val: 0,
      latch_on_trip: true,
      message: 'E-Stop active — axis disarmed',
      sort_order: n * 10
    });
    this.cpDirty = true;
  },

  cpRemoveInterlockRule(idx) {
    this.cpInterlocks.splice(idx, 1);
    this.cpDirty = true;
  },

  async resetLatchedInterlocksNow() {
    const r = await this.apiPost('/api/control-plane/interlock/reset', {});
    if (r && r.ok) {
      this.showToast(`Cleared ${r.cleared || 0} latched interlock(s)`, 'green');
      this.fetchControlPlaneState(false);
    } else if (r && r.error) {
      this.showToast(r.error, 'coral');
    }
  },

  // ==========================================================================
  // Sub-view B: Tabular State Sequence Sheet Helpers
  // ==========================================================================

  cpActiveMachineObj() {
    if (!this.cpMachines.length) return null;
    let m = this.cpMachines.find(x => x.name === this.cpSelectedMachine);
    if (!m) {
      m = this.cpMachines[0];
      this.cpSelectedMachine = m.name;
    }
    return m;
  },

  cpMachineStates() {
    const m = this.cpActiveMachineObj();
    if (!m) return [];
    return this.cpStates
      .filter(s => s.machine_name === m.name)
      .sort((a, b) => Number(a.state_id) - Number(b.state_id));
  },

  cpTransitionsForState(stateName) {
    const m = this.cpActiveMachineObj();
    if (!m) return [];
    return this.cpTransitions
      .filter(t => t.machine_name === m.name && t.from_state === stateName)
      .sort((a, b) => Number(a.priority) - Number(b.priority));
  },

  cpPrimaryTransition(stateObj) {
    const list = this.cpTransitionsForState(stateObj.state_name);
    if (list.length > 0) return list[0];
    return null;
  },

  cpEnsurePrimaryTransition(stateObj) {
    let tr = this.cpPrimaryTransition(stateObj);
    if (!tr) {
      tr = {
        _uid: `tr_auto_${Date.now()}_${Math.random()}`,
        machine_name: stateObj.machine_name,
        from_state: stateObj.state_name,
        priority: 10,
        cond_tag: 'ALWAYS',
        cond_op: '==',
        cond_val: 1,
        cond2_tag: '',
        cond2_op: '==',
        cond2_val: 1,
        to_state: 'IDLE',
        note: ''
      };
      this.cpTransitions.push(tr);
    }
    this.cpDirty = true;
    return tr;
  },

  cpIsStateActiveLive(stateObj) {
    if (!stateObj) return false;
    const live = this.cpLiveMachineMap[stateObj.machine_name];
    return Boolean(live && live.active_state_name === stateObj.state_name);
  },

  cpStateProgressPct(stateObj) {
    if (!this.cpIsStateActiveLive(stateObj)) return 0;
    const live = this.cpLiveMachineMap[stateObj.machine_name];
    if (!live || !live.timeout_ms || live.timeout_ms <= 0) return 0;
    return Math.min(100, Math.round((live.dwell_ms / live.timeout_ms) * 100));
  },

  cpStateElapsedLabel(stateObj) {
    if (!this.cpIsStateActiveLive(stateObj)) return '';
    const live = this.cpLiveMachineMap[stateObj.machine_name];
    if (!live) return '';
    const dSec = (Number(live.dwell_ms || 0) / 1000).toFixed(1);
    if (stateObj.state_id === 0 || stateObj.is_fault_state || !live.timeout_ms) {
      return `${dSec}s`;
    }
    return `${dSec}s / ${(Number(live.timeout_ms) / 1000).toFixed(1)}s`;
  },

  cpFormatEntryActionsSummary(stateObj) {
    const acts = Array.isArray(stateObj.entry_actions) ? stateObj.entry_actions : [];
    if (!acts.length) return '— No Entry Actions —';
    return acts.map(a => {
      const op = String(a.action_op || 'SET').toUpperCase();
      const tgt = String(a.target_tag || '');
      const val = (a.value_or_tag !== undefined && a.value_or_tag !== '') ? ` = ${a.value_or_tag}` : '';
      return `${op}(${tgt}${val})`;
    }).join(' • ');
  },

  cpOpenEntryActionsEditor(stateObj) {
    this.cpActionTargetState = stateObj;
    this.cpActionDraftList = (stateObj.entry_actions || []).map(a => ({
      action_op: String(a.action_op || 'SET'),
      target_tag: String(a.target_tag || ''),
      value_or_tag: String(a.value_or_tag ?? '1')
    }));
    this.cpActionModalOpen = true;
  },

  cpSaveEntryActionsEditor() {
    if (this.cpActionTargetState) {
      this.cpActionTargetState.entry_actions = this.cpActionDraftList
        .filter(a => String(a.target_tag || '').trim().length > 0)
        .map(a => ({
          action_op: String(a.action_op || 'SET').toUpperCase(),
          target_tag: String(a.target_tag || '').trim(),
          value_or_tag: String(a.value_or_tag ?? '')
        }));
      this.cpDirty = true;
    }
    this.cpActionModalOpen = false;
  },

  cpAddMachine() {
    const idx = this.cpMachines.length + 1;
    const name = `SEQ_${idx}`;
    this.cpMachines.push({
      name,
      enabled: true,
      task_name: '',
      initial_state: 'IDLE',
      fault_state: 'FAULT',
      reset_tag: `SEQ.${name}_Reset`,
      start_tag: `SEQ.${name}_Start`,
      stop_tag: `SEQ.${name}_Stop`,
      description: 'Tabular machine state sequence'
    });
    this.cpStates.push(
      {
        machine_name: name,
        state_name: 'IDLE',
        state_id: 0,
        is_fault_state: false,
        entry_actions: [],
        dwell_min_ms: 0,
        timeout_ms: 0,
        timeout_fault_state: 'FAULT',
        timeout_msg: ''
      },
      {
        machine_name: name,
        state_name: 'FAULT',
        state_id: 99,
        is_fault_state: true,
        entry_actions: [{ action_op: 'AXIS_STOP', target_tag: 'AXIS.BACKSTOP', value_or_tag: '0' }],
        dwell_min_ms: 0,
        timeout_ms: 0,
        timeout_fault_state: 'FAULT',
        timeout_msg: ''
      }
    );
    this.cpSelectedMachine = name;
    this.cpDirty = true;
  },

  cpAddStateRow() {
    const m = this.cpActiveMachineObj();
    if (!m) {
      this.cpAddMachine();
      return;
    }
    const existing = this.cpMachineStates().filter(s => !s.is_fault_state);
    const maxId = existing.reduce((acc, s) => Math.max(acc, Number(s.state_id || 0)), 0);
    const nextId = maxId + 10;
    const stName = `STEP_${nextId}`;
    this.cpStates.push({
      machine_name: m.name,
      state_name: stName,
      state_id: nextId,
      is_fault_state: false,
      entry_actions: [],
      dwell_min_ms: 0,
      timeout_ms: 5000,
      timeout_fault_state: m.fault_state || 'FAULT',
      timeout_msg: `${stName} timed out`
    });
    this.cpTransitions.push({
      _uid: `tr_new_${Date.now()}`,
      machine_name: m.name,
      from_state: stName,
      priority: 10,
      cond_tag: 'ALWAYS',
      cond_op: '==',
      cond_val: 1,
      cond2_tag: '',
      cond2_op: '==',
      cond2_val: 1,
      to_state: m.initial_state || 'IDLE',
      note: ''
    });
    this.cpDirty = true;
  },

  cpDeleteStateRow(stateObj) {
    this.cpStates = this.cpStates.filter(
      s => !(s.machine_name === stateObj.machine_name && s.state_name === stateObj.state_name)
    );
    this.cpTransitions = this.cpTransitions.filter(
      t => !(t.machine_name === stateObj.machine_name && t.from_state === stateObj.state_name)
    );
    this.cpDirty = true;
  },

  async sendFsmCommand(cmd) {
    const m = this.cpActiveMachineObj();
    if (!m) return;
    const r = await this.apiPost('/api/control-plane/fsm/command', {
      machine: m.name,
      command: cmd
    });
    if (r && r.ok) {
      this.showToast(`${m.name}: ${cmd.toUpperCase()} sent`, 'cyan');
      this.fetchControlPlaneState(false);
    } else if (r && r.error) {
      this.showToast(r.error, 'coral');
    }
  },

  // 1-Click Starter Blueprint: Clamp -> Move Backstop -> Cut -> Retract + Safety Interlocks
  cpLoadClampCutStarter() {
    if (!this.canEdit()) return;
    const mName = 'SAW_CYCLE';
    this.cpInterlocks = [
      {
        name: 'IL_ESTOP_BACKSTOP',
        enabled: true,
        cause_tag: 'DI.EStop',
        cause_op: '==',
        cause_val: 1,
        effect_target: 'AXIS.BACKSTOP.Enable',
        safe_val: 0,
        latch_on_trip: true,
        message: 'Emergency Stop pressed — Backstop servo disarmed',
        sort_order: 10
      },
      {
        name: 'IL_GUARD_SAW_BLADE',
        enabled: true,
        cause_tag: 'DI.GuardOpen',
        cause_op: '==',
        cause_val: 1,
        effect_target: 'DO.SawFeedSolenoid',
        safe_val: 0,
        latch_on_trip: false,
        message: 'Blade guard open — Saw feed solenoid locked OFF',
        sort_order: 20
      }
    ];
    this.cpMachines = [
      {
        name: mName,
        enabled: true,
        task_name: '',
        initial_state: 'IDLE',
        fault_state: 'FAULT',
        reset_tag: 'SEQ.SawReset',
        start_tag: 'SEQ.SawStart',
        stop_tag: 'SEQ.SawStop',
        description: 'Clamp -> Move Backstop -> Cut -> Retract Automated Cycle'
      }
    ];
    this.cpStates = [
      {
        machine_name: mName, state_name: 'IDLE', state_id: 0, is_fault_state: false,
        entry_actions: [
          { action_op: 'SET', target_tag: 'DO.SawFeedSolenoid', value_or_tag: '0' },
          { action_op: 'SET', target_tag: 'DO.ClampSolenoid', value_or_tag: '0' }
        ],
        dwell_min_ms: 0, timeout_ms: 0, timeout_fault_state: 'FAULT', timeout_msg: ''
      },
      {
        machine_name: mName, state_name: 'MOVE_BACKSTOP', state_id: 10, is_fault_state: false,
        entry_actions: [
          { action_op: 'SET', target_tag: 'AXIS.BACKSTOP.Enable', value_or_tag: '1' },
          { action_op: 'AXIS_MOVE_ABS', target_tag: 'AXIS.BACKSTOP', value_or_tag: '12.5000' }
        ],
        dwell_min_ms: 50, timeout_ms: 8000, timeout_fault_state: 'FAULT',
        timeout_msg: 'Backstop failed to reach 12.5000 in within 8.0s'
      },
      {
        machine_name: mName, state_name: 'CLAMP_PART', state_id: 20, is_fault_state: false,
        entry_actions: [
          { action_op: 'SET', target_tag: 'DO.ClampSolenoid', value_or_tag: '1' }
        ],
        dwell_min_ms: 100, timeout_ms: 3500, timeout_fault_state: 'FAULT',
        timeout_msg: 'Part clamp pressure switch (DI.ClampClosed) did not close within 3.5s'
      },
      {
        machine_name: mName, state_name: 'CUT_STROKE', state_id: 30, is_fault_state: false,
        entry_actions: [
          { action_op: 'SET', target_tag: 'DO.SawFeedSolenoid', value_or_tag: '1' }
        ],
        dwell_min_ms: 150, timeout_ms: 6000, timeout_fault_state: 'FAULT',
        timeout_msg: 'Saw down-limit switch (DI.SawDownDone) not reached within 6.0s'
      },
      {
        machine_name: mName, state_name: 'RETRACT', state_id: 40, is_fault_state: false,
        entry_actions: [
          { action_op: 'SET', target_tag: 'DO.SawFeedSolenoid', value_or_tag: '0' },
          { action_op: 'SET', target_tag: 'DO.ClampSolenoid', value_or_tag: '0' }
        ],
        dwell_min_ms: 100, timeout_ms: 4000, timeout_fault_state: 'FAULT',
        timeout_msg: 'Saw retract home switch (DI.SawUpHome) not reached within 4.0s'
      },
      {
        machine_name: mName, state_name: 'FAULT', state_id: 99, is_fault_state: true,
        entry_actions: [
          { action_op: 'SET', target_tag: 'DO.SawFeedSolenoid', value_or_tag: '0' },
          { action_op: 'AXIS_STOP', target_tag: 'AXIS.BACKSTOP', value_or_tag: '0' }
        ],
        dwell_min_ms: 0, timeout_ms: 0, timeout_fault_state: 'FAULT', timeout_msg: ''
      }
    ];
    this.cpTransitions = [
      { _uid: 't1', machine_name: mName, from_state: 'IDLE', priority: 10, cond_tag: 'SEQ.SawStart', cond_op: '==', cond_val: 1, cond2_tag: '', cond2_op: '==', cond2_val: 1, to_state: 'MOVE_BACKSTOP', note: 'Start cycle' },
      { _uid: 't2', machine_name: mName, from_state: 'MOVE_BACKSTOP', priority: 10, cond_tag: 'AXIS.BACKSTOP.InPosition', cond_op: '==', cond_val: 1, cond2_tag: '', cond2_op: '==', cond2_val: 1, to_state: 'CLAMP_PART', note: 'Backstop in position' },
      { _uid: 't3', machine_name: mName, from_state: 'CLAMP_PART', priority: 10, cond_tag: 'DI.ClampClosed', cond_op: '==', cond_val: 1, cond2_tag: '', cond2_op: '==', cond2_val: 1, to_state: 'CUT_STROKE', note: 'Clamp locked' },
      { _uid: 't4', machine_name: mName, from_state: 'CUT_STROKE', priority: 10, cond_tag: 'DI.SawDownDone', cond_op: '==', cond_val: 1, cond2_tag: '', cond2_op: '==', cond2_val: 1, to_state: 'RETRACT', note: 'Cut complete' },
      { _uid: 't5', machine_name: mName, from_state: 'RETRACT', priority: 10, cond_tag: 'DI.SawUpHome', cond_op: '==', cond_val: 1, cond2_tag: '', cond2_op: '==', cond2_val: 1, to_state: 'IDLE', note: 'Head retracted' }
    ];
    this.cpSelectedMachine = mName;
    this.cpDirty = true;
    this.syncSimWatchedTags();
    this.showToast('Loaded Clamp -> Move Backstop -> Cut -> Retract starter (Click Stage & Deploy to activate)', 'cyan');
  },

  // ==========================================================================
  // Stage Diff & Atomic Deploy (/api/control-plane/stage & /deploy)
  // ==========================================================================

  cpBuildPayload() {
    return {
      safety_interlocks: this.cpInterlocks.map((r, idx) => ({
        name: String(r.name || `IL_${idx + 1}`).trim(),
        enabled: Boolean(r.enabled),
        cause_tag: String(r.cause_tag || '').trim(),
        cause_op: String(r.cause_op || '==').trim(),
        cause_val: Number(r.cause_val ?? 1),
        effect_target: String(r.effect_target || '').trim(),
        safe_val: Number(r.safe_val ?? 0),
        latch_on_trip: Boolean(r.latch_on_trip),
        message: String(r.message || '').trim(),
        sort_order: Number(r.sort_order ?? idx * 10)
      })),
      fsm_machines: this.cpMachines.map(m => ({
        name: String(m.name || '').trim(),
        enabled: Boolean(m.enabled),
        task_name: String(m.task_name || '').trim(),
        initial_state: String(m.initial_state || 'IDLE').trim(),
        fault_state: String(m.fault_state || 'FAULT').trim(),
        reset_tag: String(m.reset_tag || '').trim(),
        start_tag: String(m.start_tag || '').trim(),
        stop_tag: String(m.stop_tag || '').trim(),
        description: String(m.description || '').trim()
      })),
      fsm_states: this.cpStates.map(s => ({
        machine_name: String(s.machine_name || '').trim(),
        state_name: String(s.state_name || '').trim(),
        state_id: Number(s.state_id ?? 0),
        is_fault_state: Boolean(s.is_fault_state),
        entry_actions_json: JSON.stringify(Array.isArray(s.entry_actions) ? s.entry_actions : []),
        dwell_min_ms: Number(s.dwell_min_ms ?? 0),
        timeout_ms: Number(s.timeout_ms ?? 5000),
        timeout_fault_state: String(s.timeout_fault_state || 'FAULT').trim(),
        timeout_msg: String(s.timeout_msg || '').trim()
      })),
      fsm_transitions: this.cpTransitions.map((t, idx) => ({
        machine_name: String(t.machine_name || '').trim(),
        from_state: String(t.from_state || '').trim(),
        priority: Number(t.priority ?? (idx + 1) * 10),
        cond_tag: String(t.cond_tag || 'ALWAYS').trim(),
        cond_op: String(t.cond_op || '==').trim(),
        cond_val: Number(t.cond_val ?? 1),
        cond2_tag: String(t.cond2_tag || '').trim(),
        cond2_op: String(t.cond2_op || '==').trim(),
        cond2_val: Number(t.cond2_val ?? 1),
        to_state: String(t.to_state || '').trim(),
        note: String(t.note || '').trim()
      }))
    };
  },

  async openControlPlaneStageModal() {
    this.cpStageError = '';
    this.cpStageDiffs = [];
    this.cpStageWarnings = [];
    const payload = this.cpBuildPayload();
    const r = await this.apiPost('/api/control-plane/stage', payload);
    if (!r || !r.ok) {
      this.cpStageError = (r && r.error) ? r.error : 'Validation failed';
      this.cpStageModalOpen = true;
      return;
    }
    this.cpStageDiffs = Array.isArray(r.diffs) ? r.diffs : [];
    this.cpStageWarnings = Array.isArray(r.warnings) ? r.warnings : [];
    this.cpStageModalOpen = true;
  },

  async deployControlPlaneChanges() {
    if (this.cpBusy) return;
    this.cpBusy = true;
    try {
      const payload = this.cpBuildPayload();
      const r = await this.apiPost('/api/control-plane/deploy', payload);
      if (r && r.ok) {
        this.cpStageModalOpen = false;
        this.cpDirty = false;
        this.showToast('Control-Plane Interlocks & Sequences Deployed Atomically', 'green');
        await this.fetchControlPlaneState(true);
      } else {
        this.cpStageError = (r && r.error) ? r.error : 'Deploy failed';
      }
    } finally {
      this.cpBusy = false;
    }
  },

  cpEventKindBadge(ev) {
    const k = Number(ev.event_kind ?? 0);
    if (k === 1) return { text: 'TRANSITION', cls: 'bg-emerald-500/15 border-emerald-500/40 text-gh-green' };
    if (k === 2) return { text: 'TIMEOUT FAULT', cls: 'bg-red-500/20 border-red-500/50 text-gh-coral' };
    if (k === 3) return { text: 'INTERLOCK TRIP', cls: 'bg-red-600/25 border-red-400 text-red-300' };
    if (k === 4) return { text: 'SIM TOGGLE', cls: 'bg-amber-500/20 border-amber-500/50 text-gh-amber' };
    return { text: String(ev.event_name || 'EVENT'), cls: 'bg-blue-500/15 border-blue-500/40 text-gh-cyan' };
  }
};
