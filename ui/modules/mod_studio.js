window.MechModStudio = {
  paramModalOpen: false,
  paramModalBlockName: '',
  paramModalSpecStr: '',
  paramRows: [],
  inlineDirParamBlock: '',
  inlineDirParamSpec: '',
  studioViewMode: 'directory',
  selectedStudioFamily: 'ALL',
  selectedFamily: 'ALL',
  selectedBlock: '',
  studioSearch: '',
  popoutSubTab: 'source',
  watchlistShowAll: false,
  watchlistMode: 'FAMILY',
  studioGvlFamilyFilter: 'GENERAL',
  studioBottomOpen: true,
  studioRightRefOpen: true,
  studioBundlesBarOpen: false,
  refFilterSection: 'ALL',
  refAccordion: { bundles: true, gvl: true, timers: true },
  blockTestArgs: '',
  blockTestArgsMap: {},
  studioScheduleModalOpen: false,
  scheduleTargetBlockName: '',
  scheduleTaskName: 'NONE',
  scheduleTaskOrder: 10,
  studioLogsDrawerOpen: false,
  logsTargetBlockName: '',
  studioManageFamiliesModal: false,
  editingFamilyOrig: '',
  editingFamilyName: '',
  editingFamilyDesc: '',
  xrayEnabled: true,
  backtestLimit: 100,
  backtestBusy: false,
  backtestResult: null,
  blockRunning: false,
  blockSaving: false,

  toggleRefSection(secKey) {
    if (!this.refAccordion) {
      this.refAccordion = { bundles: true, gvl: true, timers: true };
    }
    this.refAccordion[secKey] = !this.refAccordion[secKey];
  },

  setRefSectionFilter(sec) {
    const clean = String(sec || 'ALL').toUpperCase();
    this.refFilterSection = clean;
    if (!this.refAccordion) {
      this.refAccordion = { bundles: true, gvl: true, timers: true };
    }
    if (clean === 'ALL') {
      this.refAccordion = { bundles: true, gvl: true, timers: true };
    } else if (clean === 'BUNDLES') {
      this.refAccordion.bundles = true;
    } else if (clean === 'GLOBALS') {
      this.refAccordion.gvl = true;
    } else if (clean === 'TIMERS') {
      this.refAccordion.timers = true;
    }
    setTimeout(() => {
      const container = document.getElementById('studio-right-ref-scroll');
      if (!container) return;
      if (clean === 'ALL') {
        container.scrollTo({ top: 0, behavior: 'smooth' });
        return;
      }
      const idMap = {
        BUNDLES: 'studio-right-bundles-pane',
        GLOBALS: 'studio-right-gvl-pane',
        TIMERS: 'studio-right-timers-math-pane'
      };
      const targetEl = document.getElementById(idMap[clean]);
      if (targetEl) {
        targetEl.scrollIntoView({ behavior: 'smooth', block: 'start' });
      }
    }, 20);
  },

  isRefSectionVisible(secKey) {
    const f = String(this.refFilterSection || 'ALL').toUpperCase();
    if (f === 'ALL') return true;
    if (f === 'BUNDLES' && secKey === 'bundles') return true;
    if (f === 'GLOBALS' && secKey === 'gvl') return true;
    if (f === 'TIMERS' && secKey === 'timers') return true;
    return false;
  },

  scanTimingHelpers() {
    return [
      {
        key: 'scan_held_for',
        label: 'heldFor(condition, 250)',
        badge: 'TON DELAY',
        desc: 'Non-blocking @nogc on-delay: returns true once condition stays true for delayMs, resets to 0 immediately when false',
        code: 'heldFor(condition, 250)'
      },
      {
        key: 'scan_rising_edge',
        label: 'risingEdge(signal)',
        badge: 'R_TRIG',
        desc: '1-scan rising-edge detector (false -> true)',
        code: 'risingEdge(signal)'
      },
      {
        key: 'scan_falling_edge',
        label: 'fallingEdge(signal)',
        badge: 'F_TRIG',
        desc: '1-scan falling-edge detector (true -> false)',
        code: 'fallingEdge(signal)'
      },
      {
        key: 'scan_pulse_for',
        label: 'pulseFor(trigger, 100)',
        badge: 'TP PULSE',
        desc: 'Non-blocking rising-edge pulse generator: holds true for pulseMs on rising edge of trigger',
        code: 'pulseFor(trigger, 100)'
      }
    ];
  },

  processMapperSnippets() {
    const procs = (this.state && Array.isArray(this.state.processes)) ? this.state.processes : [];
    const p0 = procs.length ? procs[0] : null;
    const pid = (p0 && p0.process_id) ? p0.process_id : 'multi_stage_orchestrator';
    const col0 = (p0 && Array.isArray(p0.columns) && p0.columns.length && p0.columns[0].col_id) ? p0.columns[0].col_id : 'col_stage1';
    const pfx = (p0 && p0.token_prefix) ? p0.token_prefix : 'UNIT_';
    const sampleTok = `${pfx.endsWith('_') || pfx.endsWith('-') ? pfx : (pfx + '_')}101`;
    return [
      {
        key: 'proc_spawn',
        label: `proc.spawn("${pid}", "${sampleTok}");`,
        desc: 'Spawn a new unit/cycle at Step 1 when the first station column is FREE',
        badge: 'SPAWN UNIT',
        code: `proc.spawn("${pid}", "${sampleTok}");`
      },
      {
        key: 'proc_is_station_free',
        label: `proc.isStationFree("${pid}", "${col0}")`,
        desc: 'Returns true if the station column is FREE (not occupied by a token)',
        badge: 'STATION FREE',
        code: `proc.isStationFree("${pid}", "${col0}")`
      },
      {
        key: 'proc_active_count',
        label: `proc.activeCount("${pid}")`,
        desc: 'Returns number of work tokens currently in flight across the process grid',
        badge: 'ACTIVE COUNT',
        code: `proc.activeCount("${pid}")`
      },
      {
        key: 'proc_pause',
        label: `proc.pause("${pid}");`,
        desc: 'Pause the bucket-brigade state machine in-place',
        badge: 'PAUSE LINE',
        code: `proc.pause("${pid}");`
      },
      {
        key: 'proc_resume',
        label: `proc.resume("${pid}");`,
        desc: 'Resume or start the bucket-brigade state machine',
        badge: 'RESUME LINE',
        code: `proc.resume("${pid}");`
      },
      {
        key: 'proc_reset',
        label: `proc.reset("${pid}");`,
        desc: 'Reset line, clear active tokens, and set all stations to FREE',
        badge: 'RESET LINE',
        code: `proc.reset("${pid}");`
      }
    ];
  },

  plcSdkSnippets() {
    return [
      {
        key: 'plc_ton',
        label: 'plc.ton("t_delay", cond, 3000)',
        badge: 'TON DELAY',
        desc: 'Non-blocking On-Delay Timer (true once cond stays true for 3000ms)',
        code: 'if (plc.ton("t_delay", cond, 3000)) {\n    // Elapsed 3000 ms continuously\n}\n'
      },
      {
        key: 'plc_tof',
        label: 'plc.tof("t_off", cond, 2000)',
        badge: 'TOF DELAY',
        desc: 'Non-blocking Off-Delay Timer (remains true for 2000ms after cond goes false)',
        code: 'bool keepAlive = plc.tof("t_off", cond, 2000);\n'
      },
      {
        key: 'plc_tp',
        label: 'plc.tp("t_pulse", trigger, 500)',
        badge: 'TP PULSE',
        desc: 'Non-blocking Pulse Timer (outputs 500ms pulse on rising edge of trigger)',
        code: 'bool pulseOut = plc.tp("t_pulse", trigger, 500);\n'
      },
      {
        key: 'plc_r_trig',
        label: 'plc.r_trig("edge_1", clk)',
        badge: 'R_TRIG 0→1',
        desc: 'Rising Edge Trigger (true for 1 scan cycle on false -> true)',
        code: 'if (plc.r_trig("edge_1", clk)) {\n    // Rising edge detected\n}\n'
      },
      {
        key: 'plc_f_trig',
        label: 'plc.f_trig("edge_2", clk)',
        badge: 'F_TRIG 1→0',
        desc: 'Falling Edge Trigger (true for 1 scan cycle on true -> false)',
        code: 'if (plc.f_trig("edge_2", clk)) {\n    // Falling edge detected\n}\n'
      },
      {
        key: 'plc_hysteresis',
        label: 'plc.hysteresis("tstat", g.temp_f, g.target_temp_f, 1.5)',
        badge: 'HYSTERESIS',
        desc: 'Chatter-Free Thermostat / Comparator (latches ON <= sp-db, OFF >= sp+db)',
        code: 'bool callForHeat = plc.hysteresis("tstat", g.temp_f, g.target_temp_f, 1.5);\n'
      },
      {
        key: 'plc_scale',
        label: 'plc.scale(raw, 4.0, 20.0, 0.0, 100.0, true)',
        badge: 'SCALE',
        desc: 'Linear analog scaling with optional clamping',
        code: 'double scaledPct = plc.scale(rawVal, 4.0, 20.0, 0.0, 100.0, true);\n'
      },
      {
        key: 'plc_pid',
        label: 'plc.pid("loop_1", g.temp_f, g.target_temp_f, 2.0, 0.1, 0.05, 0.0, 100.0)',
        badge: 'PID LOOP',
        desc: 'Time-delta aware PID controller with anti-windup clamping',
        code: 'double pidOut = plc.pid("loop_1", g.temp_f, g.target_temp_f, 2.0, 0.1, 0.05, 0.0, 100.0);\n'
      }
    ];
  },

  async clearBlockFault(blockName = '', taskName = '') {
    const nm = String(blockName || (this.blkForm && this.blkForm.name) || this.selBlock || '').trim();
    const res = await this.apiPost('/api/block/clear_fault', { name: nm, task_name: taskName || '' });
    if (res && res.ok) {
      if (this.blkForm && (!nm || this.blkForm.name === nm)) {
        this.blkForm.faulted = false;
        this.blkForm.last_error = '';
        this.blkForm.last_status = 'IDLE';
      }
      if (this.state && Array.isArray(this.state.blocks)) {
        this.state.blocks.forEach(b => {
          if (!nm || b.name === nm) {
            b.faulted = false;
            b.last_error = '';
            if (b.last_status === 'FAULT') b.last_status = 'IDLE';
          }
        });
      }
      await this.fetchFullState(false);
      if (typeof this.showToast === 'function') {
        this.showToast(nm ? `✓ Cleared fault & re-armed ${nm}()` : '✓ Cleared all block faults', 'green');
      }
    } else if (res && res.error && typeof this.showToast === 'function') {
      this.showToast(res.error, 'error');
    }
  },

  timersMathSnippets() {
    return [
      {
        key: 'rtc_time_window',
        label: 'timeWindow(g.nightlight.onTime, g.nightlight.offTime)',
        badge: 'TIME & SCHEDULE',
        code: 'timeWindow(g.nightlight.onTime, g.nightlight.offTime)'
      },
      {
        key: 'rtc_time_now',
        label: 'timeNow()',
        badge: 'TIME & SCHEDULE',
        code: 'timeNow()'
      },
      {
        key: 'rtc_clock_time',
        label: 'clockTime()',
        badge: 'RTC HH:MM',
        code: 'clockTime()'
      },
      {
        key: 'rtc_clock_date',
        label: 'clockDate()',
        badge: 'RTC DATE',
        code: 'clockDate()'
      },
      {
        key: 'rtc_time_is',
        label: 'timeIs(g.alarm)',
        badge: 'SCHEDULE',
        code: 'timeIs(g.alarm)'
      },
      {
        key: 'rtc_time_between',
        label: 'timeBetween("08:00", "17:00")',
        badge: 'WINDOW',
        code: 'timeBetween("08:00", "17:00")'
      },
      {
        key: 'rtc_date_is',
        label: 'dateIs(g.target_date)',
        badge: 'DATE MATCH',
        code: 'dateIs(g.target_date)'
      },
      {
        key: 'tm_rising_edge',
        label: 'risingEdge(digitalRead(P1))',
        badge: 'EDGE 0→1',
        code: 'risingEdge(digitalRead(P1))'
      },
      {
        key: 'tm_hold_for',
        label: 'holdFor("timer_1", cond, 3000)',
        badge: 'TON MS',
        code: 'holdFor("timer_1", cond, 3000)'
      },
      {
        key: 'tm_every',
        label: 'every(5000)',
        badge: 'TICK MS',
        code: 'every(5000)'
      },
      {
        key: 'tm_map_clamp',
        label: 'mapClamp(val, 0.0, 10.0, 0.0, 100.0)',
        badge: 'SCALE',
        code: 'mapClamp(val, 0.0, 10.0, 0.0, 100.0)'
      },
      {
        key: 'tm_smooth',
        label: 'smooth("sensor_1", rawVal, 0.15)',
        badge: 'EMA FILTER',
        code: 'smooth("sensor_1", rawVal, 0.15)'
      },
      {
        key: 'tm_json_float',
        label: 'jsonGetFloat(rx, "temperature", g.temperature)',
        badge: 'JSON FLOAT',
        code: 'jsonGetFloat(rx, "temperature", g.temperature)'
      },
      {
        key: 'tm_json_str',
        label: 'jsonGetStr(rx, "status", "")',
        badge: 'JSON STR',
        code: 'jsonGetStr(rx, "status", "")'
      }
    ];
  },

  dataMlSnippets() {
    const dfs = (this.state && Array.isArray(this.state.dataframes)) ? this.state.dataframes : [];
    const dfName = (dfs.length && dfs[0].name) ? dfs[0].name : 'heater_df';
    const dbDevs = (this.state && Array.isArray(this.state.devices))
      ? this.state.devices.filter(d => this.isDbProto && this.isDbProto(d.protocol))
      : [];
    const mariaDev = dbDevs.find(d => (d.protocol || '').toUpperCase() === 'MARIADB_MYSQL') || dbDevs[0];
    const connId = (mariaDev && mariaDev.name) ? mariaDev.name : 'lilac_db';
    const tblName = (mariaDev && mariaDev.default_table) ? mariaDev.default_table : (this.selDbTable || 'telemetry_log');
    return [
      {
        key: 'df_handle_push',
        label: `df("${dfName}").push(["in_f": g.temp_f, "out_f": g.wx_f]);`,
        desc: 'Append Row to Shared-Memory DataFrame (auto-rotates at max_rows)',
        badge: 'DF PUSH',
        code: `df("${dfName}").push(["in_f": g.temp_f, "out_f": g.wx_f]);`
      },
      {
        key: 'df_handle_get_float',
        label: `df("${dfName}").getFloat(0, "in_f")`,
        desc: 'Read Float Cell at (row, col) from Shared-Memory DataFrame',
        badge: 'DF FLOAT',
        code: `df("${dfName}").getFloat(0, "in_f")`
      },
      {
        key: 'df_handle_get_int',
        label: `df("${dfName}").getInt(0, "in_f")`,
        desc: 'Read 64-Bit Int Cell at (row, col) from Shared-Memory DataFrame',
        badge: 'DF INT',
        code: `df("${dfName}").getInt(0, "in_f")`
      },
      {
        key: 'df_handle_get_str',
        label: `df("${dfName}").getString(0, "status")`,
        desc: 'Read String/Time Cell at (row, col) from Shared-Memory DataFrame',
        badge: 'DF STR',
        code: `df("${dfName}").getString(0, "status")`
      },
      {
        key: 'df_handle_set',
        label: `df("${dfName}").set(0, "status", "COMPLETED");`,
        desc: 'Update Cell In-Place at (row, col) in Shared-Memory DataFrame',
        badge: 'DF SET',
        code: `df("${dfName}").set(0, "status", "COMPLETED");`
      },
      {
        key: 'df_handle_pop_oldest',
        label: `df("${dfName}").popOldest();`,
        desc: 'FIFO Dequeue Oldest Row (row 0) from DataFrame Pipeline',
        badge: 'DF POP',
        code: `df("${dfName}").popOldest();`
      },
      {
        key: 'df_handle_count',
        label: `df("${dfName}").count()`,
        desc: 'Current Row Count in Shared-Memory DataFrame',
        badge: 'DF COUNT',
        code: `df("${dfName}").count()`
      },
      {
        key: 'df_handle_clear',
        label: `df("${dfName}").clear();`,
        desc: 'Clear All Rows in Shared-Memory DataFrame',
        badge: 'DF CLEAR',
        code: `df("${dfName}").clear();`
      },
      {
        key: 'db_push_async',
        label: `db.push("${connId}", "${tblName}", \`{"temp_f": 72.5, "humidity": 44.0}\`);`,
        desc: 'Non-Blocking Fire-and-Forget Outbox Insert (< 0.02 ms)',
        badge: 'DB PUSH',
        code: `db.push("${connId}", "${tblName}", \`{"temp_f": 72.5, "humidity": 44.0}\`);`
      },
      {
        key: 'db_flush_df_async',
        label: `db.flushDataFrame("${connId}", "${tblName}", "${dfName}");`,
        desc: 'Batch-Flush Shared-Memory DataFrame to MariaDB Outbox',
        badge: 'DB FLUSH DF',
        code: `db.flushDataFrame("${connId}", "${tblName}", "${dfName}");`
      },
      {
        key: 'db_query_sync',
        label: `auto rows = db.query("${connId}", "SELECT * FROM ${tblName} ORDER BY id DESC LIMIT 10;");`,
        desc: 'Synchronous SQL SELECT Query (returns JSONValue array of rows)',
        badge: 'DB QUERY',
        code: `auto rows = db.query("${connId}", "SELECT * FROM ${tblName} ORDER BY id DESC LIMIT 10;");`
      },
      {
        key: 'db_exec_sync',
        label: `db.exec("${connId}", "UPDATE ${tblName} SET status='OK' WHERE id=1;");`,
        desc: 'Synchronous SQL UPDATE/INSERT/DDL Execution',
        badge: 'DB EXEC',
        code: `db.exec("${connId}", "UPDATE ${tblName} SET status='OK' WHERE id=1;");`
      },
      {
        key: 'lut_interp',
        label: 'lut.interp("reset_curve", g.temp_f)',
        desc: 'Interpolate Lookup Table',
        badge: 'LOOKUP',
        code: 'lut.interp("reset_curve", g.temp_f)'
      },
      {
        key: 'arr_push',
        label: 'arr.push("vib_win", analogRead(0), 256);',
        desc: 'Push Sample to Rolling Array',
        badge: 'ARRAY',
        code: 'arr.push("vib_win", analogRead(0), 256);'
      },
      {
        key: 'ml_train_iforest',
        label: `ml.trainIsolationForest("${dfName}");`,
        desc: 'Train Isolation Forest on DataFrame',
        badge: 'TRAIN ML',
        code: `ml.trainIsolationForest("${dfName}");`
      },
      {
        key: 'ml_isolation_score',
        label: `ml.isolationScore("${dfName}", ["in_f": g.temp_f, "out_f": g.wx_f])`,
        desc: 'Anomaly Score (0.0–1.0)',
        badge: 'IFOREST',
        code: `ml.isolationScore("${dfName}", ["in_f": g.temp_f, "out_f": g.wx_f])`
      }
    ];
  },

  edgeAiBridgeSnippets() {
    return this.dataMlSnippets();
  },

  toggleXrayValues() {
    this.xrayEnabled = !this.xrayEnabled;
    this.updateXRayBookmarks(true);
  },

  updateXRayBookmarks(forceRebuild = true) {
    return this.refreshXrayGhostValues(forceRebuild);
  },

  normalizeBlockType(raw) {
    const u = String(raw || 'DLANG').trim().toUpperCase();
    const map = {
      PYTHON: 'DLANG', PYTHON3: 'DLANG', PY: 'DLANG',
      DLANG: 'DLANG', D: 'DLANG',
      DLANG_HEADER: 'DLANG_HEADER', D_HEADER: 'DLANG_HEADER', DI: 'DLANG_HEADER',
      CPP: 'CPP', 'C++': 'CPP', C: 'CPP',
      CPP_HEADER: 'CPP_HEADER', C_HEADER: 'CPP_HEADER', HPP: 'CPP_HEADER', H: 'CPP_HEADER',
      SHELL: 'SHELL', SH: 'SHELL', BASH: 'SHELL',
      SQL: 'SQL', SQLITE: 'SQL',
      HTML: 'HTML',
      CSS: 'CSS',
      JS: 'JS', JAVASCRIPT: 'JS', CLIENT_JS: 'JS',
      JSON: 'JSON'
    };
    return map[u] || u;
  },

  codeEditorTabLabel() {
    const t = this.normalizeBlockType((this.blkForm && (this.blkForm.block_type || this.blkForm.runtime)) || 'DLANG');
    const labels = {
      DLANG: 'D-Lang Source (.d)',
      DLANG_HEADER: 'D-Lang Header (.di/.d)',
      CPP: 'C/C++ Source (.cpp)',
      CPP_HEADER: 'C/C++ Header (.hpp)',
      SHELL: 'Shell Script (.sh)',
      SQL: 'SQLite Query (.sql)',
      HTML: 'HTML Snippet (.html)',
      CSS: 'CSS Stylesheet (.css)',
      JS: 'Client JS (.js)',
      JSON: 'JSON Object (.json)'
    };
    return labels[t] || 'D-Lang Source (.d)';
  },

  clearXrayBookmarks() {
    if (window._xrayBookmarks && Array.isArray(window._xrayBookmarks)) {
      window._xrayBookmarks.forEach(entry => {
        try { if (entry && entry.bm) entry.bm.clear(); } catch (e) {}
      });
    }
    window._xrayBookmarks = [];
    if (window._xrayPillsByLine && window._xrayPillsByLine instanceof Map) {
      window._xrayPillsByLine.forEach(span => {
        try { if (span && span.parentNode) span.parentNode.removeChild(span); } catch (e) {}
      });
      window._xrayPillsByLine.clear();
    }
    if (typeof blockCM !== 'undefined' && blockCM && typeof blockCM.getWrapperElement === 'function') {
      const wrap = blockCM.getWrapperElement();
      const layer = wrap ? wrap.querySelector('.cm-xray-layer') : null;
      if (layer) layer.innerHTML = '';
    }
  },

  refreshXrayGhostValues(forceRebuild = false) {
    if (typeof blockCM === 'undefined' || !blockCM) return;
    const curType = this.normalizeBlockType((this.blkForm && (this.blkForm.block_type || this.blkForm.runtime)) || 'DLANG');
    if (!this.xrayEnabled || !['DLANG', 'DLANG_HEADER', 'CPP', 'CPP_HEADER'].includes(curType)) {
      this.clearXrayBookmarks();
      return;
    }

    const wrap = typeof blockCM.getWrapperElement === 'function' ? blockCM.getWrapperElement() : null;
    const sizer = wrap ? wrap.querySelector('.CodeMirror-sizer') : null;
    if (!sizer) return;
    let layer = sizer.querySelector('.cm-xray-layer');
    if (!layer) {
      layer = document.createElement('div');
      layer.className = 'cm-xray-layer';
      layer.setAttribute('aria-hidden', 'true');
      sizer.appendChild(layer);
    }

    const globalsList = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
    const blkFamLower = String((this.blkForm && (this.blkForm.family || this.blkForm.category)) || 'GENERAL').trim().toLowerCase() || 'general';
    const gByQual = new Map();
    const gByBare = new Map();
    globalsList.forEach(g => {
      if (!g || !g.name) return;
      const fam = String(g.family || 'GENERAL').trim().toLowerCase() || 'general';
      const nm = String(g.name).trim();
      const nmLow = nm.toLowerCase();
      gByQual.set(`${fam}.${nmLow}`, g);
      if (!gByBare.has(nmLow) || fam === blkFamLower || (fam === 'general' && String(gByBare.get(nmLow).family || '').toLowerCase() !== blkFamLower)) {
        gByBare.set(nmLow, g);
      }
    });

    const resolveGlobalToken = (famPart, varName) => {
      const nmLow = String(varName || '').trim().toLowerCase();
      if (!nmLow) return null;
      if (famPart) {
        const fLow = String(famPart).trim().toLowerCase();
        return gByQual.get(`${fLow}.${nmLow}`) || null;
      }
      return gByQual.get(`${blkFamLower}.${nmLow}`) || gByQual.get(`general.${nmLow}`) || gByBare.get(nmLow) || null;
    };

    const doc = blockCM.getDoc();
    const lineCount = doc.lineCount();
    const ignoredFns = new Set([
      'get', 'set', 'get_int', 'get_float', 'get_bool', 'get_str',
      'set_int', 'set_float', 'set_bool', 'set_str', 'keys', 'values', 'items'
    ]);

    const desiredByLine = new Map();
    for (let i = 0; i < lineCount; i++) {
      const lineText = doc.getLine(i) || '';
      const trimmed = lineText.trim();
      if (!trimmed || trimmed.startsWith('#') || trimmed.startsWith('//')) continue;
      const codeOnly = lineText.replace(/\/\/.*$/, '');
      if (!codeOnly.trim() || !codeOnly.includes('g.')) continue;

      const refsOnLine = [];
      const seenKey = new Set();

      // Match hierarchical g.<family>.<var_name>
      const hierRe = /\bg\.([a-zA-Z_][a-zA-Z0-9_]*)\.([a-zA-Z_][a-zA-Z0-9_]*)\b/g;
      let m;
      while ((m = hierRe.exec(codeOnly)) !== null) {
        const famPart = m[1];
        const vname = m[2];
        if (ignoredFns.has(famPart) || ignoredFns.has(vname)) continue;
        const key = `${famPart.toLowerCase()}.${vname.toLowerCase()}`;
        if (!seenKey.has(key)) {
          seenKey.add(key);
          refsOnLine.push({ fam: famPart, name: vname, label: `g.${famPart.toLowerCase()}.${vname}` });
        }
      }

      // Match legacy flat g.<var_name> (not followed by a dot)
      const dotRe = /\bg\.([a-zA-Z_][a-zA-Z0-9_]*)\b(?!\s*\.)/g;
      while ((m = dotRe.exec(codeOnly)) !== null) {
        const vname = m[1];
        if (ignoredFns.has(vname)) continue;
        const key = `*.${vname.toLowerCase()}`;
        if (!seenKey.has(key)) {
          seenKey.add(key);
          refsOnLine.push({ fam: null, name: vname, label: vname });
        }
      }

      // Match g.get('var') / g.get_float("family.var") / g.set_int("var", ...)
      const fnRe = /\bg\.(?:get|set)(?:_int|_float|_bool|_str)?\s*\(\s*['"](?:g\.)?(?:([a-zA-Z_][a-zA-Z0-9_]*)\.)?([a-zA-Z_][a-zA-Z0-9_]*)['"]/g;
      while ((m = fnRe.exec(codeOnly)) !== null) {
        const famPart = m[1] || null;
        const vname = m[2];
        const key = famPart ? `${famPart.toLowerCase()}.${vname.toLowerCase()}` : `*.${vname.toLowerCase()}`;
        if (!seenKey.has(key)) {
          seenKey.add(key);
          refsOnLine.push({ fam: famPart, name: vname, label: famPart ? `g.${famPart.toLowerCase()}.${vname}` : vname });
        }
      }

      if (!refsOnLine.length) continue;

      const parts = [];
      let hasStale = false;
      refsOnLine.forEach(ref => {
        const gObj = resolveGlobalToken(ref.fam, ref.name);
        if (!gObj) return;
        const valDisp = (typeof this.displayGvlVal === 'function')
          ? this.displayGvlVal(gObj)
          : String(gObj.live_value ?? gObj.value_str ?? '');
        const isStale = gObj.quality === 'STALE';
        const isForced = Boolean(gObj.forced);
        if (isStale) hasStale = true;
        parts.push(`${ref.label} = ${valDisp === '' ? '""' : valDisp}${isForced ? ' [FORCED]' : ''}${isStale ? ' [STALE]' : ''}`);
      });

      if (parts.length > 0) {
        const coords = blockCM.charCoords({ line: i, ch: lineText.length }, 'local');
        desiredByLine.set(i, {
          line: i,
          left: Math.round((coords.right || coords.left || 0) + 14),
          top: Math.round((coords.top || 0) + 1),
          text: `⚡ ${parts.join('  |  ')}`,
          hasStale
        });
      }
    }

    if (!window._xrayPillsByLine || !(window._xrayPillsByLine instanceof Map)) {
      window._xrayPillsByLine = new Map();
    }
    if (forceRebuild) {
      layer.innerHTML = '';
      window._xrayPillsByLine.clear();
    }

    // Remove pills for lines that no longer have a g.<name> reference
    for (const [lineIdx, span] of Array.from(window._xrayPillsByLine.entries())) {
      if (!desiredByLine.has(lineIdx) || !span.isConnected) {
        if (span && span.parentNode) span.parentNode.removeChild(span);
        window._xrayPillsByLine.delete(lineIdx);
      }
    }

    // Add or update pills strictly at the right end of each line with g.<name>
    for (const [lineIdx, d] of desiredByLine.entries()) {
      let span = window._xrayPillsByLine.get(lineIdx);
      if (!span || !span.isConnected) {
        span = document.createElement('span');
        span.className = 'cm-xray-ghost';
        span.setAttribute('contenteditable', 'false');
        layer.appendChild(span);
        window._xrayPillsByLine.set(lineIdx, span);
      }
      const leftStr = `${d.left}px`;
      const topStr = `${d.top}px`;
      if (span.style.left !== leftStr) span.style.left = leftStr;
      if (span.style.top !== topStr) span.style.top = topStr;
      if (span.textContent !== d.text) span.textContent = d.text;
      span.classList.toggle('cm-xray-stale', Boolean(d.hasStale));
    }
  },

  async runBlockBacktest() {
    const bname = (this.blkForm && this.blkForm.name) || this.selBlock || 'thermostat_ctrl';
    const candidateCode = (typeof blockCM !== 'undefined' && blockCM) ? blockCM.getValue() : '';
    this.backtestBusy = true;
    try {
      const res = await fetch('/api/blocks/backtest', {
        method: 'POST',
        headers: this.authHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify({
          name: bname,
          code: candidateCode,
          limit: Number(this.backtestLimit || 100)
        })
      });
      const data = await res.json();
      if (!data.ok) {
        this.showToast(data.error || 'Backtest failed', 'error');
      } else {
        this.backtestResult = data;
        this.showToast(`Simulated ${data.steps_run} steps in ${data.exec_time_total_ms} ms (${data.total_transitions || 0} transitions)`, 'green');
      }
    } catch (e) {
      this.showToast('Backtest request failed: ' + e.message, 'error');
    } finally {
      this.backtestBusy = false;
    }
  },

  renderBacktestSvg() {
    if (!this.backtestResult || !Array.isArray(this.backtestResult.timeline) || !this.backtestResult.timeline.length) {
      return '';
    }
    const tl = this.backtestResult.timeline;
    const W = 900, H = 120, padL = 36, padR = 16, padT = 12, padB = 22;
    const plotW = W - padL - padR;
    const plotH = H - padT - padB;
    const temps = tl.map(r => Number((r.inputs && r.inputs.temp_f) ?? 70));
    const minT = Math.min(55, ...temps);
    const maxT = Math.max(90, ...temps);
    const spanT = Math.max(1, maxT - minT);

    const xAt = (idx) => padL + (tl.length > 1 ? (idx / (tl.length - 1)) * plotW : plotW / 2);
    const yAt = (t) => padT + plotH - ((t - minT) / spanT) * plotH;

    const polyPts = tl.map((r, idx) => {
      const tf = Number((r.inputs && r.inputs.temp_f) ?? 70);
      return `${xAt(idx).toFixed(1)},${yAt(tf).toFixed(1)}`;
    }).join(' ');

    let heatRects = '';
    tl.forEach((r, idx) => {
      const hOn = r.outputs && (r.outputs.heater_active === 1 || r.outputs.heater_active === true);
      if (hOn) {
        const x1 = xAt(idx);
        const w = Math.max(2, plotW / Math.max(1, tl.length));
        heatRects += `<rect x="${x1.toFixed(1)}" y="${padT}" width="${w.toFixed(1)}" height="${plotH}" fill="rgba(63,185,80,0.14)" />`;
      }
    });

    return `<svg viewBox="0 0 ${W} ${H}" class="w-full h-full">
      ${heatRects}
      <line x1="${padL}" y1="${padT}" x2="${W - padR}" y2="${padT}" stroke="#1b2432" stroke-dasharray="3,3"/>
      <line x1="${padL}" y1="${padT + plotH / 2}" x2="${W - padR}" y2="${padT + plotH / 2}" stroke="#1b2432" stroke-dasharray="3,3"/>
      <line x1="${padL}" y1="${padT + plotH}" x2="${W - padR}" y2="${padT + plotH}" stroke="#263244"/>
      <text x="4" y="${padT + 8}" fill="#7d8998" font-size="9" font-family="monospace">${maxT.toFixed(0)}°F</text>
      <text x="4" y="${padT + plotH}" fill="#7d8998" font-size="9" font-family="monospace">${minT.toFixed(0)}°F</text>
      <polyline fill="none" stroke="#58a6ff" stroke-width="2.2" points="${polyPts}" />
    </svg>`;
  },

  studioFamilyStats() {
    const fams = this.availableFamilies();
    const allBlocks = this.state.blocks || [];
    return fams.map(fam => {
      const members = allBlocks.filter(b => (b.family || 'GENERAL').toUpperCase() === fam);
      const faultCount = members.filter(b => b.last_status === 'FAULT').length;
      const scheduledCount = members.filter(b => b.task_name && b.task_name !== 'NONE').length;
      let dotClass = 'bg-gh-muted/60';
      if (faultCount > 0) dotClass = 'bg-gh-coral shadow-[0_0_6px_#ff7b72]';
      else if (scheduledCount > 0) dotClass = 'bg-gh-green shadow-[0_0_6px_#3fb950]';
      else if (members.length > 0) dotClass = 'bg-gh-cyan';
      return {
        name: fam,
        count: members.length,
        scheduledCount,
        faultCount,
        dotClass
      };
    });
  },

  directoryBlocks() {
    const q = ((this.studioSearch || this.filter || '')).toLowerCase().trim();
    const famFilter = (this.selectedStudioFamily || 'ALL').toUpperCase();
    const all = (this.state.blocks || []).filter(b => {
      const bFam = (b.family || 'GENERAL').toUpperCase();
      if (famFilter !== 'ALL' && bFam !== famFilter) return false;
      if (!q) return true;
      const sum = this.extractBlockSummary(b).toLowerCase();
      return (
        (b.name || '').toLowerCase().includes(q) ||
        bFam.toLowerCase().includes(q) ||
        (b.task_name || '').toLowerCase().includes(q) ||
        (b.block_type || '').toLowerCase().includes(q) ||
        sum.includes(q)
      );
    });

    const sortFn = (a, b) => {
      const fa = (a.family || 'GENERAL').toUpperCase();
      const fb = (b.family || 'GENERAL').toUpperCase();
      if (fa !== fb) return fa.localeCompare(fb);
      return ((Number(a.task_order) || 10) - (Number(b.task_order) || 10)) || a.name.localeCompare(b.name);
    };

    const byName = {};
    const parents = [];
    all.forEach(b => { byName[b.name.toLowerCase()] = { ...b, _children: [] }; });
    all.forEach(b => {
      const p = (b.parent_block || '').trim().toLowerCase();
      if (p && byName[p] && p !== b.name.toLowerCase()) {
        byName[p]._children.push(byName[b.name.toLowerCase()]);
      } else {
        parents.push(byName[b.name.toLowerCase()]);
      }
    });
    parents.sort(sortFn);
    const flat = [];
    parents.forEach(p => {
      flat.push({ ...p, _isChild: false });
      p._children.sort(sortFn).forEach(c => {
        flat.push({ ...c, _isChild: true });
      });
    });
    return flat;
  },

  extractBlockSummary(b) {
    if (!b) return '';
    if (b.description && String(b.description).trim()) {
      return String(b.description).trim().split('\n')[0];
    }
    const code = String(b.code || '').trim();
    if (!code) return 'Industrial control & automation function block.';
    const docMatch = code.match(/^(?:#!.*\n)?\s*(?:"""|''')([\s\S]*?)(?:"""|''')/);
    if (docMatch && docMatch[1]) {
      const firstLine = docMatch[1].split('\n').map(l => l.trim()).find(Boolean);
      if (firstLine) return firstLine;
    }
    const lines = code.split('\n').map(l => l.trim()).filter(Boolean);
    for (const ln of lines) {
      if (ln.startsWith('#!')) continue;
      if (ln.startsWith('#')) {
        const clean = ln.replace(/^#+\s*/, '').trim();
        if (clean) return clean;
      }
      if (ln.startsWith('//')) {
        const clean = ln.replace(/^\/\/+\s*/, '').trim();
        if (clean) return clean;
      }
      break;
    }
    return 'Executable PLC logic & telemetry processing block.';
  },

  formatBlockRuntimeBadge(b) {
    const t = this.normalizeBlockType((b && (b.block_type || b.runtime)) || 'DLANG');
    const map = {
      DLANG: { label: 'Dlang .so', cls: 'bg-red-500/15 text-gh-coral border-red-500/30' },
      DLANG_HEADER: { label: 'Dlang Header', cls: 'bg-purple-500/15 text-gh-purple border-purple-500/30' },
      CPP: { label: 'C++ Native', cls: 'bg-indigo-500/15 text-indigo-300 border-indigo-500/30' },
      CPP_HEADER: { label: 'C++ Header', cls: 'bg-purple-500/15 text-gh-purple border-purple-500/30' },
      SQL: { label: 'SQL Query', cls: 'bg-cyan-500/15 text-gh-cyan border-cyan-500/30' },
      SHELL: { label: 'Bash Shell', cls: 'bg-emerald-500/15 text-gh-green border-emerald-500/30' },
      HTML: { label: 'HTML View', cls: 'bg-orange-500/15 text-orange-300 border-orange-500/30' },
      CSS: { label: 'CSS Style', cls: 'bg-sky-500/15 text-sky-300 border-sky-500/30' },
      JS: { label: 'Client JS', cls: 'bg-amber-500/15 text-gh-amber border-amber-500/30' },
      JSON: { label: 'JSON Data', cls: 'bg-amber-500/15 text-gh-amber border-amber-500/30' }
    };
    return map[t] || { label: t, cls: 'bg-gh-inset text-gh-muted border-gh-border' };
  },

  formatBlockTaskBinding(b) {
    const tname = (b && b.task_name) ? String(b.task_name).trim() : 'NONE';
    if (!tname || tname === 'NONE') {
      return { assigned: false, taskName: 'Unassigned', intervalLabel: 'Manual / On-Demand', fullLabel: 'Unassigned', order: (b && b.task_order) || 10 };
    }
    if (tname === 'STARTUP') {
      return { assigned: true, taskName: 'STARTUP', intervalLabel: 'On System Boot', fullLabel: 'STARTUP • On Boot', order: (b && b.task_order) || 10 };
    }
    const t = (this.state.tasks || []).find(x => x.task_name === tname);
    if (!t) {
      return { assigned: true, taskName: tname, intervalLabel: 'Scheduled', fullLabel: `${tname} • Scheduled`, order: (b && b.task_order) || 10 };
    }
    let iv = '';
    const u = (t.display_unit || 'sec').toLowerCase();
    const ms = Number(t.interval_ms) || 1000;
    if (u === 'ms' || ms < 2000) iv = `Every ${Math.round(ms)}ms`;
    else if (u === 'sec') iv = `Every ${+(ms / 1000).toFixed(1)}s`;
    else if (u === 'min') iv = `Every ${+(ms / 60000).toFixed(1)}m`;
    else if (u === 'hr') iv = `Every ${+(ms / 3600000).toFixed(1)}h`;
    else iv = t.schedule_at || `Every ${Math.round(ms)}ms`;
    return {
      assigned: true,
      taskName: tname,
      intervalLabel: iv,
      fullLabel: `${tname} • ${iv}`,
      enabled: Boolean(t.enabled),
      order: (b && b.task_order) || 10
    };
  },

  async executeBlockFromDir(b) {
    if (!b || !b.name || this.blockRunning) return;
    this.blockRunning = true;
    try {
      const res = await this.apiPost('/api/block/run', { name: b.name, block_id: b.block_id || '' });
      const dur = (res && res.duration_ms !== undefined) ? res.duration_ms : (b.last_duration_ms || 0);
      if (this.selBlock === b.name) {
        this.blkForm.last_status = (res && res.ok) ? 'OK' : 'FAULT';
        this.blkForm.last_output = (res && res.ok) ? (res.output ?? '') : (res.error ?? '');
        this.blkForm.last_duration_ms = dur;
      }
      if (typeof this.showToast === 'function') {
        if (res && res.ok) {
          this.showToast(`▶ Executed ${b.name}() — OK in ${dur} ms`, 'green');
        } else {
          this.showToast(`⚠ ${b.name}() FAULT: ${(res && res.error) || 'Execution error'}`, 'coral');
        }
      }
    } finally {
      this.blockRunning = false;
    }
  },

  openScheduleBlockModal(b) {
    const target = b || (this.state.blocks || []).find(x => x.name === this.selBlock) || this.blkForm;
    if (!target || !target.name) return;
    this.scheduleTargetBlockName = target.name;
    this.scheduleTaskName = target.task_name || 'NONE';
    this.scheduleTaskOrder = Number(target.task_order) || 10;
    this.studioScheduleModalOpen = true;
  },

  async saveScheduleBlockModal() {
    if (!this.scheduleTargetBlockName) return;
    const res = await this.apiPost('/api/block/assign_task', {
      block_name: this.scheduleTargetBlockName,
      task_name: this.scheduleTaskName || 'NONE',
      task_order: Number(this.scheduleTaskOrder) || 10
    });
    if (res && res.ok) {
      if (this.selBlock === this.scheduleTargetBlockName) {
        this.blkForm.task_name = this.scheduleTaskName || 'NONE';
        this.blkForm.task_order = Number(this.scheduleTaskOrder) || 10;
      }
      this.studioScheduleModalOpen = false;
      if (typeof this.showToast === 'function') {
        this.showToast(`⚙ Assigned ${this.scheduleTargetBlockName} → ${this.scheduleTaskName || 'NONE'} (#${this.scheduleTaskOrder || 10})`, 'cyan');
      }
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },

  openBlockLogsDrawer(b) {
    if (!b || !b.name) return;
    this.selectBlock(b);
    this.logsTargetBlockName = b.name;
    this.studioLogsDrawerOpen = true;
  },

  logsTargetBlock() {
    const nm = this.logsTargetBlockName || this.selBlock;
    return (this.state.blocks || []).find(x => x.name === nm) || this.blkForm;
  },

  logsForBlock(bname) {
    const q = (bname || this.selBlock || '').toLowerCase().trim();
    if (!q) return (this.state.logs || []).slice(0, 30);
    const filtered = (this.state.logs || []).filter(l =>
      (l.source || '').toLowerCase().includes(q) ||
      (l.message || '').toLowerCase().includes(q)
    );
    return filtered.length ? filtered : (this.state.logs || []).slice(0, 20);
  },

  openPopoutBlockStudio(blockName) {
    const target = blockName || this.selBlock || ((this.state.blocks && this.state.blocks[0]) ? this.state.blocks[0].name : 'thermostat_ctrl');
    return this.openPopoutWindow('block', target);
  },

  openInlineBlockEditor(b) {
    if (b) this.selectBlock(b);
    this.studioViewMode = 'split';
    this.popoutSubTab = 'source';
    setTimeout(() => { if (typeof blockCM !== 'undefined' && blockCM) blockCM.refresh(); }, 30);
  },

  createNewBlockFromDirectory() {
    const activeFam = [
      this.selectedStudioFamily,
      this.selectedFamily,
      this.studioGvlFamilyFilter,
      this.selectedGvlFamily
    ].map(x => String(x || '').trim().toUpperCase()).find(x => x && x !== 'ALL') || 'GENERAL';
    this.newBlock(activeFam);
    this.blkForm.family = activeFam;
    this.studioGvlFamilyFilter = activeFam;
    this.studioViewMode = 'split';
    this.popoutSubTab = 'source';
    if (typeof this.$nextTick === 'function') {
      this.$nextTick(() => {
        this.blkForm.family = activeFam;
      });
    }
    setTimeout(() => {
      this.blkForm.family = activeFam;
      if (typeof blockCM !== 'undefined' && blockCM) {
        blockCM.refresh();
        blockCM.focus();
      }
    }, 40);
  },

  blockUsedGlobals() {
    const allGlobals = this.state.globals || [];
    const userG = this.userGlobals ? this.userGlobals() : allGlobals;
    if (this.watchlistShowAll || this.watchlistMode === 'ALL') {
      return userG;
    }
    if (this.watchlistMode === 'FAMILY') {
      const targetFam = String(this.studioGvlFamilyFilter || (this.blkForm && this.blkForm.family) || 'GENERAL').trim().toUpperCase();
      if (!targetFam || targetFam === 'ALL') return userG;
      return userG.filter(g => String(g.family || 'GENERAL').trim().toUpperCase() === targetFam);
    }
    const curBlk = allGlobals.length ? (this.state.blocks || []).find(x => x.name === this.selBlock) : null;
    const src = ((typeof blockCM !== 'undefined' && blockCM) ? blockCM.getValue() : '') || (curBlk && curBlk.code) || '';
    const usedSet = new Set();
    const hierMatches = src.matchAll(/\bg\.([a-zA-Z_][a-zA-Z0-9_]*)\.([a-zA-Z_][a-zA-Z0-9_]*)\b/g);
    for (const m of hierMatches) {
      if (m[2]) usedSet.add(m[2].toLowerCase());
    }
    const dotMatches = src.matchAll(/\bg\.([a-zA-Z_][a-zA-Z0-9_]*)\b(?!\s*\.)/g);
    for (const m of dotMatches) {
      if (m[1] && !['get_int', 'set_int', 'get_float', 'set_float', 'get_bool', 'set_bool', 'get_str', 'set_str'].includes(m[1])) {
        usedSet.add(m[1].toLowerCase());
      }
    }
    const fnMatches = src.matchAll(/\b(?:g\.(?:get|set)_(?:int|float|bool|str)|lut\.(?:interp|setPoint)|arr\.(?:push|mean|rms|std|peakToPeak|crestFactor|clear)|df\.(?:push|mean|min|max|count|clear)|ml\.(?:trainIsolationForest|isolationScore))\s*\(\s*['"]([a-zA-Z_][a-zA-Z0-9_]*)['"]/g);
    for (const m of fnMatches) {
      if (m[1]) usedSet.add(m[1].toLowerCase());
    }
    const matched = userG.filter(g => usedSet.has((g.name || '').toLowerCase()));
    if (matched.length > 0) return matched;
    return userG.slice(0, 10);
  },

  parseSpecToRows(specStr, jsonStr = '') {
    if (typeof jsonStr === 'string' && jsonStr.trim().startsWith('[')) {
      try {
        const parsed = JSON.parse(jsonStr);
        if (Array.isArray(parsed) && parsed.length > 0) {
          // Backend params_json rows use {name, type, default, description}; the UI editor uses
          // {name, var_type, default_val, test_val, description} — accept both shapes.
          const pick = (r, a, b) => (r[a] !== undefined && r[a] !== null) ? r[a] : r[b];
          return parsed.map(r => {
            const vt = String(pick(r, 'var_type', 'type') || '').toLowerCase();
            const dv = pick(r, 'default_val', 'default');
            const tv = pick(r, 'test_val', 'test_value');
            return {
              name: String(r.name || '').trim(),
              var_type: ['float', 'int', 'str', 'bool', 'dict', 'list', 'any'].includes(vt) ? vt : 'any',
              default_val: dv !== undefined && dv !== null ? String(dv) : '',
              test_val: tv !== undefined && tv !== null ? String(tv) : '',
              description: r.description ? String(r.description) : ''
            };
          }).filter(r => r.name);
        }
      } catch (e) {}
    }
    const s = (specStr || '').trim().replace(/^\(|\)$/g, '').trim();
    if (!s) return [];
    if (s.startsWith('[')) {
      try { return JSON.parse(s); } catch (e) {}
    }
    return s.split(',').map(raw => {
      let pt = raw.trim();
      if (!pt) return null;
      let dval = '';
      let hasEq = false;
      if (pt.includes('=')) {
        hasEq = true;
        const sp = pt.split('=');
        pt = sp[0].trim();
        dval = sp.slice(1).join('=').trim();
      }
      let nm = '';
      let t = '';
      if (pt.includes(':')) {
        const cp = pt.split(':');
        nm = cp[0].trim();
        t = cp.slice(1).join(':').trim().toLowerCase();
      } else {
        pt = pt.replace('[]', '');
        const tk = pt.split(/\s+/);
        t = tk.length >= 2 ? tk[0].toLowerCase() : '';
        nm = tk[tk.length - 1];
      }
      if (!t && hasEq) {
        const lowD = dval.toLowerCase();
        if (lowD === 'true' || lowD === 'false') t = 'bool';
        else if (/^-?\d+$/.test(dval)) t = 'int';
        else if (/^-?\d+\.\d+$/.test(dval)) t = 'float';
        else if (dval.startsWith('[') && dval.endsWith(']')) t = 'list';
        else if (dval.startsWith('{') && dval.endsWith('}')) t = 'dict';
        else if (lowD === 'none') t = 'any';
        else t = 'str';
      }
      const cleanDval = dval.replace(/^['"]|['"]$/g, '');
      const vtype = ['float', 'int', 'str', 'bool', 'dict', 'list', 'any'].includes(t) ? t : 'str';
      return { name: nm, var_type: vtype, default_val: cleanDval, test_val: '', description: '' };
    }).filter(Boolean);
  },

  formatLiteralForType(valStr, vtype) {
    const dv = (valStr !== undefined && valStr !== null) ? String(valStr).trim() : '';
    const vt = (vtype || 'str').toLowerCase();
    if (!dv) return '';
    if (dv === 'None' || dv === 'True' || dv === 'False') return dv;
    if (vt === 'int') {
      const n = parseInt(dv, 10);
      return isNaN(n) ? '0' : String(n);
    }
    if (vt === 'float') {
      const n = parseFloat(dv);
      if (isNaN(n)) return '0.0';
      return Number.isInteger(n) && !dv.includes('.') ? `${n}.0` : String(n);
    }
    if (vt === 'bool') {
      return ['true', '1', 'yes', 'on'].includes(dv.toLowerCase()) ? 'True' : 'False';
    }
    if (vt === 'dict') {
      return (dv.startsWith('{') && dv.endsWith('}')) ? dv : '{}';
    }
    if (vt === 'list') {
      return (dv.startsWith('[') && dv.endsWith(']')) ? dv : '[]';
    }
    if (vt === 'str') {
      if ((dv.startsWith("'") && dv.endsWith("'")) || (dv.startsWith('"') && dv.endsWith('"'))) {
        return dv;
      }
      return `'${dv.replace(/'/g, "\\'")}'`;
    }
    if (/^-?\d+(\.\d+)?$/.test(dv) || (dv.startsWith('[') && dv.endsWith(']')) || (dv.startsWith('{') && dv.endsWith('}'))) {
      return dv;
    }
    if ((dv.startsWith("'") && dv.endsWith("'")) || (dv.startsWith('"') && dv.endsWith('"'))) {
      return dv;
    }
    return `'${dv.replace(/'/g, "\\'")}'`;
  },

  rowsToTypedSpecString(rows) {
    return (rows || []).map(r => {
      const nm = (r.name || '').trim().replace(/\s+/g, '_').replace(/[^a-zA-Z0-9_]/g, '');
      if (!nm) return '';
      const vt = (r.var_type || 'any').toLowerCase();
      const lit = this.formatLiteralForType(r.default_val, vt);
      if (!lit) return `${nm}: ${vt}`;
      return `${nm}: ${vt} = ${lit}`;
    }).filter(Boolean).join(', ');
  },

  rowsToSpecString(rows) {
    return this.rowsToTypedSpecString(rows);
  },

  rowsToTestArgsString(rows) {
    const valid = (rows || []).filter(r => (r.name || '').trim());
    if (!valid.length) return '';
    const hasAnyTest = valid.some(r => r.test_val !== undefined && String(r.test_val).trim() !== '');
    if (!hasAnyTest) return '';
    return valid.map(r => {
      const nm = (r.name || '').trim().replace(/\s+/g, '_');
      const vt = (r.var_type || 'any').toLowerCase();
      const raw = (r.test_val !== undefined && String(r.test_val).trim() !== '') ? r.test_val : r.default_val;
      const lit = this.formatLiteralForType(raw, vt) || 'None';
      return `${nm}=${lit}`;
    }).join(', ');
  },

  formatModalCallPreview() {
    const bname = this.paramModalBlockName || (this.blkForm && this.blkForm.name) || 'block_name';
    const valid = (this.paramRows || []).filter(r => (r.name || '').trim());
    if (!valid.length) return `call('${bname}')`;
    const args = valid.map(r => {
      const nm = (r.name || '').trim();
      const vt = (r.var_type || 'any').toLowerCase();
      const lit = this.formatLiteralForType(r.default_val, vt) || nm;
      return `${nm}=${lit}`;
    });
    return `call('${bname}', ${args.join(', ')})`;
  },

  formatDefSignature(b) {
    const nm = (b && b.name) ? b.name : (this.blkForm && this.blkForm.name ? this.blkForm.name : 'block_name');
    const pJson = (b && b.params_json) ? b.params_json : (this.blkForm && this.blkForm.params_json ? this.blkForm.params_json : '');
    const rawSpec = (b && (b.params_spec || b.params) !== undefined)
      ? (b.params_spec || b.params || '')
      : ((this.blkForm && (this.blkForm.params_spec || this.blkForm.params)) || '');
    const rows = this.parseSpecToRows(rawSpec, pJson);
    if (rows.length > 0) {
      return `void ${nm}(${this.rowsToTypedSpecString(rows)})`;
    }
    const clean = String(rawSpec).trim().replace(/^\(|\)$/g, '').trim();
    return `void ${nm}(${clean})`;
  },

  async saveInlineParamsSpec() {
    const clean = String(this.blkForm.params_spec || '').trim().replace(/^\(|\)$/g, '').trim();
    this.paramRows = this.parseSpecToRows(clean, this.blkForm.params_json);
    const typedSpec = this.rowsToTypedSpecString(this.paramRows) || clean;
    this.blkForm.params_spec = typedSpec;
    this.blkForm.params = typedSpec;
    this.blkForm.params_json = JSON.stringify(this.paramRows);
    const blk = (this.state.blocks || []).find(x => x.name === (this.blkForm.name || this.selBlock));
    if (blk) {
      blk.params_spec = typedSpec;
      blk.params = typedSpec;
      blk.params_json = this.blkForm.params_json;
    }
    if (this.selBlock && this.canEdit()) {
      await this.saveBlock(false);
    }
  },

  fleetRpcSnippets() {
    const regDevs = (this.state.devices || []).filter(d => {
      if (!d || !d.name) return false;
      if (typeof this.isHwProto === 'function') return this.isHwProto(d.protocol);
      const p = String(d.protocol || '').toUpperCase();
      return !['DISCORD_WEBHOOK', 'SLACK_WEBHOOK', 'HTTP_POST', 'INBOUND_API_KEY'].includes(p);
    });
    const activeFam = [
      this.blkForm && this.blkForm.family,
      this.selectedStudioFamily,
      this.studioGvlFamilyFilter
    ].map(x => String(x || '').trim().toUpperCase()).find(x => x && x !== 'ALL') || '';
    const allBlocks = this.state.blocks || [];
    const famBlock = activeFam ? allBlocks.find(b => String(b.family || 'GENERAL').toUpperCase() === activeFam) : null;
    const b0 = (famBlock && famBlock.name) ? famBlock.name : ((allBlocks[0] && allBlocks[0].name) ? allBlocks[0].name : 'block_name');
    const uGlobs = (typeof this.userGlobals === 'function') ? this.userGlobals() : (this.state.globals || []);
    const famGlob = activeFam ? uGlobs.find(g => String(g.family || 'GENERAL').toUpperCase() === activeFam) : null;
    const g0Obj = famGlob || uGlobs[0] || null;
    const g0Fam = (g0Obj && g0Obj.family ? g0Obj.family : (activeFam || 'test')).toLowerCase();
    const g0Name = g0Obj ? g0Obj.name : 'pin_state';
    const g0Path = `g.${g0Fam}.${g0Name}`;
    const list = [];
    regDevs.forEach(d => {
      const devTag = d.name;
      list.push({
        key: `peer_call_dev_${devTag}`,
        label: `string res = peer.call("${devTag}", "${b0}", "{}");`,
        badge: `${devTag} • CALL`,
        code: `string res = peer.call("${devTag}", "${b0}", "{}");\n`
      });
      list.push({
        key: `rpc_set_dev_${devTag}`,
        label: `dev.rpc_set_global("${devTag}", "${g0Path}", 1);`,
        badge: `${devTag} • SET GVL`,
        code: `dev.rpc_set_global("${devTag}", "${g0Path}", 1);\n`
      });
      list.push({
        key: `peer_set_float_dev_${devTag}`,
        label: `peer.setFloat("${devTag}", "${g0Path}", 1);`,
        badge: `${devTag} • SET FLOAT`,
        code: `peer.setFloat("${devTag}", "${g0Path}", 1);\n`
      });
      list.push({
        key: `peer_get_float_dev_${devTag}`,
        label: `double remoteVal = peer.getFloat("${devTag}", "${g0Path}");`,
        badge: `${devTag} • GET FLOAT`,
        code: `double remoteVal = peer.getFloat("${devTag}", "${g0Path}");\n`
      });
      list.push({
        key: `rpc_call_dev_${devTag}`,
        label: `string res = dev.rpc_call("${devTag}", "${b0}");`,
        badge: `${devTag} • RPC`,
        code: `string res = dev.rpc_call("${devTag}", "${b0}");\n`
      });
    });
    const defTarget = (regDevs[0] && regDevs[0].name) ? regDevs[0].name : '127.0.0.1:12000';
    list.push(
      {
        key: 'peer_push_default',
        label: `peer.push("${defTarget}", "${g0Path}", ${g0Path});`,
        badge: 'PEER PUSH',
        code: `peer.push("${defTarget}", "${g0Path}", ${g0Path});\n`
      },
      {
        key: 'peer_get_float_default',
        label: `double remoteVal = peer.getFloat("${defTarget}", "${g0Path}");`,
        badge: 'PEER GET',
        code: `double remoteVal = peer.getFloat("${defTarget}", "${g0Path}");\n`
      },
      {
        key: 'rpc_call_default',
        label: `string res = dev.rpc_call("${defTarget}", "${b0}");`,
        badge: 'FLEET RPC',
        code: `string res = dev.rpc_call("${defTarget}", "${b0}");\n`
      },
      {
        key: 'rpc_set_default',
        label: `dev.rpc_set_global("${defTarget}", "${g0Path}", 1);`,
        badge: 'SET GVL',
        code: `dev.rpc_set_global("${defTarget}", "${g0Path}", 1);\n`
      },
      {
        key: 'rpc_get_float_default',
        label: `double remoteVal = dev.rpc_get_float("${defTarget}", "${g0Path}");`,
        badge: 'GET FLOAT',
        code: `double remoteVal = dev.rpc_get_float("${defTarget}", "${g0Path}");\n`
      },
      {
        key: 'rpc_get_str_default',
        label: `string remoteStr = dev.rpc_get_str("${defTarget}", "fault_msg");`,
        badge: 'GET STR',
        code: `string remoteStr = dev.rpc_get_str("${defTarget}", "fault_msg");\n`
      },
      {
        key: 'net_discord_default',
        label: `net.discord(g.discord_webhook, "Alert message");`,
        badge: 'DISCORD',
        code: `net.discord(g.discord_webhook, "Alert message");\n`
      },
      {
        key: 'webhook_send_default',
        label: `webhook.send("discord_alerts", "Power restored & online");`,
        badge: 'STORE+FWD',
        code: `webhook.send("discord_alerts", "Power restored & online");\n`
      }
    );
    return list;
  },

  resilienceSdkSnippets() {
    const hwDevs = (this.state && Array.isArray(this.state.devices))
      ? this.state.devices.filter(d => this.isHwProto ? this.isHwProto(d.protocol) : true)
      : [];
    const apiDevs = (this.state && Array.isArray(this.state.devices))
      ? this.state.devices.filter(d => this.isApiProto && this.isApiProto(d.protocol))
      : [];
    const devId = (hwDevs[0] && hwDevs[0].name) ? hwDevs[0].name : 'device_id';
    const whId = (apiDevs[0] && apiDevs[0].name) ? apiDevs[0].name : 'discord_alerts';
    return [
      {
        key: 'res_hal_ram_mb',
        label: 'double ram = hal.ramMb();',
        badge: 'RAM MB',
        desc: 'Current process RAM usage (VmRSS) in MB',
        code: 'double ram = hal.ramMb();\n'
      },
      {
        key: 'res_hal_ram_limit_mb',
        label: 'double lim = hal.ramLimitMb();',
        badge: 'RAM LIMIT',
        desc: 'Configured Soft RAM Threshold (sys_ram_limit_mb) in MB',
        code: 'double lim = hal.ramLimitMb();\n'
      },
      {
        key: 'res_hal_uptime_ms',
        label: 'double upMs = hal.uptimeMs();',
        badge: 'UPTIME MS',
        desc: 'Monotonic milliseconds since service start (boot-order warmup holdoff)',
        code: 'double upMs = hal.uptimeMs();\n'
      },
      {
        key: 'res_dev_is_online',
        label: `bool online = dev.isOnline("${devId}");`,
        badge: 'LINK UP?',
        desc: 'Non-blocking background link-monitor state for Ethernet or Serial/USB device',
        code: `if (dev.isOnline("${devId}")) {\n    // Device link verified online by background monitor\n}\n`
      },
      {
        key: 'res_dev_stale_ms',
        label: `double stale = dev.staleMs("${devId}");`,
        badge: 'STALE MS',
        desc: 'Milliseconds since the device last responded or was verified online',
        code: `double stale = dev.staleMs("${devId}");\n`
      },
      {
        key: 'res_webhook_send',
        label: `webhook.send("${whId}", "Power restored");`,
        badge: 'WEBHOOK Q',
        desc: 'Store-and-forward outbound webhook (64-msg ring buffer, retries every 10s for 10m)',
        code: `webhook.send("${whId}", "Power restored");\n`
      },
      {
        key: 'res_hal_safe_off',
        label: 'hal.safeOff();',
        badge: 'SAFE OFF',
        desc: 'Immediately drive all physical digital & analog outputs to safe 0',
        code: 'hal.safeOff();\n'
      },
      {
        key: 'res_hal_restart_service',
        label: 'hal.restartService();',
        badge: 'RESTART',
        desc: 'Force outputs safe-off, checkpoint SQLite WAL, and perform clean service restart',
        code: 'if (hal.ramMb() > hal.ramLimitMb()) {\n    hal.safeOff();\n    hal.restartService();\n}\n'
      }
    ];
  },

  sqliteBridgeSnippets() {
    const dbDevs = (this.state.devices || []).filter(d => this.isDbProto && this.isDbProto(d.protocol));
    const dfs = (this.state && Array.isArray(this.state.dataframes)) ? this.state.dataframes : [];
    const dfName = (dfs.length && dfs[0].name) ? dfs[0].name : 'heater_df';
    const list = [];
    const targets = dbDevs.length > 0 ? dbDevs : [{ name: 'lilac_db', protocol: 'MARIADB_MYSQL', default_table: 'telemetry_log' }];
    targets.forEach(d => {
      const tbl = d.default_table || this.selDbTable || 'telemetry_log';
      const isMaria = (d.protocol || '').toUpperCase() === 'MARIADB_MYSQL';
      list.push({
        key: `db_push_${d.name}`,
        label: `db.push("${d.name}", "${tbl}", \`{"temp_f": g.thermostat.temperature_f}\`);`,
        badge: isMaria ? 'MARIADB ASYNC' : 'DB PUSH',
        code: `db.push("${d.name}", "${tbl}", \`{"temp_f": g.thermostat.temperature_f, "humidity": g.thermostat.humidity}\`);`
      });
      list.push({
        key: `db_flush_df_${d.name}`,
        label: `db.flushDataFrame("${d.name}", "${tbl}", "${dfName}");`,
        badge: 'FLUSH DF',
        code: `db.flushDataFrame("${d.name}", "${tbl}", "${dfName}");`
      });
      list.push({
        key: `db_query_${d.name}`,
        label: `auto rows = db.query("${d.name}", "SELECT * FROM ${tbl} LIMIT 10;");`,
        badge: 'SYNC SELECT',
        code: `auto rows = db.query("${d.name}", "SELECT * FROM ${tbl} ORDER BY id DESC LIMIT 10;");`
      });
      list.push({
        key: `db_exec_${d.name}`,
        label: `db.exec("${d.name}", "UPDATE ${tbl} SET status='OK' WHERE id=1;");`,
        badge: 'SYNC EXEC',
        code: `db.exec("${d.name}", "UPDATE ${tbl} SET status='OK' WHERE id=1;");`
      });
    });
    return list;
  },

  insertOrCopySnippet(snippet, addNewline = true) {
    if (!snippet) return;
    if (typeof this.insertSnippet === 'function') {
      this.insertSnippet(snippet, addNewline);
    }
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(snippet);
      }
    } catch (e) {}
    if (typeof this.showToast === 'function') {
      this.showToast(`✓ Inserted: ${snippet.slice(0, 48)}${snippet.length > 48 ? '...' : ''}`, 'cyan');
    }
  },

  studioConfiguredBundles() {
    const out = [];
    const seen = new Set();
    const isCpp = typeof this.isCppBlock === 'function' && this.isCppBlock();
    const propCall = (prop) => isCpp ? `${prop}()` : prop;
    const curBlk = String((this.blkForm && this.blkForm.name) || this.selBlock || '').trim().toLowerCase();
    const sanitize = (raw) => {
      let s = String(raw || '').replace(/[^a-zA-Z0-9_]/g, '');
      if (/^[0-9]/.test(s)) s = 'B' + s;
      return s;
    };
    const buildOwnerMeta = (rawOwner) => {
      const owner = String(rawOwner || '').trim();
      if (!owner) {
        return {
          ownerBlock: '',
          ownedByCurrent: false,
          canWriteInCurrent: true,
          ownerBadge: 'ANY RW',
          ownerBadgeCls: 'bg-gh-inset border-gh-border text-gh-muted'
        };
      }
      const isMine = Boolean(curBlk && owner.toLowerCase() === curBlk);
      return {
        ownerBlock: owner,
        ownedByCurrent: isMine,
        canWriteInCurrent: isMine,
        ownerBadge: isMine ? `OWNED • ${owner}` : `RO • ${owner}`,
        ownerBadgeCls: isMine
          ? 'bg-emerald-500/20 border-emerald-500/50 text-gh-green shadow-[0_0_8px_rgba(63,185,80,0.25)]'
          : 'bg-amber-500/15 border-amber-500/40 text-gh-amber'
      };
    };

    const axes = (this.state && Array.isArray(this.state.axis_config) && this.state.axis_config.length > 0)
      ? this.state.axis_config
      : (Array.isArray(this.pbAxes) ? this.pbAxes : []);
    axes.forEach(ax => {
      const nm = sanitize(ax && ax.name);
      if (!nm || seen.has(nm.toLowerCase())) return;
      seen.add(nm.toLowerCase());
      const defV = Number((ax && ax.default_vel) || 2.0).toFixed(1);
      const dm = String((ax && ax.drive_mode) || 'CIA402');
      const own = buildOwnerMeta(ax && ax.owner_block);
      const writeMethods = [
        { label: 'moveTo()', code: `g.bundles.${nm}.moveTo(12.0, ${defV});`, stmt: true, rw: 'write' },
        { label: 'jog()', code: `g.bundles.${nm}.jog(${defV});`, stmt: true, rw: 'write' },
        { label: 'home()', code: `g.bundles.${nm}.home();`, stmt: true, rw: 'write' },
        { label: 'stop()', code: `g.bundles.${nm}.stop();`, stmt: true, rw: 'write' },
        { label: 'resetFault()', code: `g.bundles.${nm}.resetFault();`, stmt: true, rw: 'write' }
      ];
      const readMethods = [
        { label: 'inPosition', code: `g.bundles.${nm}.${propCall('inPosition')}`, stmt: false, rw: 'read' },
        { label: 'actualPos', code: `g.bundles.${nm}.${propCall('actualPos')}`, stmt: false, rw: 'read' },
        { label: 'fault', code: `g.bundles.${nm}.${propCall('fault')}`, stmt: false, rw: 'read' }
      ];
      out.push({
        key: `ax_${nm}`,
        name: nm,
        kind: 'AXIS',
        subMode: dm,
        ...own,
        tone: 'text-gh-green border-emerald-500/40 bg-emerald-500/10',
        methods: own.canWriteInCurrent ? [...writeMethods, ...readMethods] : readMethods
      });
    });

    const bundles = (this.state && Array.isArray(this.state.equipment_bundles) && this.state.equipment_bundles.length > 0)
      ? this.state.equipment_bundles
      : (Array.isArray(this.pbEquipmentBundles) ? this.pbEquipmentBundles : []);
    bundles.forEach(eb => {
      const nm = sanitize(eb && eb.bundle_name);
      if (!nm || seen.has(nm.toLowerCase())) return;
      seen.add(nm.toLowerCase());
      const k = String((eb && eb.bundle_kind) || 'CYLINDER').toUpperCase();
      const sub = String((eb && eb.sub_mode) || '');
      const own = buildOwnerMeta(eb && eb.owner_block);
      let pObj = (eb && eb.params && typeof eb.params === 'object') ? eb.params : null;
      if (!pObj && eb && typeof eb.params_json === 'string' && eb.params_json.trim().startsWith('{')) {
        try { pObj = JSON.parse(eb.params_json); } catch (_) {}
      }
      pObj = pObj || {};

      if (k === 'PRIMEMOVER') {
        const writeMethods = [
          { label: 'start()', code: `g.bundles.${nm}.start();`, stmt: true, rw: 'write' },
          { label: 'setRpm()', code: `g.bundles.${nm}.setRpm(3400.0);`, stmt: true, rw: 'write' },
          { label: 'stop()', code: `g.bundles.${nm}.stop();`, stmt: true, rw: 'write' },
          { label: 'resetFault()', code: `g.bundles.${nm}.resetFault();`, stmt: true, rw: 'write' }
        ];
        const readMethods = [
          { label: 'atSpeed', code: `g.bundles.${nm}.${propCall('atSpeed')}`, stmt: false, rw: 'read' },
          { label: 'actualRpm', code: `g.bundles.${nm}.${propCall('actualRpm')}`, stmt: false, rw: 'read' },
          { label: 'fault', code: `g.bundles.${nm}.${propCall('fault')}`, stmt: false, rw: 'read' }
        ];
        out.push({
          key: `eb_${nm}`,
          name: nm,
          kind: 'MOVER',
          subMode: sub || 'IC_ENGINE',
          ...own,
          tone: 'text-gh-amber border-amber-500/40 bg-amber-500/10',
          methods: own.canWriteInCurrent ? [...writeMethods, ...readMethods] : readMethods
        });
      } else if (k === 'LOOP') {
        const writeMethods = [
          { label: 'enable(sp)', code: `g.bundles.${nm}.enable(185.0);`, stmt: true, rw: 'write' },
          { label: 'setTarget()', code: `g.bundles.${nm}.setTarget(185.0);`, stmt: true, rw: 'write' },
          { label: 'disable()', code: `g.bundles.${nm}.disable();`, stmt: true, rw: 'write' },
          { label: 'resetFault()', code: `g.bundles.${nm}.resetFault();`, stmt: true, rw: 'write' }
        ];
        const readMethods = [
          { label: 'inBand', code: `g.bundles.${nm}.${propCall('inBand')}`, stmt: false, rw: 'read' },
          { label: 'actual', code: `g.bundles.${nm}.${propCall('actual')}`, stmt: false, rw: 'read' },
          { label: 'fault', code: `g.bundles.${nm}.${propCall('fault')}`, stmt: false, rw: 'read' }
        ];
        out.push({
          key: `eb_${nm}`,
          name: nm,
          kind: 'LOOP',
          subMode: sub || 'SSR_PWM_DO',
          ...own,
          tone: 'text-gh-purple border-purple-500/40 bg-purple-500/10',
          methods: own.canWriteInCurrent ? [...writeMethods, ...readMethods] : readMethods
        });
      } else {
        const aliasPair = String(pObj.alias_pair || 'NONE').toUpperCase();
        const writeMethods = [];
        const readMethods = [];
        if (aliasPair === 'OPEN_CLOSE') {
          writeMethods.push({ label: 'open()', code: `g.bundles.${nm}.open();`, stmt: true, rw: 'write' });
          writeMethods.push({ label: 'close()', code: `g.bundles.${nm}.close();`, stmt: true, rw: 'write' });
          readMethods.push({ label: 'isOpen', code: `g.bundles.${nm}.${propCall('isOpen')}`, stmt: false, rw: 'read' });
          readMethods.push({ label: 'isClosed', code: `g.bundles.${nm}.${propCall('isClosed')}`, stmt: false, rw: 'read' });
        } else if (aliasPair === 'LOCK_UNLOCK') {
          writeMethods.push({ label: 'lock()', code: `g.bundles.${nm}.lock();`, stmt: true, rw: 'write' });
          writeMethods.push({ label: 'unlock()', code: `g.bundles.${nm}.unlock();`, stmt: true, rw: 'write' });
          readMethods.push({ label: 'isLocked', code: `g.bundles.${nm}.${propCall('isLocked')}`, stmt: false, rw: 'read' });
          readMethods.push({ label: 'isUnlocked', code: `g.bundles.${nm}.${propCall('isUnlocked')}`, stmt: false, rw: 'read' });
        } else if (aliasPair === 'CLAMP_UNCLAMP') {
          writeMethods.push({ label: 'clamp()', code: `g.bundles.${nm}.clamp();`, stmt: true, rw: 'write' });
          writeMethods.push({ label: 'unclamp()', code: `g.bundles.${nm}.unclamp();`, stmt: true, rw: 'write' });
          readMethods.push({ label: 'isClamped', code: `g.bundles.${nm}.${propCall('isClamped')}`, stmt: false, rw: 'read' });
          readMethods.push({ label: 'isUnclamped', code: `g.bundles.${nm}.${propCall('isUnclamped')}`, stmt: false, rw: 'read' });
        }
        writeMethods.push({ label: 'extend()', code: `g.bundles.${nm}.extend();`, stmt: true, rw: 'write' });
        writeMethods.push({ label: 'retract()', code: `g.bundles.${nm}.retract();`, stmt: true, rw: 'write' });
        writeMethods.push({ label: 'resetFault()', code: `g.bundles.${nm}.resetFault();`, stmt: true, rw: 'write' });
        readMethods.push({ label: 'isExtended', code: `g.bundles.${nm}.${propCall('isExtended')}`, stmt: false, rw: 'read' });
        readMethods.push({ label: 'isRetracted', code: `g.bundles.${nm}.${propCall('isRetracted')}`, stmt: false, rw: 'read' });
        readMethods.push({ label: 'fault', code: `g.bundles.${nm}.${propCall('fault')}`, stmt: false, rw: 'read' });
        out.push({
          key: `eb_${nm}`,
          name: nm,
          kind: 'CYL',
          subMode: sub || 'SINGLE_SOLENOID',
          aliasPair,
          ...own,
          tone: 'text-teal-300 border-teal-500/40 bg-teal-500/10',
          methods: own.canWriteInCurrent ? [...writeMethods, ...readMethods] : readMethods
        });
      }
    });
    // Sort bundles owned by the open block to the top!
    out.sort((a, b) => Number(b.ownedByCurrent) - Number(a.ownedByCurrent));
    return out;
  },

  customHalFfiPrimitives() {
    const all = (this.state && Array.isArray(this.state.hal_primitives)) ? this.state.hal_primitives : [];
    return all.filter(h => {
      const n = String((h && h.name) || '').toLowerCase();
      return n !== 'karbon_300' && n !== 'dell_edge_gateway_3001' && n !== 'dell_latitude_7212' && n !== 'panasonic_toughpad_fzg1' && n !== 'beckhoff_cx2030';
    });
  },

  studioEquipmentCallGroups() {
    if (typeof this.equipmentHalCallGroups === 'function') {
      return this.equipmentHalCallGroups();
    }
    return [];
  },

  blockParamCount(b) {
    const spec = (b && (b.params_spec || b.params) !== undefined) ? (b.params_spec || b.params) : (this.blkForm ? (this.blkForm.params_spec || this.blkForm.params) : '');
    const pJson = (b && b.params_json) ? b.params_json : (this.blkForm ? this.blkForm.params_json : '');
    return this.parseSpecToRows(spec, pJson).length;
  },

  openBlockParamsModal(b = null) {
    if (b && b.name) {
      this.selectBlock(b);
    }
    const targetName = (b && b.name) || this.blkForm.name || this.selBlock || '';
    const blkObj = (this.state.blocks || []).find(x => x.name === targetName) || b || this.blkForm || {};
    this.paramModalBlockName = targetName;
    const rawSpec = (blkObj.params_spec || blkObj.params || this.blkForm.params_spec || this.blkForm.params || '');
    const cleanSpec = String(rawSpec).trim().replace(/^\(|\)$/g, '').trim();
    const rawJson = blkObj.params_json || this.blkForm.params_json || '';
    this.paramRows = this.parseSpecToRows(cleanSpec, rawJson);
    this.paramModalSpecStr = this.rowsToTypedSpecString(this.paramRows);
    this.blockTestArgs = (this.blockTestArgsMap && this.blockTestArgsMap[targetName]) || this.blockTestArgs || '';
    this.paramModalOpen = true;
  },

  syncModalSpecToRows() {
    const clean = String(this.paramModalSpecStr || '').trim().replace(/^\(|\)$/g, '').trim();
    this.paramRows = this.parseSpecToRows(clean);
  },

  syncRowsToModalSpec() {
    this.paramRows = [...this.paramRows];
    this.paramModalSpecStr = this.rowsToTypedSpecString(this.paramRows);
  },

  sanitizeParamRowName(pr) {
    if (!pr) return;
    pr.name = String(pr.name || '').replace(/\s+/g, '_').replace(/[^a-zA-Z0-9_]/g, '');
    if (/^[0-9]/.test(pr.name)) pr.name = '_' + pr.name;
  },

  onParamRowTypeChange(pr) {
    if (!pr) return;
    const vt = (pr.var_type || 'float').toLowerCase();
    if (pr.default_val === '' || pr.default_val === 'None') {
      if (vt === 'float') pr.default_val = '0.0';
      else if (vt === 'int') pr.default_val = '0';
      else if (vt === 'bool') pr.default_val = 'False';
      else if (vt === 'dict') pr.default_val = '{}';
      else if (vt === 'list') pr.default_val = '[]';
      else if (vt === 'str') pr.default_val = '';
    }
  },

  moveBlockParamRow(idx, dir) {
    const targetIdx = idx + dir;
    if (targetIdx < 0 || targetIdx >= this.paramRows.length) return;
    const copy = [...this.paramRows];
    const tmp = copy[idx];
    copy[idx] = copy[targetIdx];
    copy[targetIdx] = tmp;
    this.paramRows = copy;
    this.syncRowsToModalSpec();
  },

  addBlockParamRow() {
    const idx = (this.paramRows || []).length + 1;
    this.paramRows.push({
      name: `param_${idx}`,
      var_type: 'float',
      default_val: '0.0',
      test_val: '',
      description: ''
    });
    this.syncRowsToModalSpec();
  },

  removeBlockParamRow(idx) {
    this.paramRows.splice(idx, 1);
    this.syncRowsToModalSpec();
  },

  async saveBlockParamsModal() {
    const targetName = this.paramModalBlockName || this.blkForm.name || this.selBlock;
    const cleanRows = (this.paramRows || []).filter(r => (r.name || '').trim());
    cleanRows.forEach(r => this.sanitizeParamRowName(r));
    this.paramRows = cleanRows;
    const spec = this.rowsToTypedSpecString(cleanRows);
    const pjson = JSON.stringify(cleanRows);
    this.paramModalSpecStr = spec;
    this.blkForm.params_spec = spec;
    this.blkForm.params = spec;
    this.blkForm.params_json = pjson;
    const autoTestArgs = this.rowsToTestArgsString(cleanRows);
    if (autoTestArgs) {
      this.blockTestArgs = autoTestArgs;
    }
    if (targetName && this.blockTestArgsMap) {
      this.blockTestArgsMap[targetName] = this.blockTestArgs || '';
    }
    this.paramModalOpen = false;
    if (targetName) {
      const blk = (this.state.blocks || []).find(x => x.name === targetName);
      if (blk) {
        blk.params_spec = spec;
        blk.params = spec;
        blk.params_json = pjson;
      }
      const payload = {
        block_id: (blk && blk.block_id) || this.blkForm.block_id || window.g_active_block_id || '',
        name: targetName,
        prev_name: (blk && blk.name) || this.blkForm.original_name || window.g_active_block_orig_name || targetName,
        original_name: (blk && blk.name) || this.blkForm.original_name || window.g_active_block_orig_name || targetName,
        block_type: this.normalizeBlockType((blk && blk.block_type) || this.blkForm.block_type || 'DLANG'),
        family: (blk && blk.family) || this.blkForm.family || 'GENERAL',
        parent_block: (blk && blk.parent_block) || this.blkForm.parent_block || '',
        params: spec,
        params_spec: spec,
        params_json: pjson,
        task_name: (blk && blk.task_name) || this.blkForm.task_name || 'NONE',
        task_order: (blk && blk.task_order) || this.blkForm.task_order || 10,
        allow_remote_rpc: Boolean((blk && blk.allow_remote_rpc !== undefined) ? blk.allow_remote_rpc : this.blkForm.allow_remote_rpc),
        bob_exposure: String((blk && blk.bob_exposure) || this.blkForm.bob_exposure || 'EXCLUDED').toUpperCase(),
        bob_min_tier: Number((blk && blk.bob_min_tier !== undefined) ? blk.bob_min_tier : (this.blkForm.bob_min_tier || 1)),
        bob_require_confirm: Boolean((blk && blk.bob_require_confirm !== undefined) ? blk.bob_require_confirm : this.blkForm.bob_require_confirm),
        bob_spoken_alias: String((blk && blk.bob_spoken_alias !== undefined) ? blk.bob_spoken_alias : (this.blkForm.bob_spoken_alias || '')),
        description: (blk && blk.description) || this.blkForm.description || '',
        code: (this.selBlock === targetName && blockCM && blockCM.getValue()) ? blockCM.getValue() : ((blk && blk.code) || ''),
        commit_rev: false
      };
      await this.apiPost('/api/block/save', payload);
      const blkAfter = (this.state.blocks || []).find(x => x.name === targetName);
      if (blkAfter) {
        blkAfter.params_spec = spec;
        blkAfter.params = spec;
        blkAfter.params_json = pjson;
      }
      if (typeof this.showToast === 'function') {
        this.showToast(`✓ Saved signature: void ${targetName}(${spec})`, 'cyan');
      }
    }
  },

    blockTypeIcon(btype) {
      const t = this.normalizeBlockType(btype || 'DLANG');
      const icons = {
        DLANG: `<span class="inline-flex items-center justify-center px-1.5 py-0.5 rounded bg-red-500/20 text-[#ff7b72] border border-red-500/40 font-extrabold text-[11px] tracking-tight leading-none shadow-[0_0_6px_rgba(255,123,114,0.25)]" title="Dlang Native Multi-Thread (.d)">D</span>`,
        DLANG_HEADER: `<span class="inline-flex items-center justify-center px-1.5 py-0.5 rounded bg-purple-500/20 text-[#d2a8ff] border border-purple-500/40 font-extrabold text-[10.5px] tracking-tighter leading-none" title="Dlang Shared Header (.di/.d)">.DI</span>`,
        CPP: `<span class="inline-flex items-center justify-center px-1.5 py-0.5 rounded bg-blue-500/20 text-[#58a6ff] border border-blue-500/40 font-extrabold text-[11px] tracking-tighter leading-none" title="C++ Native (.cpp)">C++</span>`,
        CPP_HEADER: `<span class="inline-flex items-center justify-center px-1.5 py-0.5 rounded bg-purple-500/20 text-[#d2a8ff] border border-purple-500/40 font-extrabold text-[10.5px] tracking-tighter leading-none" title="C++ Header (.hpp)">.HPP</span>`,
        HTML: `<svg class="w-5 h-5 inline-block shrink-0 drop-shadow-sm" viewBox="0 0 24 24" fill="none" title="HTML (.html)"><path d="M4 2l1.4 16.2L12 20l6.6-1.8L20 2H4z" fill="#e34f26"/><path d="M12 3.6v14.7l5.3-1.5L18.5 3.6H12z" fill="#ef652a"/><path d="M12 9.5H8.8l-.2-2h3.4V5.6H6.6l.6 5.8h4.8v2.3l-2.2-.6-.1-1.5H7.8l.3 3 3.9 1.1v-6.2zm0 0h3.1l-.3 2.9-2.8.8v2l4.6-1.3.6-6.3H12v1.9zm0-3.9v1.9h5.2l.2-1.9H12z" fill="#fff"/></svg>`,
        CSS: `<svg class="w-5 h-5 inline-block shrink-0 drop-shadow-sm" viewBox="0 0 24 24" fill="none" title="CSS (.css)"><path d="M4 2l1.4 16.2L12 20l6.6-1.8L20 2H4z" fill="#264de4"/><path d="M12 3.6v14.7l5.3-1.5L18.5 3.6H12z" fill="#2965f1"/><path d="M6.8 5.6h10.4l-.2 2H12v2h4.8l-.5 5.6-4.3 1.2-4.3-1.2-.3-3h2l.1 1.5 2.5.7 2.5-.7.2-2.2H7.2l-.4-5.9z" fill="#fff"/></svg>`,
        JS: `<span class="inline-flex items-center justify-center px-1.5 py-0.5 rounded bg-[#f7df1e]/20 text-[#f7df1e] border border-[#f7df1e]/40 font-extrabold text-[10px] leading-none" title="Client Browser JavaScript Asset (.js)">UI.JS</span>`,
        JSON: `<span class="inline-flex items-center justify-center px-1.5 py-0.5 rounded bg-amber-500/20 text-[#d29922] border border-amber-500/40 font-extrabold text-[11px] leading-none" title="JSON (.json)">{ }</span>`,
        SHELL: `<span class="inline-flex items-center justify-center px-1.5 py-0.5 rounded bg-emerald-500/20 text-[#3fb950] border border-emerald-500/40 font-extrabold text-[11px] leading-none" title="Shell (.sh)">&gt;_</span>`,
        SQL: `<svg class="w-5 h-5 inline-block shrink-0 text-[#79c0ff]" viewBox="0 0 24 24" fill="currentColor" title="SQL (.sql)"><ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 8v4c0 1.66 3.58 3 8 3s8-1.34 8-3V8c-1.76 1.5-4.7 2.2-8 2.2S5.76 9.5 4 8zm0 6v4c0 1.66 3.58 3 8 3s8-1.34 8-3v-4c-1.76 1.5-4.7 2.2-8 2.2S5.76 15.5 4 14z"/></svg>`
      };
      return icons[t] || `<span class="text-[11px] font-bold">${t}</span>`;
    },

    onDragStartBlock(ev, b) {
      if (!this.canEdit()) return;
      this.dragBlockName = b.name;
      this.dropTarget = '';
      this.dropZone = '';
      ev.dataTransfer.effectAllowed = 'move';
      try { ev.dataTransfer.setData('text/plain', b.name); } catch (e) {}
    },

    onDragOverSubBlock(ev, subBlk, parentBlk) {
      if (!this.dragBlockName) return;
      const srcBlk = this.state.blocks.find(x => x.name === this.dragBlockName);
      if (!srcBlk) return;
      if (!srcBlk.parent_block) {
        this.onDragOverBlock(ev, parentBlk);
      } else {
        this.onDragOverBlock(ev, subBlk);
      }
    },

    onDragOverBlock(ev, targetBlk) {
      if (!this.dragBlockName || this.dragBlockName === targetBlk.name) return;
      const srcBlk = this.state.blocks.find(x => x.name === this.dragBlockName);
      if (!srcBlk) return;
      const sameFam = (srcBlk.family || 'GENERAL').toUpperCase() === (targetBlk.family || 'GENERAL').toUpperCase();
      const sameParent = (srcBlk.parent_block || '') === (targetBlk.parent_block || '');
      if (!sameFam || !sameParent) return;

      const sortFn = (a, b) => ((Number(a.task_order) || 10) - (Number(b.task_order) || 10)) || a.name.localeCompare(b.name);
      const peers = this.state.blocks
        .filter(x => (x.family || 'GENERAL').toUpperCase() === (targetBlk.family || 'GENERAL').toUpperCase() && (x.parent_block || '') === (targetBlk.parent_block || ''))
        .sort(sortFn);

      const fromIdx = peers.findIndex(x => x.name === this.dragBlockName);
      const toIdx = peers.findIndex(x => x.name === targetBlk.name);
      if (fromIdx < 0 || toIdx < 0) return;

      this.dropTarget = targetBlk.name;
      if (toIdx === fromIdx + 1) {
        this.dropZone = 'after';
      } else if (toIdx === fromIdx - 1) {
        this.dropZone = 'before';
      } else {
        const rect = ev.currentTarget.getBoundingClientRect();
        const relY = (ev.clientY - rect.top) / Math.max(1, rect.height);
        this.dropZone = relY < 0.5 ? 'before' : 'after';
      }
    },

    async commitActiveDrop() {
      const srcName = this.dragBlockName;
      const targetName = this.dropTarget;
      const zone = this.dropZone || 'after';
      this.dragBlockName = '';
      this.dropTarget = '';
      this.dropZone = '';
      if (!srcName || !targetName || srcName === targetName) return;

      const srcBlk = this.state.blocks.find(x => x.name === srcName);
      const targetBlk = this.state.blocks.find(x => x.name === targetName);
      if (!srcBlk || !targetBlk) return;

      const fam = (targetBlk.family || 'GENERAL').toUpperCase();
      const parent = targetBlk.parent_block || '';
      if ((srcBlk.family || 'GENERAL').toUpperCase() !== fam || (srcBlk.parent_block || '') !== parent) return;

      const sortFn = (a, b) => ((Number(a.task_order) || 10) - (Number(b.task_order) || 10)) || a.name.localeCompare(b.name);
      const peers = this.state.blocks
        .filter(x => (x.family || 'GENERAL').toUpperCase() === fam && (x.parent_block || '') === parent && x.name !== srcName)
        .sort(sortFn);

      const tIdx = peers.findIndex(x => x.name === targetBlk.name);
      const insIdx = (zone === 'before') ? Math.max(0, tIdx) : (tIdx + 1);
      peers.splice(insIdx, 0, srcBlk);

      const orders = peers.map((blk, i) => {
        blk.task_order = (i + 1) * 10;
        if (this.selBlock === blk.name) this.blkForm.task_order = blk.task_order;
        return { name: blk.name, task_order: blk.task_order };
      });
      this.state.blocks = [...this.state.blocks];
      await this.apiPost('/api/block/reorder', { orders });
    },

    onDragEndBlock() {
      if (this.dragBlockName && this.dropTarget) {
        this.commitActiveDrop();
      } else {
        this.dragBlockName = '';
        this.dropTarget = '';
        this.dropZone = '';
      }
    },

    async updateSingleBlockOrder() {
      if (!this.selBlock) return;
      const ord = parseInt(this.blkForm.task_order) || 10;
      const b = this.state.blocks.find(x => x.name === this.selBlock);
      if (b) b.task_order = ord;
      await this.apiPost('/api/block/reorder', { orders: [{ name: this.selBlock, task_order: ord }] });
    },

    togglePrimSub(name) {
      this.primCollapsed[name] = !this.primCollapsed[name];
    },

    callableBlockTree() {
      const all = this.state.blocks || [];
      const byName = {}, parents = [];
      const sortFn = (a, b) => ((Number(a.task_order) || 10) - (Number(b.task_order) || 10)) || a.name.localeCompare(b.name);
      all.forEach(b => { byName[b.name] = { ...b, children: [] }; });
      all.forEach(b => {
        const p = (b.parent_block || '').trim().toLowerCase();
        if (p && byName[p] && p !== b.name) byName[p].children.push(byName[b.name]);
        else parents.push(byName[b.name]);
      });
      parents.sort(sortFn);
      parents.forEach(p => p.children.sort(sortFn));
      return parents;
    },

    formatDeviceSnippet(d) {
      const proto = (d.protocol || '').toUpperCase();
      const subProto = (d.sub_protocol || '').toUpperCase();
      const comm = (d.comm_method || '').toUpperCase();
      const name = (d.name || '').toLowerCase();
      if (['LOCAL_SQLITE', 'MARIADB_MYSQL', 'POSTGRESQL', 'VALKEY_REDIS'].includes(proto)) {
        const gname = (this.state.globals && this.state.globals[0]) ? this.state.globals[0].name : 'sample_counter';
        return `dev.db_push("${d.name}", "sensor_telemetry", {"metric": "${gname}", "value": g.${gname}})`;
      }
      if (proto === 'MECH_PEER' || subProto === 'MECH_PEER') {
        return `string resp = peer.call("${d.name}", "thermostat_ctrl", "{}");`;
      }
      if (proto.includes('HTTP')) {
        if (proto.includes('POST') || name.includes('discord')) {
          if (name.includes('discord')) {
            return `res = dev.post("${d.name}", "", json_body={"content": str(msg)[:1900]})`;
          }
          return `res = dev.post("${d.name}", "", json_body={})`;
        }
        return `data = dev.get("${d.name}", "", params={})`;
      }
      if (['USB', 'RS-232', 'RS-422', 'RS-485'].includes(comm) || proto.includes('SERIAL')) {
        return `serial.send("${d.name}", "STATUS\\n"); string rx = serial.readLine("${d.name}");`;
      }
      return `string resp = dev.rpc_call("${d.name}", "thermostat_ctrl", "{}");`;
    },

    availableFamilies() {
      const s = new Set(['GENERAL']);
      (this.state.families || []).forEach(f => { if (f && f.name) s.add(String(f.name).trim().toUpperCase()); });
      (this.state.blocks || []).forEach(b => { if (b && b.family) s.add(String(b.family).trim().toUpperCase()); });
      (this.state.globals || []).forEach(g => { if (g && g.family) s.add(String(g.family).trim().toUpperCase()); });
      (this.state.devices || []).forEach(d => { if (d && d.group_name) s.add(String(d.group_name).trim().toUpperCase()); });
      [
        this.selectedStudioFamily,
        this.selectedFamily,
        this.selectedGvlFamily,
        this.studioGvlFamilyFilter,
        this.blkForm && this.blkForm.family
      ].forEach(fam => {
        const clean = String(fam || '').trim().toUpperCase();
        if (clean && clean !== 'ALL') s.add(clean);
      });
      return Array.from(s).filter(Boolean).sort();
    },

    managedFamiliesList() {
      const fams = this.availableFamilies();
      const famMap = {};
      (this.state.families || []).forEach(f => {
        if (f && f.name) famMap[String(f.name).trim().toUpperCase()] = f.description || '';
      });
      const allBlocks = this.state.blocks || [];
      const allGlobals = this.userGlobals ? this.userGlobals() : (this.state.globals || []);
      const allDevs = (this.state.devices || []).filter(d => !this.isDbProto || (!this.isDbProto(d.protocol) && !this.isApiProto(d.protocol)));
      return fams.map(name => {
        const blockCount = allBlocks.filter(b => String(b.family || 'GENERAL').trim().toUpperCase() === name).length;
        const globalCount = allGlobals.filter(g => String(g.family || 'GENERAL').trim().toUpperCase() === name).length;
        const deviceCount = allDevs.filter(d => String(d.group_name || 'GENERAL').trim().toUpperCase() === name).length;
        return {
          name,
          description: famMap[name] || (name === 'GENERAL' ? 'Default system family' : ''),
          blockCount,
          globalCount,
          deviceCount
        };
      });
    },

    selectStudioFamilyRail(famName) {
      const clean = String(famName || 'ALL').trim().toUpperCase() || 'ALL';
      this.selectedStudioFamily = clean;
      this.selectedFamily = clean;
      if (clean !== 'ALL') {
        this.studioGvlFamilyFilter = clean;
        if (!this.selBlock && this.blkForm && (!this.blkForm.name || !this.blkForm.original_name)) {
          this.blkForm.family = clean;
        }
      }
    },

    availableParentBlocks() {
      const cur = (this.blkForm.name || '').toLowerCase(), fam = (this.blkForm.family || 'GENERAL').toUpperCase();
      return (this.state.blocks || []).filter(b => b.name.toLowerCase() !== cur && !b.parent_block && (b.family || 'GENERAL').toUpperCase() === fam);
    },

    toggleSubBlocks(p) { this.subCollapsed[p] = !this.subCollapsed[p]; },

    async promptNewFamily() {
      const n = prompt("Enter new Family name:");
      if (!n || !n.trim()) return;
      const clean = n.trim().toUpperCase().replace(/\s+/g, '_');
      const res = await this.apiPost('/api/family/save', { name: clean, description: '' });
      if (res.ok) {
        this.selectedStudioFamily = clean;
        this.selectedFamily = clean;
        this.studioGvlFamilyFilter = clean;
        if (this.blkForm) this.blkForm.family = clean;
        if (typeof this.showToast === 'function') this.showToast(`✓ Created family '${clean}'`, 'amber');
      } else if (res.error) this.showToast(res.error, 'error');
    },

    startInlineRenameFamily(f) {
      if (!f || !f.name || f.name === 'GENERAL') return;
      this.editingFamilyOrig = f.name;
      this.editingFamilyName = f.name;
      this.editingFamilyDesc = (f.description && f.description !== 'Default system family') ? f.description : '';
      this.familyForm = {
        name: f.name,
        original_name: f.name,
        description: this.editingFamilyDesc
      };
    },

    cancelInlineRenameFamily() {
      this.editingFamilyOrig = '';
      this.editingFamilyName = '';
      this.editingFamilyDesc = '';
      this.familyForm = { name: '', original_name: '', description: '' };
    },

    applyFamilyCascadeInMemory(oldFam, newFam, desc = '') {
      const cleanOld = String(oldFam || '').trim().toUpperCase();
      const cleanNew = String(newFam || 'GENERAL').trim().toUpperCase() || 'GENERAL';
      if (this.state && Array.isArray(this.state.blocks)) {
        this.state.blocks.forEach(b => {
          if (String(b.family || '').trim().toUpperCase() === cleanOld) b.family = cleanNew;
        });
      }
      if (this.state && Array.isArray(this.state.globals)) {
        this.state.globals.forEach(g => {
          if (String(g.family || '').trim().toUpperCase() === cleanOld) g.family = cleanNew;
        });
      }
      if (this.state && Array.isArray(this.state.devices)) {
        this.state.devices.forEach(d => {
          if (String(d.group_name || '').trim().toUpperCase() === cleanOld) d.group_name = cleanNew;
        });
      }
      if (this.state && Array.isArray(this.state.families)) {
        this.state.families = this.state.families.filter(f => String(f.name || '').trim().toUpperCase() !== cleanOld);
        if (cleanNew !== 'GENERAL' && !this.state.families.some(f => String(f.name || '').trim().toUpperCase() === cleanNew)) {
          this.state.families.push({ name: cleanNew, description: desc || '' });
        }
      }
      if (this.blkForm && String(this.blkForm.family || '').trim().toUpperCase() === cleanOld) {
        this.blkForm.family = cleanNew;
      }
      if (this.devForm && String(this.devForm.group_name || '').trim().toUpperCase() === cleanOld) {
        this.devForm.group_name = cleanNew;
      }
      if (String(this.devSelectedGroup || '').trim().toUpperCase() === cleanOld) {
        this.devSelectedGroup = cleanNew === 'GENERAL' ? 'ALL' : cleanNew;
      }
      if (String(this.selectedStudioFamily || '').trim().toUpperCase() === cleanOld) {
        this.selectedStudioFamily = cleanNew === 'GENERAL' ? 'ALL' : cleanNew;
      }
      if (String(this.selectedFamily || '').trim().toUpperCase() === cleanOld) {
        this.selectedFamily = cleanNew === 'GENERAL' ? 'ALL' : cleanNew;
      }
      if (String(this.selectedGvlFamily || '').trim().toUpperCase() === cleanOld) {
        this.selectedGvlFamily = cleanNew === 'GENERAL' ? 'ALL' : cleanNew;
      }
      if (String(this.studioGvlFamilyFilter || '').trim().toUpperCase() === cleanOld) {
        this.studioGvlFamilyFilter = cleanNew;
      }
    },

    async confirmInlineRenameFamily(f) {
      const orig = String((f && f.name) || this.editingFamilyOrig || '').trim().toUpperCase();
      const nextRaw = String(this.editingFamilyName || '').trim();
      if (!nextRaw) return this.showToast('New family name is required.', 'error');
      const cleanNew = nextRaw.toUpperCase().replace(/\s+/g, '_');
      const desc = String(this.editingFamilyDesc || '').trim();
      if (orig && orig !== 'GENERAL') {
        this.applyFamilyCascadeInMemory(orig, cleanNew, desc);
      }
      const res = await this.apiPost('/api/family/save', {
        name: cleanNew,
        original_name: orig,
        description: desc
      });
      if (res && res.ok) {
        if (orig && orig !== 'GENERAL') {
          this.applyFamilyCascadeInMemory(orig, res.name || cleanNew, desc);
        }
        this.cancelInlineRenameFamily();
        await this.fetchFullState(false);
        if (typeof this.showToast === 'function') {
          this.showToast(orig && orig !== cleanNew ? `✓ Renamed family '${orig}' → '${cleanNew}'` : `✓ Saved family '${cleanNew}'`, 'amber');
        }
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    async saveFamily() {
      if (!this.familyForm || !this.familyForm.name || !this.familyForm.name.trim()) return;
      const cleanNew = this.familyForm.name.trim().toUpperCase().replace(/\s+/g, '_');
      const orig = String(this.familyForm.original_name || '').trim().toUpperCase();
      const desc = String(this.familyForm.description || '').trim();
      if (orig && orig !== 'GENERAL' && orig !== cleanNew) {
        this.applyFamilyCascadeInMemory(orig, cleanNew, desc);
      }
      const res = await this.apiPost('/api/family/save', {
        name: cleanNew,
        original_name: orig,
        description: desc
      });
      if (res && res.ok) {
        if (orig && orig !== 'GENERAL' && orig !== cleanNew) {
          this.applyFamilyCascadeInMemory(orig, res.name || cleanNew, desc);
        } else if (this.blkForm) {
          this.blkForm.family = res.name || cleanNew;
        }
        this.cancelInlineRenameFamily();
        await this.fetchFullState(false);
        if (typeof this.showToast === 'function') {
          this.showToast(orig && orig !== cleanNew ? `✓ Renamed family '${orig}' → '${cleanNew}'` : `✓ Saved family '${cleanNew}'`, 'amber');
        }
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    deleteFamily(famName) {
      const cleanFam = String(famName || '').trim().toUpperCase();
      if (!cleanFam || cleanFam === 'GENERAL') return;
      this.askConfirm(`Delete family '${cleanFam}'? All Function Blocks and Global Variables in '${cleanFam}' will be reassigned to GENERAL.`, async () => {
        this.applyFamilyCascadeInMemory(cleanFam, 'GENERAL', '');
        if (this.editingFamilyOrig === cleanFam) {
          this.cancelInlineRenameFamily();
        }
        const res = await this.apiPost('/api/family/delete', { name: cleanFam });
        if (!res.ok && res.error) return this.showToast(res.error, 'error');
        this.applyFamilyCascadeInMemory(cleanFam, 'GENERAL', '');
        await this.fetchFullState(false);
        if (typeof this.showToast === 'function') {
          this.showToast(`✓ Deleted family '${cleanFam}' (reassigned members to GENERAL)`, 'cyan');
        }
      });
    },

    syncPopoutBlockLock() {
      if (this.popoutMode === 'block' && this.popoutTarget) {
        this.selectedBlock = this.popoutTarget;
        this.selBlock = this.popoutTarget;
        if (!this.blkForm.name || this.blkForm.name === 'block_name') {
          this.blkForm.name = this.popoutTarget;
          this.blkForm.original_name = this.popoutTarget;
        }
        if (this.blockForm && (!this.blockForm.name || this.blockForm.name === 'block_name')) {
          this.blockForm.name = this.popoutTarget;
        }
      }
    },

    blockFamilies() {
      const f = this.filter.toLowerCase(), groups = {};
      (this.state.families || []).forEach(fm => { groups[(fm.name || 'GENERAL').toUpperCase()] = []; });
      (this.state.blocks || []).filter(b => b.name.toLowerCase().includes(f) || (b.family || '').toLowerCase().includes(f)).forEach(b => {
        const fam = (b.family || 'GENERAL').toUpperCase();
        if (!groups[fam]) groups[fam] = [];
        groups[fam].push(b);
      });
      return Object.keys(groups).filter(fam => groups[fam].length > 0 || !f).sort().map(fam => {
        const all = groups[fam], byName = {}, parents = [];
        all.forEach(b => { byName[b.name] = { ...b, children: [] }; });
        all.forEach(b => {
          const p = (b.parent_block || '').trim().toLowerCase();
          if (p && byName[p] && p !== b.name) byName[p].children.push(byName[b.name]);
          else parents.push(byName[b.name]);
        });
        const sortFn = (a, b) => ((Number(a.task_order) || 10) - (Number(b.task_order) || 10)) || a.name.localeCompare(b.name);
        parents.sort(sortFn);
        parents.forEach(p => p.children.sort(sortFn));
        return { fam, parents, totalCount: all.length };
      });
    },

    selectBlock(b) {
      if (!b) return;
      this.selBlock = b.name;
      this.selectedBlock = b.name;
      if (this.popoutMode === 'block' && b.name) {
        this.popoutTarget = b.name;
      }
      const pSpec = (b.params_spec || b.params || '').trim().replace(/^\(|\)$/g, '').trim();
      const bId = b.block_id || '';
      window.g_active_block_id = bId;
      window.g_active_block_orig_name = b.name || '';
      this.blkForm = {
        block_id: bId, uid: bId,
        name: b.name, original_name: b.name, orig_name: b.name, block_type: this.normalizeBlockType(b.block_type || 'DLANG'),
        family: (b.family || 'GENERAL').toUpperCase(), parent_block: b.parent_block || '',
        params: pSpec, params_spec: pSpec, params_json: b.params_json || '[]',
        task_name: b.task_name || 'NONE', task_order: b.task_order || 10, enabled: Boolean(b.enabled),
        allow_remote_rpc: Boolean(b.allow_remote_rpc),
        bob_exposure: String(b.bob_exposure || 'EXCLUDED').toUpperCase(),
        bob_min_tier: Number(b.bob_min_tier || 1),
        bob_require_confirm: Boolean(b.bob_require_confirm),
        bob_spoken_alias: b.bob_spoken_alias || '',
        description: b.description || '', commit_msg: '', current_rev: b.current_rev || 1,
        last_author: b.last_author || 'admin', last_duration_ms: b.last_duration_ms || 0, run_count: b.run_count || 0,
        last_status: b.last_status || 'IDLE', last_output: b.last_output || '', last_run: b.last_run || 'NEVER',
        faulted: Boolean(b.faulted || b.last_status === 'FAULT'), last_error: b.last_error || ''
      };
      this.blockForm = this.blkForm;
      this.studioGvlFamilyFilter = (this.blkForm.family || 'GENERAL').toUpperCase();
      this.blockTestArgs = (this.blockTestArgsMap && this.blockTestArgsMap[b.name]) || '';
      if (this.popoutMode === 'block') {
        document.title = `Studio: ${b.name} — Mech Studio`;
        try {
          const u = new URL(window.location.href);
          if (u.searchParams.has('name')) u.searchParams.set('name', b.name);
          if (u.searchParams.has('block')) u.searchParams.set('block', b.name);
          window.history.replaceState(null, '', u.toString());
        } catch (e) {}
      }
      this.syncCMMode();
      if (blockCM) {
        blockCM.setValue(b.code || '');
        blockCM.clearHistory();
        this.refreshXrayGhostValues(true);
        setTimeout(() => {
          blockCM.refresh();
          this.refreshXrayGhostValues(true);
        }, 25);
      }
    },

    newBlock(preferredFamily = '') {
      const railFam = [
        preferredFamily,
        this.selectedStudioFamily,
        this.selectedFamily,
        this.studioGvlFamilyFilter,
        this.selectedGvlFamily
      ].map(x => String(x || '').trim().toUpperCase()).find(x => x && x !== 'ALL') || '';
      const curFam = railFam || ((this.blkForm && this.blkForm.family) ? String(this.blkForm.family).trim().toUpperCase() : 'GENERAL');
      this.selBlock = '';
      this.selectedBlock = '';
      window.g_active_block_id = '';
      window.g_active_block_orig_name = '';
      this.centerSubTab = 'code';
      this.blockTestArgs = '';
      this.blkForm = {
        block_id: '', uid: '', name: '', original_name: '', orig_name: '', block_type: 'DLANG', family: curFam, parent_block: '',
        params: '', params_spec: '', params_json: '[]',
        task_name: 'NONE', task_order: 10, enabled: true, allow_remote_rpc: false,
        bob_exposure: 'EXCLUDED', bob_min_tier: 1, bob_require_confirm: false, bob_spoken_alias: '',
        description: '', commit_msg: 'Initial creation',
        current_rev: 1, last_author: 'admin', last_duration_ms: 0, run_count: 0,
        last_status: 'IDLE', last_output: '', last_run: 'NEVER'
      };
      this.blockForm = this.blkForm;
      this.studioGvlFamilyFilter = curFam;
      this.syncCMMode();
      if (blockCM) {
        blockCM.setValue("// Native Dlang Function Block (Compiled via ldc2 -O3 -release -shared -fPIC)\ndouble pv = g.temp_f;\ndouble sp = g.target_temp_f;\nmech_print(\"Executing Dlang block...\");\n");
        blockCM.focus();
      }
    },

    syncCMMode() {
      if (!blockCM) return;
      const t = this.normalizeBlockType(this.blkForm.block_type || this.blkForm.runtime);
      if (t === 'CPP' || t === 'CPP_HEADER' || t === 'DLANG' || t === 'DLANG_HEADER') blockCM.setOption("mode", "text/x-c++src");
      else if (t === 'HTML') blockCM.setOption("mode", "htmlmixed");
      else if (t === 'CSS') blockCM.setOption("mode", "css");
      else if (t === 'JS') blockCM.setOption("mode", "javascript");
      else if (t === 'JSON') blockCM.setOption("mode", { name: "javascript", json: true });
      else if (t === 'SHELL') blockCM.setOption("mode", "shell");
      else if (t === 'SQL') blockCM.setOption("mode", "text/x-sql");
      else blockCM.setOption("mode", "text/x-c++src");
    },

    onBlockTypeChange() {
      this.syncCMMode();
      this.updateXRayBookmarks(true);
      if (!this.selBlock && blockCM) {
        const cur = (blockCM.getValue() || '').trim();
        const isDefault = !cur
          || cur.startsWith("// Native Dlang Function Block")
          || cur.startsWith("// Native C++ Function Block")
          || cur.startsWith("// Native Dlang Multi-Threaded Block")
          || cur.startsWith("// Shared Dlang Header")
          || cur.startsWith("// Shared C++ Header Block")
          || cur.startsWith("#!/bin/bash")
          || cur.startsWith("-- SQLite Query")
          || cur.startsWith("<!-- HTML Snippet")
          || cur.startsWith("/* CSS Stylesheet")
          || cur.startsWith("// Client JS")
          || cur === "{\n  \"status\": \"OK\"\n}";
        if (isDefault) {
          const t = this.normalizeBlockType(this.blkForm.block_type || this.blkForm.runtime);
          if (t === 'DLANG') {
            blockCM.setValue("// Native Dlang Function Block (Compiled via ldc2 -O3 -release -shared -fPIC)\ndouble pv = g.temp_f;\ndouble sp = g.target_temp_f;\nmech_print(\"Executing Dlang block...\");\n");
          } else if (t === 'DLANG_HEADER') {
            blockCM.setValue("// Shared Dlang Header Block (Auto-imported in all DLANG blocks)\ndouble myHelper(double x) nothrow @nogc {\n    return x * 2.0;\n}\n");
          } else if (t === 'CPP') {
            blockCM.setValue("// Native C++ Function Block (Compiled via g++ -O3 -shared -fPIC)\nlong count = g.get_int(\"sample_counter\") + 1;\ng.set_int(\"sample_counter\", count);\nmech_printf(\"[C++] sample_counter = %ld\", count);\n");
          } else if (t === 'CPP_HEADER') {
            blockCM.setValue("// Shared C++ Header Block (Auto-#included in all CPP blocks)\ninline int my_cpp_helper(int x) {\n    return x * 2;\n}\n");
          } else if (t === 'SHELL') {
            blockCM.setValue("#!/bin/bash\necho \"Mech Studio Shell Block executing in $(pwd)\"\n");
          } else if (t === 'SQL') {
            blockCM.setValue("-- SQLite Query against local_historian.sqlite\nSELECT name, type FROM sqlite_master WHERE type='table';\n");
          } else if (t === 'HTML') {
            blockCM.setValue("<!-- HTML Snippet -->\n<div class=\"mech-widget\">Ready</div>\n");
          } else if (t === 'CSS') {
            blockCM.setValue("/* CSS Stylesheet */\n.mech-widget {\n  color: #58a6ff;\n}\n");
          } else if (t === 'JS') {
            blockCM.setValue("// Client JS Snippet\nconst status = 'READY';\nconsole.log(status);\n");
          } else if (t === 'JSON') {
            blockCM.setValue("{\n  \"status\": \"OK\"\n}");
          } else {
            blockCM.setValue("// Native Dlang Function Block\nmech_print(\"Executing block...\");\n");
          }
        }
      }
    },

    isCppBlock() {
      const t = this.normalizeBlockType(this.blkForm && (this.blkForm.block_type || this.blkForm.runtime));
      return this.activeTab === 'studio' && ['CPP', 'CPP_HEADER'].includes(t);
    },

    formatGlobalRefPath(g) {
      if (!g) return 'g.general.var';
      let fam = String(g.family || 'GENERAL').trim().toLowerCase().replace(/[^a-z0-9_]/g, '_') || 'general';
      if (/^[0-9]/.test(fam)) fam = '_' + fam;
      return `g.${fam}.${g.name}`;
    },

    formatGlobalSnippet(g) {
      if (!this.isCppBlock()) return this.formatGlobalRefPath(g);
      if (g.var_type === 'int') return `g.get_int("${g.name}")`;
      if (g.var_type === 'float') return `g.get_float("${g.name}")`;
      if (g.var_type === 'bool') return `g.get_bool("${g.name}")`;
      return `g.get_str("${g.name}")`;
    },

    formatBlockCallSnippet(b) {
      if (this.blkForm.block_type === 'HTML') {
        if (b.block_type === 'CSS') return `<style>\n{{block:${b.name}}}\n</style>`;
        if (b.block_type === 'JS') return `<script>\n{{block:${b.name}}}\n</script>`;
        return `{{block:${b.name}}}`;
      }
      if (b.block_type === 'CPP_HEADER') return `// Shared header '${b.name}' is auto-#included in all C++ blocks`;
      if (b.block_type === 'DLANG_HEADER') return `// Shared Dlang module '${b.name}' is auto-imported in all DLANG blocks`;
      return `call_block("${b.name}");`;
    },

    isEditorBlockDirty() {
      if (!this.blkForm || !this.blkForm.name) return false;
      const nextName = this.blkForm.name.trim().toLowerCase().replace(/\s+/g, '_');
      const prevName = (this.blkForm.original_name || window.g_active_block_orig_name || this.selBlock || '').trim().toLowerCase().replace(/\s+/g, '_');
      if (nextName !== prevName) return true;
      const blockId = (this.blkForm.block_id || window.g_active_block_id || '').trim();
      const existing = (this.state && Array.isArray(this.state.blocks))
        ? this.state.blocks.find(x => (blockId && x.block_id === blockId) || (x.name || '').toLowerCase() === nextName)
        : null;
      if (!existing) return true;
      const editorCode = (typeof blockCM !== 'undefined' && blockCM) ? blockCM.getValue() : '';
      if ((existing.code || '') !== editorCode) return true;
      if (String(existing.family || 'GENERAL').toUpperCase() !== String(this.blkForm.family || 'GENERAL').toUpperCase()) return true;
      if (String(existing.block_type || 'DLANG').toUpperCase() !== String(this.blkForm.block_type || 'DLANG').toUpperCase()) return true;
      const rawSpec = String(this.blkForm.params_spec || this.blkForm.params || '').trim().replace(/^\(|\)$/g, '').trim();
      const existSpec = String(existing.params_spec || existing.params || '').trim().replace(/^\(|\)$/g, '').trim();
      if (rawSpec !== existSpec) return true;
      if (Boolean(existing.allow_remote_rpc) !== Boolean(this.blkForm.allow_remote_rpc)) return true;
      if (String(existing.bob_exposure || 'EXCLUDED').toUpperCase() !== String(this.blkForm.bob_exposure || 'EXCLUDED').toUpperCase()) return true;
      if (Number(existing.bob_min_tier || 1) !== Number(this.blkForm.bob_min_tier || 1)) return true;
      if (Boolean(existing.bob_require_confirm) !== Boolean(this.blkForm.bob_require_confirm)) return true;
      if (String(existing.bob_spoken_alias || '').trim() !== String(this.blkForm.bob_spoken_alias || '').trim()) return true;
      return false;
    },

    async saveBlock(commitRev = false) {
      if (!this.blkForm.name) return this.showToast("Enter a Block ID.", 'error');
      this.blockSaving = true;
      try {
        const nextName = this.blkForm.name.trim().toLowerCase().replace(/\s+/g, '_');
        const prevName = (this.blkForm.original_name || this.blkForm.orig_name || window.g_active_block_orig_name || this.selBlock || '').trim().toLowerCase().replace(/\s+/g, '_');
        const blockId = (this.blkForm.block_id || this.blkForm.uid || window.g_active_block_id || '').trim();
        const rawSpec = String(this.blkForm.params_spec || this.blkForm.params || '').trim().replace(/^\(|\)$/g, '').trim();
        const rows = this.parseSpecToRows(rawSpec, this.blkForm.params_json);
        const cleanSpec = rows.length ? this.rowsToTypedSpecString(rows) : rawSpec;
        this.blkForm.name = nextName;
        this.blkForm.params_spec = cleanSpec;
        this.blkForm.params = cleanSpec;
        this.blkForm.params_json = JSON.stringify(rows);
        this.selBlock = nextName;
        this.selectedBlock = nextName;
        if (this.popoutMode === 'block') {
          this.popoutTarget = nextName;
        }
        if (prevName && prevName !== nextName && this.blockTestArgsMap && this.blockTestArgsMap[prevName] !== undefined) {
          this.blockTestArgsMap[nextName] = this.blockTestArgsMap[prevName];
        }
        const payload = {
          ...this.blkForm,
          name: nextName,
          block_id: blockId,
          uid: blockId,
          prev_name: prevName,
          orig_name: prevName,
          original_name: prevName,
          allow_remote_rpc: Boolean(this.blkForm.allow_remote_rpc),
          bob_exposure: String(this.blkForm.bob_exposure || 'EXCLUDED').toUpperCase(),
          bob_min_tier: Number(this.blkForm.bob_min_tier || 1),
          bob_require_confirm: Boolean(this.blkForm.bob_require_confirm),
          bob_spoken_alias: String(this.blkForm.bob_spoken_alias || '').trim(),
          code: blockCM ? blockCM.getValue() : '',
          commit_rev: Boolean(commitRev)
        };
        const res = await this.apiPost('/api/block/save', payload);
        if (res && (res.ok || res.block || res.renamed)) {
          const finalId = (res.block && res.block.block_id) || res.block_id || blockId;
          this.selBlock = nextName;
          this.selectedBlock = nextName;
          this.blkForm.name = nextName;
          this.blkForm.original_name = nextName;
          this.blkForm.orig_name = nextName;
          this.blkForm.block_id = finalId;
          this.blkForm.uid = finalId;
          window.g_active_block_id = finalId;
          window.g_active_block_orig_name = nextName;
          this.blkForm.commit_msg = '';
          if (this.popoutMode === 'block') {
            this.popoutTarget = nextName;
            document.title = `Studio: ${nextName} — Mech Studio`;
            try {
              const u = new URL(window.location.href);
              if (u.searchParams.has('name')) u.searchParams.set('name', nextName);
              if (u.searchParams.has('block')) u.searchParams.set('block', nextName);
              if (!u.searchParams.has('name') && !u.searchParams.has('block')) u.searchParams.set('name', nextName);
              window.history.replaceState(null, '', u.toString());
            } catch (e) {}
          }
          const updated = (this.state.blocks || []).find(x => (finalId && x.block_id === finalId) || x.name === nextName);
          if (updated) {
            updated.params_spec = cleanSpec;
            updated.params = cleanSpec;
            updated.params_json = this.blkForm.params_json;
            if (blockCM && blockCM.getValue() !== updated.code) {
              const cur = blockCM.getCursor();
              blockCM.setValue(updated.code || '');
              blockCM.setCursor(cur);
            }
          }
          if (typeof this.broadcastStudioUpdate === 'function') {
            this.broadcastStudioUpdate('block_saved', { block_id: finalId, name: nextName, prev_name: prevName });
          }
          if (res.ok && typeof this.showToast === 'function' && commitRev) {
            const renNote = (prevName && prevName !== nextName) ? ` (renamed ${prevName} → ${nextName})` : '';
            this.showToast(`✓ Saved & committed ${this.selBlock}() (Rev ${this.blkForm.current_rev || 1})${renNote}`, 'cyan');
          }
        }
        if (res && !res.ok && res.error) {
          this.studioBottomOpen = true;
          this.studioConsoleTab = 'output';
          this.blkForm.last_status = 'FAULT';
          this.blkForm.last_output = res.error;
          this.showToast(res.error, 'error');
        }
        return res;
      } finally {
        this.blockSaving = false;
      }
    },

    async runBlock() {
      if (this.blockRunning) return;
      this.blockRunning = true;
      try {
        if (this.selBlock && this.blockTestArgsMap) {
          this.blockTestArgsMap[this.selBlock] = this.blockTestArgs || '';
        }
        this.studioConsoleOpen = true;
        this.studioBottomOpen = true;
        this.studioConsoleTab = 'output';
        this.blkForm.last_status = 'RUNNING';
        this.blkForm.last_output = `⏳ Executing ${this.blkForm.name || this.selBlock}()...`;
        if (this.canEdit() && this.blkForm.name && this.isEditorBlockDirty()) {
          const saveRes = await this.saveBlock(false);
          if (saveRes && !saveRes.ok) {
            this.blkForm.last_status = 'FAULT';
            this.blkForm.last_output = saveRes.error || 'Compilation / save failed';
            return;
          }
        }
        if (this.selBlock) {
          const prevNm = (this.blkForm.original_name || this.blkForm.orig_name || window.g_active_block_orig_name || this.selBlock || '').trim().toLowerCase().replace(/\s+/g, '_');
          const res = await this.apiPost('/api/block/run', {
            name: this.selBlock,
            prev_name: prevNm,
            orig_name: prevNm,
            original_name: prevNm,
            block_id: this.blkForm.block_id || this.blkForm.uid || window.g_active_block_id || '',
            uid: this.blkForm.block_id || this.blkForm.uid || window.g_active_block_id || '',
            test_args: (this.blockTestArgs || '').trim(),
            use_test_defaults: true
          });
          this.blkForm.last_status = res.ok ? 'OK' : 'FAULT';
          const dur = (res && res.duration_ms !== undefined) ? res.duration_ms : (this.blkForm.last_duration_ms || 0);
          this.blkForm.last_duration_ms = dur;
          this.blkForm.last_output = res.ok
            ? ((res.output && String(res.output).trim()) ? res.output : `[OK] Executed ${this.selBlock}() in ${dur} ms`)
            : (res.error ?? 'Execution fault');
          if (typeof this.showToast === 'function') {
            if (res.ok) {
              this.showToast(`▶ Ran ${this.selBlock}(${this.blockTestArgs || ''}) — OK in ${dur} ms`, 'green');
            } else {
              this.showToast(`⚠ ${this.selBlock}() FAULT: ${res.error || 'Error'}`, 'coral');
            }
          }
        }
      } finally {
        this.blockRunning = false;
      }
    },

    deleteBlock(targetName = null) {
      const candidate = (typeof targetName === 'string' && targetName.trim())
        ? targetName.trim()
        : (
          (this.popoutMode === 'block' && this.popoutTarget)
          || this.selBlock
          || this.selectedBlock
          || (this.blkForm && this.blkForm.name !== 'block_name' ? this.blkForm.name : '')
          || ''
        ).trim();
      if (!candidate || candidate === 'block_name') return;
      const targetObj = (this.state && Array.isArray(this.state.blocks))
        ? this.state.blocks.find(b => (b.name || '').toLowerCase() === candidate.toLowerCase())
        : null;
      const targetId = (targetObj && targetObj.block_id)
        ? targetObj.block_id
        : ((candidate.toLowerCase() === (this.selBlock || '').toLowerCase()) ? (this.blkForm.block_id || window.g_active_block_id || '') : '');
      this.askConfirm(`Delete block '${candidate}'?`, async () => {
        const res = await this.apiPost('/api/block/delete', { name: candidate, block_id: targetId });
        if (!res.ok && res.error) return this.showToast(res.error, 'error');
        if (this.state && Array.isArray(this.state.blocks)) {
          this.state.blocks = this.state.blocks.filter(b => (b.name || '').toLowerCase() !== candidate.toLowerCase() && (!targetId || b.block_id !== targetId));
        }
        if ((this.selBlock || '').toLowerCase() === candidate.toLowerCase()) {
          this.selBlock = '';
          this.selectedBlock = '';
          window.g_active_block_id = '';
          window.g_active_block_orig_name = '';
        }
        if (typeof this.broadcastStudioUpdate === 'function') {
          this.broadcastStudioUpdate('block_deleted', { name: candidate, block_id: targetId });
        }
        if (this.popoutMode === 'block') {
          window.close();
          return;
        }
        await this.fetchFullState(false);
        if (typeof this.showToast === 'function') {
          this.showToast(`✓ Deleted block '${candidate}'`, 'cyan');
        }
      });
    },
};
