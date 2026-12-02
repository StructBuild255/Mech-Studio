window.MechModGvl = {
  selFlightRecId: null,
  flightFrameIdx: 0,
  flightFramesById: {},
  _flightFetchPending: null,
  flightCaptureBusy: false,
  selectedGvlFamily: 'ALL',
  gvlSearch: '',
  gvlShowRawSystemSlots: false,
  selectedGvlKeys: {},
  lastClickedGvlKey: '',
  selectedDfName: '',
  dfForm: {
    name: 'sensor_pipeline',
    family: 'GENERAL',
    max_rows: 256,
    description: 'Shared-memory pipeline & telemetry DataFrame',
    columns: [
      { name: 'temp_f', type: 'float' },
      { name: 'humidity', type: 'float' },
      { name: 'status', type: 'string' }
    ]
  },

  openDataFramesView() {
    this.gvlSubView = 'dataframes';
    const dfs = (this.state && Array.isArray(this.state.dataframes)) ? this.state.dataframes : [];
    if (dfs.length > 0 && !this.selectedDfName) {
      this.selectDataFrame(dfs[0]);
    }
  },
  selectDataFrame(d) {
    if (!d) return;
    this.selectedDfName = d.name || '';
    const cols = Array.isArray(d.columns) && d.columns.length
      ? d.columns.map(c => ({ name: c.name, type: c.type || 'float' }))
      : (Array.isArray(d.col_names) ? d.col_names.map((cn, idx) => ({
          name: cn,
          type: (Array.isArray(d.col_types) && d.col_types[idx]) ? d.col_types[idx] : 'float'
        })) : []);
    this.dfForm = {
      name: d.name || '',
      family: (d.family || 'GENERAL').toUpperCase(),
      max_rows: Number(d.max_rows || 256),
      description: d.description || '',
      columns: cols.length ? cols : [{ name: 'value', type: 'float' }]
    };
  },
  createNewDataFrameDraft() {
    this.gvlSubView = 'dataframes';
    const dfs = (this.state && Array.isArray(this.state.dataframes)) ? this.state.dataframes : [];
    const idx = dfs.length + 1;
    const defFam = (this.selectedGvlFamily && this.selectedGvlFamily !== 'ALL') ? this.selectedGvlFamily : 'GENERAL';
    this.selectedDfName = '';
    this.dfForm = {
      name: `pipeline_table_${idx}`,
      family: defFam,
      max_rows: 256,
      description: 'Shared-memory 2D pipeline & telemetry table',
      columns: [
        { name: 'temp_f', type: 'float' },
        { name: 'humidity', type: 'float' },
        { name: 'status', type: 'string' }
      ]
    };
  },
  addDfColumnRow() {
    if (!this.dfForm) return;
    if (!Array.isArray(this.dfForm.columns)) this.dfForm.columns = [];
    this.dfForm.columns.push({ name: `col_${this.dfForm.columns.length + 1}`, type: 'float' });
  },
  removeDfColumnRow(idx) {
    if (!this.dfForm || !Array.isArray(this.dfForm.columns)) return;
    this.dfForm.columns.splice(idx, 1);
  },
  currentDataFrameObj() {
    const dfs = (this.state && Array.isArray(this.state.dataframes)) ? this.state.dataframes : [];
    const target = this.selectedDfName || (this.dfForm && this.dfForm.name) || '';
    return dfs.find(d => d.name === target) || { name: target, max_rows: (this.dfForm && this.dfForm.max_rows) || 256, rows: [], columns: [] };
  },
  currentDataFrameColumns() {
    const live = this.currentDataFrameObj();
    if (Array.isArray(live.columns) && live.columns.length) return live.columns;
    if (this.dfForm && Array.isArray(this.dfForm.columns) && this.dfForm.columns.length) {
      return this.dfForm.columns.filter(c => c && c.name && String(c.name).trim());
    }
    return [{ name: 'value', type: 'float' }];
  },
  async saveCurrentDataFrameSchema() {
    if (!this.dfForm || !String(this.dfForm.name || '').trim()) {
      return this.showToast('DataFrame name is required.', 'error');
    }
    const cleanName = String(this.dfForm.name).trim().replace(/\s+/g, '_');
    const cols = (this.dfForm.columns || [])
      .map(c => ({ name: String(c.name || '').trim().replace(/\s+/g, '_'), type: String(c.type || 'float').toLowerCase() }))
      .filter(c => c.name.length > 0);
    const res = await this.apiPost('/api/dataframe/save', {
      name: cleanName,
      family: String(this.dfForm.family || 'GENERAL').toUpperCase(),
      max_rows: Number(this.dfForm.max_rows || 256),
      description: this.dfForm.description || '',
      columns: cols
    });
    if (res && res.ok) {
      if (Array.isArray(res.dataframes)) this.state.dataframes = res.dataframes;
      this.selectedDfName = cleanName;
      this.dfForm.name = cleanName;
      this.showToast(`✓ Saved DataFrame df("${cleanName}") in /dev/shm`, 'green');
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },
  async deleteCurrentDataFrame() {
    const target = this.selectedDfName || (this.dfForm && this.dfForm.name);
    if (!target) return;
    this.askConfirm(`Delete DataFrame 'df("${target}")' from /dev/shm and SQLite?`, async () => {
      const res = await this.apiPost('/api/dataframe/delete', { name: target });
      if (res && res.ok) {
        if (Array.isArray(res.dataframes)) this.state.dataframes = res.dataframes;
        this.selectedDfName = (this.state.dataframes && this.state.dataframes[0]) ? this.state.dataframes[0].name : '';
        if (this.state.dataframes && this.state.dataframes[0]) this.selectDataFrame(this.state.dataframes[0]);
        this.showToast(`Deleted DataFrame '${target}'`, 'amber');
      }
    });
  },
  async pushNewDataFrameRowUI() {
    const target = this.selectedDfName || (this.dfForm && this.dfForm.name);
    if (!target) return this.showToast('Save DataFrame schema first.', 'error');
    if (!this.selectedDfName) {
      await this.saveCurrentDataFrameSchema();
    }
    const cols = this.currentDataFrameColumns();
    const rowObj = {};
    cols.forEach(c => {
      if (c.type === 'string') rowObj[c.name] = 'OK';
      else if (c.type === 'time') rowObj[c.name] = '08:00';
      else if (c.type === 'bool') rowObj[c.name] = false;
      else rowObj[c.name] = 0;
    });
    const res = await this.apiPost('/api/dataframe/push_row', { name: target, row: rowObj });
    if (res && res.ok && Array.isArray(res.dataframes)) {
      this.state.dataframes = res.dataframes;
    }
  },
  async updateDataFrameCellUI(rowIdx, colName, newVal) {
    const target = this.selectedDfName || (this.dfForm && this.dfForm.name);
    if (!target) return;
    const res = await this.apiPost('/api/dataframe/set_cell', {
      name: target,
      row: Number(rowIdx),
      col: colName,
      value: String(newVal ?? '')
    });
    if (res && res.ok && Array.isArray(res.dataframes)) {
      this.state.dataframes = res.dataframes;
    }
  },
  async popOldestDataFrameRowUI() {
    const target = this.selectedDfName || (this.dfForm && this.dfForm.name);
    if (!target) return;
    const res = await this.apiPost('/api/dataframe/pop_oldest', { name: target });
    if (res && res.ok && Array.isArray(res.dataframes)) {
      this.state.dataframes = res.dataframes;
    }
  },
  async clearDataFrameTableUI() {
    const target = this.selectedDfName || (this.dfForm && this.dfForm.name);
    if (!target) return;
    const res = await this.apiPost('/api/dataframe/clear', { name: target });
    if (res && res.ok && Array.isArray(res.dataframes)) {
      this.state.dataframes = res.dataframes;
      this.showToast(`Cleared all rows in df("${target}")`, 'cyan');
    }
  },
  exportDataFrameCsvUI() {
    const target = this.selectedDfName || (this.dfForm && this.dfForm.name);
    if (!target) return;
    window.open(`/api/dataframe/export_csv?name=${encodeURIComponent(target)}`, '_blank');
  },

  openBlackBoxView() {
    this.gvlSubView = 'blackbox';
    const recs = this.state.flight_recordings || [];
    if (recs.length > 0 && !this.selFlightRecId) {
      this.selectFlightRecording(recs[0]);
    }
  },
  async selectFlightRecording(rec) {
    if (!rec) return;
    this.selFlightRecId = rec.id;
    // /api/state carries recording metadata only; frames are fetched once per recording and cached by id
    // so periodic state refreshes (which replace state.flight_recordings) never blank the scrubber.
    if (Array.isArray(rec.frames) && rec.frames.length) {
      this.flightFramesById = { ...(this.flightFramesById || {}), [rec.id]: rec.frames };
    } else if (!((this.flightFramesById || {})[rec.id] || []).length) {
      let frames = [];
      try {
        const res = await fetch(`/api/flight_recorder/get?id=${encodeURIComponent(rec.id)}`, {
          headers: this.authHeaders()
        });
        if (res.ok) {
          const data = await res.json();
          if (data && data.ok && data.recording && Array.isArray(data.recording.frames)) {
            frames = data.recording.frames;
          }
        }
      } catch (e) {}
      this.flightFramesById = { ...(this.flightFramesById || {}), [rec.id]: frames };
    }
    const frames = (this.flightFramesById || {})[rec.id] || [];
    this.flightFrameIdx = Math.max(0, frames.length - 1);
  },
  currentFlightRecording() {
    const recs = this.state.flight_recordings || [];
    if (!recs.length) return null;
    return recs.find(r => r.id === this.selFlightRecId) || recs[0];
  },
  currentFlightFrames() {
    const rec = this.currentFlightRecording();
    if (!rec) return [];
    const cached = (this.flightFramesById || {})[rec.id];
    if (Array.isArray(cached)) return cached;
    if (Array.isArray(rec.frames) && rec.frames.length) return rec.frames;
    if (this._flightFetchPending !== rec.id) {
      this._flightFetchPending = rec.id;
      setTimeout(() => { this.selectFlightRecording(rec).finally(() => { this._flightFetchPending = null; }); }, 0);
    }
    return [];
  },
  currentFlightFrame() {
    const frames = this.currentFlightFrames();
    if (!frames.length) return { ts: 0, time_str: '--:--:--.---', tick: 0, globals: {}, do: {}, di: {} };
    const idx = Math.min(Math.max(0, Number(this.flightFrameIdx || 0)), frames.length - 1);
    return frames[idx] || frames[frames.length - 1];
  },
  currentFlightGlobalsEntries() {
    const frame = this.currentFlightFrame();
    const globs = (frame && frame.globals) ? frame.globals : {};
    const frames = this.currentFlightFrames();
    const firstGlobs = (frames.length > 0 && frames[0].globals) ? frames[0].globals : {};
    return Object.keys(globs)
      .filter(k => !k.startsWith('sys_'))
      .sort()
      .map(k => {
        const curVal = globs[k];
        const baseVal = firstGlobs[k];
        return {
          name: k,
          value: typeof curVal === 'object' ? JSON.stringify(curVal) : String(curVal ?? ''),
          baseValue: typeof baseVal === 'object' ? JSON.stringify(baseVal) : String(baseVal ?? ''),
          changed: JSON.stringify(curVal) !== JSON.stringify(baseVal)
        };
      });
  },
  async captureFlightSnapshot(reason = 'Manual Operator Black Box Snapshot') {
    this.flightCaptureBusy = true;
    try {
      const res = await this.apiPost('/api/flight_recorder/capture', { reason });
      if (res && res.ok) {
        if (!Array.isArray(this.state.flight_recordings)) {
          this.state.flight_recordings = [];
        }
        const newRec = {
          id: res.id,
          recorded_at: res.recorded_at,
          trigger_reason: res.trigger_reason,
          frame_count: res.frame_count,
          frames: res.frames || []
        };
        this.state.flight_recordings = [newRec, ...this.state.flight_recordings.filter(r => r.id !== newRec.id)].slice(0, 20);
        this.gvlSubView = 'blackbox';
        this.selectFlightRecording(newRec);
        this.showToast(`Captured Black Box Recording #${res.id} (${res.frame_count} frames)`, 'green');
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    } finally {
      this.flightCaptureBusy = false;
    }
  },

  isSysGlobal(g) {
    if (!g) return false;
    const n = String(g._orig_name || g.name || '').trim().toLowerCase();
    return n.startsWith('sys_');
  },
  isRawSystemPlumbingGlobal(g) {
    if (!g) return false;
    const fam = String(g._orig_family || g.family || 'GENERAL').trim().toUpperCase();
    return ['MOTION', 'AXIS', 'CYL', 'MOVER', 'LOOP', 'FSM'].includes(fam);
  },
  gvlWriterOwnerOptions() {
    const opts = [
      { value: 'ANY', label: 'Any (Legacy RW)' },
      { value: 'HMI', label: 'HMI Setpoint (Read-Only in Blocks)' },
      { value: 'HARDWARE', label: 'Hardware Read-Only' }
    ];
    ((this.state && Array.isArray(this.state.blocks)) ? this.state.blocks : []).forEach(b => {
      if (b && b.name) {
        opts.push({ value: `BLOCK:${b.name}`, label: `Function Block: ${b.name}` });
      }
    });
    return opts;
  },
  formatWriterOwnerBadge(g) {
    const raw = String((g && g.writer_owner) || 'ANY').trim();
    const up = raw.toUpperCase();
    if (!up || up === 'ANY') {
      return { text: 'RW', title: 'Writer Owner: Any (Legacy Read/Write)', cls: 'bg-gh-inset border-gh-border text-gh-muted' };
    }
    if (up === 'HMI') {
      return { text: 'HMI', title: 'Writer Owner: HMI Setpoint (Read-Only in Function Blocks)', cls: 'bg-purple-500/20 border-purple-500/45 text-gh-purple' };
    }
    if (up === 'HARDWARE') {
      return { text: 'HW', title: 'Writer Owner: Hardware Input (Read-Only in Function Blocks)', cls: 'bg-cyan-500/20 border-cyan-500/45 text-gh-cyan' };
    }
    if (up.startsWith('BLOCK:')) {
      const bnm = raw.slice(6).trim();
      return { text: bnm, title: `Single-Writer Owner: Function Block '${bnm}'`, cls: 'bg-emerald-500/20 border-emerald-500/45 text-gh-green' };
    }
    return { text: raw, title: `Writer Owner: ${raw}`, cls: 'bg-amber-500/20 border-amber-500/45 text-gh-amber' };
  },
  gvlStorageBadgeStyle(pers) {
    if (Number(pers) === 0) {
      return 'color: #38bdf8; border-color: rgba(56, 189, 248, 0.45); background: rgba(56, 189, 248, 0.10);';
    }
    return 'color: #f59e0b; border-color: rgba(245, 158, 11, 0.55); background: rgba(245, 158, 11, 0.12);';
  },
  gvlTypeBadgeStyle(vt) {
    const t = String(vt || 'float').toLowerCase();
    const map = {
      float:     'color: #79c0ff; border-color: rgba(121, 192, 255, 0.45); background: rgba(121, 192, 255, 0.10);',
      int:       'color: #3fb950; border-color: rgba(63, 185, 80, 0.45); background: rgba(63, 185, 80, 0.10);',
      str:       'color: #d2a8ff; border-color: rgba(210, 168, 255, 0.45); background: rgba(210, 168, 255, 0.10);',
      bool:      'color: #f59e0b; border-color: rgba(245, 158, 11, 0.45); background: rgba(245, 158, 11, 0.10);',
      time:      'color: #2dd4bf; border-color: rgba(45, 212, 191, 0.50); background: rgba(45, 212, 191, 0.12);',
      date:      'color: #a3e635; border-color: rgba(163, 230, 53, 0.50); background: rgba(163, 230, 53, 0.12);',
      lookup:    'color: #ffa657; border-color: rgba(255, 166, 87, 0.50); background: rgba(255, 166, 87, 0.12);',
      array:     'color: #38bdf8; border-color: rgba(56, 189, 248, 0.50); background: rgba(56, 189, 248, 0.12);',
      dataframe: 'color: #ff7b72; border-color: rgba(255, 123, 114, 0.50); background: rgba(255, 123, 114, 0.12);',
      json:      'color: #e3b341; border-color: rgba(227, 179, 65, 0.45); background: rgba(227, 179, 65, 0.10);'
    };
    return map[t] || map.float;
  },
  todayIsoDateStr() {
    const d = new Date();
    const yyyy = d.getFullYear();
    const mm = String(d.getMonth() + 1).padStart(2, '0');
    const dd = String(d.getDate()).padStart(2, '0');
    return `${yyyy}-${mm}-${dd}`;
  },
  normalizeTimeVal(raw) {
    const s = String(raw ?? '').trim();
    if (!s || s === '0' || s === '0.0') return '08:00';
    const m = s.match(/^(\d{1,2}):(\d{1,2})(?::(\d{1,2}))?$/);
    if (!m) return s;
    const hh = String(Math.min(23, Math.max(0, parseInt(m[1], 10) || 0))).padStart(2, '0');
    const mm = String(Math.min(59, Math.max(0, parseInt(m[2], 10) || 0))).padStart(2, '0');
    if (m[3] !== undefined) {
      const ss = String(Math.min(59, Math.max(0, parseInt(m[3], 10) || 0))).padStart(2, '0');
      return `${hh}:${mm}:${ss}`;
    }
    return `${hh}:${mm}`;
  },
  onGlobalTypeChange(g, autoSave = true) {
    if (!g) return;
    const vt = String(g.var_type || 'float').toLowerCase();
    const curVal = String(g._edit_val ?? g.value_str ?? '').trim();
    const curInit = String(g.initial_value ?? '').trim();
    if (vt === 'time') {
      if (!/^\d{1,2}:\d{1,2}(:\d{1,2})?$/.test(curVal)) {
        g._edit_val = '08:00';
        g.value_str = '08:00';
        g.live_value = '08:00';
      } else {
        g._edit_val = this.normalizeTimeVal(curVal);
        g.value_str = g._edit_val;
        g.live_value = g._edit_val;
      }
      if (!/^\d{1,2}:\d{1,2}(:\d{1,2})?$/.test(curInit)) {
        g.initial_value = g._edit_val || '08:00';
      } else {
        g.initial_value = this.normalizeTimeVal(curInit);
      }
    } else if (vt === 'date') {
      const today = this.todayIsoDateStr();
      if (!/^\d{4}-\d{2}-\d{2}$/.test(curVal)) {
        g._edit_val = today;
        g.value_str = today;
        g.live_value = today;
      }
      if (!/^\d{4}-\d{2}-\d{2}$/.test(curInit)) {
        g.initial_value = g._edit_val || today;
      }
    }
    if (autoSave) {
      this.saveGlobalRow(g);
    }
  },
  rawPlumbingGlobalsCount() {
    return ((this.state && Array.isArray(this.state.globals)) ? this.state.globals : [])
      .filter(g => this.isRawSystemPlumbingGlobal(g)).length;
  },
  userGlobals() {
    return (this.state.globals || []).filter(g => !this.isSysGlobal(g) && (this.gvlShowRawSystemSlots || !this.isRawSystemPlumbingGlobal(g)));
  },
  sysGlobals() {
    return (this.state.globals || []).filter(g => this.isSysGlobal(g));
  },
  gvlBaseGlobals() {
    if (this.gvlTagFilter === 'SYSTEM' || this.gvlTagFilter === 'SYS') return this.sysGlobals();
    if (this.gvlTagFilter === 'ALL') {
      return (this.state.globals || []).filter(g => this.gvlShowRawSystemSlots || !this.isRawSystemPlumbingGlobal(g));
    }
    return this.userGlobals();
  },
  gvlFamilyStats() {
    const rawFams = (typeof this.availableFamilies === 'function') ? this.availableFamilies() : ['GENERAL'];
    const fams = this.gvlShowRawSystemSlots
      ? rawFams
      : rawFams.filter(f => !['MOTION', 'AXIS', 'CYL', 'MOVER', 'LOOP', 'FSM'].includes(String(f || '').toUpperCase()));
    const baseList = this.gvlBaseGlobals();
    return fams.map(fam => {
      const members = baseList.filter(g => String(g.family || 'GENERAL').toUpperCase() === fam);
      const staleCount = members.filter(g => g.quality === 'STALE' || g.quality === 'FAULT').length;
      let dotClass = 'bg-gh-muted/60';
      if (staleCount > 0) dotClass = 'bg-gh-coral shadow-[0_0_6px_#ff7b72]';
      else if (members.length > 0) dotClass = 'bg-gh-cyan';
      return {
        name: fam,
        count: members.length,
        staleCount,
        dotClass
      };
    });
  },
  async promptNewGvlFamily() {
    const n = prompt('Enter new Family name:');
    if (!n || !n.trim()) return;
    const clean = n.trim().toUpperCase().replace(/\s+/g, '_');
    const res = await this.apiPost('/api/family/save', { name: clean, description: '' });
    if (res && res.ok) {
      this.selectedGvlFamily = clean;
      if (typeof this.showToast === 'function') {
        this.showToast(`✓ Created family '${clean}'`, 'amber');
      }
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },
  filteredGlobals() {
    const base = this.gvlBaseGlobals();
    const famFilter = String(this.selectedGvlFamily || 'ALL').toUpperCase();
    const q = String(this.gvlSearch || '').trim().toLowerCase();
    return base.filter(g => {
      const gFam = String(g.family || 'GENERAL').toUpperCase();
      if (famFilter !== 'ALL' && gFam !== famFilter) return false;
      if (!q) return true;
      return (
        String(g.name || '').toLowerCase().includes(q) ||
        gFam.toLowerCase().includes(q) ||
        String(g.var_type || '').toLowerCase().includes(q) ||
        String(g.description || '').toLowerCase().includes(q) ||
        String(g._edit_val ?? g.value_str ?? '').toLowerCase().includes(q)
      );
    });
  },
  globalUsedInRefs(g) {
    if (!g) return [];
    const gname = String(g._orig_name || g.name || '').trim();
    if (!gname) return [];
    const esc = gname.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const dotRe = new RegExp(`\\bg\\.(?:[a-zA-Z_][a-zA-Z0-9_]*\\.)?${esc}\\b`);
    const fnRe = new RegExp(`\\b(?:g\\.(?:get|set)_(?:int|float|bool|str)|lut\\.(?:interp|setPoint)|arr\\.(?:push|mean|rms|std|peakToPeak|crestFactor|clear)|df\\.(?:push|mean|min|max|count|clear)|ml\\.(?:trainIsolationForest|isolationScore))\\s*\\(\\s*['"]${esc}['"]`);
    const refs = [];

    // 1. Function Blocks
    (this.state.blocks || []).forEach(b => {
      const code = String(b.code || '');
      if (dotRe.test(code) || fnRe.test(code)) {
        refs.push({
          key: `blk_${b.name}`,
          type: 'block',
          label: b.name,
          target: b.name,
          title: `Function Block: ${b.name} (Click to open)`
        });
      }
    });

    // 2. HMI Widgets
    const widgets = (typeof this.hmiCfg === 'function' && this.hmiCfg() && Array.isArray(this.hmiCfg().widgets))
      ? this.hmiCfg().widgets
      : ((this.state.hmi && Array.isArray(this.state.hmi.widgets)) ? this.state.hmi.widgets : []);
    widgets.forEach(w => {
      const wg = String(w.watch_global || '').trim().replace(/^g\./, '');
      const wrg = String(w.write_global || '').trim().replace(/^g\./, '');
      const bg = String(w.bind_global || '').trim().replace(/^g\./, '');
      if (wg === gname || wrg === gname || bg === gname) {
        refs.push({
          key: `hmi_${w.id}`,
          type: 'hmi',
          label: `HMI: ${w.id || w.label}`,
          target: w.id,
          tabIdx: Number(w.tab_index ?? w.tab ?? 0),
          title: `HMI Widget: ${w.label || w.id} on Tab #${Number(w.tab_index ?? w.tab ?? 0) + 1} (Click to inspect in HMI Builder)`
        });
      }
    });

    // 3. Reactive Watchers
    (this.state.watchers || []).forEach(w => {
      if (String(w.var_name || '').trim().replace(/^g\./, '') === gname) {
        refs.push({
          key: `watch_${w.id || w.name}`,
          type: 'watcher',
          label: `Watch: ${w.name}`,
          target: w.name,
          title: `Reactive Watcher: ${w.name} -> ${w.target_block}`
        });
      }
    });

    // 4. HAL Digital I/O Points
    const ioPts = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    ioPts.forEach(pt => {
      let rawTag = String(pt.mirror_global || pt.mapped_global || '').trim();
      const pIdx = rawTag.indexOf('(');
      if (pIdx >= 0) rawTag = rawTag.slice(0, pIdx).trim();
      rawTag = rawTag.replace(/^g\./i, '');
      const dotIdx = rawTag.indexOf('.');
      const tagFam = dotIdx > 0 ? rawTag.slice(0, dotIdx).trim().toUpperCase() : '';
      const tagVar = dotIdx > 0 ? rawTag.slice(dotIdx + 1).trim() : rawTag;
      const gFam = String(g.family || 'GENERAL').trim().toUpperCase();
      if (tagVar === gname && (!tagFam || tagFam === gFam)) {
        const ch = pt.point || pt.channel || 'IO';
        refs.push({
          key: `hal_${ch}`,
          type: 'hal',
          label: `HAL: ${ch}`,
          target: ch,
          title: `Digital I/O Channel: ${ch}`
        });
      }
    });

    return refs;
  },
  openGlobalRef(ref) {
    if (!ref) return;
    if (ref.type === 'block') {
      const b = (this.state.blocks || []).find(x => x.name === ref.target);
      if (b && typeof this.selectBlock === 'function') this.selectBlock(b);
      this.switchTab('studio');
    } else if (ref.type === 'hmi') {
      this.hmiActiveTab = Number(ref.tabIdx || 0);
      this.selHmiWidgetId = ref.target;
      this.switchTab('hmi');
    } else if (ref.type === 'watcher') {
      this.gvlSubView = 'watchers';
    } else if (ref.type === 'hal') {
      this.halSubView = 'dio';
      this.switchTab('hal');
    }
  },
  displayGvlVal(g) {
    if (!g) return '';
    if (g.var_type === 'secret') return '••••••••••••';
    const v = (g.live_value !== undefined && g.live_value !== null) ? g.live_value : g.value_str;
    if (v !== null && typeof v === 'object') {
      try { return JSON.stringify(v); } catch (e) { return String(g.value_str || ''); }
    }
    return String(v ?? '');
  },
  syncLiveGvlInputsDom() {
    if (typeof document === 'undefined' || !this.state || !Array.isArray(this.state.globals)) return;
    const activeEl = document.activeElement;
    const inputsByKey = {};
    document.querySelectorAll('input[data-gvl-live-input]').forEach(el => {
      const k = el.getAttribute('data-gvl-live-input');
      if (k) inputsByKey[k] = el;
    });
    this.state.globals.forEach(g => {
      if (!g) return;
      const key = g._orig_name || g.name;
      const inputEl = inputsByKey[key] || inputsByKey[g.name] || null;
      if (inputEl && activeEl === inputEl) {
        g._live_editing = true;
        return;
      }
      g._live_editing = false;
      const rowEl = inputEl ? inputEl.closest('tr[data-gvl-row]') : null;
      if (!rowEl || !activeEl || !rowEl.contains(activeEl)) {
        g._editing = false;
      }
      const nextDisp = this.displayGvlVal(g);
      if (g._edit_val !== nextDisp) {
        g._edit_val = nextDisp;
      }
      if (inputEl && inputEl.value !== nextDisp) {
        inputEl.value = nextDisp;
      }
    });
  },
  prepGridState(unsavedGlobals = [], editingGlobals = {}, unsavedWatchers = [], prevUidMap = {}) {
    (this.state.globals || []).forEach(g => {
      g.family = String(g.family || 'GENERAL').toUpperCase();
      if (!g.access_scope) g.access_scope = 'private';
      if (!g.writer_owner) g.writer_owner = 'ANY';
      if (!g.bob_exposure) g.bob_exposure = 'EXCLUDED';
      if (g.bob_min_tier === undefined || g.bob_min_tier === null) g.bob_min_tier = 1;
      // Pass 3: identity is (family, name); remember both so renames/family moves keep the slot
      g._orig_name = g.name; g._orig_family = g.family;
      const famKey = g.family + '.' + g.name;
      if (!g._uid) {
        g._uid = (prevUidMap && (prevUidMap[famKey] || prevUidMap[g.name]))
          || ('g_' + g.family + '.' + g.name);
      }
      const ed = editingGlobals && (editingGlobals[famKey] || editingGlobals[g.name]);
      if (ed) {
        Object.assign(g, ed);
      }
      if (!g._live_editing) {
        g._edit_val = this.displayGvlVal(g);
      }
    });
    if (Array.isArray(unsavedGlobals) && unsavedGlobals.length) {
      unsavedGlobals.forEach(ug => {
        ug.family = String(ug.family || 'GENERAL').toUpperCase();
        if (!this.state.globals.some(x => (x.name === ug.name && String(x.family || 'GENERAL').toUpperCase() === ug.family) || x._uid === ug._uid)) {
          this.state.globals.push(ug);
        }
      });
    }
    (this.state.watchers || []).forEach(w => { w._orig_name = w.name; });
    if (Array.isArray(unsavedWatchers) && unsavedWatchers.length) {
      unsavedWatchers.forEach(uw => {
        if (!this.state.watchers.some(x => x.name === uw.name || x.id === uw.id)) {
          this.state.watchers.push(uw);
        }
      });
    }
    (this.state.devices || []).forEach(d => { d._orig_name = d.name; });
    if (this.selectedGvlKeys && typeof this.selectedGvlKeys === 'object') {
      const validKeys = new Set();
      (this.state.globals || []).forEach(g => {
        const k = this.gvlRowSelectionKey(g);
        if (k && !this.isReservedSysGlobalUI(g)) validKeys.add(k);
      });
      const curKeys = Object.keys(this.selectedGvlKeys);
      if (curKeys.some(k => !validKeys.has(k))) {
        const pruned = {};
        curKeys.forEach(k => { if (validKeys.has(k) && this.selectedGvlKeys[k]) pruned[k] = true; });
        this.selectedGvlKeys = pruned;
      }
    }
  },
  selectGlobal(g) { this.selGlobal = g.name; this.gvlSubView = 'vars'; },
  newGlobal() { this.addGlobalRow(); },
  addGlobalRow() {
    this.gvlSubView = 'vars';
    const list = this.state.globals || [];
    let idx = list.length + 1;
    let gname = `new_var_${idx}`;
    while (list.some(x => x.name === gname)) { idx++; gname = `new_var_${idx}`; }
    const defaultFam = (this.selectedGvlFamily && this.selectedGvlFamily !== 'ALL')
      ? String(this.selectedGvlFamily).toUpperCase()
      : 'GENERAL';
    list.push({
      name: gname,
      _orig_name: '',
      _orig_family: defaultFam,
      family: defaultFam,
      var_type: 'float',
      persistent: 0,
      stale_timeout_ms: 0,
      quality: 'GOOD',
      age_ms: 0,
      value_str: '0.0',
      initial_value: '0.0',
      live_value: 0.0,
      _edit_val: '0.0',
      description: '',
      access_scope: 'private',
      writer_owner: 'ANY',
      bob_exposure: 'EXCLUDED',
      bob_min_tier: 1,
      _isNew: true,
      _uid: 'new_' + Date.now() + '_' + Math.random()
    });
    this.selGlobal = gname;
  },
  async saveGlobalRow(g) {
    if (!g) return;
    if (g._saving) {
      g._saveQueued = true;
      return;
    }
    const cleanName = (g.name || '').trim().replace(/^g\./, '').replace(/\s+/g, '_');
    if (!cleanName) return this.showToast('Variable name is required.', 'error');
    g._saving = true;
    try {
      let valStr = g.var_type === 'bool' ? String(Boolean(g.live_value)) : (g._edit_val !== undefined ? String(g._edit_val) : this.displayGvlVal(g));
      let initStr = g.initial_value !== undefined && g.initial_value !== null ? String(g.initial_value) : '';
      if (g.var_type === 'time') {
        valStr = this.normalizeTimeVal(valStr);
        initStr = (!initStr || initStr === '0' || initStr === '0.0') ? valStr : this.normalizeTimeVal(initStr);
        g._edit_val = valStr;
        g.initial_value = initStr;
      } else if (g.var_type === 'date') {
        const today = this.todayIsoDateStr();
        if (!valStr || valStr === '0' || valStr === '0.0' || !/^\d{4}-\d{2}-\d{2}$/.test(valStr.trim())) valStr = today;
        if (!initStr || initStr === '0' || initStr === '0.0' || !/^\d{4}-\d{2}-\d{2}$/.test(initStr.trim())) initStr = valStr;
        g._edit_val = valStr;
        g.initial_value = initStr;
      } else if (valStr === '0.0' || valStr === '0' || valStr === '') {
        if (g.var_type === 'lookup') {
          valStr = '-20:140, 0:125, 32:100, 65:70';
          if (initStr === '0.0' || initStr === '0' || initStr === '') initStr = valStr;
        } else if (g.var_type === 'array') {
          valStr = '[]';
          if (initStr === '0.0' || initStr === '0' || initStr === '') initStr = '[]';
        } else if (g.var_type === 'dataframe') {
          valStr = 'DataFrame(0 rows)';
          if (initStr === '0.0' || initStr === '0' || initStr === '') initStr = 'DataFrame(0 rows)';
        } else if (g.var_type === 'json') {
          valStr = '{}';
          if (initStr === '0.0' || initStr === '0' || initStr === '') initStr = '{}';
        }
        g._edit_val = valStr;
        g.initial_value = initStr;
      }
      if ((valStr === '' || (g._isNew && valStr === '0' && initStr !== '' && initStr !== '0')) && initStr !== '') {
        valStr = initStr;
        g._edit_val = initStr;
      }
      const cleanFam = String(g.family || 'GENERAL').trim().toUpperCase() || 'GENERAL';
      const prevOrigName = g._orig_name || cleanName;
      const prevOrigFam = g._orig_family || cleanFam;
      const cleanType = g.var_type || 'float';
      g.name = cleanName;
      g.family = cleanFam;
      g.type = cleanType;
      const wasNew = g._isNew;
      g._isNew = false;
      g._editing = false;
      g._orig_name = cleanName;
      g._orig_family = cleanFam;

      const httpRes = await fetch('/api/global/save', {
        method: 'POST',
        headers: this.authHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify({
          name: cleanName, original_name: prevOrigName,
          family: cleanFam, original_family: prevOrigFam,
          var_type: cleanType, persistent: Number(g.persistent ?? 1),
          stale_timeout_ms: Math.max(0, Number(g.stale_timeout_ms || 0)),
          value_str: valStr, initial_value: initStr, description: g.description || '',
          access_scope: g.access_scope || 'private',
          writer_owner: g.writer_owner || 'ANY',
          bob_exposure: g.bob_exposure || 'EXCLUDED',
          bob_min_tier: Number(g.bob_min_tier ?? 1)
        })
      });
      const res = await httpRes.json();
      if (!res || !res.ok) {
        g._isNew = wasNew;
        g._orig_name = prevOrigName;
        g._orig_family = prevOrigFam;
        if (res && res.error) this.showToast(res.error, 'error');
      } else {
        if (Array.isArray(res.families)) {
          this.state.families = res.families;
        }
        // Update g in-place from server response without replacing the DOM row reference or changing g._uid
        if (Array.isArray(res.globals)) {
          const srvMatch = res.globals.find(x =>
            String(x.family || 'GENERAL').toUpperCase() === cleanFam && x.name === cleanName
          );
          if (srvMatch && !g._saveQueued) {
            g.live_value = srvMatch.live_value;
            g.value_str = srvMatch.value_str ?? srvMatch.value ?? valStr;
            g.value = g.value_str;
            g.quality = srvMatch.quality || g.quality || 'GOOD';
            g.updated_at = srvMatch.updated_at || g.updated_at;
            if (srvMatch.access_scope) g.access_scope = srvMatch.access_scope;
            if (srvMatch.writer_owner) g.writer_owner = srvMatch.writer_owner;
            if (srvMatch.bob_exposure) g.bob_exposure = srvMatch.bob_exposure;
            if (srvMatch.bob_min_tier !== undefined) g.bob_min_tier = Number(srvMatch.bob_min_tier);
            if (!g._live_editing) {
              g._edit_val = this.displayGvlVal(g);
            }
          }
          // Remove any duplicate stale entry if a rename/family move merged rows
          if (Array.isArray(this.state.globals)) {
            this.state.globals = this.state.globals.filter(x =>
              x === g || !(x.name === cleanName && String(x.family || 'GENERAL').toUpperCase() === cleanFam)
            );
          }
        }
        g._orig_name = cleanName;
        g._orig_family = cleanFam;
        this.selGlobal = cleanName;
        if (typeof this.broadcastStudioUpdate === 'function') {
          this.broadcastStudioUpdate('global_saved', { name: cleanName, family: cleanFam });
        }
        if (typeof this.showToast === 'function' && !g._saveQueued) {
          this.showToast(`✓ Saved g.${cleanFam.toLowerCase()}.${cleanName} (${g.var_type || 'float'})`, 'green');
        }
      }
    } finally {
      g._saving = false;
      if (g._saveQueued) {
        g._saveQueued = false;
        await this.saveGlobalRow(g);
      }
    }
  },
  async saveAllGlobalRows() {
    const list = this.filteredGlobals();
    if (!Array.isArray(list) || list.length === 0) {
      if (typeof this.showToast === 'function') this.showToast('No global variables to save.', 'amber');
      return;
    }
    const payloadRows = [];
    list.forEach(g => {
      if (!g) return;
      const cleanName = (g.name || '').trim().replace(/^g\./, '').replace(/\s+/g, '_');
      if (!cleanName) return;
      let valStr = g.var_type === 'bool' ? String(Boolean(g.live_value)) : (g._edit_val !== undefined ? String(g._edit_val) : this.displayGvlVal(g));
      let initStr = g.initial_value !== undefined && g.initial_value !== null ? String(g.initial_value) : '';
      if (g.var_type === 'time') {
        valStr = this.normalizeTimeVal(valStr);
        initStr = (!initStr || initStr === '0' || initStr === '0.0') ? valStr : this.normalizeTimeVal(initStr);
        g._edit_val = valStr;
        g.initial_value = initStr;
      } else if (g.var_type === 'date') {
        const today = this.todayIsoDateStr();
        if (!valStr || valStr === '0' || valStr === '0.0' || !/^\d{4}-\d{2}-\d{2}$/.test(valStr.trim())) valStr = today;
        if (!initStr || initStr === '0' || initStr === '0.0' || !/^\d{4}-\d{2}-\d{2}$/.test(initStr.trim())) initStr = valStr;
        g._edit_val = valStr;
        g.initial_value = initStr;
      }
      if ((valStr === '' || (g._isNew && valStr === '0' && initStr !== '' && initStr !== '0')) && initStr !== '') {
        valStr = initStr;
        g._edit_val = initStr;
      }
      const cleanFam = String(g.family || 'GENERAL').trim().toUpperCase() || 'GENERAL';
      g.family = cleanFam;
      g.name = cleanName;
      payloadRows.push({
        name: cleanName,
        original_name: g._orig_name || cleanName,
        family: cleanFam,
        original_family: g._orig_family || cleanFam,
        var_type: g.var_type || 'str',
        persistent: Number(g.persistent ?? 1),
        stale_timeout_ms: Math.max(0, Number(g.stale_timeout_ms || 0)),
        value_str: valStr,
        initial_value: initStr,
        description: g.description || '',
        access_scope: g.access_scope || 'private',
        writer_owner: g.writer_owner || 'ANY',
        bob_exposure: g.bob_exposure || 'EXCLUDED',
        bob_min_tier: Number(g.bob_min_tier ?? 1)
      });
    });
    if (payloadRows.length === 0) return;
    const res = await this.apiPost('/api/globals/save_all', { globals: payloadRows });
    if (res && res.ok) {
      if (Array.isArray(res.globals)) {
        this.state.globals = res.globals;
        if (typeof this.prepGridState === 'function') this.prepGridState();
      }
      if (Array.isArray(res.families)) {
        this.state.families = res.families;
      }
      list.forEach(g => {
        if (!g) return;
        const cleanName = (g.name || '').trim().replace(/^g\./, '').replace(/\s+/g, '_');
        if (cleanName) g._orig_name = cleanName;
        g._orig_family = String(g.family || 'GENERAL').toUpperCase();
        g._isNew = false;
        g._editing = false;
        g._live_editing = false;
      });
      if (typeof this.showToast === 'function') {
        this.showToast(`✓ Saved ${res.saved || payloadRows.length} global variable(s)`, 'green');
      }
    } else if (res && res.error && typeof this.showToast === 'function') {
      this.showToast(res.error, 'error');
    }
  },
  forcedGlobalsCount() {
    return ((this.state && Array.isArray(this.state.globals)) ? this.state.globals : []).filter(g => g && g.forced).length;
  },
  async toggleForceGlobal(g) {
    if (!g) return;
    const cleanName = (g._orig_name || g.name || '').trim().replace(/^g\./, '').replace(/\s+/g, '_');
    if (!cleanName) return this.showToast('Save variable name first before forcing.', 'error');
    if (g._isNew && !g._orig_name) {
      await this.saveGlobalRow(g);
    }
    const nextForced = !Boolean(g.forced);
    let valStr = g.var_type === 'bool'
      ? String(Boolean(g.live_value))
      : (g._edit_val !== undefined ? String(g._edit_val) : this.displayGvlVal(g));
    const res = await this.apiPost('/api/globals/force', {
      name: cleanName,
      family: String(g._orig_family || g.family || 'GENERAL').toUpperCase(),
      forced: nextForced,
      value: valStr,
      value_str: valStr
    });
    if (res && res.ok) {
      g.forced = Boolean(res.forced);
      g.forced_value = res.forced_value || (nextForced ? valStr : '');
      g._editing = false;
      const famLow = String(g.family || 'GENERAL').toLowerCase();
      if (typeof this.showToast === 'function') {
        this.showToast(
          nextForced
            ? `⚠ Forced g.${famLow}.${cleanName} = ${valStr} (PLC writes locked)`
            : `✓ Released force on g.${famLow}.${cleanName}`,
          nextForced ? 'amber' : 'cyan'
        );
      }
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },
  async unforceAllGlobals() {
    const res = await this.apiPost('/api/globals/unforce_all', {});
    if (res && res.ok) {
      (this.state.globals || []).forEach(g => {
        g.forced = false;
        g.forced_value = '';
      });
      if (this.state.mechlink && Array.isArray(this.state.mechlink.adopted)) {
        this.state.mechlink.adopted.forEach(ml => {
          (ml.channels || []).forEach(ch => { ch.forced = false; });
        });
      }
      if (typeof this.showToast === 'function') {
        this.showToast(`✓ Released all variable forces (${res.cleared || 0} cleared)`, 'cyan');
      }
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },
  async resetGlobalInitial(g) {
    if (!g) return;
    if (g._isNew && !g._orig_name) {
      g._edit_val = String(g.initial_value ?? '');
      g.live_value = g.initial_value ?? '';
      return;
    }
    const target = g._orig_name || g.name;
    if (g._editing) {
      g._editing = false;
      await this.saveGlobalRow(g);
    }
    const res = await this.apiPost('/api/global/reset_initial', { name: target, family: String(g._orig_family || g.family || 'GENERAL').toUpperCase() });
    if (!res.ok && res.error) this.showToast(res.error, 'error');
  },
  async setFamilyAccessScope(family, accessScope) {
    const cleanFam = String(family || 'GENERAL').trim().toUpperCase() || 'GENERAL';
    const cleanScope = String(accessScope || 'private').trim().toLowerCase() || 'private';
    const res = await this.apiPost('/api/global/family_access_scope', {
      family: cleanFam,
      access_scope: cleanScope
    });
    if (res && res.ok) {
      if (Array.isArray(this.state && this.state.globals)) {
        this.state.globals.forEach(g => {
          if (g && String(g.family || 'GENERAL').toUpperCase() === cleanFam) {
            g.access_scope = res.access_scope || cleanScope;
          }
        });
      }
      const label = cleanScope === 'read_write' ? 'EXTERNAL READ / WRITE (RW)' : (cleanScope === 'read_only' ? 'EXTERNAL READ-ONLY (RO)' : 'LOCAL PRIVATE (PRIV)');
      if (typeof this.showToast === 'function') {
        this.showToast(`✓ Family '${cleanFam}' (${res.updated || 0} globals) set to ${label}`, 'cyan');
      }
    } else if (res && res.error && typeof this.showToast === 'function') {
      this.showToast(res.error, 'error');
    }
  },
  async setFamilyBobExposure(family, bobExposure, bobMinTier = 1) {
    const cleanFam = String(family || 'GENERAL').trim().toUpperCase() || 'GENERAL';
    const cleanExp = String(bobExposure || 'EXCLUDED').trim().toUpperCase() || 'EXCLUDED';
    const cleanTier = Math.max(0, Math.min(2, Number(bobMinTier ?? 1)));
    const res = await this.apiPost('/api/global/family_bob_exposure', {
      family: cleanFam,
      bob_exposure: cleanExp,
      bob_min_tier: cleanTier
    });
    if (res && res.ok) {
      if (Array.isArray(this.state && this.state.globals)) {
        this.state.globals.forEach(g => {
          if (g && String(g.family || 'GENERAL').toUpperCase() === cleanFam) {
            g.bob_exposure = res.bob_exposure || cleanExp;
            g.bob_min_tier = res.bob_min_tier !== undefined ? Number(res.bob_min_tier) : cleanTier;
          }
        });
      }
      if (typeof this.showToast === 'function') {
        this.showToast(`✓ Family '${cleanFam}' (${res.updated || 0} globals) B.O.B. exposure -> ${res.bob_exposure || cleanExp} (L${cleanTier})`, 'purple');
      }
    } else if (res && res.error && typeof this.showToast === 'function') {
      this.showToast(res.error, 'error');
    }
  },
  async quickToggleBool(g) {
    const res = await this.apiPost('/api/global/save', {
      name: g.name, original_name: g._orig_name || g.name,
      family: String(g.family || 'GENERAL').trim().toUpperCase() || 'GENERAL',
      original_family: String(g._orig_family || g.family || 'GENERAL').trim().toUpperCase() || 'GENERAL',
      var_type: 'bool',
      persistent: g.persistent ?? 1, stale_timeout_ms: Math.max(0, Number(g.stale_timeout_ms || 0)),
      value_str: String(!g.live_value),
      initial_value: g.initial_value !== undefined ? String(g.initial_value) : '',
      description: g.description || '',
      access_scope: g.access_scope || 'private',
      writer_owner: g.writer_owner || 'ANY',
      bob_exposure: g.bob_exposure || 'EXCLUDED',
      bob_min_tier: Number(g.bob_min_tier ?? 1)
    });
    if (!res.ok && res.error) this.showToast(res.error, 'error');
  },
  isReservedSysGlobalUI(g) {
    if (!g) return false;
    const fam = String(g._orig_family || g.family || 'GENERAL').trim().toUpperCase();
    if (fam !== 'GENERAL') return false;
    const n = String(g._orig_name || g.name || '').trim().toLowerCase();
    return n.startsWith('sys_') || n === 'loop_ticks';
  },
  gvlRowSelectionKey(g) {
    if (!g) return '';
    if (g._isNew && !g._orig_name) {
      return g._uid ? `draft:${g._uid}` : '';
    }
    const fam = String(g._orig_family || g.family || 'GENERAL').trim().toUpperCase();
    const nm = String(g._orig_name || g.name || '').trim();
    return nm ? `${fam}.${nm}` : '';
  },
  isGlobalRowSelected(g) {
    const k = this.gvlRowSelectionKey(g);
    return Boolean(k && this.selectedGvlKeys && this.selectedGvlKeys[k]);
  },
  selectableFilteredGlobals() {
    return this.filteredGlobals().filter(g => g && !this.isReservedSysGlobalUI(g) && Boolean(this.gvlRowSelectionKey(g)));
  },
  selectedGlobalsList() {
    const map = this.selectedGvlKeys || {};
    const list = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
    return list.filter(g => {
      if (!g || this.isReservedSysGlobalUI(g)) return false;
      const k = this.gvlRowSelectionKey(g);
      return Boolean(k && map[k]);
    });
  },
  selectedGlobalsCount() {
    return this.selectedGlobalsList().length;
  },
  areAllVisibleGlobalsSelected() {
    const vis = this.selectableFilteredGlobals();
    if (vis.length === 0) return false;
    const map = this.selectedGvlKeys || {};
    return vis.every(g => Boolean(map[this.gvlRowSelectionKey(g)]));
  },
  areSomeVisibleGlobalsSelected() {
    const vis = this.selectableFilteredGlobals();
    if (vis.length === 0) return false;
    const map = this.selectedGvlKeys || {};
    let cnt = 0;
    for (let i = 0; i < vis.length; i++) {
      if (map[this.gvlRowSelectionKey(vis[i])]) cnt++;
    }
    return cnt > 0 && cnt < vis.length;
  },
  toggleSelectGlobalRow(g, event = null) {
    if (!g || !this.canEdit() || this.isReservedSysGlobalUI(g)) return;
    const key = this.gvlRowSelectionKey(g);
    if (!key) return;
    const prevMap = this.selectedGvlKeys || {};
    const nextChecked = !Boolean(prevMap[key]);
    const nextMap = { ...prevMap };

    if (event && event.shiftKey && this.lastClickedGvlKey) {
      const vis = this.selectableFilteredGlobals();
      const idxA = vis.findIndex(x => this.gvlRowSelectionKey(x) === this.lastClickedGvlKey);
      const idxB = vis.findIndex(x => this.gvlRowSelectionKey(x) === key);
      if (idxA >= 0 && idxB >= 0) {
        const lo = Math.min(idxA, idxB);
        const hi = Math.max(idxA, idxB);
        for (let i = lo; i <= hi; i++) {
          const rk = this.gvlRowSelectionKey(vis[i]);
          if (!rk) continue;
          if (nextChecked) nextMap[rk] = true;
          else delete nextMap[rk];
        }
        this.selectedGvlKeys = nextMap;
        this.lastClickedGvlKey = key;
        if (event.target && event.target.type === 'checkbox') {
          event.target.checked = Boolean(nextMap[key]);
        }
        return;
      }
    }

    if (nextChecked) nextMap[key] = true;
    else delete nextMap[key];
    this.selectedGvlKeys = nextMap;
    this.lastClickedGvlKey = key;
    if (event && event.target && event.target.type === 'checkbox') {
      event.target.checked = Boolean(nextMap[key]);
    }
  },
  toggleSelectAllVisibleGlobals(event = null) {
    if (!this.canEdit()) return;
    const vis = this.selectableFilteredGlobals();
    if (vis.length === 0) return;
    const allSel = this.areAllVisibleGlobalsSelected();
    const nextMap = { ...(this.selectedGvlKeys || {}) };
    vis.forEach(g => {
      const k = this.gvlRowSelectionKey(g);
      if (!k) return;
      if (allSel) delete nextMap[k];
      else nextMap[k] = true;
    });
    this.selectedGvlKeys = nextMap;
    if (event && event.target && event.target.type === 'checkbox') {
      event.target.checked = !allSel;
      event.target.indeterminate = this.areSomeVisibleGlobalsSelected();
    }
  },
  clearGlobalSelection() {
    this.selectedGvlKeys = {};
    this.lastClickedGvlKey = '';
  },
  collectWarningsForGlobalRows(rows) {
    const warnings = [];
    const seen = new Set();
    (rows || []).forEach(g => {
      if (!g) return;
      const fam = String(g._orig_family || g.family || 'GENERAL').toLowerCase();
      const nm = g._orig_name || g.name;
      const refs = this.globalUsedInRefs(g) || [];
      refs.forEach(r => {
        const msg = `g.${fam}.${nm} -> ${r.title || r.label}`;
        if (!seen.has(msg)) {
          seen.add(msg);
          warnings.push(msg);
        }
      });
    });
    return warnings;
  },
  confirmBulkDeleteGlobals() {
    const targets = this.selectedGlobalsList();
    if (!targets.length) return;
    const count = targets.length;
    const labels = targets.map(g => `g.${String(g._orig_family || g.family || 'GENERAL').toLowerCase()}.${g._orig_name || g.name}`);
    const previewLimit = 16;
    const previewItems = labels.slice(0, previewLimit);
    const previewMoreCount = Math.max(0, labels.length - previewLimit);
    const warnings = this.collectWarningsForGlobalRows(targets).slice(0, 8);

    this.askConfirm(
      `Permanently delete ${count} selected global variable${count === 1 ? '' : 's'} from SQLite and /dev/shm/mech_gvl?`,
      async () => {
        const drafts = targets.filter(g => g._isNew && !g._orig_name);
        const persisted = targets.filter(g => !(g._isNew && !g._orig_name));
        let deletedCount = drafts.length;

        if (drafts.length > 0 && Array.isArray(this.state.globals)) {
          const draftSet = new Set(drafts);
          this.state.globals = this.state.globals.filter(x => !draftSet.has(x));
        }

        if (persisted.length > 0) {
          const items = persisted.map(g => ({
            name: g._orig_name || g.name,
            family: String(g._orig_family || g.family || 'GENERAL').toUpperCase()
          }));
          const res = await this.apiPost('/api/globals/bulk_delete', { items });
          if (!res || !res.ok) {
            if (res && res.error) this.showToast(res.error, 'error');
            return;
          }
          deletedCount += Number(res.deleted_count || 0);
          if (Array.isArray(res.globals)) {
            const remainingDrafts = (this.state.globals || []).filter(g => g && g._isNew && !g._orig_name);
            this.state.globals = res.globals;
            this.prepGridState(remainingDrafts);
          } else {
            await this.fetchFullState(false);
          }
        }

        const nextSel = { ...(this.selectedGvlKeys || {}) };
        targets.forEach(g => {
          const k = this.gvlRowSelectionKey(g);
          if (k) delete nextSel[k];
        });
        this.selectedGvlKeys = nextSel;
        this.lastClickedGvlKey = '';

        if (typeof this.broadcastStudioUpdate === 'function') {
          this.broadcastStudioUpdate('globals_bulk_deleted', { count: deletedCount });
        }
        if (typeof this.showToast === 'function') {
          this.showToast(`✓ Deleted ${deletedCount} global variable${deletedCount === 1 ? '' : 's'}`, 'cyan');
        }
      },
      `DELETE ${count} GLOBAL VARIABLE${count === 1 ? '' : 'S'}`,
      `Delete ${count} Global${count === 1 ? '' : 's'}`,
      { previewItems, previewMoreCount, warnings }
    );
  },
  deleteGlobalRow(g) {
    if (!g) return;
    if (this.isReservedSysGlobalUI(g)) {
      return this.showToast('Reserved system telemetry globals cannot be deleted.', 'amber');
    }
    if (g._isNew && !g._orig_name) {
      const dk = this.gvlRowSelectionKey(g);
      if (dk && this.selectedGvlKeys && this.selectedGvlKeys[dk]) {
        const nextSel = { ...this.selectedGvlKeys };
        delete nextSel[dk];
        this.selectedGvlKeys = nextSel;
      }
      this.state.globals = this.state.globals.filter(x => x !== g);
      return;
    }
    const target = g._orig_name || g.name;
    const targetFam = String(g._orig_family || g.family || 'GENERAL').toUpperCase();
    const rowKey = this.gvlRowSelectionKey(g);
    const warnings = this.collectWarningsForGlobalRows([g]);
    this.askConfirm(
      `Delete global variable 'g.${targetFam.toLowerCase()}.${target}'?`,
      async () => {
        const res = await this.apiPost('/api/global/delete', { name: target, family: targetFam });
        if (!res || !res.ok) {
          if (res && res.error) this.showToast(res.error, 'error');
          return;
        }
        if (rowKey && this.selectedGvlKeys && this.selectedGvlKeys[rowKey]) {
          const nextSel = { ...this.selectedGvlKeys };
          delete nextSel[rowKey];
          this.selectedGvlKeys = nextSel;
        }
        if (Array.isArray(res.globals)) {
          const remainingDrafts = (this.state.globals || []).filter(x => x && x._isNew && !x._orig_name);
          this.state.globals = res.globals;
          this.prepGridState(remainingDrafts);
        } else {
          this.state.globals = (this.state.globals || []).filter(x => x !== g);
        }
      },
      'DELETE GLOBAL VARIABLE',
      'Delete Global',
      { warnings }
    );
  },
  addWatcherRow() {
    this.gvlSubView = 'watchers';
    const list = this.state.watchers || [];
    let idx = list.length + 1;
    const defVar = (this.state.globals && this.state.globals[0]) ? this.state.globals[0].name : '';
    const defBlk = (this.state.blocks && this.state.blocks[0]) ? this.state.blocks[0].name : '';
    list.push({ id: 'draft_' + Date.now(), name: `watcher_${idx}`, var_name: defVar, condition: 'ON_CHANGE', threshold: '', target_block: defBlk, enabled: 1, trigger_count: 0, last_triggered: 'NEVER', _isNew: true, _uid: 'new_' + Date.now() + '_' + Math.random() });
  },
  async saveWatcherRow(w) {
    if (!w.name || !w.var_name || !w.target_block) return this.showToast('Watcher ID, variable, and target block are required.', 'error');
    const wasNew = w._isNew;
    w._isNew = false;
    const res = await this.apiPost('/api/watcher/save', { id: wasNew ? null : w.id, name: w.name.trim(), var_name: w.var_name, condition: w.condition || 'ON_CHANGE', threshold: w.threshold || '', target_block: w.target_block, enabled: Boolean(w.enabled) });
    if (!res.ok) {
      w._isNew = wasNew;
      if (res.error) this.showToast(res.error, 'error');
    }
  },
  deleteWatcherRow(w) {
    if (w._isNew) { this.state.watchers = this.state.watchers.filter(x => x !== w); return; }
    this.askConfirm(`Delete watcher '${w.name}'?`, async () => {
      await this.apiPost('/api/watcher/delete', { id: w.id });
    });
  }
};
