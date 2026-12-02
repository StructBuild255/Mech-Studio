window.MechModTasks = (() => {
  // `display_unit` = SCHEDULE MODE only. Active/Paused lives exclusively in `enabled`
  // and is changed only through /api/task/toggle (never through display_unit / interval).
  const CAL_UNITS = ['daily', 'weekly', 'monthly', 'quarterly', 'datetime'];
  const CYCLIC_UNITS = ['ms', 'sec', 'min', 'hr'];
  const UNIT_MS = { ms: 1, sec: 1000, min: 60000, hr: 3600000 };
  const MIN_MS = 50;
  const MAX_MS = 31536000000; // 1 year
  const WEEKDAYS = ['MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT', 'SUN'];
  const WEEKDAY_ALIASES = {
    MON: 'MON', MONDAY: 'MON', TUE: 'TUE', TUES: 'TUE', TUESDAY: 'TUE', WED: 'WED', WEDNESDAY: 'WED',
    THU: 'THU', THUR: 'THU', THURS: 'THU', THURSDAY: 'THU', FRI: 'FRI', FRIDAY: 'FRI',
    SAT: 'SAT', SATURDAY: 'SAT', SUN: 'SUN', SUNDAY: 'SUN'
  };
  const WEEKDAY_LONG = { MON: 'Monday', TUE: 'Tuesday', WED: 'Wednesday', THU: 'Thursday', FRI: 'Friday', SAT: 'Saturday', SUN: 'Sunday' };
  const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
  const QUARTER_MONTHS = { M1: 'Jan · Apr · Jul · Oct', M2: 'Feb · May · Aug · Nov', M3: 'Mar · Jun · Sep · Dec' };
  const TIME_RE = /(\d{1,2}):(\d{2})(?::\d{2})?(?:\s*([AaPp][Mm]))?\s*$/;
  const DATE_RE = /(\d{4})-(\d{1,2})-(\d{1,2})/;
  const pad2 = (n) => String(n).padStart(2, '0');
  const clampMs = (ms) => Math.min(MAX_MS, Math.max(MIN_MS, Math.round(Number(ms) || 1000)));
  const round2 = (n) => Math.round(n * 100) / 100;

  // Mirrors core_tasks.parse_time_12h: trailing 12h ("09:58 PM") or legacy 24h ("21:58").
  function parseTime12(text) {
    const s = String(text || '').trim();
    const m = s.match(TIME_RE);
    if (!m) return null;
    let h = parseInt(m[1], 10);
    const mm = parseInt(m[2], 10);
    const ap = (m[3] || '').toUpperCase();
    if (mm > 59) return null;
    if (ap) {
      if (h < 1 || h > 12) return null;
      if (ap === 'PM' && h < 12) h += 12;
      if (ap === 'AM' && h === 12) h = 0;
    } else if (h > 23) return null;
    const prefix = s.slice(0, m.index).trim().toUpperCase().replace(/(\d)T$/, '$1').replace(/[,\-@\s]+$/, '');
    return { prefix, h24: h, mm };
  }

  function bestCyclicUnit(ms) {
    ms = Math.round(Number(ms) || 1000);
    if (ms >= 3600000 && ms % 3600000 === 0) return 'hr';
    if (ms >= 60000 && ms % 60000 === 0) return 'min';
    if (ms >= 1000 && ms % 1000 === 0) return 'sec';
    return 'ms';
  }

  return {
    taskModalOpen: false,
    blkInspectRow: null,
    taskSaveBusy: false,
    calOpen: false,
    calYear: new Date().getFullYear(),
    calMonth: new Date().getMonth(),
    calDay: new Date().getDate(),
    schedHour12: '06',
    schedMin: '00',
    schedAmPm: 'AM',
    schedWeekday: 'MON',
    schedMonthDay: 1,
    schedQuarterMonth: 'M1',

    isCalendarUnit(u) { return CAL_UNITS.includes(u); },
    isCyclicUnit(u) { return CYCLIC_UNITS.includes(u); },
    hourOptions() { return Array.from({ length: 12 }, (_, i) => pad2(i + 1)); },
    minuteOptions() { return Array.from({ length: 60 }, (_, i) => pad2(i)); },
    weekdayOptions() { return WEEKDAYS; },
    quarterMonthLabel(q) { return QUARTER_MONTHS[q] || ''; },

    cpuCoreOptions() {
      const n = Math.max(
        1,
        Number((this.state && this.state.cpu_count) || (this.state && this.state.host_btop && Array.isArray(this.state.host_btop.per_core_pct) && this.state.host_btop.per_core_pct.length) || 4)
      );
      const opts = [{ value: -1, label: 'Auto (OS Balanced)' }];
      for (let i = 0; i < n; i++) {
        opts.push({ value: i, label: `Core ${i} (Pinned)` });
      }
      return opts;
    },

    taskOwnedFamiliesList(t) {
      if (!t) return [];
      if (Array.isArray(t.owned_families_list)) {
        return t.owned_families_list.map(f => String(f || '').trim().toUpperCase()).filter(Boolean);
      }
      return String(t.owned_families || '')
        .split(',')
        .map(f => f.trim().toUpperCase())
        .filter(Boolean);
    },

    isFamilyOwnedByTaskForm(fam) {
      const clean = String(fam || '').trim().toUpperCase();
      if (!clean) return false;
      const list = this.taskOwnedFamiliesList(this.taskForm);
      return list.includes(clean);
    },

    toggleTaskOwnedFamily(fam) {
      const clean = String(fam || '').trim().toUpperCase();
      if (!clean) return;
      const list = this.taskOwnedFamiliesList(this.taskForm);
      const idx = list.indexOf(clean);
      if (idx >= 0) list.splice(idx, 1);
      else list.push(clean);
      this.taskForm.owned_families_list = list;
      this.taskForm.owned_families = list.join(',');
    },

    formatTaskCoreBadge(t) {
      if (!t) return 'Auto';
      const pinned = Number(t.cpu_core ?? -1);
      const active = Number(t.active_core ?? 0);
      if (pinned >= 0) return `Core: ${pinned}`;
      return `Auto → Core ${active}`;
    },

    to12hParts(hh24, mm) {
      let h = parseInt(hh24, 10);
      if (isNaN(h)) h = 6;
      const ampm = h >= 12 ? 'PM' : 'AM';
      let h12 = h % 12;
      if (h12 === 0) h12 = 12;
      return { h12: pad2(h12), min: pad2(parseInt(mm || 0, 10)), ampm };
    },

    // Mirrors core_tasks.infer_display_unit — recovers a real mode for legacy 'off' / blank rows.
    normalizeTaskUnit(t) {
      const u = String((t && t.display_unit) || '').trim().toLowerCase();
      if (CAL_UNITS.includes(u) || CYCLIC_UNITS.includes(u)) return u;
      const s = String((t && t.schedule_at) || '').trim().toUpperCase();
      if (s && parseTime12(s.split(',')[0])) {
        if (DATE_RE.test(s)) return 'datetime';
        if (/\bM[123]\b/.test(s)) return 'quarterly';
        if (/\bDAY\s+\d/.test(s)) return 'monthly';
        if ((s.match(/[A-Z]+/g) || []).some(tok => WEEKDAY_ALIASES[tok])) return 'weekly';
        if (u === 'off') return 'daily';
      }
      return bestCyclicUnit(t && t.interval_ms);
    },

    parseScheduleIntoParts(unit, rawSched) {
      // Calendar UI edits a single slot; with comma-separated slots the first one is loaded.
      const first = String(rawSched || '').split(',')[0].trim() || '06:00 AM';
      const parsed = parseTime12(first);
      const p = this.to12hParts(parsed ? parsed.h24 : 6, parsed ? parsed.mm : 0);
      this.schedHour12 = p.h12;
      this.schedMin = p.min;
      this.schedAmPm = p.ampm;
      const prefix = parsed ? parsed.prefix : '';

      if (unit === 'weekly') {
        const tok = (prefix.match(/[A-Z]+/g) || []).find(x => WEEKDAY_ALIASES[x]);
        this.schedWeekday = tok ? WEEKDAY_ALIASES[tok] : 'MON';
      } else if (unit === 'monthly') {
        const dm = prefix.match(/(\d+)(?!.*\d)/);
        this.schedMonthDay = dm ? Math.min(31, Math.max(1, parseInt(dm[1], 10))) : 1;
      } else if (unit === 'quarterly') {
        const qm = prefix.match(/M([123])/);
        this.schedQuarterMonth = qm ? `M${qm[1]}` : 'M1';
        const dm = prefix.replace(/M[123]/, '').match(/(\d+)(?!.*\d)/);
        this.schedMonthDay = dm ? Math.min(28, Math.max(1, parseInt(dm[1], 10))) : 1;
      } else if (unit === 'datetime') {
        const dt = prefix.match(DATE_RE);
        const now = new Date();
        this.calYear = dt ? parseInt(dt[1], 10) : now.getFullYear();
        this.calMonth = dt ? parseInt(dt[2], 10) - 1 : now.getMonth();
        this.calDay = dt ? parseInt(dt[3], 10) : now.getDate();
      }
    },

    schedTime12() {
      let h12 = parseInt(this.schedHour12, 10);
      if (isNaN(h12) || h12 < 1 || h12 > 12) h12 = 12;
      let mm = parseInt(this.schedMin, 10);
      if (isNaN(mm) || mm < 0) mm = 0;
      if (mm > 59) mm = 59;
      return `${pad2(h12)}:${pad2(mm)} ${this.schedAmPm === 'PM' ? 'PM' : 'AM'}`;
    },

    syncPartsToSchedule() {
      const u = this.taskForm.display_unit;
      const t = this.schedTime12();
      if (u === 'daily') this.taskForm.schedule_at = t;
      else if (u === 'weekly') this.taskForm.schedule_at = `${this.schedWeekday} ${t}`;
      else if (u === 'monthly') this.taskForm.schedule_at = `DAY ${this.schedMonthDay} ${t}`;
      else if (u === 'quarterly') this.taskForm.schedule_at = `${this.schedQuarterMonth} DAY ${this.schedMonthDay} ${t}`;
      else if (u === 'datetime') this.taskForm.schedule_at = `${this.calYear}-${pad2(this.calMonth + 1)}-${pad2(this.calDay)} ${t}`;
    },

    setAmPm(v) { this.schedAmPm = v === 'PM' ? 'PM' : 'AM'; this.syncPartsToSchedule(); },
    pickWeekday(d) { this.schedWeekday = d; this.syncPartsToSchedule(); },
    pickMonthDay(d) { this.schedMonthDay = d; this.syncPartsToSchedule(); },
    pickQuarterMonth(q) { this.schedQuarterMonth = q; this.syncPartsToSchedule(); },
    monthDayGrid() {
      const max = this.taskForm.display_unit === 'quarterly' ? 28 : 31;
      return Array.from({ length: max }, (_, i) => i + 1);
    },

    onTaskUnitChange() {
      const prev = this.taskForm.prev_unit;
      const u = this.taskForm.display_unit;
      // Remember the cyclic rate so hopping through calendar modes never loses it.
      if (CYCLIC_UNITS.includes(prev)) {
        this.taskForm.cyclic_ms = clampMs((parseFloat(this.taskForm.rate_val) || 1) * UNIT_MS[prev]);
      }
      if (CYCLIC_UNITS.includes(u)) {
        this.calOpen = false;
        this.taskForm.rate_val = round2((this.taskForm.cyclic_ms || 1000) / UNIT_MS[u]);
      } else {
        this.parseScheduleIntoParts(u, this.taskForm.schedule_at);
        this.syncPartsToSchedule();
      }
      this.taskForm.prev_unit = u;
    },

    openSchedPicker() {
      if (!this.calOpen) {
        this.parseScheduleIntoParts(this.taskForm.display_unit, this.taskForm.schedule_at);
        this.syncPartsToSchedule();
      }
      this.calOpen = !this.calOpen;
    },

    schedPreview() {
      const u = this.taskForm.display_unit;
      const t = this.schedTime12();
      if (u === 'daily') return `Every day @ ${t}`;
      if (u === 'weekly') return `Every ${WEEKDAY_LONG[this.schedWeekday] || 'Monday'} @ ${t}`;
      if (u === 'monthly') return `Day ${this.schedMonthDay} of every month @ ${t}`;
      if (u === 'quarterly') return `Day ${this.schedMonthDay} of ${QUARTER_MONTHS[this.schedQuarterMonth]} @ ${t}`;
      if (u === 'datetime') {
        const d = new Date(this.calYear, this.calMonth, this.calDay);
        return `${d.toLocaleDateString('en-US', { weekday: 'short', month: 'short', day: 'numeric', year: 'numeric' })} @ ${t}`;
      }
      return '';
    },

    calMonthLabel() { return `${MONTHS[this.calMonth]} ${this.calYear}`; },
    calPrevMonth() { if (this.calMonth === 0) { this.calMonth = 11; this.calYear--; } else this.calMonth--; this.calClampDay(); },
    calNextMonth() { if (this.calMonth === 11) { this.calMonth = 0; this.calYear++; } else this.calMonth++; this.calClampDay(); },
    calClampDay() {
      const dim = new Date(this.calYear, this.calMonth + 1, 0).getDate();
      if (this.calDay > dim) this.calDay = dim;
      this.syncPartsToSchedule();
    },
    calDaysGrid() {
      const firstDay = new Date(this.calYear, this.calMonth, 1).getDay();
      const daysInMonth = new Date(this.calYear, this.calMonth + 1, 0).getDate();
      const cells = [];
      for (let i = 0; i < firstDay; i++) cells.push(null);
      for (let d = 1; d <= daysInMonth; d++) cells.push(d);
      return cells;
    },
    calIsToday(d) {
      const n = new Date();
      return d === n.getDate() && this.calMonth === n.getMonth() && this.calYear === n.getFullYear();
    },
    calIsPast(d) {
      const n = new Date();
      return new Date(this.calYear, this.calMonth, d) < new Date(n.getFullYear(), n.getMonth(), n.getDate());
    },
    calPickDay(d) { if (!d) return; this.calDay = d; this.syncPartsToSchedule(); },
    calToday() {
      const dt = new Date();
      this.calYear = dt.getFullYear();
      this.calMonth = dt.getMonth();
      this.calDay = dt.getDate();
      this.syncPartsToSchedule();
    },

    formatSchedule(t) {
      const u = this.normalizeTaskUnit(t);
      const ms = t.interval_ms || 1000;
      let desc = '';
      if (CAL_UNITS.includes(u)) {
        // Display legacy 24h values ('06:00') in 12h form ('06:00 AM').
        const at = String(t.schedule_at || '06:00 AM').split(',').map(slot => {
          const p = parseTime12(slot);
          if (!p) return slot.trim();
          const h = this.to12hParts(p.h24, p.mm);
          return `${p.prefix ? p.prefix + ' ' : ''}${h.h12}:${h.min} ${h.ampm}`;
        }).join(', ');
        desc = u === 'datetime' ? at : `${u.toUpperCase()} @ ${at}`;
      }
      else if (u === 'hr') desc = `Every ${round2(ms / 3600000)} hr`;
      else if (u === 'min') desc = `Every ${round2(ms / 60000)} min`;
      else if (u === 'sec') desc = `Every ${round2(ms / 1000)} sec`;
      else desc = `Every ${ms} ms`;
      return t.enabled ? desc : `PAUSED (${desc})`;
    },

    hasSlowIntegrationBlock(t) {
      if (!t || !t.task_name) return false;
      const blks = this.blocksForTask(t.task_name);
      return blks.some(b => ['SQL', 'SHELL'].includes(String(b.block_type || '').toUpperCase()));
    },

    isFastDeterministicTask(t) {
      if (!t) return false;
      const u = this.normalizeTaskUnit(t);
      if (!this.isCyclicUnit(u)) return false;
      if (this.hasSlowIntegrationBlock(t)) return false;
      const ms = Number(t.interval_ms || 1000);
      return ms <= 500;
    },

    fastDeterministicTasks(filterStr = '') {
      const q = String(filterStr || '').trim().toLowerCase();
      return ((this.state && Array.isArray(this.state.tasks)) ? this.state.tasks : []).filter(t => {
        if (!this.isFastDeterministicTask(t)) return false;
        if (!q) return true;
        return (t.task_name || '').toLowerCase().includes(q) || (t.description || '').toLowerCase().includes(q);
      });
    },

    slowBackgroundTasks(filterStr = '') {
      const q = String(filterStr || '').trim().toLowerCase();
      return ((this.state && Array.isArray(this.state.tasks)) ? this.state.tasks : []).filter(t => {
        if (this.isFastDeterministicTask(t)) return false;
        if (!q) return true;
        return (t.task_name || '').toLowerCase().includes(q) || (t.description || '').toLowerCase().includes(q);
      });
    },

    formatTaskRtMetrics(t) {
      if (!t) return '0.0 µs';
      const scanUs = Number(t.last_cycle_us ?? ((Number(t.last_cycle_ms || 0)) * 1000));
      const maxJitUs = Number(t.max_jitter_us ?? t.jitter_us ?? 0);
      const ms = Number(t.interval_ms || 1000);
      return `${ms}ms • Scan ${scanUs.toFixed(1)}µs • MaxJit ${maxJitUs.toFixed(1)}µs`;
    },

    blockOwnedWriteBadges(b) {
      if (!b || !b.name) return [];
      const bLow = String(b.name).trim().toLowerCase();
      const bTag = `BLOCK:${bLow.toUpperCase()}`;
      const badges = [];
      const axes = (this.state && Array.isArray(this.state.axis_config)) ? this.state.axis_config : [];
      axes.forEach(ax => {
        if (ax && ax.name && String(ax.owner_block || '').trim().toLowerCase() === bLow) {
          badges.push({
            key: `own_ax_${ax.name}`,
            label: `g.bundles.${ax.name}`,
            cls: 'bg-emerald-500/15 border-emerald-500/40 text-gh-green'
          });
        }
      });
      const ebs = (this.state && Array.isArray(this.state.equipment_bundles)) ? this.state.equipment_bundles : [];
      ebs.forEach(eb => {
        if (eb && eb.bundle_name && String(eb.owner_block || '').trim().toLowerCase() === bLow) {
          badges.push({
            key: `own_eb_${eb.bundle_name}`,
            label: `g.bundles.${eb.bundle_name}`,
            cls: 'bg-teal-500/15 border-teal-500/40 text-teal-300'
          });
        }
      });
      const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      globs.forEach(g => {
        if (g && g.name && String(g.writer_owner || '').trim().toUpperCase() === bTag) {
          const famLow = String(g.family || 'GENERAL').trim().toLowerCase();
          badges.push({
            key: `own_gl_${famLow}_${g.name}`,
            label: `g.${famLow}.${g.name}`,
            cls: 'bg-amber-500/15 border-amber-500/40 text-gh-amber'
          });
        }
      });
      return badges;
    },

    blocksForTask(tname) {
      if (!tname) return [];
      return (this.state.blocks || [])
        .filter(x => (x.task_name || '').toUpperCase() === tname.toUpperCase())
        .sort((a, b) => ((Number(a.task_order) || 10) - (Number(b.task_order) || 10)) || a.name.localeCompare(b.name));
    },

    blocksByFamily(fam) {
      const target = (fam || 'ALL').trim().toUpperCase();
      if (!target || target === 'ALL') return this.state.blocks || [];
      const filtered = (this.state.blocks || []).filter(b => (b.family || 'GENERAL').toUpperCase() === target);
      return filtered.length ? filtered : (this.state.blocks || []);
    },

    // Pause/Resume: flips `enabled` only. Schedule mode, interval and schedule_at are untouched.
    async toggleTaskActive() {
      if (!this.selTask) {
        // Unsaved new task: the state is applied when it is first saved.
        this.taskForm.enabled = !this.taskForm.enabled;
        return;
      }
      const prev = Boolean(this.taskForm.enabled);
      this.taskForm.enabled = !prev;
      const res = await this.apiPost('/api/task/toggle', { task_name: this.selTask });
      if (!res || !res.ok) {
        this.taskForm.enabled = prev;
        if (res && res.error) this.showToast(res.error, 'error');
        return;
      }
      if (typeof res.enabled === 'boolean') this.taskForm.enabled = res.enabled;
    },

    addTaskGridRow() {
      if (!this.selTask) return this.showToast("Select or create a Master Task on the left first.", 'error');
      const existing = this.blocksForTask(this.selTask);
      const maxOrd = [...existing, ...this.taskDraftRows].reduce((m, r) => Math.max(m, Number(r.task_order) || 0), 0);
      this.taskDraftRows.push({ id: Date.now() + Math.random(), family: 'ALL', block_name: '', task_order: maxOrd + 10, enabled: 1 });
    },

    async onDraftBlockSelect(draft, explicitBlockName = '') {
      if (!draft || !this.selTask) return;
      const chosenName = String(explicitBlockName || draft.block_name || '').trim();
      if (!chosenName) return;
      draft.block_name = chosenName;
      const targetTask = String(this.selTask).trim().toUpperCase();
      const targetOrder = Number(draft.task_order || 10);

      // Optimistically update in-memory state so the assigned row renders immediately
      const blk = (this.state.blocks || []).find(b => String(b.name || '').toLowerCase() === chosenName.toLowerCase());
      if (blk) {
        blk.task_name = targetTask;
        blk.task_order = targetOrder;
        blk.enabled = 1;
      }

      const res = await this.apiPost('/api/task/grid_row', {
        action: 'assign', task_name: targetTask, block_name: chosenName,
        task_order: targetOrder, enabled: true
      });
      if (!res || (!res.ok && res.error)) {
        if (res && res.error) this.showToast(res.error, 'error');
        return;
      }
      this.taskDraftRows = this.taskDraftRows.filter(d => d.id !== draft.id);
      if (typeof this.showToast === 'function') {
        this.showToast(`Assigned ${chosenName}() to ${targetTask}`, 'cyan');
      }
    },

    async onGridRowChangeBlock(row, newBlockName) {
      if (!newBlockName || !this.selTask) return;
      const res = await this.apiPost('/api/task/grid_row', {
        action: 'assign', task_name: this.selTask, old_block_name: row.name,
        block_name: newBlockName, task_order: row.task_order || 10, enabled: row.enabled !== 0
      });
      if (!res.ok && res.error) this.showToast(res.error, 'error');
    },

    async onGridRowChangeOrder(row, newOrder) {
      const ord = parseInt(newOrder) || 10;
      row.task_order = ord;
      const res = await this.apiPost('/api/task/grid_row', {
        action: 'assign', task_name: this.selTask, block_name: row.name,
        task_order: ord, enabled: row.enabled !== 0
      });
      if (!res.ok && res.error) this.showToast(res.error, 'error');
    },

    async onGridRowToggleEnabled(row) {
      const next = !(row.enabled !== 0);
      row.enabled = next ? 1 : 0;
      const res = await this.apiPost('/api/task/grid_row', {
        action: 'assign', task_name: this.selTask, block_name: row.name,
        task_order: row.task_order || 10, enabled: next
      });
      if (!res.ok && res.error) this.showToast(res.error, 'error');
    },

    async onGridRowRemove(row) {
      row.task_name = 'NONE';
      const res = await this.apiPost('/api/task/grid_row', { action: 'unassign', task_name: this.selTask, block_name: row.name });
      if (!res.ok && res.error) this.showToast(res.error, 'error');
    },

    selectTask(t) {
      if (!t) return;
      if (this.selTask !== t.task_name) {
        this.taskDraftRows = [];
      }
      this.calOpen = false;
      this.selTask = t.task_name;
      const u = this.normalizeTaskUnit(t);
      const cyclicMs = clampMs(t.interval_ms || 1000);
      const rateUnit = CYCLIC_UNITS.includes(u) ? u : bestCyclicUnit(cyclicMs);
      const ownedList = this.taskOwnedFamiliesList(t);

      this.taskForm = {
        task_name: t.task_name, original_name: t.task_name, display_unit: u,
        rate_val: round2(cyclicMs / UNIT_MS[rateUnit]), cyclic_ms: cyclicMs, prev_unit: u,
        schedule_at: t.schedule_at || '06:00 AM', priority: t.priority, description: t.description || '',
        enabled: Boolean(t.enabled), max_consec_faults: t.max_consec_faults || 3,
        on_fault_block: t.on_fault_block || 'NONE', consec_faults: t.consec_faults || 0,
        overrun_count: t.overrun_count || 0, exceed_count: t.exceed_count ?? t.overrun_count ?? 0,
        cpu_core: Number(t.cpu_core ?? -1), active_core: Number(t.active_core ?? 0),
        thread_state: t.thread_state || (t.enabled ? 'IDLE' : 'IDLE'),
        owned_families: ownedList.join(','), owned_families_list: ownedList,
        status: t.status || 'READY'
      };
      this.parseScheduleIntoParts(u, this.taskForm.schedule_at);
    },

    newTask() {
      this.selTask = '';
      this.calOpen = false;
      this.taskForm = {
        task_name: '', original_name: '', display_unit: 'sec', rate_val: 1, cyclic_ms: 1000, prev_unit: 'sec',
        schedule_at: '06:00 AM', priority: 10, description: '', enabled: true, max_consec_faults: 3,
        on_fault_block: 'NONE', consec_faults: 0, overrun_count: 0, exceed_count: 0,
        cpu_core: -1, active_core: 0, thread_state: 'IDLE',
        owned_families: '', owned_families_list: [], status: 'READY'
      };
      this.parseScheduleIntoParts('sec', '06:00 AM');
      this.taskModalOpen = true;
    },

    // Returns true on success so the inspector only closes when the save went through.
    async saveTask() {
      const cleanName = String((this.taskForm && this.taskForm.task_name) || '').trim().toUpperCase().replace(/\s+/g, '_');
      if (!cleanName) {
        if (typeof this.showToast === 'function') this.showToast("Enter a Task ID.", 'error');
        return false;
      }
      this.taskForm.task_name = cleanName;
      const u = this.normalizeTaskUnit(this.taskForm);
      let ms;
      if (CAL_UNITS.includes(u)) {
        this.syncPartsToSchedule();
        ms = clampMs(this.taskForm.cyclic_ms || 1000); // ignored server-side for existing calendar tasks
      } else {
        ms = clampMs((parseFloat(this.taskForm.rate_val) || 1) * UNIT_MS[u]);
      }
      const ownedList = this.taskOwnedFamiliesList(this.taskForm);
      const ownedCsv = ownedList.join(',');
      const cpuCore = Number(this.taskForm.cpu_core ?? -1);
      const { prev_unit, cyclic_ms, ...form } = this.taskForm;
      const payload = {
        ...form,
        task_name: cleanName,
        display_unit: u,
        interval_ms: ms,
        cpu_core: isNaN(cpuCore) ? -1 : cpuCore,
        owned_families: ownedCsv,
        owned_families_list: ownedList
      };

      // Optimistically close modal & update state.tasks so UI responds immediately even when 0 tasks existed
      this.calOpen = false;
      this.taskModalOpen = false;
      if (!this.state) this.state = {};
      if (!Array.isArray(this.state.tasks)) this.state.tasks = [];
      const origName = String(this.taskForm.original_name || '').trim().toUpperCase();
      let existingIdx = this.state.tasks.findIndex(t => String(t.task_name || '').toUpperCase() === (origName || cleanName));
      const optimisticTask = {
        ...(existingIdx >= 0 ? this.state.tasks[existingIdx] : {}),
        task_name: cleanName,
        interval_ms: ms,
        display_unit: u,
        schedule_at: payload.schedule_at || '06:00 AM',
        priority: Number(payload.priority) || 10,
        enabled: Boolean(payload.enabled),
        description: payload.description || '',
        max_consec_faults: Number(payload.max_consec_faults) || 3,
        on_fault_block: payload.on_fault_block || 'NONE',
        consec_faults: Number(payload.consec_faults) || 0,
        overrun_count: Number(payload.overrun_count) || 0,
        exceed_count: Number(payload.exceed_count ?? payload.overrun_count ?? 0),
        cpu_core: payload.cpu_core,
        active_core: existingIdx >= 0 ? (this.state.tasks[existingIdx].active_core ?? 0) : 0,
        thread_state: existingIdx >= 0 ? (this.state.tasks[existingIdx].thread_state || 'IDLE') : 'IDLE',
        owned_families: ownedCsv,
        owned_families_list: ownedList,
        status: payload.status || 'OK',
        cycle_count: existingIdx >= 0 ? (this.state.tasks[existingIdx].cycle_count || 0) : 0,
        last_cycle_ms: existingIdx >= 0 ? (this.state.tasks[existingIdx].last_cycle_ms || 0) : 0
      };
      if (existingIdx >= 0) {
        this.state.tasks.splice(existingIdx, 1, optimisticTask);
      } else {
        this.state.tasks.push(optimisticTask);
      }
      this.selTask = cleanName;
      this.taskForm.original_name = cleanName;

      this.taskSaveBusy = true;
      try {
        const res = await this.apiPost('/api/task/save', payload);
        if (!res || !res.ok) {
          this.taskModalOpen = true;
          if (res && res.error && typeof this.showToast === 'function') this.showToast(res.error, 'error');
          return false;
        }
        if (res.schedule_at !== undefined) this.taskForm.schedule_at = res.schedule_at;
        if (CYCLIC_UNITS.includes(u)) this.taskForm.cyclic_ms = ms;
        const savedTask = (this.state.tasks || []).find(t => String(t.task_name || '').toUpperCase() === cleanName);
        if (savedTask) {
          this.selectTask(savedTask);
        } else {
          this.selTask = cleanName;
          this.taskForm.original_name = cleanName;
        }
        this.calOpen = false;
        this.taskModalOpen = false;
        if (typeof this.showToast === 'function') {
          this.showToast(`✓ Saved Master Task '${cleanName}'`, 'green');
        }
        return true;
      } catch (err) {
        this.taskModalOpen = true;
        if (typeof this.showToast === 'function') this.showToast('Failed to save Master Task', 'error');
        return false;
      } finally {
        this.taskSaveBusy = false;
      }
    },

    async resetWatchdog() {
      if (!this.selTask) return;
      const res = await this.apiPost('/api/task/reset_watchdog', { task_name: this.selTask });
      if (!res.ok && res.error) this.showToast(res.error, 'error');
    }
  };
})();
