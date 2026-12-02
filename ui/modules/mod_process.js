window.MechModProcess = {
  selectedProcessId: 'multi_stage_orchestrator',
  procStepModalOpen: false,
  procStationModalOpen: false,
  procNewModalOpen: false,
  procGridCompact: false,
  procGridPanning: false,
  procGridPanStart: { x: 0, y: 0, scrollLeft: 0, scrollTop: 0 },

  procDragState: {
    active: false,
    type: '', // 'card' | 'row' | 'station'
    srcStepNum: 0,
    srcColId: '',
    srcColIdx: -1,
    hoverCellKey: '',
    hoverRowStepNum: 0,
    hoverInsertIdx: -1,
    hoverInsertColId: '',
    hoverStationColId: '',
    copyMode: false
  },

  procStepForm: {
    isEdit: false,
    step_num: 10,
    orig_step_num: 10,
    column_id: 'col_stage1',
    orig_column_id: 'col_stage1',
    title: '',
    action_type: 'RPC',
    rpc_command: '',
    advance_mode: 'TIMER',
    condition_expr: '',
    duration_ms: 1000,
    timeout_ms: 10000
  },

  procStationForm: {
    isEdit: false,
    col_id: '',
    device_id: '',
    name: '',
    ip_address: '127.0.0.1',
    icon_type: 'conveyor'
  },

  procNewForm: {
    isEdit: false,
    process_id: '',
    title: '',
    family: 'PROCESS',
    token_prefix: 'UNIT_'
  },

  activeProcess() {
    const procs = (this.state && Array.isArray(this.state.processes)) ? this.state.processes : [];
    if (!procs.length) return null;
    let found = procs.find(p => p.process_id === this.selectedProcessId);
    if (!found) {
      found = procs[0];
      if (found && found.process_id) {
        this.selectedProcessId = found.process_id;
      }
    }
    return found || null;
  },

  otherProcessMaps() {
    const procs = (this.state && Array.isArray(this.state.processes)) ? this.state.processes : [];
    const cur = this.activeProcess();
    const curId = cur ? cur.process_id : '';
    return procs.filter(p => p.process_id !== curId);
  },

  totalRunningMapsCount() {
    const procs = (this.state && Array.isArray(this.state.processes)) ? this.state.processes : [];
    return procs.filter(p => (p.state || 'RUNNING') === 'RUNNING').length;
  },

  totalActiveUnitsAllMaps() {
    const procs = (this.state && Array.isArray(this.state.processes)) ? this.state.processes : [];
    return procs.reduce((acc, p) => acc + ((p.active_tokens && p.active_tokens.length) || 0), 0);
  },

  onSelectProcess(pid) {
    this.selectedProcessId = pid || 'multi_stage_orchestrator';
  },

  toggleProcGridCompact() {
    this.procGridCompact = !this.procGridCompact;
  },

  scrollProcGrid(dx, dy) {
    const vp = document.getElementById('proc-grid-viewport');
    if (!vp) return;
    vp.scrollBy({ left: Number(dx) || 0, top: Number(dy) || 0, behavior: 'smooth' });
  },

  onProcGridMouseDown(e) {
    if (!e) return;
    // Middle-mouse (button === 1) or Shift + Left-Click (button === 0 && e.shiftKey)
    if (e.button === 1 || (e.button === 0 && e.shiftKey)) {
      const vp = document.getElementById('proc-grid-viewport');
      if (!vp) return;
      e.preventDefault();
      this.procGridPanning = true;
      this.procGridPanStart = {
        x: e.clientX,
        y: e.clientY,
        scrollLeft: vp.scrollLeft,
        scrollTop: vp.scrollTop
      };
    }
  },

  onProcGridMouseMove(e) {
    if (!this.procGridPanning || !e) return;
    const vp = document.getElementById('proc-grid-viewport');
    if (!vp) return;
    const dx = e.clientX - this.procGridPanStart.x;
    const dy = e.clientY - this.procGridPanStart.y;
    vp.scrollLeft = this.procGridPanStart.scrollLeft - dx;
    vp.scrollTop = this.procGridPanStart.scrollTop - dy;
  },

  onProcGridMouseUp() {
    if (this.procGridPanning) {
      this.procGridPanning = false;
    }
  },

  stationIconGlyph(iconType) {
    const t = String(iconType || 'conveyor').toLowerCase();
    if (t === 'robot') return '🤖';
    if (t === 'conveyor') return '⇄';
    if (t === 'wrapper') return '⚙';
    if (t === 'sensor') return '📡';
    if (t === 'plc') return '🎛';
    return '⚙';
  },

  stationNameById(colId) {
    const p = this.activeProcess();
    if (!p || !Array.isArray(p.columns)) return colId || '';
    const c = p.columns.find(x => x.col_id === colId);
    return c ? `${this.stationIconGlyph(c.icon_type)} ${c.name}` : (colId || '');
  },

  stationShortNameById(colId) {
    const p = this.activeProcess();
    if (!p || !Array.isArray(p.columns)) return colId || '';
    const c = p.columns.find(x => x.col_id === colId);
    return c ? c.name : (colId || '');
  },

  formatAdvanceBadge(row) {
    if (!row) return 'TIMER';
    const mode = String(row.advance_mode || 'TIMER').toUpperCase();
    if (mode === 'ACK') return 'ACK';
    if (mode === 'GLOBAL_COND') return `Cond: ${row.condition_expr || 'true'}`;
    return `${row.duration_ms || 1000} ms`;
  },

  groupedStepRows() {
    const p = this.activeProcess();
    if (!p) return [];
    const cols = Array.isArray(p.columns) ? p.columns : [];
    const colOrder = {};
    cols.forEach((c, idx) => {
      colOrder[c.col_id] = idx;
    });

    const rawRows = Array.isArray(p.rows) ? p.rows : (Array.isArray(p.steps) ? p.steps : []);
    const mapByStep = new Map();
    for (const r of rawRows) {
      const sNum = Number(r.step_num) || 10;
      if (!mapByStep.has(sNum)) {
        mapByStep.set(sNum, []);
      }
      mapByStep.get(sNum).push(r);
    }

    const sortedNums = Array.from(mapByStep.keys()).sort((a, b) => a - b);
    return sortedNums.map((sNum, rIdx) => {
      const cards = mapByStep.get(sNum).slice().sort((a, b) => {
        const oa = (a.column_id in colOrder) ? colOrder[a.column_id] : 9999;
        const ob = (b.column_id in colOrder) ? colOrder[b.column_id] : 9999;
        return oa - ob;
      });
      const cardsByCol = {};
      let firstColIdx = 9999;
      let lastColIdx = -1;
      for (const c of cards) {
        cardsByCol[c.column_id] = c;
        if (c.column_id in colOrder) {
          const ci = colOrder[c.column_id];
          if (ci < firstColIdx) firstColIdx = ci;
          if (ci > lastColIdx) lastColIdx = ci;
        }
      }
      const isContingent = cards.length > 1;
      const primaryTitle = isContingent
        ? cards.map(c => c.title || c.label || `Step ${sNum}`).join(' + ')
        : ((cards[0] && (cards[0].title || cards[0].label)) || `Step ${sNum}`);
      const stationSummary = isContingent
        ? cards.map(c => this.stationShortNameById(c.column_id)).join(' ⚡ ')
        : (cards[0] ? this.stationNameById(cards[0].column_id) : '');

      return {
        step_num: sNum,
        rIdx,
        cards,
        cardsByCol,
        isContingent,
        firstColIdx,
        lastColIdx,
        primaryTitle,
        stationSummary,
        primaryCard: cards[0] || null
      };
    });
  },

  cardInCell(rowGroup, colId) {
    if (!rowGroup || !rowGroup.cardsByCol || !colId) return null;
    return rowGroup.cardsByCol[colId] || null;
  },

  isColBetweenContingent(rowGroup, colIdx) {
    if (!rowGroup || !rowGroup.isContingent) return false;
    return colIdx >= rowGroup.firstColIdx && colIdx <= rowGroup.lastColIdx;
  },

  tokenInStepCell(stepNum, colId) {
    const p = this.activeProcess();
    if (!p || !Array.isArray(p.active_tokens)) return null;
    const sNum = Number(stepNum) || 0;
    return p.active_tokens.find(t => {
      if (t.state === 'QUEUED' || t.state === 'COMPLETED' || t.state === 'COMPLETE') return false;
      if (Number(t.current_step_num) !== sNum) return false;
      if (Array.isArray(t.active_cols) && t.active_cols.length > 0) {
        return t.active_cols.includes(colId);
      }
      return t.current_col_id === colId || t.current_col === colId;
    }) || null;
  },

  tokenInCell(rowIdx, colId) {
    const groups = this.groupedStepRows();
    const grp = groups[rowIdx];
    if (grp) {
      return this.tokenInStepCell(grp.step_num, colId);
    }
    const p = this.activeProcess();
    if (!p || !Array.isArray(p.active_tokens)) return null;
    return p.active_tokens.find(t =>
      t.current_row === rowIdx &&
      (Array.isArray(t.active_cols) ? t.active_cols.includes(colId) : t.current_col_id === colId) &&
      t.state !== 'QUEUED' &&
      t.state !== 'COMPLETED'
    ) || null;
  },

  isCellCompletedForToken(tok, colId) {
    if (!tok || !colId || !Array.isArray(tok.completed_cols)) return false;
    return tok.completed_cols.includes(colId);
  },

  // =====================================================================
  // HTML5 DRAG-AND-DROP HANDLERS (CARDS, STEP ROWS, BETWEEN-ROW & STATIONS)
  // =====================================================================

  resetProcDragState() {
    this.procDragState = {
      active: false,
      type: '',
      srcStepNum: 0,
      srcColId: '',
      srcColIdx: -1,
      hoverCellKey: '',
      hoverRowStepNum: 0,
      hoverInsertIdx: -1,
      hoverInsertColId: '',
      hoverStationColId: '',
      copyMode: false
    };
  },

  onProcCardDragStart(e, card) {
    if (!card) return;
    const isCopy = !!(e && (e.ctrlKey || e.altKey || e.metaKey));
    this.procDragState = {
      active: true,
      type: 'card',
      srcStepNum: Number(card.step_num) || 10,
      srcColId: card.column_id || '',
      srcColIdx: -1,
      hoverCellKey: '',
      hoverRowStepNum: 0,
      hoverInsertIdx: -1,
      hoverInsertColId: '',
      hoverStationColId: '',
      copyMode: isCopy
    };
    if (e && e.dataTransfer) {
      e.dataTransfer.effectAllowed = 'copyMove';
      try {
        e.dataTransfer.setData('text/plain', JSON.stringify({
          type: 'card',
          step_num: this.procDragState.srcStepNum,
          column_id: this.procDragState.srcColId
        }));
      } catch (_) {}
    }
  },

  onProcRowDragStart(e, rowGroup) {
    if (!rowGroup) return;
    const isCopy = !!(e && (e.ctrlKey || e.altKey || e.metaKey));
    this.procDragState = {
      active: true,
      type: 'row',
      srcStepNum: Number(rowGroup.step_num) || 10,
      srcColId: '',
      srcColIdx: -1,
      hoverCellKey: '',
      hoverRowStepNum: 0,
      hoverInsertIdx: -1,
      hoverInsertColId: '',
      hoverStationColId: '',
      copyMode: isCopy
    };
    if (e && e.dataTransfer) {
      e.dataTransfer.effectAllowed = 'copyMove';
      try {
        e.dataTransfer.setData('text/plain', JSON.stringify({
          type: 'row',
          step_num: this.procDragState.srcStepNum
        }));
      } catch (_) {}
    }
  },

  onProcStationDragStart(e, col, cIdx) {
    if (!col) return;
    this.procDragState = {
      active: true,
      type: 'station',
      srcStepNum: 0,
      srcColId: col.col_id || '',
      srcColIdx: Number(cIdx),
      hoverCellKey: '',
      hoverRowStepNum: 0,
      hoverInsertIdx: -1,
      hoverInsertColId: '',
      hoverStationColId: '',
      copyMode: false
    };
    if (e && e.dataTransfer) {
      e.dataTransfer.effectAllowed = 'move';
      try {
        e.dataTransfer.setData('text/plain', JSON.stringify({
          type: 'station',
          col_id: col.col_id
        }));
      } catch (_) {}
    }
  },

  onProcDragEnd() {
    this.resetProcDragState();
  },

  onProcCellDragOver(e, stepNum, colId) {
    if (!this.procDragState.active) return;
    if (this.procDragState.type !== 'card' && this.procDragState.type !== 'row') return;
    if (e) {
      e.preventDefault();
      this.procDragState.copyMode = !!(e.ctrlKey || e.altKey || e.metaKey);
      if (e.dataTransfer) {
        e.dataTransfer.dropEffect = this.procDragState.copyMode ? 'copy' : 'move';
      }
    }
    this.procDragState.hoverCellKey = `${stepNum}:${colId}`;
    this.procDragState.hoverInsertIdx = -1;
    this.procDragState.hoverRowStepNum = 0;
  },

  async onProcCellDrop(e, targetStepNum, targetColId) {
    if (e) e.preventDefault();
    const ds = { ...this.procDragState };
    const isCopy = !!(ds.copyMode || (e && (e.ctrlKey || e.altKey || e.metaKey)));
    this.resetProcDragState();

    const p = this.activeProcess();
    if (!p || !ds.active) return;

    if (ds.type === 'row') {
      if (ds.srcStepNum === Number(targetStepNum) && !isCopy) return;
      const res = await this.apiPost('/api/process/reorder', {
        process_id: p.process_id,
        action: 'move_row',
        src_step_num: ds.srcStepNum,
        target_step_num: Number(targetStepNum),
        copy: isCopy
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
      }
      return;
    }

    if (ds.type === 'card') {
      if (ds.srcStepNum === Number(targetStepNum) && ds.srcColId === targetColId && !isCopy) return;
      const res = await this.apiPost('/api/process/reorder', {
        process_id: p.process_id,
        action: isCopy ? 'copy_card' : 'move_card',
        src_step_num: ds.srcStepNum,
        src_col_id: ds.srcColId,
        target_step_num: Number(targetStepNum),
        target_col_id: targetColId,
        copy: isCopy
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
      }
    }
  },

  onProcRowHeaderDragOver(e, stepNum) {
    if (!this.procDragState.active) return;
    if (this.procDragState.type !== 'row' && this.procDragState.type !== 'card') return;
    if (e) {
      e.preventDefault();
      this.procDragState.copyMode = !!(e.ctrlKey || e.altKey || e.metaKey);
    }
    this.procDragState.hoverRowStepNum = Number(stepNum) || 0;
    this.procDragState.hoverCellKey = '';
    this.procDragState.hoverInsertIdx = -1;
  },

  async onProcRowHeaderDrop(e, targetStepNum) {
    if (e) e.preventDefault();
    const ds = { ...this.procDragState };
    const isCopy = !!(ds.copyMode || (e && (e.ctrlKey || e.altKey || e.metaKey)));
    this.resetProcDragState();

    const p = this.activeProcess();
    if (!p || !ds.active) return;

    if (ds.type === 'row') {
      if (ds.srcStepNum === Number(targetStepNum) && !isCopy) return;
      const res = await this.apiPost('/api/process/reorder', {
        process_id: p.process_id,
        action: 'move_row',
        src_step_num: ds.srcStepNum,
        target_step_num: Number(targetStepNum),
        copy: isCopy
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
      }
    } else if (ds.type === 'card') {
      if (ds.srcStepNum === Number(targetStepNum) && !isCopy) return;
      const res = await this.apiPost('/api/process/reorder', {
        process_id: p.process_id,
        action: isCopy ? 'copy_card' : 'move_card',
        src_step_num: ds.srcStepNum,
        src_col_id: ds.srcColId,
        target_step_num: Number(targetStepNum),
        target_col_id: ds.srcColId,
        copy: isCopy
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
      }
    }
  },

  onProcBetweenRowDragOver(e, insertIdx, colId) {
    if (!this.procDragState.active) return;
    if (this.procDragState.type !== 'card' && this.procDragState.type !== 'row') return;
    if (e) {
      e.preventDefault();
      this.procDragState.copyMode = !!(e.ctrlKey || e.altKey || e.metaKey);
      if (e.dataTransfer) {
        e.dataTransfer.dropEffect = this.procDragState.copyMode ? 'copy' : 'move';
      }
    }
    this.procDragState.hoverInsertIdx = Number(insertIdx);
    this.procDragState.hoverInsertColId = colId || '';
    this.procDragState.hoverCellKey = '';
    this.procDragState.hoverRowStepNum = 0;
  },

  async onProcBetweenRowDrop(e, insertIdx, targetColId) {
    if (e) e.preventDefault();
    const ds = { ...this.procDragState };
    const isCopy = !!(ds.copyMode || (e && (e.ctrlKey || e.altKey || e.metaKey)));
    this.resetProcDragState();

    const p = this.activeProcess();
    if (!p || !ds.active) return;

    if (ds.type === 'card') {
      const res = await this.apiPost('/api/process/reorder', {
        process_id: p.process_id,
        action: 'insert_card_between',
        src_step_num: ds.srcStepNum,
        src_col_id: ds.srcColId,
        target_col_id: targetColId || ds.srcColId,
        insert_index: Number(insertIdx),
        copy: isCopy
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
      }
    } else if (ds.type === 'row') {
      const res = await this.apiPost('/api/process/reorder', {
        process_id: p.process_id,
        action: 'insert_row_between',
        src_step_num: ds.srcStepNum,
        insert_index: Number(insertIdx),
        copy: isCopy
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
      }
    }
  },

  onProcStationDragOver(e, col) {
    if (!this.procDragState.active || this.procDragState.type !== 'station') return;
    if (e) {
      e.preventDefault();
      if (e.dataTransfer) e.dataTransfer.dropEffect = 'move';
    }
    this.procDragState.hoverStationColId = col ? col.col_id : '';
  },

  async onProcStationDrop(e, targetCol, targetIdx) {
    if (e) e.preventDefault();
    const ds = { ...this.procDragState };
    this.resetProcDragState();

    const p = this.activeProcess();
    if (!p || !ds.active || ds.type !== 'station' || !targetCol) return;
    if (ds.srcColId === targetCol.col_id) return;

    const res = await this.apiPost('/api/process/reorder', {
      process_id: p.process_id,
      action: 'reorder_stations',
      src_col_id: ds.srcColId,
      target_col_id: targetCol.col_id,
      insert_index: Number(targetIdx)
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
  },

  processMariaDbConnectors() {
    const devs = (this.state && Array.isArray(this.state.devices)) ? this.state.devices : [];
    return devs.filter(d => {
      const p = String(d.protocol || '').toUpperCase();
      return p === 'MARIADB_MYSQL' || p === 'POSTGRESQL' || p === 'SQLITE_LOCAL';
    });
  },

  async refreshProcessState() {
    try {
      const res = await fetch('/api/processes', { headers: this.authHeaders() });
      if (res.ok) {
        const data = await res.json();
        if (Array.isArray(data.processes)) {
          this.state.processes = data.processes;
        }
      }
    } catch (e) {}
  },

  async controlProcess(actionStr) {
    const p = this.activeProcess();
    if (!p) return;
    const res = await this.apiPost('/api/process/control', {
      process_id: p.process_id,
      action: actionStr
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    } else {
      await this.refreshProcessState();
    }
  },

  async spawnProcessToken(customTokenId, targetProcessId) {
    const p = this.activeProcess();
    const pid = targetProcessId || (p ? p.process_id : '');
    if (!pid) return;
    const res = await this.apiPost('/api/process/spawn', {
      process_id: pid,
      token_id: customTokenId || ''
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    } else {
      await this.refreshProcessState();
    }
  },

  async spawnBurstTokens(count) {
    const n = Math.max(1, Math.min(10, Number(count) || 3));
    for (let i = 0; i < n; i++) {
      await this.spawnProcessToken('');
    }
  },

  async spawnBurstAllRunningMaps(count) {
    const procs = (this.state && Array.isArray(this.state.processes)) ? this.state.processes : [];
    const n = Math.max(1, Math.min(5, Number(count) || 2));
    for (const pr of procs) {
      if ((pr.state || 'RUNNING') === 'RUNNING') {
        for (let i = 0; i < n; i++) {
          await this.spawnProcessToken('', pr.process_id);
        }
      }
    }
  },

  async updateProcessMariaDb(connId, tblName) {
    const p = this.activeProcess();
    if (!p) return;
    p.mariadb_conn_id = connId || '';
    p.mariadb_table = tblName || 'process_trace_log';
    const res = await this.apiPost('/api/process/save', p);
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
  },

  jumpToProcessDataFrame() {
    const p = this.activeProcess();
    const dfName = p ? `${p.process_id}_pipeline` : 'multi_stage_orchestrator_pipeline';
    if (typeof this.switchTab === 'function') {
      this.switchTab('gvl');
    } else {
      this.activeTab = 'gvl';
    }
    this.gvlSubView = 'dataframes';
    this.selDataFrame = dfName;
    this.selectedDataFrameName = dfName;
    if (typeof this.refreshDataFrames === 'function') {
      this.refreshDataFrames();
    }
  },

  processStationDevices() {
    const out = [];
    const seen = new Set();
    const devs = (this.state && Array.isArray(this.state.devices)) ? this.state.devices : [];
    devs.forEach(d => {
      if (!d || !d.name) return;
      const key = String(d.name).trim().toLowerCase();
      if (seen.has(key)) return;
      seen.add(key);
      out.push({
        name: d.name,
        ip_address: d.ip_address || d.address || '127.0.0.1',
        address: d.address || d.ip_address || '127.0.0.1',
        protocol: String(d.protocol || '').toUpperCase()
      });
    });
    const adopted = (this.state && this.state.mechlink && Array.isArray(this.state.mechlink.adopted))
      ? this.state.mechlink.adopted
      : [];
    adopted.forEach(ml => {
      if (!ml || !ml.alias_name) return;
      const key = String(ml.alias_name).trim().toLowerCase();
      const ip = ml.endpoint || ml.assigned_ip || '127.0.0.1';
      if (seen.has(key)) {
        const existing = out.find(x => String(x.name).trim().toLowerCase() === key);
        if (existing && (!existing.ip_address || existing.ip_address === '127.0.0.1') && ip) {
          existing.ip_address = ip;
          existing.address = ip;
        }
        return;
      }
      seen.add(key);
      out.push({
        name: ml.alias_name,
        ip_address: ip,
        address: ip,
        protocol: 'MECHLINK'
      });
    });
    return out;
  },

  async quickChangeStationDevice(col, ipAddr) {
    const p = this.activeProcess();
    if (!p || !col) return;
    const dev = this.processStationDevices().find(d => (d.address || d.ip_address) === ipAddr);
    const res = await this.apiPost('/api/process/station/save', {
      process_id: p.process_id,
      col_id: col.col_id,
      device_id: dev ? dev.name : (col.device_id || col.col_id),
      name: col.name,
      ip_address: ipAddr || '127.0.0.1',
      icon_type: col.icon_type || 'conveyor'
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
  },

  openAddStationModal() {
    const p = this.activeProcess();
    const nextIdx = (p && Array.isArray(p.columns)) ? (p.columns.length + 1) : 1;
    this.procStationForm = {
      isEdit: false,
      col_id: `col_stage${nextIdx}`,
      device_id: `stage_dev_${nextIdx}`,
      name: `Stage ${nextIdx}: Process Unit`,
      ip_address: '127.0.0.1',
      icon_type: 'conveyor'
    };
    this.procStationModalOpen = true;
  },

  openEditStationModal(col) {
    if (!col) return;
    this.procStationForm = {
      isEdit: true,
      col_id: col.col_id,
      device_id: col.device_id || col.col_id,
      name: col.name || col.col_id,
      ip_address: col.ip_address || '127.0.0.1',
      icon_type: col.icon_type || 'conveyor'
    };
    this.procStationModalOpen = true;
  },

  onSelectStationFieldDevice(devName) {
    if (!devName) return;
    const d = this.processStationDevices().find(x => x.name === devName);
    if (d) {
      this.procStationForm.device_id = d.name;
      this.procStationForm.ip_address = d.address || d.ip_address || '127.0.0.1';
      if (!this.procStationForm.isEdit && (!this.procStationForm.name || this.procStationForm.name.startsWith('Stage '))) {
        this.procStationForm.name = d.name;
      }
    }
  },

  async saveProcStationModal() {
    const p = this.activeProcess();
    if (!p) return;
    const res = await this.apiPost('/api/process/station/save', {
      process_id: p.process_id,
      col_id: this.procStationForm.col_id,
      device_id: this.procStationForm.device_id || this.procStationForm.col_id,
      name: this.procStationForm.name,
      ip_address: this.procStationForm.ip_address || '127.0.0.1',
      icon_type: this.procStationForm.icon_type || 'conveyor'
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
    this.procStationModalOpen = false;
  },

  async deleteStationColumn(colId) {
    const p = this.activeProcess();
    if (!p || !colId) return;
    const res = await this.apiPost('/api/process/station/delete', {
      process_id: p.process_id,
      col_id: colId
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
  },

  stepSelectedStationDevice() {
    const p = this.activeProcess();
    const cols = (p && Array.isArray(p.columns)) ? p.columns : [];
    const colId = (this.procStepForm && this.procStepForm.column_id) ? this.procStepForm.column_id : '';
    const col = cols.find(c => c.col_id === colId) || cols[0];
    if (!col) return 'station_device';
    return col.device_id || col.ip_address || col.col_id || 'station_device';
  },

  detectStepActionType(cmdStr) {
    const s = String(cmdStr || '').trim();
    const sl = s.toLowerCase();
    if (sl.includes('proc.spawn(')) return 'HANDOFF';
    if (sl.startsWith('block:')) return 'BLOCK';
    if ((s.startsWith('g.') || s.startsWith('G.')) && s.includes('=')) return 'GLOBAL';
    return 'RPC';
  },

  setStepActionMode(mode) {
    this.procStepForm.action_type = mode;
    const cur = String(this.procStepForm.rpc_command || '').trim();
    if (mode === 'RPC' && (cur.toLowerCase().startsWith('block:') || cur.startsWith('g.') || cur.startsWith('G.') || cur.toLowerCase().includes('proc.spawn('))) {
      const devName = this.stepSelectedStationDevice();
      const b0 = (this.state && Array.isArray(this.state.blocks) && this.state.blocks.length) ? this.state.blocks[0].name : 'remote_block';
      this.procStepForm.rpc_command = `dev.rpc_call("${devName}", "${b0}", "")`;
    } else if (mode === 'BLOCK' && !cur.toLowerCase().startsWith('block:')) {
      const b0 = (this.state && Array.isArray(this.state.blocks) && this.state.blocks.length) ? this.state.blocks[0].name : 'my_block_name';
      this.procStepForm.rpc_command = `block:${b0}`;
    } else if (mode === 'GLOBAL' && !(cur.startsWith('g.') || cur.startsWith('G.'))) {
      const p = this.activeProcess();
      const fam = (p && p.family ? p.family : 'process').toLowerCase();
      this.procStepForm.rpc_command = `g.${fam}.units_completed = g.${fam}.units_completed + 1`;
    } else if (mode === 'HANDOFF' && !cur.toLowerCase().includes('proc.spawn(')) {
      const others = this.otherProcessMaps();
      const target = others.length ? others[0] : { process_id: 'thermal_zone_purge', token_prefix: 'BATCH_' };
      this.procStepForm.rpc_command = `proc.spawn("${target.process_id}", "${target.token_prefix || 'UNIT_'}")`;
    }
  },

  openAddStepModal() {
    if (typeof this.refreshPeerCatalogs === 'function') this.refreshPeerCatalogs();
    const p = this.activeProcess();
    const rows = (p && Array.isArray(p.rows)) ? p.rows : [];
    const maxStep = rows.reduce((acc, r) => Math.max(acc, Number(r.step_num) || 0), 0);
    const firstCol = (p && Array.isArray(p.columns) && p.columns.length) ? p.columns[0].col_id : 'col_stage1';
    const nextStep = maxStep + 10;
    this.procStepForm = {
      isEdit: false,
      step_num: nextStep,
      orig_step_num: nextStep,
      column_id: firstCol,
      orig_column_id: firstCol,
      title: `Sequence Step ${nextStep}`,
      action_type: 'RPC',
      rpc_command: `stage_step_${nextStep}()`,
      advance_mode: 'TIMER',
      condition_expr: `g.${(p && p.family ? p.family : 'process').toLowerCase()}.stage_gate_ready == true`,
      duration_ms: 1000,
      timeout_ms: 10000
    };
    this.procStepModalOpen = true;
  },

  openAddContingentStepModal(stepNum, colId) {
    if (typeof this.refreshPeerCatalogs === 'function') this.refreshPeerCatalogs();
    const p = this.activeProcess();
    const sNum = Number(stepNum) || 10;
    const targetCol = colId || ((p && Array.isArray(p.columns) && p.columns.length) ? p.columns[0].col_id : 'col_stage1');
    const stShort = this.stationShortNameById(targetCol);
    this.procStepForm = {
      isEdit: false,
      step_num: sNum,
      orig_step_num: sNum,
      column_id: targetCol,
      orig_column_id: targetCol,
      title: `${stShort} (Step ${sNum})`,
      action_type: 'RPC',
      rpc_command: `${targetCol}_step_${sNum}()`,
      advance_mode: 'TIMER',
      condition_expr: `g.${(p && p.family ? p.family : 'process').toLowerCase()}.stage_gate_ready == true`,
      duration_ms: 1000,
      timeout_ms: 10000
    };
    this.procStepModalOpen = true;
  },

  openEditStepModal(row) {
    if (!row) return;
    if (typeof this.refreshPeerCatalogs === 'function') this.refreshPeerCatalogs();
    const sNum = Number(row.step_num) || 10;
    const cmd = row.rpc_command || '';
    const colId = row.column_id || 'col_stage1';
    this.procStepForm = {
      isEdit: true,
      step_num: sNum,
      orig_step_num: sNum,
      column_id: colId,
      orig_column_id: colId,
      title: row.title || row.label || `Step ${sNum}`,
      action_type: this.detectStepActionType(cmd),
      rpc_command: cmd,
      advance_mode: row.advance_mode || 'TIMER',
      condition_expr: row.condition_expr || '',
      duration_ms: Number(row.duration_ms) || 1000,
      timeout_ms: Number(row.timeout_ms) || 10000
    };
    this.procStepModalOpen = true;
  },

  async saveProcStepModal() {
    const p = this.activeProcess();
    if (!p) return;
    const res = await this.apiPost('/api/process/step/save', {
      process_id: p.process_id,
      is_edit: !!this.procStepForm.isEdit,
      step_num: Number(this.procStepForm.step_num) || 10,
      orig_step_num: Number(this.procStepForm.orig_step_num || this.procStepForm.step_num) || 10,
      column_id: this.procStepForm.column_id,
      orig_column_id: this.procStepForm.orig_column_id || this.procStepForm.column_id,
      title: this.procStepForm.title,
      label: this.procStepForm.title,
      rpc_command: this.procStepForm.rpc_command,
      advance_mode: this.procStepForm.advance_mode,
      condition_expr: this.procStepForm.condition_expr,
      duration_ms: Number(this.procStepForm.duration_ms) || 1000,
      timeout_ms: Number(this.procStepForm.timeout_ms) || 10000
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
    this.procStepModalOpen = false;
  },

  async deleteStepCard(stepNum, colId) {
    const p = this.activeProcess();
    if (!p || !colId) return;
    const res = await this.apiPost('/api/process/step/delete', {
      process_id: p.process_id,
      step_num: Number(stepNum) || 0,
      column_id: colId,
      resequence: false
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
  },

  async deleteStepRow(stepNum) {
    const p = this.activeProcess();
    if (!p) return;
    const res = await this.apiPost('/api/process/step/delete', {
      process_id: p.process_id,
      step_num: Number(stepNum) || 0,
      resequence: true
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
    }
  },

  openNewProcessModal() {
    const count = (this.state && Array.isArray(this.state.processes)) ? (this.state.processes.length + 1) : 1;
    this.procNewForm = {
      isEdit: false,
      process_id: `process_map_${count}`,
      title: `Process Map ${count}`,
      family: 'PROCESS',
      token_prefix: 'UNIT_'
    };
    this.procNewModalOpen = true;
  },

  openEditProcessModal() {
    const p = this.activeProcess();
    if (!p) return;
    this.procNewForm = {
      isEdit: true,
      process_id: p.process_id,
      title: p.title || p.process_id,
      family: p.family || 'PROCESS',
      token_prefix: p.token_prefix || 'UNIT_'
    };
    this.procNewModalOpen = true;
  },

  async duplicateActiveProcess() {
    const p = this.activeProcess();
    if (!p) return;
    const existingIds = new Set(((this.state && this.state.processes) || []).map(x => x.process_id));
    let n = 2;
    let copyId = `${p.process_id}_copy`;
    while (existingIds.has(copyId)) {
      copyId = `${p.process_id}_copy_${n++}`;
    }
    const payload = {
      process_id: copyId,
      title: `${p.title || p.process_id} (Copy)`,
      family: p.family || 'PROCESS',
      token_prefix: p.token_prefix || 'UNIT_',
      state: 'RUNNING',
      mariadb_conn_id: p.mariadb_conn_id || '',
      mariadb_table: `${copyId}_trace`,
      columns: (p.columns || []).map(c => ({ ...c })),
      rows: (p.rows || []).map(r => ({ ...r }))
    };
    const res = await this.apiPost('/api/process/save', payload);
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
      this.selectedProcessId = copyId;
    }
  },

  async saveOrCreateProcess() {
    const pid = String(this.procNewForm.process_id || '').trim().toLowerCase().replace(/[^a-z0-9_]/g, '_') || 'custom_process_line';
    const title = String(this.procNewForm.title || pid).trim();
    const fam = String(this.procNewForm.family || 'PROCESS').trim().toUpperCase();
    const pfx = String(this.procNewForm.token_prefix || 'UNIT_').trim().toUpperCase();

    if (this.procNewForm.isEdit) {
      const p = this.activeProcess();
      if (!p) return;
      const res = await this.apiPost('/api/process/save', {
        ...p,
        process_id: p.process_id,
        title: title,
        family: fam,
        token_prefix: pfx
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
      }
      this.procNewModalOpen = false;
      return;
    }

    const payload = {
      process_id: pid,
      title: title,
      family: fam,
      token_prefix: pfx,
      state: 'RUNNING',
      mariadb_conn_id: '',
      mariadb_table: `${pid}_trace`,
      columns: [
        { col_id: 'col_stage1', device_id: 'stage_infeed', name: 'Stage 1: Infeed & Prep', ip_address: '127.0.0.1', icon_type: 'robot' },
        { col_id: 'col_stage2', device_id: 'stage_work', name: 'Stage 2: Primary Process', ip_address: '127.0.0.1', icon_type: 'wrapper' },
        { col_id: 'col_stage3', device_id: 'stage_discharge', name: 'Stage 3: Discharge', ip_address: '127.0.0.1', icon_type: 'conveyor' }
      ],
      rows: [
        { step_num: 10, column_id: 'col_stage1', title: 'Stage 1 Infeed', rpc_command: 'stage1_infeed()', advance_mode: 'TIMER', condition_expr: '', duration_ms: 900, timeout_ms: 10000 },
        { step_num: 20, column_id: 'col_stage2', title: 'Primary Process Cycle', rpc_command: 'stage2_process()', advance_mode: 'TIMER', condition_expr: '', duration_ms: 1200, timeout_ms: 12000 },
        { step_num: 30, column_id: 'col_stage3', title: 'Discharge Unit', rpc_command: 'stage3_discharge()', advance_mode: 'TIMER', condition_expr: '', duration_ms: 850, timeout_ms: 10000 }
      ]
    };
    const res = await this.apiPost('/api/process/save', payload);
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
      this.selectedProcessId = pid;
    }
    this.procNewModalOpen = false;
  },

  async createNewProcess() {
    return this.saveOrCreateProcess();
  },

  async loadDemoProcessTemplate(templateId = 'multi_stage_orchestrator') {
    const res = await this.apiPost('/api/process/load_demo', {
      template_id: templateId
    });
    if (res && Array.isArray(res.processes)) {
      this.state.processes = res.processes;
      if (res.process && res.process.process_id) {
        this.selectedProcessId = res.process.process_id;
      } else if (this.state.processes.length > 0) {
        this.selectedProcessId = this.state.processes[0].process_id;
      }
    }
    if (typeof this.fetchFullState === 'function') {
      await this.fetchFullState(false);
    }
  },

  deleteActiveProcess() {
    const p = this.activeProcess();
    if (!p) return;
    this.askConfirm(`Delete process map '${p.title || p.process_id}'?`, async () => {
      const res = await this.apiPost('/api/process/delete', {
        process_id: p.process_id
      });
      if (res && Array.isArray(res.processes)) {
        this.state.processes = res.processes;
        this.selectedProcessId = this.state.processes.length > 0 ? this.state.processes[0].process_id : '';
      }
      if (typeof this.fetchFullState === 'function') {
        await this.fetchFullState(false);
      }
    }, 'DELETE PROCESS MAP', 'Delete Process');
  }
};
