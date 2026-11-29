window.MechModCore = {
    activeTab: 'studio',
    centerSubTab: 'code',
    gvlSubView: 'vars',
    halSubView: 'dio',
    dioCategoryFilter: 'ALL',
    hwMatrixCategory: 'ALL',
    termSubView: 'shell',
    aiSubView: 'config',
    portalSubView: 'users',
    rightTab: 'primitives',
    bottomTab: 'logs',
    rightDrawerOpen: false,
    showRightSidebar: false,
    popoutMode: '',
    popoutTarget: '',
    studioBus: null,
    homeLayoutMode: 'grid',
    cmdPaletteOpen: false,
    cmdQuery: '',
    cmdSelIdx: 0,
    appToast: null,
    _toastTimer: null,
    confirmModal: {
      open: false,
      title: 'Confirm Action',
      message: '',
      confirmText: 'Confirm',
      onConfirm: null,
      previewItems: [],
      previewMoreCount: 0,
      warnings: [],
      checkboxLabel: '',
      checkboxChecked: false,
      isDeleting: false,
      _eventSettled: false
    },
    gvlTagFilter: 'USER',
    sysAccordionOpen: false,
    studioConsoleOpen: false,
    studioConsoleTab: 'output',
    filter: '',
    collapsed: {},
    dragBlockName: '',
    dropTarget: '',
    dropZone: '',
    subCollapsed: {},
    primCollapsed: {},
    familyForm: { name: '', original_name: '', description: '' },

    authToken: (() => {
      try {
        let t = localStorage.getItem('mech_token') || sessionStorage.getItem('mech_token') || '';
        if (!t && window.opener && window.opener.localStorage) {
          t = window.opener.localStorage.getItem('mech_token') || window.opener.sessionStorage.getItem('mech_token') || '';
          if (t) {
            localStorage.setItem('mech_token', t);
            sessionStorage.setItem('mech_token', t);
          }
        }
        return t;
      } catch (e) { return ''; }
    })(),
    currentUser: (() => {
      try {
        let rawU = localStorage.getItem('mech_user') || sessionStorage.getItem('mech_user') || '';
        if (!rawU && window.opener && window.opener.localStorage) {
          rawU = window.opener.localStorage.getItem('mech_user') || window.opener.sessionStorage.getItem('mech_user') || '';
        }
        if (rawU) {
          const parsed = JSON.parse(rawU);
          if (parsed && parsed.username) return parsed;
        }
        const tok = localStorage.getItem('mech_token') || sessionStorage.getItem('mech_token') || '';
        if (tok) {
          return { username: 'admin', role: 'ADMIN', theme: localStorage.getItem('mech_theme') || 'dark' };
        }
      } catch (e) {}
      return null;
    })(),
    loginForm: { username: 'admin', password: '', error: '' },
    portalForm: { current_password: '', new_password: '', theme: 'dark', msg: '' },
    selAdminUser: '',
    adminUserModalOpen: false,
    adminUserForm: { username: '', original_username: '', role: 'OPERATOR', theme: 'dark', max_attempts: 5, locked: false, new_password: '' },
    apiKeyForm: { name: '', role: 'ENGINEER' },
    lastCreatedApiKey: '',
    auditCategoryFilter: 'ALL',
    auditSearchQuery: '',
    auditPage: 1,

    paramModalOpen: false,
    paramModalBlockName: '',
    paramModalRows: [],

    aiManifestModal: false,
    aiManifestText: '',
    charterModal: false,
    charterText: '',
    licenseModal: false,
    licenseText: '',
    archIntentionsModal: false,
    sysMenuOpen: false,
    _lastMenuToggleMs: 0,
    _lastSettingsOpenMs: 0,
    sysUpdateModalOpen: false,
    sysUpdateChecking: false,
    sysUpdateBusy: false,
    sysUpdateSavingRemote: false,
    sysUpdateRemoteInput: '',
    sysUpdateLog: '',
    sysUpdateInfo: {
      remote_url: '',
      branch: 'main',
      local_hash: '',
      remote_hash: '',
      behind_count: 0,
      update_available: false,
      changelog: '',
      changelog_lines: []
    },
    cppCatalog: window.MECH_CPP_CATALOG || [],
    cppStoreSearch: '',
    cppStoreCat: 'ALL',
    pkgBusyMap: {},
    state: {
      families: [], cpp_packages: [], installed_sys_cpp: [],
      cpp_compiler: {},
      globals: [],
      watchers: [],
      tasks: [],
      blocks: [],
      devices: [],
      ai_models: [],
      ai_tools: [],
      ai_engine_statuses: {},
      hal_primitives: [],
      allocations: [],
      hal_io: { mode: 'VIRTUAL_HAL', backend: 'VIRTUAL_HAL', points: [] },
      controllers: [],
      controllers_telemetry: {},
      processes: [],
      flight_recordings: [],
      host_btop: { cpu_pct: 0, cpu_cores: 4, cpu_mhz: 0, core_pcts: [], load_avg: '0.0', ram_used_gb: 0, ram_total_gb: 0, ram_avail_gb: 0, ram_pct: 0, temp_c: 40.0, swap_used_gb: 0, swap_total_gb: 0, swap_pct: 0, disk_used_gb: 0, disk_total_gb: 0, disk_pct: 0, io_r_kbs: 0, io_w_kbs: 0, sizing_catalog: [] },
      notes: [],
      revisions: [],
      logs: [],
      users: [],
      api_keys: [],
      security_logs: [],
      gps: {
        config: { mode: 'SIMULATED', serial_port: '/dev/ttyUSB0', baud_rate: 9600, gpsd_host: '127.0.0.1', gpsd_port: 2947, sim_lat: 0.0, sim_lon: 0.0, sim_alt_ft: 0.0, sim_speed_mph: 0.0, sim_heading: 0.0, sim_motion: 'WAYPOINT_LOOP', sim_radius_m: 350.0, enabled: true, poll_ms: 1000 },
        telemetry: { lat: 0.0, lon: 0.0, alt_ft: 0.0, speed_mph: 0.0, heading: 0.0, sats: 0, fix: 'SIM', updated_at: 'LIVE' },
        geofences: []
      },
      historian: {
        enabled: true,
        connector: 'local_historian',
        table: 'sensor_telemetry',
        interval_mode: '5s',
        retention_limit: 10000,
        tags: ['temp_f', 'humidity', 'pressure_inhg', 'heater_active'],
        row_count: 0,
        last_logged_at: 'NEVER',
        total_batches: 0
      },
      system_hw: { interfaces: [], serial_devices: [], listening_ports: [], open_hw_handles: [] },
      system_diag: { hostname: 'mech-plc', abi_tag: 'x86_64_glibc', open_fds: 12, flash_wear_guard: 'ACTIVE (/dev/shm + WAL)', git_hash: 'HEAD', git_branch: 'main', git_remote: '' },
      git_hash: 'HEAD',
      git_branch: 'main',
      git_remote: '',
      terminal_lines: [],
      term_cwd: '',
      cyclic_enabled: false,
      tick_count: 0,
      safe_mode: false,
      sim_mode: false,
      interlock_trip_count: 0,
      process_rss_mb: 0,
      sys_ram_limit_mb: 256,
      sys_ram_over_limit: false,
      sys_uptime_ms: 0,
      webhook_queue: { depth: 0, items: [] },
      io_mode: 'SIM',
      ecat_bus_up: false,
      ecat_wkc_actual: 0,
      ecat_wkc_expected: 0,
      ecat_slave_count: 0,
      mech_ai_installed: false
    },
    uiShowAiModule: false,
    motionDockOpen: false,
    motionDockAxis: 0,
    motionJogVelDraft: 2000,
    motionTargetPosDraft: 0,
    _motionActiveJogDir: 0,
    _motionPulseCmd: '',
    sysRamLimitInput: 256,

    selBlock: '',
    blkForm: {
      block_id: '', name: '', original_name: '', block_type: 'DLANG', family: 'GENERAL', parent_block: '',
      params: '', params_json: '[]',
      task_name: 'NONE', task_order: 10, enabled: true, description: '', commit_msg: '',
      current_rev: 1, last_author: 'admin', last_duration_ms: 0, run_count: 0,
      last_status: 'IDLE', last_output: '', last_run: 'NEVER'
    },

    selGlobal: '',

    selCppPkgId: null,
    cppPkgForm: { name: '', headers_csv: '', libs_flags: '', sys_pkg: '', enabled: true, description: '' },
    sysCppInstallSpec: '',
    sysCppBusy: false,
    sysCppMsg: '',

    selTask: '',
    taskForm: {
      task_name: '', original_name: '', display_unit: 'sec', rate_val: 1, schedule_at: '06:00',
      priority: 10, description: '', enabled: true, max_consec_faults: 3, on_fault_block: 'NONE',
      consec_faults: 0, overrun_count: 0, status: 'READY'
    },
    taskDraftRows: [],

    devCategory: 'hardware',
    devSubTab: 'hardware',
    fieldDevFilter: 'ALL',
    dbSubView: 'connections',
    dbRowFilter: '',
    dbSqlQuery: 'SELECT * FROM sensor_telemetry ORDER BY id DESC LIMIT 50;',
    dbSqlResultCols: [],
    dbSqlResultRows: [],
    dbSqlRowCount: 0,
    dbSqlMsg: '',
    dbSqlBusy: false,
    historianForm: {
      enabled: true,
      connector: 'local_historian',
      table: 'sensor_telemetry',
      interval_mode: '5s',
      retention_limit: 10000,
      tags: ['temp_f', 'humidity', 'pressure_inhg', 'heater_active']
    },
    historianBusy: false,
    historianMsg: '',
    selDevice: '',
    devForm: {
      name: '', original_name: '', protocol: 'HTTPS_API', address: '', port: 443,
      api_key: '', headers_json: '{"Accept": "application/json"}', description: '',
      db_name: '', db_user: '', db_password: '', failover_enabled: true,
      failover_sqlite_file: 'local_failover.sqlite', auto_schema: true
    },
    selDbConn: '',
    dbTablesList: [],
    selDbTable: '',
    dbPreviewCols: [],
    dbPreviewRows: [],
    dbStudioMsg: '',
    dbStudioBusy: false,
    dbNewTableOpen: false,
    dbNewTableName: '',
    dbNewTableCols: [
      { name: 'sensor_id', type: 'TEXT' },
      { name: 'reading', type: 'REAL' }
    ],
    dbPushGlobalName: '',
    dbPushCustomJson: '{"sensor_id": "ch_01", "reading": 42.5}',

    apiSubTab: 'outbound',
    rpcTestForm: {
      peer: '',
      block: 'thermostat_ctrl',
      args_json: '[]',
      kwargs_json: '{"target_temp": 72.5, "mode": 1}',
      gvl_name: 'temp_setpoint_f',
      gvl_value: '72.5'
    },
    rpcTestBusy: false,
    rpcTestResult: '',
    outboundTestForm: {
      connector: '',
      path: '',
      method: 'POST',
      payload_json: '{"event": "alarm", "value": 1}'
    },
    outboundTestBusy: false,
    outboundTestResult: '',
    inboundInspectBlock: 'thermostat_ctrl',
    inboundConsoleKwargs: '',
    inboundConsoleBusy: false,
    inboundConsoleResult: '',

    gpsForm: {
      mode: 'SIMULATED',
      gpsd_host: '127.0.0.1',
      gpsd_port: 2947,
      serial_port: '/dev/ttyUSB0',
      serial_baud: 9600,
      sim_lat: 0.0,
      sim_lon: 0.0,
      sim_alt_ft: 0.0,
      sim_speed_mph: 0.0,
      sim_heading: 0.0,
      sim_sats: 0,
      auto_step_sim: false,
      poll_ms: 1000
    },
    gpsStatusMsg: '',
    geofenceModalOpen: false,
    geofenceForm: {
      id: null,
      name: '',
      center_lat: 0.0,
      center_lon: 0.0,
      radius: 500,
      unit: 'ft',
      on_enter_block: 'thermostat_ctrl',
      on_exit_block: 'NONE',
      enabled: true
    },

    aiEngineList: [
      {
        id: 'OLLAMA_LLM',
        title: 'Ollama Local LLM Server',
        subtitle: 'Local Edge LLM Daemon & Tool-Call Dispatcher',
        howItWorks: 'Runs local Large Language Models (Llama 3.2, Qwen-Coder, Mistral) on port 11434. In Mech Studio, it inspects live g.* globals and autonomously triggers Function Blocks in your chosen family.',
        installLabel: 'Pull / Update Model in Ollama',
        defaultEndpoint: 'http://127.0.0.1:11434',
        defaultModel: 'llama3.2',
        presets: ['llama3.2', 'qwen2.5-coder:7b', 'deepseek-r1:8b', 'mistral']
      },
      {
        id: 'LDC2_ML',
        title: 'Native Dlang Isolation Forest & ML (ldc2)',
        subtitle: 'Zero-GC Compiled Isolation Forest & DataFrame Analytics',
        howItWorks: 'Built-in Dlang Isolation Forest anomaly detector (ml.trainIsolationForest / ml.anomalyScore) compiled with ldc2 -O3.',
        installLabel: 'Verify Native ldc2 Binary',
        defaultEndpoint: 'native://mech_sdk.ml',
        defaultModel: 'trees=32,sample_size=64',
        presets: ['trees=32,sample_size=64', 'trees=64,sample_size=128']
      },
      {
        id: 'SQLITE3_WAL',
        title: 'SQLite3 WAL Historian & Feature Store',
        subtitle: 'Native C/Dlang SQLite3 Embedded Time-Series Engine',
        howItWorks: 'High-concurrency WAL-mode SQLite3 historian backing RETAINED globals, ML training windows, and cartridge storage.',
        installLabel: 'Verify Native sqlite3 Binary',
        defaultEndpoint: 'native://sqlite3_wal',
        defaultModel: 'journal_mode=WAL,busy_timeout=5000',
        presets: ['journal_mode=WAL,busy_timeout=5000']
      },
      {
        id: 'VOSK_STT',
        title: 'Vosk / ALSA Offline Speech & Audio',
        subtitle: 'Offline Speech-to-Text & ALSA/espeak-ng Voice Pipeline',
        howItWorks: 'Offline speech recognition and spoken annunciator pipeline for field tablets and shop consoles.',
        installLabel: 'Verify Vosk / ALSA Binaries',
        defaultEndpoint: 'local://vosk',
        defaultModel: 'vosk-model-small-en-us-0.15',
        presets: ['vosk-model-small-en-us-0.15']
      },
      {
        id: 'CAN_UTILS',
        title: 'SocketCAN & Bus Analyzer (candump)',
        subtitle: 'Linux SocketCAN / J1939 / OBD-II Frame Capture',
        howItWorks: 'Real-time SocketCAN kernel bus interface (can0) and candump/cansend diagnostic tools.',
        installLabel: 'Verify candump Binary',
        defaultEndpoint: 'can://can0',
        defaultModel: 'can0@500000',
        presets: ['can0@500000', 'can0@250000']
      },
      {
        id: 'I2C_TOOLS',
        title: 'Linux SMBus / I2C Sensor Tools (i2c-tools)',
        subtitle: 'Kernel /dev/i2c-* SMBus Telemetry & Diagnostics',
        howItWorks: 'Hardware I2C/SMBus register scanner and sensor diagnostics (i2cdetect / i2cget / i2cset).',
        installLabel: 'Verify i2cdetect Binary',
        defaultEndpoint: 'i2c:///dev/i2c-1',
        defaultModel: '/dev/i2c-1',
        presets: ['/dev/i2c-1', '/dev/i2c-0']
      }
    ],

    selAi: 'alert_dispatcher',
    aiForm: {
      name: 'alert_dispatcher',
      original_name: 'alert_dispatcher',
      engine_type: 'OLLAMA_LLM',
      endpoint: 'http://127.0.0.1:11434',
      model_id: 'llama3.2',
      api_key: '',
      system_prompt: 'Edge AI Industrial Voice & LLM Tool Dispatcher. Inspect live GVL telemetry and invoke Typed Function Block tools deterministically.',
      tool_family: 'ALL',
      watch_globals: 'temp_f,target_temp_f,humidity,pressure_inhg,heater_active,heater_mode,fault_msg',
      output_global: 'fault_msg',
      last_output: '',
      sample_count: 0
    },
    aiTestPrompt: 'Set target_temp_f to 75 and run thermostat_ctrl',
    aiTestFeatures: '[75.0, 40.0, 29.92]',
    aiSandboxResult: 'Ready for Edge AI voice / text tool-call dispatch...',

    selHal: '',
    halForm: { name: '', original_name: '', signature: '(pin=0, state=True)', hw_target: 'KARBON_DIO', description: '', last_output: 'READY' },
    allocForm: { resource_type: 'ETHERNET_NIC', identifier: '', assigned_role: '', notes: '' },

    noteScope: 'BLOCK',
    noteText: '',
    termInput: '',
    sudoPass: '',

    sysCalls: [
      { title: "Dlang Lock-Free GVL Read/Write (g.*)", desc: "Direct zero-overhead /dev/shm/mech_gvl property access in Dlang", code: "g.loop_ticks = g.loop_ticks + 1;\ndouble pv = g.temp_f;\nmech_log(\"Scan tick=\" ~ g.loop_ticks.to!string ~ \" pv=\" ~ pv.to!string);\n" },
      { title: "Arduino-Style Digital & Analog HAL", desc: "Read/write digital relays and analog channels in 1 line", code: "if (digitalRead(\"DI_0\") == HIGH) {\n    digitalWrite(\"DO_0\", HIGH);\n}\ndouble v = analogRead(\"AI_0\");\nanalogWrite(\"AO_0\", v * 0.5);\n" },
      { title: "Persistent Serial TX/RX (serial0 / serial_acm0)", desc: "Non-blocking UART write and line read without re-opening port", code: "serial0.write(\"010D\\r\");\nif (serial0.available() > 0) {\n    string line = serial0.readLine();\n    mech_log(\"UART RX: \" ~ line);\n}\n" },
      { title: "SocketCAN Frame Read & Write (can0)", desc: "Deterministic CAN bus polling and frame transmit", code: "CanFrame f;\nwhile (can0.read(f)) {\n    if (f.id == 0x18FEF100 && f.dlc >= 3) {\n        uint raw = (cast(uint)f.data[2] << 8) | f.data[1];\n        g.vehicle_speed_mph = (cast(double)raw / 256.0) * 0.621371;\n    }\n}\ncan0.write(0x100, [cast(ubyte)(g.heater_active ? 1 : 0), 0x00]);\n" },
      { title: "PID & Target Curve Control Loop (ctrl.*)", desc: "Evaluate stateful ramp/soak curve and anti-windup PID in 2 lines", code: "double sp = ctrl.profile(\"profile_step_soak\", g.temp_f);\ndouble duty = ctrl.pid(\"primary_heater_pid\", g.temp_f, sp);\ng.heater_active = ctrl.ssr(\"contactor_ssr_guard\", duty) >= 1.0;\n" },
      { title: "Power-Loss Resilience, Device Link & RAM Guard (hal.* / dev.* / webhook.*)", desc: "Boot holdoff timer, non-blocking circuit-breaker check, store-and-forward webhook, and programmable RAM limit guard", code: "if (hal.uptimeMs() < 5000.0) return; // 5s boot-order warmup holdoff\nif (dev.isOnline(\"peer_node\") && dev.staleMs(\"peer_node\") < 4000.0) {\n    double remoteTemp = peer.getFloat(\"peer_node\", \"temp_f\");\n}\nif (hal.ramMb() > hal.ramLimitMb()) {\n    webhook.send(\"discord_alerts\", \"RAM limit exceeded; restarting cleanly\");\n    hal.safeOff();\n    hal.restartService();\n}\n" },
      { title: "C++17 GVL & HAL Block Snippet", desc: "Native C++17 Function Block using mech_sdk.hpp", code: "double pv = g.get_float(\"temp_f\");\nif (pv < g.get_float(\"target_temp_f\")) {\n    digitalWrite(\"DO_0\", HIGH);\n}\nmech_printf(\"C++ PV=%.2f\", pv);\n" }
    ],

    termShortcuts: [
      { label: "ldc2 --version (Dlang Compiler)", cmd: "ldc2 --version" },
      { label: "ip -br addr (Network NICs)", cmd: "ip -br addr" },
      { label: "ss -tuln (Listening Ports)", cmd: "ss -tuln" },
      { label: "ls -la (Project Directory)", cmd: "ls -la" },
      { label: "free -h (Memory Usage)", cmd: "free -h" },
      { label: "uname -a (Kernel Info)", cmd: "uname -a" }
    ],

    canEdit() {
      return !this.currentUser || ['ADMIN', 'ENGINEER'].includes(this.currentUser.role);
    },

    canOperate() {
      return !this.currentUser || ['ADMIN', 'ENGINEER', 'OPERATOR'].includes(this.currentUser.role);
    },

    syncEditorPermissions() {
      const ro = this.currentUser && !['ADMIN', 'ENGINEER'].includes(this.currentUser.role);
      if (blockCM) blockCM.setOption('readOnly', ro);
      if (halCM) halCM.setOption('readOnly', ro);
    },

    currentEngineObj() {
      return this.aiEngineList.find(e => e.id === this.selAiEngine) || this.aiEngineList[0];
    },

    currentEngineStatus(engId) {
      const st = (this.state.ai_engine_statuses && this.state.ai_engine_statuses[engId]) || null;
      return st || { installed: false, badge: 'CHECKING', status_text: 'Checking...', version: '', local_models: [] };
    },

    async pullOrInstallAi(actionType = 'update') {
      this.aiPullBusy = true;
      this.aiPullMsg = 'Executing engine task...';
      const res = await this.apiPost('/api/ai/pull', { ...this.aiForm, engine_type: this.selAiEngine, action: actionType });
      this.aiPullBusy = false;
      if (res.statuses) this.state.ai_engine_statuses = res.statuses;
      this.aiPullMsg = res.ok ? res.message : ('Error: ' + res.error);
    },

    showToast(msg, tone = 'green') {
      const normTone = (tone === 'error' || tone === 'coral' || tone === 'red')
        ? 'coral'
        : ((tone === 'warn' || tone === 'amber') ? 'amber' : ((tone === 'info' || tone === 'cyan') ? 'cyan' : 'green'));
      this.appToast = { msg: String(msg || ''), tone: normTone };
      if (this._toastTimer) clearTimeout(this._toastTimer);
      this._toastTimer = setTimeout(() => { this.appToast = null; }, 3800);
    },

    askConfirm(message, onConfirm, title = 'Confirm Action', confirmText = 'Confirm', opts = null) {
      const extra = (opts && typeof opts === 'object') ? opts : {};
      this.confirmModal = {
        open: true,
        title: title || extra.title || 'Confirm Action',
        message: String(message || extra.message || 'Are you sure?'),
        confirmText: confirmText || extra.confirmText || 'Confirm',
        onConfirm: typeof onConfirm === 'function' ? onConfirm : null,
        previewItems: Array.isArray(extra.previewItems) ? extra.previewItems : [],
        previewMoreCount: Math.max(0, Number(extra.previewMoreCount || 0)),
        warnings: Array.isArray(extra.warnings) ? extra.warnings : [],
        checkboxLabel: extra.checkboxLabel ? String(extra.checkboxLabel) : '',
        checkboxChecked: extra.checkboxChecked !== undefined ? Boolean(extra.checkboxChecked) : false,
        isDeleting: false,
        _eventSettled: false
      };

      // Arm key handling after synchronous click/key propagation finishes, and focus Confirm button in rAF
      setTimeout(() => {
        if (this.confirmModal && this.confirmModal.open) {
          this.confirmModal._eventSettled = true;
        }
      }, 0);
      if (typeof requestAnimationFrame === 'function') {
        requestAnimationFrame(() => {
          if (!this.confirmModal || !this.confirmModal.open) return;
          this.confirmModal._eventSettled = true;
          const focusPrimary = () => {
            if (!this.confirmModal || !this.confirmModal.open) return;
            const btn = document.getElementById('mech-confirm-ok-btn');
            if (btn && btn.offsetParent !== null) {
              btn.focus({ preventScroll: true });
            } else if (btn) {
              requestAnimationFrame(() => {
                if (this.confirmModal && this.confirmModal.open) {
                  btn.focus({ preventScroll: true });
                }
              });
            }
          };
          focusPrimary();
        });
      }
    },

    cancelConfirmModal() {
      if (!this.confirmModal || this.confirmModal.isDeleting) return;
      this.confirmModal.open = false;
    },

    handleConfirmModalKeydown(e) {
      if (!this.confirmModal || !this.confirmModal.open) return;
      if (!this.confirmModal._eventSettled) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        if (typeof e.stopImmediatePropagation === 'function') e.stopImmediatePropagation();
        this.cancelConfirmModal();
        return;
      }
      if (e.key === 'Enter') {
        if (e.isComposing || e.keyCode === 229) return;
        const active = (typeof document !== 'undefined') ? document.activeElement : null;
        if (active) {
          if (active.id === 'mech-confirm-cancel-btn' || (typeof active.hasAttribute === 'function' && active.hasAttribute('data-confirm-cancel'))) {
            e.preventDefault();
            e.stopPropagation();
            if (typeof e.stopImmediatePropagation === 'function') e.stopImmediatePropagation();
            this.cancelConfirmModal();
            return;
          }
          const tag = String(active.tagName || '').toUpperCase();
          const inpType = String(active.type || '').toLowerCase();
          if (tag === 'TEXTAREA' || (tag === 'INPUT' && !['checkbox', 'radio', 'button', 'submit'].includes(inpType))) {
            return;
          }
        }
        e.preventDefault();
        e.stopPropagation();
        if (typeof e.stopImmediatePropagation === 'function') e.stopImmediatePropagation();
        this.runConfirmModal();
      }
    },

    async runConfirmModal() {
      if (!this.confirmModal || !this.confirmModal.open || this.confirmModal.isDeleting) return;
      this.confirmModal.isDeleting = true;
      const fn = this.confirmModal.onConfirm;
      const checked = Boolean(this.confirmModal.checkboxChecked);
      try {
        if (typeof fn === 'function') {
          await fn({ checkboxChecked: checked });
        }
      } finally {
        if (this.confirmModal) {
          this.confirmModal.isDeleting = false;
          this.confirmModal.open = false;
        }
      }
    },

    refreshState() {
      return this.fetchFullState(false);
    },

    broadcastStudioUpdate(type = 'state_updated', detail = {}) {
      const msg = { type, source: this.popoutMode || 'main', detail, ts: Date.now() };
      if (this.syncChannel) {
        try { this.syncChannel.postMessage(msg); } catch (e) {}
      }
      if (this.studioBus) {
        try { this.studioBus.postMessage(msg); } catch (e) {}
      }
      try {
        localStorage.setItem('mech_studio_sync_evt', JSON.stringify(msg));
      } catch (e) {}
    },

    activeModuleTitle() {
      if (this.activeTab === 'home') return 'All Modules';
      if (this.activeTab === 'studio') return 'Function Blocks';
      if (this.activeTab === 'gvl') return 'Globals & Watchers';
      if (this.activeTab === 'tasks') return 'Master Tasks';
      if (this.activeTab === 'control') return 'PID & Control Loops';
      if (this.activeTab === 'sequences') return 'Sequences & Interlocks';
      if (this.activeTab === 'scope') return 'MechScope 1 kHz';
      if (this.activeTab === 'patchbay') return 'Hardware Patchbay';
      if (this.activeTab === 'hmi') return 'HMI Builder';
      if (this.activeTab === 'hal') {
        if (this.halSubView === 'dio') return 'Digital I/O & Relays';
        if (this.halSubView === 'ports') return 'Hardware Matrix';
        return 'HAL Drivers (C++/D)';
      }
      if (this.activeTab === 'databases') return 'Database Connectors';
      if (this.activeTab === 'devices') {
        if (this.devCategory === 'db') return 'Database Connectors';
        if (this.devCategory === 'api') return 'Web APIs';
        return 'Snap-On Modules';
      }
      if (this.activeTab === 'terminal') return this.termSubView === 'cartridge' ? 'Cartridge / Backup' : 'Web Terminal';
      if (this.activeTab === 'portal') return 'Users & Access';
      return 'Function Blocks';
    },

    activeBreadcrumb() {
      return this.activeModuleTitle();
    },

    currentModuleId() {
      if (this.activeTab === 'studio') return 'mod_blocks';
      if (this.activeTab === 'gvl') return 'mod_gvl';
      if (this.activeTab === 'tasks') return 'mod_tasks';
      if (this.activeTab === 'control') return 'mod_control';
      if (this.activeTab === 'sequences') return 'mod_sequences';
      if (this.activeTab === 'scope') return 'mod_scope';
      if (this.activeTab === 'patchbay') return 'mod_patchbay';
      if (this.activeTab === 'hmi') return 'mod_hmi';
      if (this.activeTab === 'hal') {
        if (this.halSubView === 'dio') return 'mod_dio';
        if (this.halSubView === 'ports') return 'mod_bus';
        return 'mod_hal_drv';
      }
      if (this.activeTab === 'databases') return 'mod_db_conn';
      if (this.activeTab === 'devices') {
        if (this.devCategory === 'db') return 'mod_db_conn';
        if (this.devCategory === 'api') return 'mod_web_fleet_api';
        return 'mod_field_devs';
      }
      if (this.activeTab === 'terminal') return this.termSubView === 'cartridge' ? 'mod_cart' : 'mod_term';
      if (this.activeTab === 'portal') return 'mod_rbac';
      return 'mod_blocks';
    },

    applianceModules(domain = 'ALL') {
      const blocks = (this.state.blocks || []).length;
      const uGlobals = this.userGlobals ? this.userGlobals().length : (this.state.globals || []).length;
      const watchers = (this.state.watchers || []).length;
      const tasks = (this.state.tasks || []);
      const firstTask = tasks[0];
      const taskSummary = tasks.length
        ? `${tasks.length} Task${tasks.length > 1 ? 's' : ''} @ ${firstTask ? (firstTask.rate_val || 1) + (firstTask.display_unit || 's') : '1000ms'}`
        : '0 Tasks';
      const hmiTabs = (this.hmiCfg ? (this.hmiCfg().tabs || []).length : 3);
      const hmiRun = Boolean((this.state.hmi_telemetry && this.state.hmi_telemetry.running) || (this.hmiCfg && this.hmiCfg().running));
      const ioPoints = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points.length : 8;
      const ioMode = (this.state.hal_io && this.state.hal_io.mode) ? this.state.hal_io.mode : 'VIRTUAL_HAL';
      const nics = (this.state.system_hw && Array.isArray(this.state.system_hw.interfaces)) ? this.state.system_hw.interfaces.length : 1;
      const allocs = (this.state.allocations || []).length;
      const allDevs = (this.state.devices || []);
      const hwDevs = allDevs.filter(d => this.isHwProto ? this.isHwProto(d.protocol) : true).length;
      const dbDevs = allDevs.filter(d => this.isDbProto ? this.isDbProto(d.protocol) : false).length;
      const apiDevs = allDevs.filter(d => this.isApiProto ? this.isApiProto(d.protocol) : false).length;
      const halDrvs = (this.state.hal_primitives || []).length;
      const cartCount = (this.state.cartridge_info && Array.isArray(this.state.cartridge_info.cartridges)) ? this.state.cartridge_info.cartridges.length : 1;
      const usrCount = (this.state.users || []).length || 1;

      const list = [
        // 1. CONTROL & AUTOMATION (Exact Order: Function Blocks, Globals & Watchers, Master Tasks, PID & Control Loops, Sequences & Interlocks, MechScope 1 kHz)
        {
          id: 'mod_blocks', domain: 'CONTROL', title: 'Function Blocks',
          subtitle: 'Function Block Directory, typed parameters & multi-monitor Pop-Out Code Studio (Dlang Native .d & C++17 .cpp).',
          badge: `${blocks} Active Blocks`, badgeTone: 'cyan', accent: 'border-l-gh-cyan',
          iconBg: 'bg-cyan-500/10 border border-cyan-500/20 group-hover:bg-cyan-500/20 group-hover:border-cyan-400/40 group-hover:scale-105',
          tab: 'studio', popout: { mode: 'block', name: (this.selBlock || ((this.state.blocks && this.state.blocks[0]) ? this.state.blocks[0].name : 'thermostat_ctrl')) },
          icon: `<svg class="w-5 h-5 text-cyan-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="16 18 22 12 16 6"/><polyline points="8 6 2 12 8 18"/><line x1="14" y1="4" x2="10" y2="20"/></svg>`
        },
        {
          id: 'mod_gvl', domain: 'CONTROL', title: 'Globals & Watchers',
          subtitle: 'Retentive PLC process tags (g.*), boot initial setpoints, system telemetry filter & reactive edge watchers.',
          badge: `${uGlobals} Globals • ${watchers} Watchers`, badgeTone: 'green', accent: 'border-l-gh-green',
          iconBg: 'bg-blue-500/10 border border-blue-500/20 group-hover:bg-blue-500/20 group-hover:border-blue-400/40 group-hover:scale-105',
          tab: 'gvl', popout: { mode: 'gvl', name: '' },
          icon: `<svg class="w-5 h-5 text-blue-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 5v14c0 1.66 3.58 3 8 3s8-1.34 8-3V5"/><path d="M4 12c0 1.66 3.58 3 8 3s8-1.34 8-3"/></svg>`
        },
        {
          id: 'mod_tasks', domain: 'CONTROL', title: 'Master Tasks',
          subtitle: 'Deterministic cyclic scan loops (ms/sec), priority ordering & watchdog fault recovery.',
          badge: taskSummary, badgeTone: 'amber', accent: 'border-l-gh-amber',
          iconBg: 'bg-sky-500/10 border border-sky-500/20 group-hover:bg-sky-500/20 group-hover:border-sky-400/40 group-hover:scale-105',
          tab: 'tasks', popout: null,
          icon: `<svg class="w-5 h-5 text-sky-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="9"/><polyline points="12 7 12 12 15.5 14"/></svg>`
        },
        {
          id: 'mod_control', domain: 'CONTROL', title: 'PID & Control Loops',
          subtitle: 'Stateful multi-stage ramp/soak & polynomial setpoint profiles, anti-windup PID loops, slew limiters & SSR window drivers (ctrl.*).',
          badge: `${(this.state.controllers || []).length || 4} Control Loops`, badgeTone: 'cyan', accent: 'border-l-gh-cyan',
          iconBg: 'bg-cyan-500/10 border border-cyan-500/20 group-hover:bg-cyan-500/20 group-hover:border-cyan-400/40 group-hover:scale-105',
          tab: 'control', popout: null,
          icon: `<svg class="w-5 h-5 text-cyan-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M3 17c3 0 4-10 7-10s4 10 7 10 4-6 4-6"/><line x1="3" y1="21" x2="21" y2="21"/><line x1="3" y1="3" x2="3" y2="21"/></svg>`
        },
        {
          id: 'mod_sequences', domain: 'CONTROL', title: 'Sequences & Interlocks',
          subtitle: 'Master Hardware Safety Interlock Matrix, Tabular Machine State Sequence Sheet, Flight Recorder & SIM DRY-RUN Workbench.',
          badge: Boolean(this.state && this.state.sim_mode) ? 'SIM DRY-RUN' : '1 kHz RT GUARD', badgeTone: Boolean(this.state && this.state.sim_mode) ? 'amber' : 'green', accent: 'border-l-gh-green',
          iconBg: 'bg-emerald-500/10 border border-emerald-500/20 group-hover:bg-emerald-500/20 group-hover:border-emerald-400/40 group-hover:scale-105',
          tab: 'sequences', popout: null,
          icon: `<svg class="w-5 h-5 text-emerald-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/></svg>`
        },
        {
          id: 'mod_scope', domain: 'CONTROL', title: 'MechScope 1 kHz',
          subtitle: '8-Channel 1 kHz lock-free /dev/shm/mech_gvl digital oscilloscope with Free-Run, Edge & On-Fault triggers.',
          badge: '8 CH • 4096 PTS', badgeTone: 'cyan', accent: 'border-l-gh-cyan',
          iconBg: 'bg-cyan-500/10 border border-cyan-500/20 group-hover:bg-cyan-500/20 group-hover:border-cyan-400/40 group-hover:scale-105',
          tab: 'scope', popout: null,
          icon: `<svg class="w-5 h-5 text-cyan-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="2 12 6 12 9 4 13 20 16 9 19 12 22 12"/></svg>`
        },

        // 2. FIELD I/O & HMI (Exact Order: Hardware Patchbay, HMI Builder, Digital I/O & Relays, Hardware Matrix, HAL Drivers (C++/D))
        {
          id: 'mod_patchbay', domain: 'HMI_HW', title: 'Hardware Patchbay',
          subtitle: 'Multi-sheet visual wiring canvas unifying EtherCAT drives, MechLink P1AM racks, Mech-Mini nodes, Onboard DIO & AxisSupervisor.',
          badge: `${Boolean(this.state && this.state.ecat_bus_up) ? 'ECAT OP' : 'MULTI-SHEET'} • AXIS SUP`, badgeTone: Boolean(this.state && this.state.ecat_bus_up) ? 'green' : 'amber', accent: 'border-l-gh-amber',
          iconBg: 'bg-amber-500/10 border border-amber-500/20 group-hover:bg-amber-500/20 group-hover:border-amber-400/40 group-hover:scale-105',
          tab: 'patchbay', popout: null,
          icon: `<svg class="w-5 h-5 text-amber-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="5" cy="7" r="2.5"/><circle cx="5" cy="17" r="2.5"/><rect x="14" y="5" width="7" height="14" rx="2"/><path d="M7.5 7h3.5a2 2 0 0 1 2 2v1h1"/><path d="M7.5 17h3.5a2 2 0 0 0 2-2v-1h1"/></svg>`
        },
        {
          id: 'mod_hmi', domain: 'HMI_HW', title: 'HMI Builder',
          subtitle: '60 FPS native touchscreen WYSIWYG canvas, Web HMI (:12001), Cut-List / Job Queue manager & Boot-to-Glass.',
          badge: `${hmiTabs} HMI Tabs • ${hmiRun ? 'RUNNING' : 'WEB :' + (this.state.webapp?.port || 12001)}`, badgeTone: hmiRun ? 'green' : 'purple', accent: 'border-l-gh-purple',
          iconBg: 'bg-emerald-500/10 border border-emerald-500/20 group-hover:bg-emerald-500/20 group-hover:border-emerald-400/40 group-hover:scale-105',
          tab: 'hmi', popout: { mode: 'hmi', name: '' },
          icon: `<svg class="w-5 h-5 text-emerald-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="2" y="3" width="20" height="14" rx="2"/><line x1="8" y1="21" x2="16" y2="21"/><line x1="12" y1="17" x2="12" y2="21"/></svg>`
        },
        {
          id: 'mod_dio', domain: 'HMI_HW', title: 'Digital I/O & Relays',
          subtitle: 'Interactive DO_0..DO_N relay coils, DI_0..DI_N opto-isolated sensor inputs, live simulation & host CPU/thermal health.',
          badge: `${ioPoints} I/O Points • ${ioMode}`, badgeTone: 'green', accent: 'border-l-gh-green',
          iconBg: 'bg-teal-500/10 border border-teal-500/20 group-hover:bg-teal-500/20 group-hover:border-teal-400/40 group-hover:scale-105',
          tab: 'hal', sub: 'dio', popout: null,
          icon: `<svg class="w-5 h-5 text-teal-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="6" y="6" width="12" height="12" rx="2"/><rect x="9" y="9" width="6" height="6"/><path d="M9 2v4M15 2v4M9 18v4M15 18v4M2 9h4M2 15h4M18 9h4M18 15h4"/></svg>`
        },
        {
          id: 'mod_bus', domain: 'HMI_HW', title: 'Hardware Matrix',
          subtitle: 'Physical Ethernet NICs, RS-232/485 UART serial ports, SocketCAN buses, USB controllers & hardware role bindings.',
          badge: `${nics} NICs • ${allocs} Bound`, badgeTone: 'cyan', accent: 'border-l-gh-cyan',
          iconBg: 'bg-emerald-500/10 border border-emerald-500/20 group-hover:bg-emerald-500/20 group-hover:border-emerald-400/40 group-hover:scale-105',
          tab: 'hal', sub: 'ports', popout: null,
          icon: `<svg class="w-5 h-5 text-emerald-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="2" y="6" width="20" height="12" rx="2"/><path d="M6 10h2M11 10h2M16 10h2M6 14h12"/></svg>`
        },
        {
          id: 'mod_hal_drv', domain: 'HMI_HW', title: 'HAL Drivers (C++/D)',
          subtitle: 'Low-level hardware abstraction primitives (hal.*) with Karbon 300, Dell Edge 3001 & P1AM PLC driver templates.',
          badge: `${halDrvs} HAL Drivers`, badgeTone: 'amber', accent: 'border-l-gh-amber',
          iconBg: 'bg-teal-500/10 border border-teal-500/20 group-hover:bg-teal-500/20 group-hover:border-teal-400/40 group-hover:scale-105',
          tab: 'hal', sub: 'driver', popout: { mode: 'hal_driver', name: (this.selHal || ((this.state.hal_primitives && this.state.hal_primitives[0]) ? this.state.hal_primitives[0].name : '')) },
          icon: `<svg class="w-5 h-5 text-teal-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></svg>`
        },

        // 3. DATA & INTEGRATIONS (Exact Order: Database Connectors, Web APIs)
        {
          id: 'mod_db_conn', domain: 'DATA_INT', title: 'Database Connectors',
          subtitle: 'SQLite WAL Historian, MariaDB, PostgreSQL & Valkey/Redis connectors with Auto-Historian logger & SQL Studio.',
          badge: `${dbDevs} DB Connectors`, badgeTone: 'cyan', accent: 'border-l-gh-cyan',
          iconBg: 'bg-cyan-500/10 border border-cyan-500/20 group-hover:bg-cyan-500/20 group-hover:border-cyan-400/40 group-hover:scale-105',
          tab: 'devices', devSub: 'db', popout: null,
          icon: `<svg class="w-5 h-5 text-cyan-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 5v14c0 1.66 3.58 3 8 3s8-1.34 8-3V5"/><path d="M4 12c0 1.66 3.58 3 8 3s8-1.34 8-3"/></svg>`
        },
        {
          id: 'mod_web_fleet_api', domain: 'DATA_INT', title: 'Web APIs',
          subtitle: 'Outbound HTTP/REST Webhooks, external service integrations & Inbound REST / Fleet API Keys inspector.',
          badge: `${apiDevs} Webhooks • REST`, badgeTone: 'purple', accent: 'border-l-gh-purple',
          iconBg: 'bg-purple-500/10 border border-purple-500/20 group-hover:bg-purple-500/20 group-hover:border-purple-400/40 group-hover:scale-105',
          tab: 'devices', devSub: 'api', popout: null,
          icon: `<svg class="w-5 h-5 text-purple-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="9"/><line x1="3.6" y1="9" x2="20.4" y2="9"/><line x1="3.6" y1="15" x2="20.4" y2="15"/><path d="M11.5 3a17 17 0 0 0 0 18"/><path d="M12.5 3a17 17 0 0 1 0 18"/></svg>`
        },

        // 4. APPLIANCE & SYSTEM (Exact Order: Snap-On Modules, Cartridge / Backup, Web Terminal, Users & Access)
        {
          id: 'mod_field_devs', domain: 'SYS_SEC', title: 'Snap-On Modules',
          subtitle: 'Appliance Debian packages & systemd daemons (mech-studio, mech-ethercat, mech-com, mech-historian, mech-manager, mech-driver) + Field Devices.',
          badge: `${hwDevs} Devices • Systemd`, badgeTone: 'amber', accent: 'border-l-gh-amber',
          iconBg: 'bg-amber-500/10 border border-amber-500/20 group-hover:bg-amber-500/20 group-hover:border-amber-400/40 group-hover:scale-105',
          tab: 'devices', devSub: 'hardware', popout: { mode: 'device', name: (this.selDevice || ((allDevs.find(d => this.isHwProto ? this.isHwProto(d.protocol) : true) || {}).name || '')) },
          icon: `<svg class="w-5 h-5 text-amber-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="2 12 6 12 9 4 15 20 18 12 22 12"/><circle cx="4" cy="12" r="1.5"/><circle cx="20" cy="12" r="1.5"/></svg>`
        },
        {
          id: 'mod_cart', domain: 'SYS_SEC', title: 'Cartridge / Backup',
          subtitle: 'One-click portable .mech_cartridge.json appliance snapshots, .sqlite machine cloning & durable boot pinning.',
          badge: `${cartCount} Cartridges`, badgeTone: 'green', accent: 'border-l-gh-green',
          iconBg: 'bg-amber-500/10 border border-amber-500/20 group-hover:bg-amber-500/20 group-hover:border-amber-400/40 group-hover:scale-105',
          tab: 'terminal', sub: 'cartridge', popout: null,
          icon: `<svg class="w-5 h-5 text-amber-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M19 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h11l5 5v11a2 2 0 0 1-2 2z"/><polyline points="17 21 17 13 7 13 7 21"/><polyline points="7 3 7 8 15 8"/></svg>`
        },
        {
          id: 'mod_term', domain: 'SYS_SEC', title: 'Web Terminal',
          subtitle: 'Authenticated Linux bash shell console, system network/process diagnostics & warm engine restart controls.',
          badge: `bash • LDC2 Native`, badgeTone: 'amber', accent: 'border-l-gh-amber',
          iconBg: 'bg-amber-500/10 border border-amber-500/20 group-hover:bg-amber-500/20 group-hover:border-amber-400/40 group-hover:scale-105',
          tab: 'terminal', sub: 'shell', popout: null,
          icon: `<svg class="w-5 h-5 text-amber-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="4 17 10 11 4 5"/><line x1="12" y1="19" x2="20" y2="19"/></svg>`
        },
        {
          id: 'mod_rbac', domain: 'SYS_SEC', title: 'Users & Access',
          subtitle: 'PBKDF2-SHA256 operator/engineer/admin role gate, Fleet RPC API keys, permission matrix & security audit log.',
          badge: `${usrCount} Users • RBAC`, badgeTone: 'purple', accent: 'border-l-gh-purple',
          iconBg: 'bg-amber-500/10 border border-amber-500/20 group-hover:bg-amber-500/20 group-hover:border-amber-400/40 group-hover:scale-105',
          tab: 'portal', popout: null,
          icon: `<svg class="w-5 h-5 text-amber-400" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg>`
        }
      ];

      if (domain === 'ALL') return list;
      if (domain === 'DATA_AI') return list.filter(m => m.domain === 'DATA_INT');
      if (domain === 'EDGE_SYS') return list.filter(m => m.domain === 'DATA_INT' || m.domain === 'SYS_SEC');
      return list.filter(m => m.domain === domain);
    },

    isAiModuleEnabled() {
      return false;
    },

    async toggleGlobalSimMode() {
      if (this.canOperate && !this.canOperate()) return;
      const next = !(this.state && this.state.sim_mode);
      const res = await this.apiPost('/api/sim/mode', { enabled: next });
      if (res && res.ok) {
        if (this.state) this.state.sim_mode = Boolean(res.sim_mode !== undefined ? res.sim_mode : next);
        this.showToast(next ? '⚡ SIM DRY-RUN Enabled (Physical outputs clamped safe-off)' : '● LIVE HW Mode Active', next ? 'amber' : 'green');
      } else if (res && res.error) {
        this.showToast(res.error, 'coral');
      }
    },

    axesDockCount() {
      if (Array.isArray(this.pbAxes) && this.pbAxes.length > 0) {
        return this.pbAxes.length;
      }
      const globals = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      const axNames = new Set();
      globals.forEach(g => {
        if (!g) return;
        if (String(g.family || '').toUpperCase() === 'AXIS') {
          const nm = String(g.name || '');
          const dot = nm.indexOf('.');
          if (dot > 0) axNames.add(nm.slice(0, dot).toUpperCase());
        }
      });
      if (axNames.size > 0) return axNames.size;
      const sc = this.motionSlaveCount();
      return sc > 0 ? sc : this.motionAxisIndices().length;
    },

    closeMotionDock() {
      if (!this.motionDockOpen) return;
      this.motionDockOpen = false;
      this.motionStopJog();
    },

    // =========================================================================
    // Bottom Dock Bar — Motion Move Card & ManualLease Arbitration Helpers
    // =========================================================================
    motionAxisIndices() {
      const globals = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      const found = new Set([0]);
      globals.forEach(g => {
        if (!g) return;
        const fam = String(g.family || '').toUpperCase();
        const nm = String(g.name || '');
        if (fam === 'MOTION') {
          const m = nm.match(/^AXIS(\d+)\./i);
          if (m) found.add(Number(m[1]));
        }
      });
      return Array.from(found).sort((a, b) => a - b);
    },

    motionTagShort(sfx) {
      const ax = Math.max(0, Math.round(Number(this.motionDockAxis || 0)));
      return `AXIS${ax}.${sfx}`;
    },

    motionGetRaw(shortName, fallback = null) {
      const full = `MOTION.${shortName}`;
      const tele = (this.state && this.state.globals_telemetry) ? this.state.globals_telemetry : null;
      if (tele) {
        if (tele[full] !== undefined && tele[full] !== null) {
          return typeof tele[full] === 'object' ? (tele[full].live_value ?? tele[full].value ?? fallback) : tele[full];
        }
      }
      const globals = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      for (let i = 0; i < globals.length; i++) {
        const g = globals[i];
        if (g && String(g.family || '').toUpperCase() === 'MOTION' && String(g.name || '') === shortName) {
          return g.live_value !== undefined ? g.live_value : (g.value_str !== undefined ? g.value_str : fallback);
        }
      }
      return fallback;
    },

    motionGetBool(shortName) {
      const v = this.motionGetRaw(shortName, false);
      if (typeof v === 'boolean') return v;
      const s = String(v ?? '').trim().toLowerCase();
      return s === '1' || s === 'true' || s === 'on';
    },

    motionGetNum(shortName, fallback = 0) {
      const v = this.motionGetRaw(shortName, fallback);
      const n = Number(v);
      return isNaN(n) ? fallback : n;
    },

    motionBusUp() {
      return Boolean((this.state && this.state.ecat_bus_up) || this.motionGetBool('ECAT.BusUp'));
    },

    motionSlaveCount() {
      const fromState = (this.state && this.state.ecat_slave_count !== undefined) ? Number(this.state.ecat_slave_count) : NaN;
      const fromTag = this.motionGetNum('ECAT.SlaveCount', 0);
      const best = (!isNaN(fromState) && fromState > 0) ? fromState : fromTag;
      return Math.max(0, Math.round(best || 0));
    },

    motionWkcActual() {
      const fromState = (this.state && this.state.ecat_wkc_actual !== undefined) ? Number(this.state.ecat_wkc_actual) : NaN;
      const fromTag = this.motionGetNum('ECAT.WkcActual', 0);
      return Math.max(0, Math.round((!isNaN(fromState) && fromState > 0) ? fromState : (fromTag || 0)));
    },

    motionWkcExpected() {
      const fromState = (this.state && this.state.ecat_wkc_expected !== undefined) ? Number(this.state.ecat_wkc_expected) : NaN;
      const fromTag = this.motionGetNum('ECAT.WkcExpected', 0);
      return Math.max(0, Math.round((!isNaN(fromState) && fromState > 0) ? fromState : (fromTag || 0)));
    },

    motionCycleJitterStr() {
      return Number(this.motionGetNum('ECAT.CycleJitterUs', 0) || 0).toFixed(1) + ' us';
    },

    motionAxisSwHex() {
      const sw = Math.max(0, Math.round(this.motionGetNum(this.motionTagShort('Statusword'), 0))) & 0xFFFF;
      return '0x' + sw.toString(16).toUpperCase().padStart(4, '0');
    },

    motionAxisErrHex() {
      const ec = Math.max(0, Math.round(this.motionGetNum(this.motionTagShort('ErrorCode'), 0))) & 0xFFFF;
      return '0x' + ec.toString(16).toUpperCase().padStart(4, '0');
    },

    motionAxisDs402State() {
      const sw = Math.max(0, Math.round(this.motionGetNum(this.motionTagShort('Statusword'), 0))) & 0xFFFF;
      if ((sw & 0x004F) === 0x0008) return 'FAULT';
      if ((sw & 0x006F) === 0x0027) return 'OP ENABLED';
      if ((sw & 0x006F) === 0x0023) return 'SWITCHED ON';
      if ((sw & 0x006F) === 0x0021) return 'READY (0x06)';
      if ((sw & 0x004F) === 0x0040) return 'SW ON DISABLED';
      if (this.motionGetBool(this.motionTagShort('Fault'))) return 'FAULT';
      if (this.motionGetBool(this.motionTagShort('Enabled'))) return 'OP ENABLED';
      if (this.motionGetBool(this.motionTagShort('Ready'))) return 'READY';
      return 'STANDBY';
    },

    async motionWriteValues(kvObj) {
      if (!this.canOperate || !this.canOperate()) return;
      const res = await this.apiPost('/api/gvl/set', { values: kvObj });
      if (res && !res.ok && String(res.error || '').includes('not found')) {
        for (const [fullKey, val] of Object.entries(kvObj)) {
          const dot = fullKey.indexOf('.');
          const fam = dot > 0 ? fullKey.slice(0, dot) : 'MOTION';
          const nm = dot > 0 ? fullKey.slice(dot + 1) : fullKey;
          const sfx = nm.includes('.') ? nm.slice(nm.lastIndexOf('.') + 1) : nm;
          const isBool = (typeof val === 'boolean' || sfx === 'ManualLease' || sfx === 'Enable' || sfx === 'FaultReset' || sfx === 'JogFwd' || sfx === 'JogRev' || sfx === 'MoveAbs' || sfx === 'QuickStop' || sfx === 'Out1Cmd' || sfx === 'Out2Cmd');
          await this.apiPost('/api/global/save', {
            family: fam,
            name: nm,
            var_type: isBool ? 'bool' : ((sfx === 'Mode' || sfx === 'DoutMask') ? 'int' : 'float'),
            value_str: isBool ? ((val === true || val === 1 || val === '1' || val === 'true') ? 'true' : 'false') : String(val),
            access_scope: 'read_write',
            persistent: 0
          });
        }
      }
      if (res && res.ok && this.state) {
        if (!this.state.globals_telemetry) this.state.globals_telemetry = {};
        for (const [fullKey, val] of Object.entries(kvObj)) {
          if (this.state.globals_telemetry[fullKey] && typeof this.state.globals_telemetry[fullKey] === 'object') {
            this.state.globals_telemetry[fullKey].live_value = val;
            this.state.globals_telemetry[fullKey].value = String(val);
          } else {
            this.state.globals_telemetry[fullKey] = { live_value: val, value: String(val) };
          }
        }
        setTimeout(() => {
          if (typeof this.fetchTelemetry === 'function') this.fetchTelemetry();
        }, 60);
      }
      return res;
    },

    toggleMotionDock() {
      this.motionDockOpen = !this.motionDockOpen;
      if (this.motionDockOpen) {
        const curJv = this.motionGetNum(this.motionTagShort('JogVel'), 2000);
        if (curJv > 0) this.motionJogVelDraft = curJv;
        this.motionTargetPosDraft = this.motionGetNum(this.motionTagShort('TargetPos'), 0);
      } else {
        this.motionStopJog();
      }
    },

    async motionToggleManualLease() {
      const tag = `MOTION.${this.motionTagShort('ManualLease')}`;
      const next = !this.motionGetBool(this.motionTagShort('ManualLease'));
      await this.motionWriteValues({ [tag]: next ? 1 : 0 });
    },

    async motionToggleEnable() {
      const pfx = `MOTION.AXIS${Math.max(0, Math.round(Number(this.motionDockAxis || 0)))}`;
      const next = !this.motionGetBool(this.motionTagShort('Enable'));
      if (!next) {
        await this.motionWriteValues({ [`${pfx}.JogFwd`]: 0, [`${pfx}.JogRev`]: 0, [`${pfx}.MoveAbs`]: 0, [`${pfx}.Enable`]: 0 });
      } else {
        await this.motionWriteValues({ [`${pfx}.QuickStop`]: 0, [`${pfx}.Enable`]: 1 });
      }
    },

    async motionPulseFaultReset() {
      const pfx = `MOTION.AXIS${Math.max(0, Math.round(Number(this.motionDockAxis || 0)))}`;
      await this.motionWriteValues({ [`${pfx}.FaultReset`]: 1 });
      setTimeout(() => {
        this.motionWriteValues({ [`${pfx}.FaultReset`]: 0 });
      }, 220);
    },

    async motionStartJog(dir) {
      if (!this.canOperate || !this.canOperate()) return;
      const pfx = `MOTION.AXIS${Math.max(0, Math.round(Number(this.motionDockAxis || 0)))}`;
      const jv = Math.min(250000, Math.max(50, Math.abs(Number(this.motionJogVelDraft || 2000))));
      this._motionActiveJogDir = dir > 0 ? 1 : -1;
      await this.motionWriteValues({
        [`${pfx}.MoveAbs`]: 0,
        [`${pfx}.Home`]: 0,
        [`${pfx}.QuickStop`]: 0,
        [`${pfx}.JogVel`]: jv,
        [`${pfx}.JogFwd`]: dir > 0 ? 1 : 0,
        [`${pfx}.JogRev`]: dir < 0 ? 1 : 0
      });
    },

    async motionStopJog() {
      if (this._motionActiveJogDir === 0) return;
      this._motionActiveJogDir = 0;
      const pfx = `MOTION.AXIS${Math.max(0, Math.round(Number(this.motionDockAxis || 0)))}`;
      await this.motionWriteValues({ [`${pfx}.JogFwd`]: 0, [`${pfx}.JogRev`]: 0 });
    },

    async motionGoTarget() {
      if (this.canOperate && !this.canOperate()) return;
      const pfx = `MOTION.AXIS${Math.max(0, Math.round(Number(this.motionDockAxis || 0)))}`;
      const tgt = Number(this.motionTargetPosDraft || 0);
      this._motionPulseCmd = 'go';
      await this.motionWriteValues({
        [`${pfx}.JogFwd`]: 0,
        [`${pfx}.JogRev`]: 0,
        [`${pfx}.Home`]: 0,
        [`${pfx}.QuickStop`]: 0,
        [`${pfx}.TargetPos`]: isNaN(tgt) ? 0 : tgt,
        [`${pfx}.MoveAbs`]: 1
      });
      setTimeout(() => {
        if (this._motionPulseCmd === 'go') this._motionPulseCmd = '';
        this.motionWriteValues({ [`${pfx}.MoveAbs`]: 0 });
      }, 220);
    },

    async motionZeroHere() {
      if (this.canOperate && !this.canOperate()) return;
      const pfx = `MOTION.AXIS${Math.max(0, Math.round(Number(this.motionDockAxis || 0)))}`;
      this._motionPulseCmd = 'zero';
      await this.motionWriteValues({
        [`${pfx}.JogFwd`]: 0,
        [`${pfx}.JogRev`]: 0,
        [`${pfx}.MoveAbs`]: 0,
        [`${pfx}.QuickStop`]: 0,
        [`${pfx}.Home`]: 1
      });
      setTimeout(() => {
        if (this._motionPulseCmd === 'zero') this._motionPulseCmd = '';
        this.motionWriteValues({ [`${pfx}.Home`]: 0 });
      }, 220);
    },

    async motionToggleOut(outNum) {
      const pfx = `MOTION.AXIS${Math.max(0, Math.round(Number(this.motionDockAxis || 0)))}`;
      const cur1 = this.motionGetBool(this.motionTagShort('Out1')) || this.motionGetBool(this.motionTagShort('Out1Cmd'));
      const cur2 = this.motionGetBool(this.motionTagShort('Out2')) || this.motionGetBool(this.motionTagShort('Out2Cmd'));
      const next1 = outNum === 1 ? !cur1 : cur1;
      const next2 = outNum === 2 ? !cur2 : cur2;
      const nextMask = (next1 ? 1 : 0) | (next2 ? 2 : 0);
      await this.motionWriteValues({
        [`${pfx}.Out1Cmd`]: next1 ? 1 : 0,
        [`${pfx}.Out2Cmd`]: next2 ? 1 : 0,
        [`${pfx}.DoutMask`]: nextMask
      });
    },

    openApplianceModuleById(modId) {
      return this.openApplianceModule(modId);
    },

    openApplianceModule(mod) {
      if (!mod) return;
      if (typeof mod === 'string') {
        const key = mod.trim();
        const aliasMap = {
          hal_gpio: 'mod_dio',
          hal_dio: 'mod_dio',
          dio: 'mod_dio',
          hal_ports: 'mod_bus',
          hal_matrix: 'mod_bus',
          ports: 'mod_bus',
          hal_driver: 'mod_hal_drv',
          hal_drivers: 'mod_hal_drv',
          field_devices: 'mod_field_devs',
          devices: 'mod_field_devs',
          snapon: 'mod_field_devs',
          snap_on: 'mod_field_devs',
          db: 'mod_db_conn',
          databases: 'mod_db_conn',
          api: 'mod_web_fleet_api',
          apis: 'mod_web_fleet_api',
          cartridge: 'mod_cart',
          terminal: 'mod_term',
          users: 'mod_rbac',
          rbac: 'mod_rbac',
          control: 'mod_control',
          pid: 'mod_control',
          sequences: 'mod_sequences',
          patchbay: 'mod_patchbay',
          hardware_patchbay: 'mod_patchbay'
        };
        const resolvedId = aliasMap[key] || key;
        const found = this.applianceModules('ALL').find(m => m.id === resolvedId || m.tab === resolvedId);
        if (found) {
          mod = found;
        } else {
          this.switchTab(resolvedId);
          return;
        }
      }
      if (this.lastActiveByDomain && mod.domain) {
        this.lastActiveByDomain[mod.domain] = mod.id;
      }
      if (mod.tab === 'hal' && mod.sub) {
        this.halSubView = mod.sub;
        this.switchTab('hal');
        if (mod.sub === 'driver' && this.state && Array.isArray(this.state.hal_primitives) && this.state.hal_primitives.length) {
          const cur = this.state.hal_primitives.find(h => h.name === this.selHal) || this.state.hal_primitives[0];
          if (cur) this.selectHal(cur, true);
          setTimeout(() => { if (typeof halCM !== 'undefined' && halCM) halCM.refresh(); }, 50);
        }
      } else if (mod.tab === 'devices' && mod.devSub) {
        this.switchTab('devices');
        if (typeof this.setDevSubTab === 'function') this.setDevSubTab(mod.devSub);
        else { this.devCategory = mod.devSub; this.devSubTab = mod.devSub; }
      } else if (mod.tab === 'terminal' && mod.sub) {
        this.termSubView = mod.sub;
        this.switchTab('terminal');
      } else {
        this.switchTab(mod.tab);
      }
    },

    popOutModule(modId) {
      const targetId = (typeof modId === 'object' && modId && modId.id) ? modId.id : (modId || this.currentModuleId());
      try {
        if (this.authToken) {
          localStorage.setItem('mech_token', this.authToken);
          sessionStorage.setItem('mech_token', this.authToken);
        }
        if (this.currentUser) {
          const uJson = JSON.stringify(this.currentUser);
          localStorage.setItem('mech_user', uJson);
          sessionStorage.setItem('mech_user', uJson);
        }
      } catch (e) {}
      const params = new URLSearchParams();
      params.set('popout', 'module');
      params.set('tab', targetId);
      if (this.state && this.state.git_hash) params.set('v', this.state.git_hash);
      const origin = (typeof window !== 'undefined' && window.location && window.location.origin) ? window.location.origin : '';
      const hostKey = (typeof window !== 'undefined' && window.location && window.location.host) ? window.location.host : 'local';
      const url = `${origin}/?${params.toString()}`;
      const winName = `mech_module_${hostKey}_${targetId}`.replace(/[^a-zA-Z0-9_]/g, '_');
      const win = window.open(url, winName, 'popup=yes,width=1280,height=920,resizable=yes,scrollbars=yes');
      if (win) win.focus();
      return win;
    },

    openPopoutWindow(mode, name = '') {
      if (mode === 'module') {
        return this.popOutModule(name || this.currentModuleId());
      }
      try {
        if (this.authToken) {
          localStorage.setItem('mech_token', this.authToken);
          sessionStorage.setItem('mech_token', this.authToken);
        }
        if (this.currentUser) {
          const uJson = JSON.stringify(this.currentUser);
          localStorage.setItem('mech_user', uJson);
          sessionStorage.setItem('mech_user', uJson);
        }
      } catch (e) {}
      const params = new URLSearchParams();
      params.set('popout', mode);
      if (mode === 'device' && name) {
        params.set('device', name);
        params.set('name', name);
      } else if (name) {
        params.set('name', name);
      }
      if (this.state && this.state.git_hash) params.set('v', this.state.git_hash);
      const origin = (typeof window !== 'undefined' && window.location && window.location.origin) ? window.location.origin : '';
      const hostKey = (typeof window !== 'undefined' && window.location && window.location.host) ? window.location.host : 'local';
      const url = `${origin}/?${params.toString()}`;
      const winName = `mech_popout_${hostKey}_${mode}_${name || 'main'}`.replace(/[^a-zA-Z0-9_]/g, '_');
      const win = window.open(url, winName, 'popup=yes,width=1180,height=1200,resizable=yes,scrollbars=yes');
      if (win) win.focus();
      return win;
    },

    popOutCurrentView() {
      return this.popOutModule(this.currentModuleId());
    },

    openCmdPalette() {
      this.cmdQuery = '';
      this.cmdSelIdx = 0;
      this.cmdPaletteOpen = true;
      setTimeout(() => {
        const inp = document.getElementById('mech-cmd-palette-input');
        if (inp) inp.focus();
      }, 20);
    },

    closeCmdPalette() {
      this.cmdPaletteOpen = false;
    },

    cmdPaletteItems() {
      if (!this.cmdPaletteOpen) return [];
      const q = (this.cmdQuery || '').toLowerCase().trim();
      const items = [];

      // 1. Function Blocks (Edit in Pop-Out Studio or Open Directory)
      (this.state.blocks || []).forEach(b => {
        items.push({
          key: 'blk_pop_' + b.name,
          category: 'FUNCTION BLOCK',
          badgeColor: 'text-gh-cyan border-blue-500/30 bg-blue-500/10',
          title: `${b.name}()`,
          subtitle: `Family: ${b.family || 'GENERAL'} • ${b.block_type || 'DLANG'} • Task: ${b.task_name || 'NONE'}`,
          rightHint: '✎ Pop-Out Studio ↗',
          hasAlt: true,
          action: () => { this.openPopoutWindow('block', b.name); },
          altAction: () => { this.selectBlock(b); this.switchTab('studio'); },
          searchStr: `${b.name} ${b.family || ''} ${b.block_type || ''} ${b.description || ''} block studio code`
        });
      });

      // 2. Appliance Modules
      this.applianceModules('ALL').forEach(m => {
        items.push({
          key: 'mod_' + m.id,
          category: 'APPLIANCE MODULE',
          badgeColor: 'text-gh-purple border-purple-500/30 bg-purple-500/10',
          title: m.title,
          subtitle: m.subtitle,
          rightHint: m.badge,
          action: () => { this.openApplianceModule(m); },
          searchStr: `${m.title} ${m.subtitle} ${m.badge} module workspace`
        });
      });

      // 3. Global Variables (g.*)
      (this.state.globals || []).forEach(g => {
        const val = this.displayGvlVal ? this.displayGvlVal(g) : String(g.live_value ?? '');
        items.push({
          key: 'gvl_' + g.name,
          category: g.name.startsWith('sys_') ? 'SYSTEM GLOBAL' : 'USER GLOBAL',
          badgeColor: g.name.startsWith('sys_') ? 'text-gh-amber border-amber-500/30 bg-amber-500/10' : 'text-gh-green border-emerald-500/30 bg-emerald-500/10',
          title: `g.${g.name} = ${val}`,
          subtitle: `${g.var_type} • ${g.description || 'Global process variable'}`,
          rightHint: 'Inspect GVL →',
          action: () => {
            this.gvlTagFilter = g.name.startsWith('sys_') ? 'SYSTEM' : 'USER';
            this.selectGlobal(g);
            this.switchTab('gvl');
            setTimeout(() => window.dispatchEvent(new CustomEvent('open-gvl-modal', { detail: g })), 40);
          },
          searchStr: `g.${g.name} ${g.name} ${g.var_type} ${g.description || ''} global variable tag`
        });
      });

      // 4. HAL Drivers (hal.*)
      (this.state.hal_primitives || []).forEach(h => {
        items.push({
          key: 'hal_' + h.name,
          category: 'HAL DRIVER',
          badgeColor: 'text-gh-amber border-amber-500/30 bg-amber-500/10',
          title: `hal.${h.name}${h.signature || '()'}`,
          subtitle: `${h.hw_target} • ${h.description || 'HAL primitive'}`,
          rightHint: '✎ Pop-Out HAL ↗',
          action: () => { this.openPopoutWindow('hal_driver', h.name); },
          searchStr: `hal.${h.name} ${h.name} ${h.hw_target} ${h.description || ''} hal driver`
        });
      });

      // 5. Devices (USB, RS-232/422/485, Ethernet Peers)
      (this.state.devices || []).forEach(d => {
        if (this.isHwProto && !this.isHwProto(d.protocol)) return;
        const grp = (d.group_name || 'GENERAL').toUpperCase();
        const comm = this.inferCommMethod ? this.inferCommMethod(d) : (d.comm_method || 'ETHERNET');
        const ep = this.formatDeviceEndpointSummary ? this.formatDeviceEndpointSummary(d) : `${d.address || ''}:${d.port || ''}`;
        items.push({
          key: 'dev_' + d.name,
          category: `DEVICE · ${grp}`,
          badgeColor: 'text-gh-green border-emerald-500/30 bg-emerald-500/10',
          title: `${d.name} [${comm}]`,
          subtitle: `${ep} • ${d.description || 'Field / Fleet Device'}`,
          rightHint: '✎ Edit / Pop-Out ↗',
          hasAlt: true,
          action: () => {
            this.switchTab('devices');
            if (typeof this.setDevSubTab === 'function') this.setDevSubTab('hardware');
            if (typeof this.openDeviceWorkspace === 'function') this.openDeviceWorkspace(d);
            else if (typeof this.selectDevice === 'function') this.selectDevice(d);
          },
          altAction: () => { this.openPopoutWindow('device', d.name); },
          searchStr: `${d.name} ${grp} ${comm} ${d.protocol || ''} ${d.sub_protocol || ''} ${d.address || ''} ${d.port || ''} ${d.local_iface || ''} ${d.description || ''} device peer serial usb ethernet`
        });
      });

      if (!q) return items.slice(0, 18);
      return items.filter(it => it.searchStr.toLowerCase().includes(q)).slice(0, 24);
    },

    moveCmdSelection(delta) {
      const list = this.cmdPaletteItems();
      if (!list.length) { this.cmdSelIdx = 0; return; }
      this.cmdSelIdx = (this.cmdSelIdx + delta + list.length) % list.length;
    },

    execCmdItem(item = null) {
      const list = this.cmdPaletteItems();
      const chosen = item || list[this.cmdSelIdx] || list[0];
      this.closeCmdPalette();
      if (chosen && typeof chosen.action === 'function') chosen.action();
    },

    init() {
      window.__mechApp = this;
      const savedTheme = localStorage.getItem('mech_theme') || 'dark';
      this.applyThemeDom(savedTheme);

      // Parse Multi-Monitor Pop-Out Mode (?popout=module&tab=mod_dio, ?popout=block&name=thermostat_ctrl, ?popout=studio&block=thermostat_ctrl, etc.)
      try {
        const qs = new URLSearchParams(window.location.search);
        const rawPm = (qs.get('popout') || '').trim().toLowerCase();
        const pm = (rawPm === 'studio' && (qs.get('block') || qs.get('name'))) ? 'block' : rawPm;
        const pt = (qs.get('device') || qs.get('block') || qs.get('name') || qs.get('tab') || '').trim();
        const directMod = (qs.get('module') || '').trim();
        if (pm) {
          this.popoutMode = pm;
          this.popoutTarget = pt;
          if (pm === 'module') {
            this.openApplianceModule(pt || 'mod_blocks');
            document.title = `${this.activeModuleTitle()} — Mech Studio`;
          } else if (pm === 'device') {
            this.activeTab = 'devices';
            this.devCategory = 'hardware';
            this.devSubTab = 'hardware';
            this.devViewMode = 'workspace';
            this.rightDrawerOpen = false;
            this.showRightSidebar = false;
            if (pt) {
              this.selDevice = pt;
              this.devForm.name = pt;
              this.devForm.original_name = pt;
              this.devForm.orig_name = pt;
            }
            document.title = `Device Studio: ${pt || 'Device'} — Mech Studio`;
          } else if (pm === 'block') {
            this.activeTab = 'studio';
            this.studioViewMode = 'split';
            this.rightDrawerOpen = false;
            this.showRightSidebar = false;
            if (pt) {
              this.selBlock = pt;
              this.selectedBlock = pt;
              this.blkForm.name = pt;
              this.blkForm.original_name = pt;
              this.blockForm = this.blkForm;
              window.g_active_block_orig_name = pt;
            }
            document.title = `Studio: ${pt || 'Block'} — Mech Studio`;
          } else if (pm === 'hal_driver') {
            this.activeTab = 'hal';
            this.halSubView = 'driver';
            this.rightDrawerOpen = false;
            this.showRightSidebar = false;
            document.title = `HAL Studio: hal.${pt || 'driver'} — Mech Studio`;
          } else if (pm === 'hmi') {
            this.activeTab = 'hmi';
            const scrParam = qs.get('screen') || qs.get('tab');
            if (scrParam !== null && scrParam !== '' && !isNaN(Number(scrParam))) {
              this.hmiActiveTab = Number(scrParam);
            }
            if (qs.get('preview') === '1' || qs.get('mode') === 'run' || qs.get('screen') !== null) {
              this.rightDrawerOpen = false;
              this.showRightSidebar = false;
              setTimeout(() => { if (typeof this.openHmiPreview === 'function') this.openHmiPreview(); }, 250);
              document.title = `Operator HMI — Mech Studio`;
            } else {
              this.rightDrawerOpen = true;
              this.showRightSidebar = true;
              document.title = `HMI Builder — Mech Studio`;
            }
          } else if (pm === 'gvl') {
            this.activeTab = 'gvl';
            this.rightDrawerOpen = false;
            this.showRightSidebar = false;
            document.title = `Live GVL & Watchers Monitor — Mech Studio`;
          } else {
            this.openApplianceModule(pm);
            document.title = `${this.activeModuleTitle()} — Mech Studio`;
          }
        } else if (directMod) {
          this.openApplianceModule(directMod);
        } else {
          this.activeTab = 'studio';
        }
      } catch (e) {
        this.activeTab = 'studio';
      }

      // Cross-Window BroadcastChannel Synchronization + storage event fallback
      window.mechBroadcastSync = (type, detail) => this.broadcastStudioUpdate(type, detail);
      window.refreshState = () => this.refreshState();
      if (typeof BroadcastChannel !== 'undefined') {
        try {
          this.syncChannel = new BroadcastChannel('mech_studio_sync');
          this.syncChannel.onmessage = (ev) => {
            if (ev && ev.data && ev.data.type) {
              this.refreshState();
            }
          };
          this.studioBus = new BroadcastChannel('mech_studio_bus');
          this.studioBus.onmessage = (ev) => {
            if (ev && ev.data && ev.data.type) {
              this.refreshState();
            }
          };
        } catch (e) {}
      }
      window.addEventListener('storage', (ev) => {
        if (ev && ev.key === 'mech_studio_sync_evt' && ev.newValue) {
          this.refreshState();
        }
      });

      // Capture-phase keyboard handler for active Delete / Confirmation Cards (Enter to confirm, Esc to cancel)
      window.addEventListener('keydown', (e) => {
        this.handleConfirmModalKeydown(e);
      }, true);

      // Global Keyboard Shortcut: Ctrl+K / Cmd+K for Command Palette
      window.addEventListener('keydown', (e) => {
        if (this.confirmModal && this.confirmModal.open) return;
        if ((e.ctrlKey || e.metaKey) && (e.key === 'k' || e.key === 'K')) {
          e.preventDefault();
          if (this.cmdPaletteOpen) this.closeCmdPalette();
          else this.openCmdPalette();
        }
      });

      this.$nextTick(() => {
        const mechOverlay = {
          token: function(stream) {
            if (stream.match(/^\{[a-zA-Z0-9_.\[\]'"]+\}/)) return "mech-interp";
            if (stream.match(/^\b(string|String|bool|byte|ubyte|short|ushort|int|uint|long|ulong|float|double|real|char|wchar|dchar|void|auto|alias|enum|struct|class|interface|immutable|const|shared|__gshared|nothrow|size_t|ptrdiff_t)\b/)) return "mech-type";
            if (stream.match(/^\b(g|hal|dev|ctrl|proc|ai|lut|arr|df|db|ml|pid|curve|screen|usb0|serial0|serial1|can0|can1|eth0|eth1|eth2|wan0|inputs|result)\b(?=\.|\b)/)) return "mech-ns";
            if (stream.match(/^\b(call|include|call_block|mech_print|mech_printf|mech_log|jsonGetFloat|jsonGetStr|clockTime|clockTimeSec|clockDate|clockHour|clockMinute|clockSecond|clockDayOfWeek|timeIs|timeBetween|dateIs|os|sys|time|math|json|random|socket|platform|requests|psutil|subprocess|sqlite3)\b/)) return "mech-mod";
            if (stream.match(/^\b[a-zA-Z_][a-zA-Z0-9_]*(?=\s*\()/)) return "mech-fn";
            while (stream.next() != null && !stream.match(/^(\{[a-zA-Z0-9_.]|\b[a-zA-Z_])/, false)) {}
            return null;
          }
        };

        blockCM = CodeMirror.fromTextArea(document.getElementById('code-editor'), {
          mode: "text/x-c++src",
          theme: "github-dark",
          lineNumbers: true,
          styleActiveLine: true,
          matchBrackets: true,
          autoCloseBrackets: true,
          indentUnit: 4,
          tabSize: 4,
          extraKeys: {
            "Tab": (cm) => cm.replaceSelection("    ", "end"),
            "Ctrl-S": () => this.saveBlock(true),
            "Cmd-S": () => this.saveBlock(true),
            "Ctrl-Enter": () => this.runBlock()
          }
        });
        blockCM.addOverlay(mechOverlay);
        blockCM.on('cursorActivity', () => { lastCursor = blockCM.getDoc().getCursor(); });
        const syncXray = () => {
          if (typeof this.refreshXrayGhostValues === 'function') this.refreshXrayGhostValues();
        };
        blockCM.on('change', syncXray);
        blockCM.on('inputRead', syncXray);
        blockCM.on('keyup', syncXray);
        blockCM.on('viewportChange', syncXray);
        blockCM.on('scroll', syncXray);
        blockCM.on('refresh', syncXray);

        halCM = CodeMirror.fromTextArea(document.getElementById('hal-code-editor'), {
          mode: "text/x-c++src",
          theme: "github-dark",
          lineNumbers: true,
          styleActiveLine: true,
          matchBrackets: true,
          autoCloseBrackets: true,
          indentUnit: 4,
          tabSize: 4,
          extraKeys: {
            "Tab": (cm) => cm.replaceSelection("    ", "end"),
            "Ctrl-S": () => this.saveHal(),
            "Cmd-S": () => this.saveHal()
          }
        });
        halCM.addOverlay(mechOverlay);

        this.initResizers();
        this.fetchFullState(true);
        setInterval(() => this.fetchTelemetry(), 1000);
        setInterval(() => {
          if (this.activeTab === 'process' && typeof this.refreshProcessState === 'function') {
            this.refreshProcessState();
          }
        }, 350);
      });
    },

    applyThemeDom() {
      const htmlEl = document.documentElement;
      htmlEl.classList.remove('light');
      htmlEl.classList.add('dark');
      localStorage.setItem('mech_theme', 'dark');
      this.portalForm.theme = 'dark';
    },

    async toggleQuickTheme() {
      this.applyThemeDom('dark');
      if (this.currentUser) await this.apiPost('/api/auth/portal', { theme: 'dark' });
    },

    formatCharterHtml(raw) {
      if (!raw) return '';
      const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
      const inline = (s) => esc(s)
        .replace(/\*\*(.+?)\*\*/g, '<strong class="text-gh-cyan font-bold">$1</strong>')
        .replace(/`([^`]+)`/g, '<code class="px-1.5 py-0.5 rounded bg-gh-canvas border border-gh-border text-gh-purple text-xs">$1</code>');

      return raw.split('\n').map(line => {
        const t = line.trim();
        if (!t) return '<div class="h-3"></div>';
        if (t.startsWith('# ')) {
          return `<div class="text-lg font-extrabold text-gh-amber tracking-wider uppercase border-b border-gh-border pb-2.5 mb-3">${inline(t.slice(2))}</div>`;
        }
        if (t.startsWith('## ')) {
          return `<div class="text-xs font-extrabold text-gh-cyan tracking-widest uppercase border-l-4 border-gh-accent pl-3 py-1 mt-5 mb-2 bg-blue-500/5 rounded-r">${inline(t.slice(3))}</div>`;
        }
        if (t.startsWith('> ')) {
          return `<blockquote class="border-l-4 border-gh-amber bg-amber-500/10 px-4 py-2.5 rounded-r-lg italic text-gh-string my-3 text-[13px]">${inline(t.slice(2))}</blockquote>`;
        }
        if (t.startsWith('* ') || t.startsWith('- ')) {
          return `<div class="flex items-start space-x-2.5 pl-2 my-1.5"><span class="text-gh-green font-bold mt-0.5">&#9656;</span><span class="text-[13px] text-gh-text leading-relaxed flex-1">${inline(t.slice(2))}</span></div>`;
        }
        return `<p class="text-[13.5px] text-gh-text/95 leading-relaxed my-1.5">${inline(t)}</p>`;
      }).join('');
    },
};
