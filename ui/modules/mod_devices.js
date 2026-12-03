window.MechModDevices = {
    snaponSubTab: 'modules',
    dbSdkAccordionOpen: false,
    snaponLoading: false,
    snaponScanBusy: false,
    snaponSaveBusy: false,
    snaponSvcBusy: '',
    snaponMsg: '',
    snaponScanResult: null,
    snaponData: {
      modules: [],
      ethercat_conf: { iface: 'none', cycle_us: 1000, motor_current_ma: 1500, steps_per_rev: 0 },
      hardware: {},
      axis_configs: []
    },
    snaponEcatForm: {
      iface: 'none',
      cycle_us: 1000,
      motor_current_ma: 1500,
      steps_per_rev: 0
    },
    axisCfgSelected: 'BACKSTOP',
    axisCfgSaveBusy: false,
    axisCfgForm: {
      name: 'BACKSTOP',
      enabled_cfg: 1,
      motion_axis_idx: 0,
      units: 'in',
      pulses_per_unit: 10000.0,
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
      home_offset: 0.0
    },
    _snaponLoadedOnce: false,

    selectAxisCfgRow(row) {
      if (!row) return;
      this.axisCfgSelected = row.name || 'BACKSTOP';
      this.axisCfgForm = {
        name: row.name || 'BACKSTOP',
        enabled_cfg: row.enabled_cfg ? 1 : 0,
        motion_axis_idx: Number(row.motion_axis_idx || 0),
        units: row.units || 'in',
        pulses_per_unit: Number(row.pulses_per_unit ?? 10000.0),
        invert_dir: row.invert_dir ? 1 : 0,
        in_pos_deadband: Number(row.in_pos_deadband ?? 0.002),
        pull_in_dir: Number(row.pull_in_dir ?? 0),
        pull_in_dist: Number(row.pull_in_dist ?? 0.25),
        soft_min: Number(row.soft_min ?? 0.0),
        soft_max: Number(row.soft_max ?? 96.0),
        default_vel: Number(row.default_vel ?? 2.0),
        max_vel: Number(row.max_vel ?? 10.0),
        default_accel: Number(row.default_accel ?? 10.0),
        max_accel: Number(row.max_accel ?? 50.0),
        default_decel: Number(row.default_decel ?? 10.0),
        max_decel: Number(row.max_decel ?? 50.0),
        pin_home_tag: row.pin_home_tag || '',
        pin_home_invert: row.pin_home_invert ? 1 : 0,
        pin_lim_neg_tag: row.pin_lim_neg_tag || '',
        pin_lim_neg_invert: row.pin_lim_neg_invert ? 1 : 0,
        pin_lim_pos_tag: row.pin_lim_pos_tag || '',
        pin_lim_pos_invert: row.pin_lim_pos_invert ? 1 : 0,
        pin_estop_tag: row.pin_estop_tag || '',
        pin_estop_invert: row.pin_estop_invert ? 1 : 0,
        require_homing: row.require_homing ? 1 : 0,
        home_dir: Number(row.home_dir ?? -1),
        home_search_vel: Number(row.home_search_vel ?? 0.75),
        home_latch_vel: Number(row.home_latch_vel ?? 0.15),
        home_offset: Number(row.home_offset ?? 0.0)
      };
    },

    async saveAxisConfigRow() {
      if (this.axisCfgSaveBusy) return;
      this.axisCfgSaveBusy = true;
      try {
        const res = await this.apiPost('/api/axes/save', this.axisCfgForm);
        if (res && res.ok) {
          this.snaponData.axis_configs = Array.isArray(res.axes) ? res.axes : [];
          const match = this.snaponData.axis_configs.find(a => a.name === String(this.axisCfgForm.name || '').toUpperCase());
          if (match) this.selectAxisCfgRow(match);
          this.showToast(`Saved axis_config g.AXIS.${this.axisCfgForm.name}`, 'green');
        } else if (res && res.error) {
          this.showToast(res.error, 'coral');
        }
      } catch (e) {
        this.showToast('Axis save failed: ' + e.message, 'coral');
      }
      this.axisCfgSaveBusy = false;
    },

    async loadSnapOnModules(forceSyncForm = false) {
      if (this.snaponLoading) return;
      this.snaponLoading = true;
      try {
        const r = await fetch('/api/snapon/modules', { cache: 'no-store' });
        if (r.ok) {
          const d = await r.json();
          if (d && d.ok) {
            this.snaponData = d;
            if (!this._snaponLoadedOnce || forceSyncForm) {
              const ec = d.ethercat_conf || {};
              this.snaponEcatForm = {
                iface: ec.iface || 'none',
                cycle_us: Number(ec.cycle_us || 1000),
                motor_current_ma: Number(ec.motor_current_ma || 1500),
                steps_per_rev: Number(ec.steps_per_rev || 0)
              };
              const axes = Array.isArray(d.axis_configs) ? d.axis_configs : [];
              if (axes.length > 0) {
                const sel = axes.find(a => a.name === this.axisCfgSelected) || axes[0];
                this.selectAxisCfgRow(sel);
              }
              this._snaponLoadedOnce = true;
            }
          }
        }
      } catch (_) {}
      this.snaponLoading = false;
    },

    async scanSnapOnEthercatNics() {
      if (this.snaponScanBusy) return;
      this.snaponScanBusy = true;
      this.snaponMsg = '';
      try {
        const res = await this.apiPost('/api/snapon/ethercat/scan', {});
        if (res && res.ok) {
          this.snaponScanResult = res;
          if (res.recommended_iface) {
            this.snaponEcatForm.iface = res.recommended_iface;
            this.showToast(`Discovered ${res.total_slaves} slave(s) on ${res.recommended_iface}`, 'green');
          } else {
            this.showToast('Scan finished: 0 EtherCAT slaves responded on non-gateway NICs', 'cyan');
          }
        } else if (res && res.error) {
          this.showToast(res.error, 'coral');
        }
      } catch (e) {
        this.showToast('EtherCAT scan error: ' + e.message, 'coral');
      }
      this.snaponScanBusy = false;
    },

    async saveSnapOnEthercatConfig(restartService = true) {
      if (this.snaponSaveBusy) return;
      this.snaponSaveBusy = true;
      try {
        const res = await this.apiPost('/api/snapon/ethercat/config', {
          iface: String(this.snaponEcatForm.iface || 'none').trim() || 'none',
          cycle_us: Number(this.snaponEcatForm.cycle_us || 1000),
          motor_current_ma: Number(this.snaponEcatForm.motor_current_ma || 1500),
          steps_per_rev: Number(this.snaponEcatForm.steps_per_rev || 0),
          restart_service: Boolean(restartService)
        });
        if (res && res.ok) {
          this.snaponData = res;
          this.showToast(restartService ? `Saved /etc/mech/ethercat.conf & restarted mech-ethercat (${this.snaponEcatForm.iface})` : 'Saved /etc/mech/ethercat.conf', 'green');
        } else if (res && res.error) {
          this.showToast(res.error, 'coral');
        }
      } catch (e) {
        this.showToast('Save failed: ' + e.message, 'coral');
      }
      this.snaponSaveBusy = false;
    },

    async controlSnapOnService(unit, action) {
      if (!unit || this.snaponSvcBusy) return;
      this.snaponSvcBusy = unit + ':' + action;
      try {
        const res = await this.apiPost('/api/snapon/service', { unit, action });
        if (res && res.ok) {
          this.snaponData = res;
          this.showToast(`${unit}: ${action} OK`, 'green');
        } else if (res && res.error) {
          this.showToast(res.error, 'coral');
        }
      } catch (e) {
        this.showToast('Service action error: ' + e.message, 'coral');
      }
      this.snaponSvcBusy = '';
    },

    snaponEthercatInstalled() {
      const mods = (this.snaponData && Array.isArray(this.snaponData.modules)) ? this.snaponData.modules : [];
      return mods.some(m => m && m.package === 'mech-ethercat' && m.installed);
    },

    snaponEthercatSlaves() {
      const hw = (this.snaponData && this.snaponData.hardware && this.snaponData.hardware.ethercat) ? this.snaponData.hardware.ethercat : null;
      return (hw && Array.isArray(hw.slaves)) ? hw.slaves : [];
    },

    devViewMode: 'directory',
    devSelectedGroup: 'ALL',
    devCommFilter: 'ALL',
    devSearchQuery: '',
    devInlineNewGroupOpen: false,
    devNewGroupName: '',
    devEditingGroupOrig: '',
    devEditingGroupName: '',
    devWiretapOpen: false,
    devPingBusy: '',
    devPairBusy: '',
    wiretapPackets: {},
    wiretapOpenMap: {},
    wiretapBusy: '',
    txBusy: '',
    txConsoleForm: {
      payload: 'STATUS',
      encoding: 'ascii',
      append_newline: true,
      timeout_ms: 500,
      macroName: '',
      macroPayload: ''
    },
    mmAdoptAliases: {},
    mmAdoptSlotNums: {},
    mmReplaceSlotSel: {},
    mmTagDrafts: {},
    mmRackCollapsed: {},
    mmBusyUid: '',
    mlAdoptAliases: {},
    mlAdoptSlotNums: {},
    mlTagDrafts: {},
    mlForceDrafts: {},
    mlRackCollapsed: {},
    mlBusyUid: '',
    mlParamModalOpen: false,
    mlParamModalUid: '',
    mlParamModalSlotIdx: -1,
    mlParamModalTitle: '',
    mlParamDrafts: {},
    mlParamClearTrips: false,
    mlParamSaving: false,
    mlRpcArgDrafts: {},
    mlRpcBusyKey: '',
    mlRpcLastResp: {},
    mlAxisTargetDrafts: {},
    mlAxisDutyOvrDrafts: {},
    mlAxisJogDutyDrafts: {},
    mlAxisZeroPresetDrafts: {},
    mlAxisActiveJogKey: '',
    _mlAxisJogTimers: {},
    _mlAxisJogInFlight: {},
    mlAxisSetupOpen: false,
    mlAxisSetupUid: '',
    mlAxisSetupNum: 1,
    mlAxisSetupSaving: false,
    mlAxisDrafts: {},
    mlAxisTapeCalc: { commanded: 10, measured: 10 },
    snifferDrawerOpen: false,
    snifferBusy: false,
    snifferAutoScroll: true,
    _snifferPollTimer: null,
    snifferForm: {
      mode: 'UDP_12077',
      target: '/dev/ttyS0',
      baud_rate: 115200,
      framing: '8N1',
      udp_port: 12077
    },
    snifferTxForm: {
      format: 'HEX',
      payload: '',
      dest_ip: '255.255.255.255',
      dest_port: 12077
    },
    snifferState: {
      active: false,
      mode: 'STOPPED',
      target: '',
      rx_frames: 0,
      tx_frames: 0,
      rx_bytes: 0,
      tx_bytes: 0,
      latest_seq: 0
    },
    snifferFrames: [],
    nicCidrDrafts: {},
    nicRoleSavingIf: '',
    selectWatcher(w) {
      this.gvlSubView = 'watchers';
    },

    isDbProto(p) {
      return ['LOCAL_SQLITE', 'MARIADB_MYSQL', 'POSTGRESQL', 'VALKEY_REDIS'].includes((p || '').toUpperCase());
    },

    isPeerProto(p) {
      return (p || '').toUpperCase() === 'MECH_PEER';
    },

    isOutboundApiProto(p) {
      const up = (p || '').toUpperCase();
      return up.includes('HTTP') || up.includes('WEBHOOK') || up === 'MQTT_BROKER';
    },

    isApiProto(p) {
      return this.isOutboundApiProto(p);
    },

    isHwProto(p) {
      return !this.isDbProto(p) && !this.isApiProto(p);
    },

    inferCommMethod(d) {
      if (!d) return 'ETHERNET';
      const cm = String(d.comm_method || '').trim().toUpperCase();
      if (['USB', 'RS-232', 'RS-422', 'RS-485', 'ETHERNET'].includes(cm)) return cm;
      const p = String(d.protocol || '').trim().toUpperCase();
      const addr = String(d.address || '');
      if (p === 'USB_SERIAL' || addr.includes('ttyUSB') || addr.includes('ttyACM')) return 'USB';
      if (p === 'RS232_SERIAL' || p === 'SERIAL') return 'RS-232';
      if (p === 'RS422_SERIAL') return 'RS-422';
      if (p === 'RS485_SERIAL' || p === 'MODBUS_RTU') return 'RS-485';
      return 'ETHERNET';
    },

    inferSubProtocol(d) {
      if (!d) return 'MECH_PEER';
      const p = String(d.protocol || '').trim().toUpperCase();
      if (p === 'MECHLINK') return 'MECHLINK';
      if (p === 'MECH_MINI') return 'MECH_MINI';
      const sp = String(d.sub_protocol || '').trim().toUpperCase();
      if (sp) return sp;
      if (p === 'MECH_PEER') return 'MECH_PEER';
      if (p === 'MODBUS_TCP') return 'MODBUS_TCP';
      if (p === 'UDP_SOCKET') return 'RAW_UDP';
      if (p === 'TCP_SOCKET') return 'RAW_TCP';
      if (p === 'MODBUS_RTU') return 'MODBUS_RTU';
      return this.inferCommMethod(d) === 'ETHERNET' ? 'MECH_PEER' : 'RAW_SERIAL';
    },

    cleanPeerHost(addr) {
      let s = String(addr || '').trim();
      if (!s) return '127.0.0.1';
      s = s.replace(/^https?:\/\//i, '');
      const slashIdx = s.indexOf('/');
      if (slashIdx >= 0) s = s.slice(0, slashIdx);
      const colonIdx = s.lastIndexOf(':');
      if (colonIdx > 0) s = s.slice(0, colonIdx);
      return s || '127.0.0.1';
    },

    hardwareDevices() {
      return (this.state.devices || []).filter(d => this.isHwProto(d.protocol));
    },

    deviceGroupColor(groupName) {
      const g = String(groupName || 'GENERAL').trim().toUpperCase();
      if (g === 'GENERAL') return '#58a6ff';
      if (g.includes('THERM') || g.includes('HVAC') || g.includes('TEMP')) return '#3fb950';
      if (g.includes('BOILER') || g.includes('HEAT') || g.includes('SAFETY')) return '#f0883e';
      if (g.includes('SHOP') || g.includes('FLEET') || g.includes('PEER')) return '#bc8cff';
      if (g.includes('PUMP') || g.includes('VALVE') || g.includes('WATER')) return '#39d353';
      const palette = ['#58a6ff', '#3fb950', '#f0883e', '#bc8cff', '#ff7b72', '#d29922'];
      let hash = 0;
      for (let i = 0; i < g.length; i++) hash = ((hash << 5) - hash) + g.charCodeAt(i);
      return palette[Math.abs(hash) % palette.length];
    },

    deviceGroupsList() {
      const hw = this.hardwareDevices();
      const famMap = {};
      (this.state.families || []).forEach(f => {
        if (f && f.name) famMap[String(f.name).trim().toUpperCase()] = f.description || '';
      });
      const names = new Set(['GENERAL', ...Object.keys(famMap)]);
      hw.forEach(d => {
        const g = String(d.group_name || 'GENERAL').trim().toUpperCase();
        if (g) names.add(g);
      });
      const sorted = Array.from(names).filter(Boolean).sort((a, b) => {
        if (a === 'GENERAL') return -1;
        if (b === 'GENERAL') return 1;
        return a.localeCompare(b);
      });
      return sorted.map(name => ({
        name,
        description: famMap[name] || (name === 'GENERAL' ? 'Default device group' : ''),
        count: hw.filter(d => String(d.group_name || 'GENERAL').trim().toUpperCase() === name).length,
        color: this.deviceGroupColor(name)
      }));
    },

    commMethodCounts() {
      const selGrp = String(this.devSelectedGroup || 'ALL').trim().toUpperCase();
      const base = this.hardwareDevices().filter(d => {
        if (selGrp !== 'ALL' && String(d.group_name || 'GENERAL').trim().toUpperCase() !== selGrp) return false;
        return true;
      });
      const counts = { ALL: base.length, USB: 0, 'RS-232': 0, 'RS-422': 0, 'RS-485': 0, ETHERNET: 0 };
      base.forEach(d => {
        const cm = this.inferCommMethod(d);
        if (counts[cm] !== undefined) counts[cm]++;
      });
      return counts;
    },

    filteredHardwareDevices() {
      const selGrp = String(this.devSelectedGroup || 'ALL').trim().toUpperCase();
      const selComm = String(this.devCommFilter || 'ALL').trim().toUpperCase();
      const q = String(this.devSearchQuery || this.filter || '').trim().toLowerCase();
      return this.hardwareDevices().filter(d => {
        const grp = String(d.group_name || 'GENERAL').trim().toUpperCase();
        const cm = this.inferCommMethod(d);
        const sp = this.inferSubProtocol(d);
        if (selGrp !== 'ALL' && grp !== selGrp) return false;
        if (selComm !== 'ALL' && cm !== selComm) return false;
        if (q) {
          const hay = `${d.name || ''} ${d.description || ''} ${grp} ${cm} ${sp} ${d.protocol || ''} ${d.address || ''} ${d.port || ''} ${d.local_iface || ''}`.toLowerCase();
          if (!hay.includes(q)) return false;
        }
        return true;
      });
    },

    formatDeviceEndpointSummary(d) {
      if (!d) return '';
      const cm = this.inferCommMethod(d);
      const sp = this.inferSubProtocol(d);
      if (sp === 'MECHLINK') {
        const diag = this.mechLinkDiag(d);
        const slotLbl = diag.slot_num > 0 ? `SLOT ${diag.slot_num} · MECHLINK` : 'MECHLINK';
        const ifLbl = diag.io_ifname ? `${diag.io_ifname} -> ` : 'UDP -> ';
        return `${ifLbl}${diag.endpoint || `${this.cleanPeerHost(d.address)}:${d.port || 12077}`} [${slotLbl}]`;
      }
      if (sp === 'MECH_MINI') {
        const diag = this.mechMiniDiag(d);
        const slotLbl = diag.slot_num > 0 ? `SLOT ${diag.slot_num}` : 'LOCAL_IO';
        if (cm === 'USB') {
          return `USB COBS -> ${diag.endpoint || d.address || '/dev/ttyACM0'} @ 115200 8N1 [${slotLbl}]`;
        }
        const ifLbl = diag.io_ifname ? `${diag.io_ifname} -> ` : 'UDP -> ';
        return `${ifLbl}${diag.endpoint || `${this.cleanPeerHost(d.address)}:${d.port || 12077}`} [${slotLbl}]`;
      }
      if (cm === 'ETHERNET') {
        const iface = d.local_iface || 'ANY';
        const host = this.cleanPeerHost(d.address);
        const port = d.port || (sp === 'MECH_PEER' ? 12000 : 502);
        return `${iface} -> ${host}:${port} [${sp}]`;
      }
      const baud = d.baud_rate || (d.port > 300 ? d.port : 115200);
      const framing = d.data_framing || '8N1';
      const st = cm === 'RS-485' ? ` · ID #${d.station_id || 1}` : '';
      return `${cm} -> ${d.address || '/dev/ttyUSB0'} @ ${baud} ${framing}${st}`;
    },

    discoveredHostNetIfaces() {
      const out = [{ name: 'ANY', ip: '0.0.0.0', state: 'UP', label: 'ANY (All Host Network Interfaces)' }];
      const seen = new Set(['ANY']);
      const halIfaces = (this.state.hal_io && Array.isArray(this.state.hal_io.host_net_ifaces)) ? this.state.hal_io.host_net_ifaces : [];
      halIfaces.forEach(n => {
        if (n && n.name && !seen.has(n.name)) {
          seen.add(n.name);
          out.push({
            name: n.name,
            ip: n.ip || '',
            state: n.state || 'UP',
            label: `${n.name}${n.ip ? ' (' + n.ip + ')' : ''} [${n.state || 'UP'}]`
          });
        }
      });
      const sysIfaces = (this.state.system_hw && Array.isArray(this.state.system_hw.interfaces)) ? this.state.system_hw.interfaces : [];
      sysIfaces.forEach(n => {
        if (n && n.name && !seen.has(n.name)) {
          seen.add(n.name);
          const ip = (n.ips || '').split(',')[0] || '';
          out.push({
            name: n.name,
            ip: ip.trim(),
            state: 'UP',
            label: `${n.name}${ip ? ' (' + ip.trim() + ')' : ''}`
          });
        }
      });
      return out;
    },

    discoveredHostSerialPorts() {
      const out = [];
      const seen = new Set();
      const addPort = (path, kind, desc) => {
        const clean = String(path || '').trim();
        if (!clean || seen.has(clean)) return;
        seen.add(clean);
        out.push({
          path: clean,
          kind: kind || (clean.includes('USB') || clean.includes('ACM') ? 'USB' : 'UART'),
          label: desc ? `${clean} — ${desc}` : clean
        });
      };
      const halPorts = (this.state.hal_io && Array.isArray(this.state.hal_io.serial_ports)) ? this.state.hal_io.serial_ports : [];
      halPorts.forEach(p => {
        if (typeof p === 'string') addPort(p, '', 'Discovered on host');
        else if (p && p.path) addPort(p.path, p.kind, 'Discovered on host');
      });
      const sysPorts = (this.state.system_hw && Array.isArray(this.state.system_hw.serial_devices)) ? this.state.system_hw.serial_devices : [];
      sysPorts.forEach(s => {
        if (typeof s === 'string') addPort(s, '', 'Host UART/Serial');
        else if (s && s.dev) addPort(s.dev, s.driver || '', s.desc || 'Host UART/Serial');
      });
      ['/dev/ttyUSB0', '/dev/ttyUSB1', '/dev/ttyACM0', '/dev/ttyACM1', '/dev/ttyS0', '/dev/ttyS1', '/dev/ttyAMA0'].forEach(std => {
        addPort(std, std.includes('USB') || std.includes('ACM') ? 'USB' : 'UART', 'Standard Linux Serial Path');
      });
      return out;
    },

    setDevSubTab(tab) {
      this.devCategory = tab;
      this.devSubTab = tab;
      if (tab === 'db') {
        if (!this.dbSubView) this.dbSubView = 'connections';
        this.syncHistorianFormFromState();
        const dbDevs = (this.state.devices || []).filter(d => this.isDbProto(d.protocol));
        if (dbDevs.length && (!this.selDbConn || !dbDevs.some(x => x.name === this.selDbConn))) {
          this.inspectDbConnector(dbDevs[0]);
        } else if (this.selDbConn) {
          this.loadDbTables(this.selDbConn);
        }
      } else if (tab === 'api') {
        if (!this.apiSubTab || this.apiSubTab === 'peers') this.apiSubTab = 'outbound';
        if ((this.state.blocks || []).length && !this.inboundInspectBlock) {
          this.inboundInspectBlock = this.state.blocks[0].name;
        }
      }
    },

    selectDevice(d) {
      if (!d) return;
      this.selDevice = d.name;
      if (this.isDbProto(d.protocol)) {
        this.devCategory = 'db';
        this.devSubTab = 'db';
      } else if (this.isApiProto(d.protocol)) {
        this.devCategory = 'api';
        this.devSubTab = 'api';
      } else {
        this.devCategory = 'hardware';
        this.devSubTab = 'hardware';
      }
      const cm = this.inferCommMethod(d);
      const sp = this.inferSubProtocol(d);
      this.devForm = {
        name: d.name,
        original_name: d.name,
        orig_name: d.name,
        protocol: d.protocol || (cm === 'ETHERNET' ? 'MECH_PEER' : 'USB_SERIAL'),
        group_name: String(d.group_name || 'GENERAL').trim().toUpperCase(),
        comm_method: cm,
        sub_protocol: sp,
        local_iface: d.local_iface || 'ANY',
        address: d.address || '',
        port: d.port ?? (cm === 'ETHERNET' ? 12000 : 115200),
        baud_rate: d.baud_rate || (d.port > 300 && cm !== 'ETHERNET' ? d.port : 115200),
        data_framing: d.data_framing || '8N1',
        line_term: d.line_term || '\\n',
        station_id: d.station_id || 1,
        api_key: d.api_key || d.api_token || '',
        api_token: d.api_token || d.api_key || '',
        paired: Boolean(d.paired || d.has_token),
        headers_json: d.headers_json || '{}',
        description: d.description || '',
        db_name: d.db_name || (d.protocol === 'LOCAL_SQLITE' ? d.address : ''),
        db_user: d.db_user || '',
        db_password: d.db_password || '',
        default_table: d.default_table || 'telemetry_log',
        failover_enabled: d.failover_enabled !== undefined ? Boolean(d.failover_enabled) : true,
        failover_sqlite_file: d.failover_sqlite_file || 'local_failover.sqlite',
        auto_schema: d.auto_schema !== undefined ? Boolean(d.auto_schema) : true
      };
      if (this.isDbProto(d.protocol) && this.selDbConn !== d.name) {
        this.inspectDbConnector(d);
      }
      if (cm === 'ETHERNET') {
        this.rpcTestForm.peer = d.name;
        this.openPeerRpcTester(d);
      }
    },

    openDeviceWorkspace(d) {
      if (!d) return;
      this.selectDevice(d);
      this.devViewMode = 'workspace';
    },

    openNewDeviceWorkspace(defaultComm = null) {
      this.newHardwareDevice(defaultComm);
      this.devViewMode = 'workspace';
    },

    closeDeviceWorkspace() {
      this.devViewMode = 'directory';
    },

    setDevCommMethod(cm) {
      const clean = String(cm || 'ETHERNET').trim().toUpperCase();
      if (!this.devForm) return;
      this.devForm.comm_method = clean;
      if (clean === 'ETHERNET') {
        if (!['MECH_PEER', 'RAW_TCP', 'RAW_UDP', 'MODBUS_TCP'].includes(this.devForm.sub_protocol)) {
          this.devForm.sub_protocol = 'MECH_PEER';
        }
        if (!this.devForm.local_iface) this.devForm.local_iface = 'ANY';
        if (!this.devForm.address || this.devForm.address.startsWith('/dev/')) {
          this.devForm.address = '192.0.2.50';
        }
        this.setDevSubProtocol(this.devForm.sub_protocol);
      } else {
        if (clean === 'USB') {
          this.devForm.protocol = 'USB_SERIAL';
          this.devForm.sub_protocol = 'RAW_SERIAL';
          if (!this.devForm.address || !this.devForm.address.startsWith('/dev/')) this.devForm.address = '/dev/ttyUSB0';
        } else if (clean === 'RS-232') {
          this.devForm.protocol = 'RS232_SERIAL';
          this.devForm.sub_protocol = 'RAW_SERIAL';
          if (!this.devForm.address || !this.devForm.address.startsWith('/dev/')) this.devForm.address = '/dev/ttyS0';
        } else if (clean === 'RS-422') {
          this.devForm.protocol = 'RS422_SERIAL';
          this.devForm.sub_protocol = 'RAW_SERIAL';
          if (!this.devForm.address || !this.devForm.address.startsWith('/dev/')) this.devForm.address = '/dev/ttyS1';
        } else if (clean === 'RS-485') {
          this.devForm.protocol = 'RS485_SERIAL';
          if (!['RAW_SERIAL', 'MODBUS_RTU'].includes(this.devForm.sub_protocol)) {
            this.devForm.sub_protocol = 'MODBUS_RTU';
          }
          if (!this.devForm.address || !this.devForm.address.startsWith('/dev/')) this.devForm.address = '/dev/ttyUSB0';
          if (!this.devForm.station_id) this.devForm.station_id = 1;
        }
        if (!this.devForm.baud_rate) this.devForm.baud_rate = 115200;
        if (!this.devForm.data_framing) this.devForm.data_framing = '8N1';
        if (!this.devForm.line_term) this.devForm.line_term = '\\n';
        this.devForm.port = Number(this.devForm.baud_rate || 115200);
      }
    },

    setDevSubProtocol(sp) {
      const clean = String(sp || 'MECH_PEER').trim().toUpperCase();
      if (!this.devForm) return;
      this.devForm.sub_protocol = clean;
      if (this.devForm.comm_method === 'ETHERNET') {
        const serialBauds = [1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200];
        if (clean === 'MECH_PEER') {
          this.devForm.protocol = 'MECH_PEER';
          if (!this.devForm.port || this.devForm.port === 502 || this.devForm.port === 9000 || serialBauds.includes(Number(this.devForm.port)) || this.devForm.port > 65535) this.devForm.port = 12000;
        } else if (clean === 'MODBUS_TCP') {
          this.devForm.protocol = 'MODBUS_TCP';
          if (!this.devForm.port || this.devForm.port === 12000 || this.devForm.port === 9000 || serialBauds.includes(Number(this.devForm.port)) || this.devForm.port > 65535) this.devForm.port = 502;
        } else if (clean === 'RAW_UDP') {
          this.devForm.protocol = 'UDP_SOCKET';
          if (!this.devForm.port || serialBauds.includes(Number(this.devForm.port)) || this.devForm.port > 65535) this.devForm.port = 9000;
        } else {
          this.devForm.protocol = 'TCP_SOCKET';
          if (!this.devForm.port || serialBauds.includes(Number(this.devForm.port)) || this.devForm.port > 65535) this.devForm.port = 9000;
        }
      } else if (this.devForm.comm_method === 'RS-485') {
        this.devForm.protocol = 'RS485_SERIAL';
      }
    },

    newHardwareDevice(defaultComm = null) {
      this.selDevice = '';
      this.devCategory = 'hardware';
      this.devSubTab = 'hardware';
      const grp = (this.devSelectedGroup && this.devSelectedGroup !== 'ALL') ? this.devSelectedGroup : 'GENERAL';
      const cm = (defaultComm && defaultComm !== 'ALL')
        ? String(defaultComm).toUpperCase()
        : ((this.devCommFilter && this.devCommFilter !== 'ALL') ? this.devCommFilter : 'ETHERNET');
      this.devForm = {
        name: '',
        original_name: '',
        orig_name: '',
        group_name: grp,
        comm_method: cm,
        sub_protocol: cm === 'ETHERNET' ? 'MECH_PEER' : (cm === 'RS-485' ? 'MODBUS_RTU' : 'RAW_SERIAL'),
        protocol: cm === 'ETHERNET' ? 'MECH_PEER' : (cm === 'USB' ? 'USB_SERIAL' : (cm === 'RS-232' ? 'RS232_SERIAL' : (cm === 'RS-422' ? 'RS422_SERIAL' : 'RS485_SERIAL'))),
        local_iface: 'ANY',
        address: cm === 'ETHERNET' ? '192.0.2.50' : (cm === 'USB' || cm === 'RS-485' ? '/dev/ttyUSB0' : '/dev/ttyS0'),
        port: cm === 'ETHERNET' ? 12000 : 115200,
        baud_rate: 115200,
        data_framing: '8N1',
        line_term: '\\n',
        station_id: 1,
        api_key: '',
        api_token: '',
        paired: false,
        headers_json: '{}',
        description: '',
        db_name: '', db_user: '', db_password: '', failover_enabled: true, failover_sqlite_file: 'local_failover.sqlite', auto_schema: true
      };
    },

    async createDeviceGroupInline() {
      const raw = String(this.devNewGroupName || '').trim();
      if (!raw) return this.showToast('Enter a Device Group name (e.g. THERMOSTAT, BOILER)', 'error');
      const clean = raw.toUpperCase().replace(/\s+/g, '_');
      const res = await this.apiPost('/api/device/group/save', { name: clean, description: '' });
      if (res && res.ok) {
        this.devNewGroupName = '';
        this.devInlineNewGroupOpen = false;
        this.devSelectedGroup = clean;
        if (this.devForm) this.devForm.group_name = clean;
        this.showToast(`✓ Created Device Group '${clean}'`, 'emerald');
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    startInlineRenameDeviceGroup(g) {
      if (!g || !g.name || g.name === 'GENERAL') return;
      this.devEditingGroupOrig = g.name;
      this.devEditingGroupName = g.name;
    },

    cancelInlineRenameDeviceGroup() {
      this.devEditingGroupOrig = '';
      this.devEditingGroupName = '';
    },

    async saveInlineRenameDeviceGroup(g) {
      const orig = String((g && g.name) || this.devEditingGroupOrig || '').trim().toUpperCase();
      const nextRaw = String(this.devEditingGroupName || '').trim();
      if (!orig || orig === 'GENERAL' || !nextRaw) return;
      const cleanNew = nextRaw.toUpperCase().replace(/\s+/g, '_');
      if (typeof this.applyFamilyCascadeInMemory === 'function') {
        this.applyFamilyCascadeInMemory(orig, cleanNew, '');
      }
      const res = await this.apiPost('/api/device/group/rename', {
        original_name: orig,
        name: cleanNew
      });
      if (res && res.ok) {
        this.cancelInlineRenameDeviceGroup();
        this.showToast(`✓ Renamed group '${orig}' → '${cleanNew}'`, 'amber');
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    deleteDeviceGroup(groupName) {
      const clean = String(groupName || '').trim().toUpperCase();
      if (!clean || clean === 'GENERAL') return;
      this.askConfirm(
        `Delete Device Group '${clean}'? Any devices in '${clean}' will be moved to 'GENERAL'.`,
        async () => {
          if (typeof this.applyFamilyCascadeInMemory === 'function') {
            this.applyFamilyCascadeInMemory(clean, 'GENERAL', '');
          }
          const res = await this.apiPost('/api/device/group/delete', { name: clean });
          if (res && res.ok) {
            if (this.devSelectedGroup === clean) this.devSelectedGroup = 'ALL';
            this.showToast(`✓ Deleted group '${clean}' (devices moved to GENERAL)`, 'cyan');
          } else if (res && res.error) {
            this.showToast(res.error, 'error');
          }
        },
        'DELETE DEVICE GROUP',
        'Delete Group'
      );
    },

    deviceSdkSnippets(d = null) {
      const target = d || this.devForm || {};
      const id = String(target.name || 'device_id').trim() || 'device_id';
      const cm = this.inferCommMethod(target);
      const sp = this.inferSubProtocol(target);
      if (sp === 'MECH_MINI') {
        const mm = this.activeMechMiniForDevice(target);
        const chans = (mm && Array.isArray(mm.channels)) ? mm.channels : [];
        const diCh = chans.find(c => c.mode === 'DI');
        const doCh = chans.find(c => c.mode === 'DO');
        const aiCh = chans.find(c => c.mode === 'AI');
        const diTag = diCh ? diCh.tag_name : 's1_di1';
        const doTag = doCh ? doCh.tag_name : 's2_rl1';
        const out = [
          {
            label: 'Zero-Overhead /dev/shm I/O Read & Relay Write',
            desc: 'Direct cyclic backplane GVL tags hydrated automatically on Mech-Mini adoption',
            code: `if (g.${id}.${diTag}) {\n    g.${id}.${doTag} = true;\n}`
          }
        ];
        if (aiCh) {
          out.push({
            label: 'Read Analog Input Channel',
            desc: `Raw integer reading from ${aiCh.term_label}`,
            code: `long adcRaw = g.${id}.${aiCh.tag_name};`
          });
        }
        if (!mm || mm.stepper_count > 0) {
          out.push({
            label: 'Closed-Loop PUL/DIR Stepper Setpoint',
            desc: 'Drive MCU hardware step profiler directly from GVL / Job Queue',
            code: `g.${id}.axis_enable = true;\ng.${id}.axis_target_steps = 1200;\nbool inPos = g.${id}.axis_in_position;`
          });
        }
        out.push({
          label: 'Comm Lease & Safe-Off Interlock Guard',
          desc: 'Verify Mech-Mini rack is online and not held in SAFE_OFF before motion',
          code: `if (!g.${id}.online || g.${id}.safe_off_active) return;`
        });
        return out;
      }
      if (cm === 'ETHERNET') {
        const blk = (this.rpcTestForm && this.rpcTestForm.block) ? this.rpcTestForm.block : 'thermostat_ctrl';
        const gvl = (this.rpcTestForm && this.rpcTestForm.gvl_name) ? this.rpcTestForm.gvl_name : 'THERMOSTAT.setpoint_f';
        return [
          {
            label: 'Remote Function Block RPC (peer.call)',
            desc: 'Execute a compiled Dlang Function Block on this peer and return JSON output',
            code: `string res = peer.call("${id}", "${blk}", "{}");`
          },
          {
            label: 'Read Remote Global Variable (peer.getFloat)',
            desc: 'Read a live GVL tag from this remote Mech Studio appliance node',
            code: `double val = peer.getFloat("${id}", "${gvl}");`
          },
          {
            label: 'Write Remote Global Variable (peer.setFloat)',
            desc: 'Write a new numeric value to a remote GVL tag on this peer node',
            code: `peer.setFloat("${id}", "${gvl}", 72.5);`
          },
          {
            label: 'Low-Level Device RPC (dev.rpc_call)',
            desc: `Direct endpoint RPC call via ${sp}`,
            code: `string raw = dev.rpc_call("${id}", "${blk}", "{}");`
          }
        ];
      }
      return [
        {
          label: 'Send Serial / USB Frame (serial.send)',
          desc: `Transmit ASCII/Hex command over ${cm} (${target.address || '/dev/ttyUSB0'} @ ${target.baud_rate || 115200})`,
          code: `serial.send("${id}", "CMD\\n");`
        },
        {
          label: 'Read Serial / USB Line (serial.readLine)',
          desc: 'Read the latest terminated response frame from the serial port',
          code: `string line = serial.readLine("${id}");`
        },
        {
          label: 'Full Command-Response Transaction',
          desc: 'Transmit command and parse response inside a cyclic Function Block',
          code: `serial.send("${id}", "STATUS\\n");\nstring rx = serial.readLine("${id}");`
        }
      ];
    },

    async copyLocalNodeToken() {
      let tok = (this.state && this.state.local_api_token) ? String(this.state.local_api_token).trim() : '';
      if (!tok) {
        try {
          const r = await fetch('/api/auth/local_token', {
            method: 'GET',
            headers: this.authToken ? this.authHeaders() : {}
          });
          const j = await r.json();
          if (j && j.ok && j.local_api_token) {
            tok = String(j.local_api_token).trim();
          }
        } catch (e) {}
      }
      if (!tok) return this.showToast('Local node token not available.', 'amber');
      try {
        await navigator.clipboard.writeText(tok);
        this.showToast('✓ Copied local node X-Mech-Token to clipboard', 'emerald');
      } catch (e) {
        this.showToast(`Node Token: ${tok}`, 'cyan');
      }
    },

    async pairPeerDevice(d) {
      const target = d || this.devForm;
      if (!target || !target.name) {
        return this.showToast('Enter and save a Device Name / ID first before pairing.', 'warn');
      }
      if (this.devForm && this.devForm.name === target.name && !target.original_name && !this.selDevice) {
        await this.saveDevice();
      }
      this.devPairBusy = target.name;
      try {
        const res = await this.apiPost('/api/devices/pair', {
          name: target.name,
          address: target.address || (this.devForm && this.devForm.address) || '',
          port: Number(target.port || (this.devForm && this.devForm.port) || 12000),
          api_token: (this.devForm && this.devForm.name === target.name && this.devForm.api_token) ? this.devForm.api_token : (target.api_token || '')
        });
        if (res && res.ok) {
          target.paired = true;
          target.has_token = true;
          if (this.devForm && this.devForm.name === target.name) {
            this.devForm.paired = true;
          }
          this.showToast(`🔗 Paired with '${target.name}' (${res.remote_hostname || res.peer_node || target.address} • ${res.latency_ms ?? 0} ms)`, 'emerald');
        } else {
          this.showToast(`⚠ Pair failed for ${target.name}: ${(res && res.error) ? res.error : 'Unreachable'}`, 'amber');
        }
      } finally {
        this.devPairBusy = '';
      }
    },

    async pingHardwareDevice(d) {
      const target = d || this.devForm;
      if (!target || !target.name) return this.showToast('Save the device first before pinging.', 'warn');
      this.devPingBusy = target.name;
      try {
        const res = await this.apiPost('/api/device/ping', { name: target.name });
        if (res && res.ok) {
          this.showToast(`✓ ${target.name} ${res.status || 'ONLINE'} (${res.latency_ms ?? 0} ms)`, 'emerald');
        } else {
          this.showToast(`⚠ ${target.name}: ${(res && res.error) ? res.error : 'OFFLINE'}`, 'amber');
        }
      } finally {
        this.devPingBusy = '';
      }
    },

    filteredFieldDevices() {
      return this.filteredHardwareDevices();
    },

    fieldDeviceCount(cat = 'ALL') {
      const counts = this.commMethodCounts();
      const c = String(cat || 'ALL').toUpperCase();
      return counts[c] !== undefined ? counts[c] : counts.ALL;
    },

    fieldDeviceSnippet(d) {
      const snips = this.deviceSdkSnippets(d);
      return snips.length ? snips[0].code : '';
    },

    openLiveWireTapRail() {
      this.devWiretapOpen = !this.devWiretapOpen;
      const hwDevs = this.filteredHardwareDevices();
      if (this.devWiretapOpen && hwDevs.length && !this.wiretapPackets[hwDevs[0].name]) {
        this.sniffDevicePacket(hwDevs[0]);
      }
    },

    isWiretapOpen(d) {
      if (!d || !d.name) return false;
      return Boolean(this.wiretapOpenMap[d.name]) || this.fieldDevFilter === 'WIRETAP';
    },

    deviceBindingsMap(d) {
      if (!d || !d.name) return {};
      const pkt = this.wiretapPackets[d.name];
      if (pkt && pkt.bindings && typeof pkt.bindings === 'object') {
        return pkt.bindings;
      }
      if (d.tag_bindings && typeof d.tag_bindings === 'object') {
        return d.tag_bindings;
      }
      if (d.tag_bindings_json) {
        try { return JSON.parse(d.tag_bindings_json); } catch (e) { return {}; }
      }
      return {};
    },

    deviceBindingCount(d) {
      const m = this.deviceBindingsMap(d);
      return Object.values(m).filter(v => v && String(v).trim()).length;
    },

    wiretapKeysForDevice(d) {
      if (!d || !d.name) return [];
      const pkt = this.wiretapPackets[d.name] || {};
      const parsed = (pkt.parsed_json && typeof pkt.parsed_json === 'object') ? pkt.parsed_json : {};
      const bindings = this.deviceBindingsMap(d);
      const keys = Array.from(new Set([...Object.keys(parsed), ...Object.keys(bindings)]));
      return keys.map(k => ({
        key: k,
        value: parsed[k] !== undefined ? parsed[k] : '(bound)',
        targetGlobal: bindings[k] || ''
      }));
    },

    async sniffDevicePacket(d) {
      if (!d || !d.name) return;
      this.wiretapOpenMap = { ...this.wiretapOpenMap, [d.name]: true };
      this.wiretapBusy = d.name;
      try {
        const res = await this.apiPost('/api/devices/wiretap', {
          name: d.name,
          address: d.address,
          port: d.port,
          protocol: d.protocol
        });
        if (res && res.ok) {
          const mergedBindings = {
            ...(d.tag_bindings || {}),
            ...(res.tag_bindings || {})
          };
          this.wiretapPackets = {
            ...this.wiretapPackets,
            [d.name]: {
              ...res,
              bindings: mergedBindings
            }
          };
        } else if (res && res.error) {
          this.showToast(res.error, 'error');
        }
      } finally {
        this.wiretapBusy = '';
      }
    },

    async bindPacketKeyToGlobal(d, jsonKey, targetGlobal) {
      if (!d || !d.name || !jsonKey) return;
      const cur = { ...this.deviceBindingsMap(d) };
      const cleanGlobal = (targetGlobal || '').trim();
      if (cleanGlobal) {
        cur[jsonKey] = cleanGlobal;
      } else {
        delete cur[jsonKey];
      }
      if (this.wiretapPackets[d.name]) {
        this.wiretapPackets = {
          ...this.wiretapPackets,
          [d.name]: {
            ...this.wiretapPackets[d.name],
            bindings: cur
          }
        };
      }
      d.tag_bindings = cur;
      d.tag_bindings_json = JSON.stringify(cur);
      const res = await this.apiPost('/api/devices/bind_tags', {
        name: d.name,
        tag_bindings: cur,
        poll_enabled: cleanGlobal ? 1 : (d.poll_enabled ? 1 : 0),
        poll_ms: d.poll_ms || 1000
      });
      if (res && res.ok) {
        if (cleanGlobal) {
          d.poll_enabled = 1;
          this.showToast(`Bound packet field '${jsonKey}' -> g.${cleanGlobal}`, 'emerald');
        } else {
          this.showToast(`Unbound packet field '${jsonKey}'`, 'cyan');
        }
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    async toggleDeviceAutoPoll(d) {
      if (!d || !d.name) return;
      const next = d.poll_enabled ? 0 : 1;
      d.poll_enabled = next;
      const res = await this.apiPost('/api/devices/bind_tags', {
        name: d.name,
        tag_bindings: this.deviceBindingsMap(d),
        poll_enabled: next,
        poll_ms: d.poll_ms || 1000
      });
      if (res && res.ok) {
        this.showToast(`Auto-Poll ${next ? 'ENABLED' : 'PAUSED'} for dev.${d.name}`, next ? 'emerald' : 'cyan');
      }
    },

    openTwoWayConsole(d) {
      if (!d || !d.name) return;
      this.wiretapOpenMap = { ...this.wiretapOpenMap, [d.name]: true };
      if (!this.wiretapPackets[d.name]) {
        this.sniffDevicePacket(d);
      }
    },

    deviceCommLog(d) {
      if (!d || !d.name) return [];
      const pkt = this.wiretapPackets[d.name];
      if (pkt && Array.isArray(pkt.comm_log) && pkt.comm_log.length) return pkt.comm_log;
      if (Array.isArray(d.comm_log)) return d.comm_log;
      return [];
    },

    deviceMacrosList(d) {
      if (!d || !d.name) return [];
      const pkt = this.wiretapPackets[d.name];
      const m = (pkt && pkt.macros && typeof pkt.macros === 'object') ? pkt.macros : (d.macros || {});
      return Object.entries(m).map(([name, payload]) => ({ name, payload: String(payload || '').replace(/\n/g, '\\n') }));
    },

    async sendDeviceTx(d, overridePayload = null) {
      if (!d || !d.name) return;
      this.wiretapOpenMap = { ...this.wiretapOpenMap, [d.name]: true };
      this.txBusy = d.name;
      const txPayload = overridePayload !== null ? overridePayload : (this.txConsoleForm.payload || '');
      try {
        const res = await this.apiPost('/api/devices/transceive', {
          device_id: d.name,
          port: d.address,
          baud: d.port,
          tx_payload: txPayload,
          encoding: overridePayload !== null ? 'ascii' : (this.txConsoleForm.encoding || 'ascii'),
          append_newline: Boolean(this.txConsoleForm.append_newline),
          timeout_ms: Number(this.txConsoleForm.timeout_ms || 500)
        });
        if (res && res.ok) {
          d.comm_log = res.comm_log || [];
          d.macros = res.macros || d.macros || {};
          this.wiretapPackets = {
            ...this.wiretapPackets,
            [d.name]: {
              ...(this.wiretapPackets[d.name] || {}),
              ...res,
              bindings: { ...(d.tag_bindings || {}), ...(res.bindings || {}) }
            }
          };
          this.showToast(`[TX -> RX] ${d.name} (${res.latency_ms} ms)`, 'cyan');
        } else if (res && res.error) {
          this.showToast(res.error, 'error');
        }
      } finally {
        this.txBusy = '';
      }
    },

    async saveDeviceMacro(d) {
      if (!d || !d.name) return;
      const mName = (this.txConsoleForm.macroName || '').trim().toUpperCase();
      const mPayload = (this.txConsoleForm.macroPayload || this.txConsoleForm.payload || '').replace(/\\n/g, '\n');
      if (!mName) return this.showToast('Enter a Macro Name (e.g. HEATER_ON)', 'warn');
      const res = await this.apiPost('/api/devices/macros', {
        device_id: d.name,
        macro_name: mName,
        macro_payload: mPayload
      });
      if (res && res.ok) {
        d.macros = res.macros || {};
        if (this.wiretapPackets[d.name]) {
          this.wiretapPackets = {
            ...this.wiretapPackets,
            [d.name]: { ...this.wiretapPackets[d.name], macros: res.macros }
          };
        }
        this.txConsoleForm.macroName = '';
        this.txConsoleForm.macroPayload = '';
        this.showToast(`Saved Command Macro '${mName}' on dev.${d.name}`, 'emerald');
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    },

    async deleteDeviceMacro(d, macroName) {
      if (!d || !d.name || !macroName) return;
      const res = await this.apiPost('/api/devices/macros', {
        device_id: d.name,
        delete_macro: macroName
      });
      if (res && res.ok) {
        d.macros = res.macros || {};
        if (this.wiretapPackets[d.name]) {
          this.wiretapPackets = {
            ...this.wiretapPackets,
            [d.name]: { ...this.wiretapPackets[d.name], macros: res.macros }
          };
        }
        this.showToast(`Deleted macro '${macroName}'`, 'warn');
      }
    },

    newMechPeer() {
      this.openNewDeviceWorkspace('ETHERNET');
    },

    newWebApi() {
      this.selDevice = '';
      this.devCategory = 'api';
      this.devSubTab = 'api';
      this.apiSubTab = 'outbound';
      this.devForm = {
        name: '', original_name: '', orig_name: '', protocol: 'HTTPS_POST', address: 'http://127.0.0.1:8080/v1/webhook', port: 8080,
        api_key: '', headers_json: '{"Accept": "application/json"}', description: '',
        db_name: '', db_user: '', db_password: '', failover_enabled: true, failover_sqlite_file: 'local_failover.sqlite', auto_schema: true
      };
    },

    newDbConnector(defaultEngine = 'LOCAL_SQLITE') {
      this.selDevice = '';
      this.devCategory = 'db';
      this.devSubTab = 'db';
      const isLocal = defaultEngine === 'LOCAL_SQLITE';
      const defPort = defaultEngine === 'MARIADB_MYSQL' ? 3306 : (defaultEngine === 'POSTGRESQL' ? 5432 : (defaultEngine === 'VALKEY_REDIS' ? 6379 : 0));
      this.devForm = {
        name: isLocal ? 'local_vault' : 'lilac_db',
        original_name: '',
        orig_name: '',
        protocol: defaultEngine,
        address: isLocal ? 'local_vault.sqlite' : '127.0.0.1',
        port: defPort,
        api_key: '',
        headers_json: '{}',
        description: isLocal ? 'Local SQLite WAL Historian & Telemetry Store' : 'MariaDB / MySQL Connector with Non-Blocking Outbox & Local SQLite Failover',
        db_name: isLocal ? 'local_vault.sqlite' : 'mech_telemetry',
        db_user: isLocal ? '' : (defaultEngine === 'POSTGRESQL' ? 'postgres' : 'root'),
        db_password: '',
        default_table: 'telemetry_log',
        failover_enabled: true,
        failover_sqlite_file: 'local_failover.sqlite',
        auto_schema: true
      };
    },

    async testModalDbConnection() {
      if (!this.devForm) return;
      const res = await this.apiPost('/api/db/test_connection', {
        name: this.devForm.name || 'lilac_db',
        protocol: this.devForm.protocol || 'MARIADB_MYSQL',
        address: this.devForm.address || '127.0.0.1',
        port: Number(this.devForm.port || 3306),
        db_name: this.devForm.db_name || '',
        db_user: this.devForm.db_user || 'root',
        db_password: this.devForm.db_password || ''
      });
      if (res && res.ok) {
        this.showToast(`✓ ${res.detail || ('Connected (' + (res.latency_ms || 0) + ' ms)')}`, 'green');
      } else {
        this.showToast(`⚠ ${res && (res.detail || res.error) ? (res.detail || res.error) : 'Connection failed'}`, 'amber');
      }
    },

    onDevProtocolChange() {
      const p = (this.devForm.protocol || '').toUpperCase();
      if (this.isDbProto(p)) {
        this.devCategory = 'db';
        this.devSubTab = 'db';
        if (p === 'LOCAL_SQLITE') {
          this.devForm.port = 0;
          if (!this.devForm.db_name || !this.devForm.db_name.endsWith('.sqlite')) {
            this.devForm.db_name = (this.devForm.name || 'local_historian') + '.sqlite';
          }
          this.devForm.address = this.devForm.db_name;
        } else if (p === 'MARIADB_MYSQL') {
          this.devForm.port = 3306;
          if (!this.devForm.address || this.devForm.address.endsWith('.sqlite')) this.devForm.address = '127.0.0.1';
          if (!this.devForm.db_name || this.devForm.db_name.endsWith('.sqlite')) this.devForm.db_name = 'mech_historian';
          if (!this.devForm.db_user) this.devForm.db_user = 'root';
        } else if (p === 'POSTGRESQL') {
          this.devForm.port = 5432;
          if (!this.devForm.address || this.devForm.address.endsWith('.sqlite')) this.devForm.address = '127.0.0.1';
          if (!this.devForm.db_name || this.devForm.db_name.endsWith('.sqlite')) this.devForm.db_name = 'mech_historian';
          if (!this.devForm.db_user) this.devForm.db_user = 'postgres';
        } else if (p === 'VALKEY_REDIS') {
          this.devForm.port = 6379;
          if (!this.devForm.address || this.devForm.address.endsWith('.sqlite')) this.devForm.address = '127.0.0.1';
          if (!this.devForm.db_name || this.devForm.db_name.endsWith('.sqlite')) this.devForm.db_name = '0';
        }
      } else if (this.isApiProto(p)) {
        this.devCategory = 'api';
        this.devSubTab = 'api';
        if (!this.devForm.port || this.devForm.port === 0 || this.devForm.port === 12000) this.devForm.port = 443;
      } else {
        this.devCategory = 'hardware';
        this.devSubTab = 'hardware';
        if (this.isPeerProto(p)) {
          this.devForm.comm_method = 'ETHERNET';
          this.devForm.sub_protocol = 'MECH_PEER';
          this.devForm.port = 12000;
        } else if (this.isSerialProto(p)) {
          this.devForm.address = '/dev/ttyUSB0';
          this.devForm.port = Number(this.devForm.baud_rate || 115200);
        } else if (!this.devForm.port || this.devForm.port === 0) {
          this.devForm.port = 502;
        }
      }
    },

    newDevice() {
      if (this.devCategory === 'db' || this.devSubTab === 'db') this.newDbConnector('LOCAL_SQLITE');
      else if (this.devCategory === 'api' || this.devSubTab === 'api') this.newWebApi();
      else this.openNewDeviceWorkspace();
    },

    isSerialProto(p) {
      return ['SERIAL', 'USB_SERIAL', 'RS232_SERIAL', 'RS485_SERIAL', 'RS422_SERIAL', 'MODBUS_RTU'].includes((p || '').toUpperCase());
    },

    halAvailableSerialPorts() {
      return this.discoveredHostSerialPorts().map(p => p.path);
    },

    halAvailableNics() {
      const nics = (this.state.system_hw && this.state.system_hw.interfaces) ? this.state.system_hw.interfaces : [];
      return nics.map(n => ({ label: `NIC ${n.name} (${n.ips})`, ip: (n.ips.split(',')[0] || '').trim() }));
    },

    async saveDevice() {
      if (!this.devForm || !this.devForm.name) return this.showToast('Enter a Device Name / ID first.', 'error');
      if (this.devForm.protocol === 'LOCAL_SQLITE') {
        if (!this.devForm.db_name) this.devForm.db_name = `${this.devForm.name}.sqlite`;
        this.devForm.address = this.devForm.db_name;
      } else if (!this.isDbProto(this.devForm.protocol) && !this.isApiProto(this.devForm.protocol)) {
        const cm = String(this.devForm.comm_method || 'ETHERNET').toUpperCase();
        const sp = String(this.devForm.sub_protocol || (cm === 'ETHERNET' ? 'MECH_PEER' : 'RAW_SERIAL')).toUpperCase();
        this.devForm.group_name = String(this.devForm.group_name || 'GENERAL').trim().toUpperCase();
        if (String(this.devForm.protocol || '').toUpperCase() === 'MECHLINK' || sp === 'MECHLINK') {
          this.devForm.protocol = 'MECHLINK';
          this.devForm.sub_protocol = 'MECHLINK';
          this.devForm.port = Number(this.devForm.port || 12077);
        } else if (String(this.devForm.protocol || '').toUpperCase() === 'MECH_MINI' || sp === 'MECH_MINI') {
          this.devForm.protocol = 'MECH_MINI';
          this.devForm.sub_protocol = 'MECH_MINI';
          this.devForm.port = Number(this.devForm.port || 12077);
        } else if (cm === 'ETHERNET') {
          if (sp === 'MECH_PEER') this.devForm.protocol = 'MECH_PEER';
          else if (sp === 'MODBUS_TCP') this.devForm.protocol = 'MODBUS_TCP';
          else if (sp === 'RAW_UDP') this.devForm.protocol = 'UDP_SOCKET';
          else this.devForm.protocol = 'TCP_SOCKET';
          this.devForm.port = Number(this.devForm.port || (sp === 'MECH_PEER' ? 12000 : 502));
        } else {
          if (cm === 'USB') this.devForm.protocol = 'USB_SERIAL';
          else if (cm === 'RS-232') this.devForm.protocol = 'RS232_SERIAL';
          else if (cm === 'RS-422') this.devForm.protocol = 'RS422_SERIAL';
          else if (cm === 'RS-485') this.devForm.protocol = 'RS485_SERIAL';
          this.devForm.baud_rate = Number(this.devForm.baud_rate || 115200);
          this.devForm.port = this.devForm.baud_rate;
        }
      }
      this.devForm.orig_name = this.devForm.original_name || this.devForm.orig_name || '';
      const res = await this.apiPost('/api/device/save', this.devForm);
      if (!res.ok && res.error) return this.showToast(res.error, 'error');
      const savedName = (res && res.name) ? res.name : this.devForm.name.toLowerCase().replace(/\s+/g, '_');
      this.selDevice = savedName;
      this.devForm.name = savedName;
      this.devForm.original_name = savedName;
      this.devForm.orig_name = savedName;
      if (this.rpcTestForm && this.devForm.comm_method === 'ETHERNET') {
        this.rpcTestForm.peer = savedName;
      }
      if (this.isDbProto(this.devForm.protocol)) {
        this.selDbConn = this.selDevice;
        await this.loadDbTables(this.selDbConn);
      }
      this.showToast(`✓ Saved device '${savedName}'`, 'emerald');
    },

    deviceGlobalPrefixStr(rawName) {
      return String(rawName || '').trim().replace(/[^a-zA-Z0-9_]/g, '_').toLowerCase();
    },

    countDeviceGlobalsUI(rawName) {
      const pref = this.deviceGlobalPrefixStr(rawName);
      if (!pref) return 0;
      const famUpper = pref.toUpperCase();
      const dotPref = pref + '.';
      const list = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      return list.filter(g => {
        if (!g) return false;
        const gf = String(g._orig_family || g.family || 'GENERAL').trim().toUpperCase();
        const gn = String(g._orig_name || g.name || '').trim().toLowerCase();
        if (gf === 'GENERAL' && (gn.startsWith('sys_') || gn === 'loop_ticks')) return false;
        return (famUpper !== 'GENERAL' && gf === famUpper) || gn.startsWith(dotPref);
      }).length;
    },

    deleteDevice(devName = null) {
      const target = (typeof devName === 'string' && devName.trim())
        ? devName.trim()
        : (this.selDevice || (this.devForm && this.devForm.name) || '').trim();
      if (!target) return;
      const devPrefix = this.deviceGlobalPrefixStr(target) || target.toLowerCase();
      const tagCnt = this.countDeviceGlobalsUI(target);
      const countSuffix = tagCnt > 0 ? ` [${tagCnt} tag${tagCnt === 1 ? '' : 's'}]` : '';
      this.askConfirm(
        `Delete device '${target}'?`,
        async ({ checkboxChecked } = {}) => {
          const purgeGlobals = checkboxChecked !== undefined ? Boolean(checkboxChecked) : true;
          const res = await this.apiPost('/api/device/delete', {
            name: target,
            delete_device_globals: purgeGlobals
          });
          if (!res.ok && res.error) return this.showToast(res.error, 'error');
          this.devModalOpen = false;
          if (this.state && Array.isArray(this.state.devices)) {
            this.state.devices = this.state.devices.filter(d => (d.name || '').toLowerCase() !== target.toLowerCase());
          }
          if (this.wiretapOpenMap && this.wiretapOpenMap[target]) {
            const nextOpen = { ...this.wiretapOpenMap };
            delete nextOpen[target];
            this.wiretapOpenMap = nextOpen;
          }
          if (this.wiretapPackets && this.wiretapPackets[target]) {
            const nextPkts = { ...this.wiretapPackets };
            delete nextPkts[target];
            this.wiretapPackets = nextPkts;
          }
          if ((this.selDevice || '').toLowerCase() === target.toLowerCase()) {
            this.selDevice = '';
          }
          if (this.devViewMode === 'workspace' && this.popoutMode !== 'device') {
            this.devViewMode = 'directory';
          }
          await this.fetchFullState(false);
          if (typeof this.showToast === 'function') {
            const delN = Number(res.deleted_globals_count || 0);
            this.showToast(
              delN > 0
                ? `✓ Deleted device '${target}' and ${delN} '${devPrefix}.*' global(s)`
                : `✓ Deleted device '${target}'`,
              'cyan'
            );
          }
        },
        'DELETE DEVICE',
        'Delete Device',
        {
          checkboxLabel: `Also delete globals created by this device (${devPrefix}.*)${countSuffix}`,
          checkboxChecked: true
        }
      );
    },

    // --- FLEET RPC & INBOUND / OUTBOUND API METHODS ---
    localNodeBaseUrl() {
      if (typeof window !== 'undefined' && window.location && window.location.origin) {
        return window.location.origin;
      }
      return 'http://127.0.0.1:12000';
    },

    activeFleetTokenPreview() {
      if (this.state && this.state.local_api_token_preview) return this.state.local_api_token_preview;
      const keys = (this.state && Array.isArray(this.state.api_keys)) ? this.state.api_keys : [];
      if (keys.length > 0 && (keys[0].key_prefix || keys[0].key_token)) return keys[0].key_prefix || keys[0].key_token;
      return this.authToken || '<YOUR_MECH_TOKEN>';
    },

    openPeerRpcTester(d) {
      if (d && d.name) {
        this.rpcTestForm.peer = d.name;
        if (Array.isArray(d.remote_blocks) && d.remote_blocks.length > 0 && !this.rpcTestForm.block) {
          this.rpcTestForm.block = d.remote_blocks[0].name || d.remote_blocks[0];
        }
      }
      if (!this.rpcTestForm.block) this.rpcTestForm.block = 'thermostat_ctrl';
    },

    async runPeerRpcTest() {
      const peer = (this.rpcTestForm.peer || '').trim();
      const block = (this.rpcTestForm.block || '').trim();
      if (!peer || !block) return this.showToast('Select a Remote Peer and enter a Function Block name.', 'error');
      let args = [];
      let kwargs = {};
      try {
        args = JSON.parse((this.rpcTestForm.args_json || '[]').trim() || '[]');
      } catch (e) {
        return this.showToast('Invalid Positional Args JSON array: ' + e.message, 'error');
      }
      try {
        kwargs = JSON.parse((this.rpcTestForm.kwargs_json || '{}').trim() || '{}');
      } catch (e) {
        return this.showToast('Invalid Keyword Args JSON object: ' + e.message, 'error');
      }
      this.rpcTestBusy = true;
      try {
        const res = await this.apiPost('/api/rpc/peer_test', {
          peer,
          action: 'call',
          block,
          args,
          kwargs
        });
        this.rpcTestResult = JSON.stringify(res, null, 2);
      } catch (e) {
        this.rpcTestResult = JSON.stringify({ ok: false, error: String(e) }, null, 2);
      } finally {
        this.rpcTestBusy = false;
      }
    },

    async runPeerGvlTest(mode) {
      const peer = (this.rpcTestForm.peer || '').trim();
      const gname = (this.rpcTestForm.gvl_name || '').trim();
      if (!peer || !gname) return this.showToast('Select a Remote Peer and enter a Global Variable name.', 'error');
      let val = this.rpcTestForm.gvl_value;
      if (val !== '' && !isNaN(Number(val))) val = Number(val);
      this.rpcTestBusy = true;
      try {
        const res = await this.apiPost('/api/rpc/peer_test', {
          peer,
          action: mode === 'set' ? 'set_global' : 'get_global',
          name: gname,
          value: val
        });
        this.rpcTestResult = JSON.stringify(res, null, 2);
      } catch (e) {
        this.rpcTestResult = JSON.stringify({ ok: false, error: String(e) }, null, 2);
      } finally {
        this.rpcTestBusy = false;
      }
    },

    async runOutboundApiTest() {
      const conn = (this.outboundTestForm.connector || '').trim();
      if (!conn) return this.showToast('Select an Outbound REST / Webhook Connector first.', 'error');
      let payload = null;
      const raw = (this.outboundTestForm.payload_json || '').trim();
      if (raw) {
        try {
          payload = JSON.parse(raw);
        } catch (e) {
          payload = raw;
        }
      }
      this.outboundTestBusy = true;
      try {
        const res = await this.apiPost('/api/rpc/peer_test', {
          peer: conn,
          action: 'api_call',
          path: (this.outboundTestForm.path || '').trim(),
          method: (this.outboundTestForm.method || 'POST').trim(),
          payload
        });
        this.outboundTestResult = JSON.stringify(res, null, 2);
      } catch (e) {
        this.outboundTestResult = JSON.stringify({ ok: false, error: String(e) }, null, 2);
      } finally {
        this.outboundTestBusy = false;
      }
    },

    inboundBlockExampleKwargs(bname) {
      const blk = (this.state.blocks || []).find(b => b.name === bname);
      if (!blk) return { target_temp: 72.5, mode: 1 };
      let pList = [];
      if (typeof this.parseBlockParamsList === 'function') {
        pList = this.parseBlockParamsList(blk);
      }
      if (!pList.length) return {};
      const out = {};
      pList.forEach(p => {
        const raw = (p.test_value !== undefined && String(p.test_value).trim() !== '') ? p.test_value : p.default;
        const dt = (p.type || 'float').toLowerCase();
        if (dt === 'float' || dt === 'int') {
          const n = Number(raw);
          out[p.name] = isNaN(n) ? 0 : n;
        } else if (dt === 'bool') {
          out[p.name] = ['true', '1', 'yes', 'on'].includes(String(raw).toLowerCase());
        } else {
          out[p.name] = String(raw ?? '').replace(/^['"]|['"]$/g, '');
        }
      });
      return out;
    },

    inboundCurlSnippet() {
      const bname = this.inboundInspectBlock || ((this.state.blocks && this.state.blocks[0]) ? this.state.blocks[0].name : 'thermostat_ctrl');
      const kw = this.inboundBlockExampleKwargs(bname);
      const body = JSON.stringify({ block: bname, args: [], kwargs: kw });
      const url = `${this.localNodeBaseUrl()}/api/rpc/call`;
      const key = this.activeFleetTokenPreview();
      return `curl -X POST "${url}" \\\n  -H "Content-Type: application/json" \\\n  -H "X-Mech-Token: ${key}" \\\n  -d '${body}'`;
    },

    inboundDlangRpcSnippet() {
      const bname = this.inboundInspectBlock || ((this.state.blocks && this.state.blocks[0]) ? this.state.blocks[0].name : 'thermostat_ctrl');
      const kw = JSON.stringify(this.inboundBlockExampleKwargs(bname));
      const host = (this.state.system_diag && this.state.system_diag.hostname) ? this.state.system_diag.hostname : 'peer_node';
      const firstG = (this.state.globals && this.state.globals[0]) ? this.state.globals[0].name : 'temp_f';
      return `// Native Dlang Function Block (mech_sdk.d over WireGuard mech0)\ndouble pv = dev.rpc_get_float_or("${host}", "${firstG}", 70.0);\nbool setOk = dev.rpc_set_global("${host}", "${firstG}", pv);\nstring res = dev.rpc_call("${host}", "${bname}", \`${kw}\`);\nif (dev.last_ok()) {\n    mech_print(res);\n}`;
    },

    async runInboundRpcConsoleTest() {
      const bname = this.inboundInspectBlock || ((this.state.blocks && this.state.blocks[0]) ? this.state.blocks[0].name : 'thermostat_ctrl');
      let kwargs = {};
      const raw = (this.inboundConsoleKwargs || '').trim();
      if (raw) {
        try {
          kwargs = JSON.parse(raw);
        } catch (e) {
          return this.showToast('Invalid kwargs JSON: ' + e.message, 'error');
        }
      } else {
        kwargs = this.inboundBlockExampleKwargs(bname);
      }
      this.inboundConsoleBusy = true;
      try {
        const res = await fetch('/api/rpc/call', {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            ...this.authHeaders(),
            'X-Mech-Api-Key': this.activeFleetTokenPreview()
          },
          body: JSON.stringify({ block: bname, args: [], kwargs })
        });
        const data = await res.json();
        this.inboundConsoleResult = JSON.stringify(data, null, 2);
        await this.fetchFullState(false);
      } catch (e) {
        this.inboundConsoleResult = JSON.stringify({ ok: false, error: String(e) }, null, 2);
      } finally {
        this.inboundConsoleBusy = false;
      }
    },

    // --- VISUAL DATABASE & SQLITE TABLE STUDIO METHODS ---
    async exploreDbConnectorTables(d) {
      if (!d || !d.name) return;
      this.selDevice = d.name;
      this.selDbConn = d.name;
      this.selDbTable = '';
      this.dbStudioMsg = '';
      this.dbSubView = 'explorer';
      await this.loadDbTables(d.name);
    },

    async openDbSqlStudio(presetSql = null) {
      this.dbSubView = 'sql';
      if (!this.selDbConn) {
        const dbDevs = (this.state.devices || []).filter(d => this.isDbProto(d.protocol));
        this.selDbConn = dbDevs.length ? dbDevs[0].name : 'local_historian';
      }
      if (presetSql) {
        this.dbSqlQuery = presetSql;
      } else if (!(this.dbSqlQuery || '').trim()) {
        this.dbSqlQuery = 'SELECT * FROM sensor_telemetry ORDER BY id DESC LIMIT 50;';
      }
      await this.runDbSqlQuery();
    },

    async inspectDbConnector(d) {
      if (!d || !d.name) return;
      this.selDevice = d.name;
      this.selDbConn = d.name;
      this.dbStudioMsg = '';
      await this.loadDbTables(d.name);
    },

    async loadDbTables(connName) {
      const target = connName || this.selDbConn || 'local_historian';
      if (!target) return;
      this.selDbConn = target;
      this.dbStudioBusy = true;
      try {
        const res = await fetch('/api/db/tables', {
          method: 'POST',
          headers: this.authHeaders({ 'Content-Type': 'application/json' }),
          body: JSON.stringify({ name: target })
        });
        const data = await res.json();
        if (data.ok) {
          this.dbTablesList = data.tables || [];
          if (data.warning) this.dbStudioMsg = data.warning;
          const devObj = (this.state.devices || []).find(x => x.name === target);
          if (devObj && data.spooled_count !== undefined) {
            devObj.spooled_count = data.spooled_count;
            if (data.status) devObj.last_status = data.status;
          }
          if (this.dbTablesList.length > 0) {
            const keep = this.dbTablesList.find(t => t.name === this.selDbTable);
            await this.selectDbTable(keep ? keep.name : this.dbTablesList[0].name);
          } else {
            this.selDbTable = '';
            this.dbPreviewCols = [];
            this.dbPreviewRows = [];
          }
        } else if (data.error) {
          this.dbStudioMsg = data.error;
        }
      } catch (e) {
        this.dbStudioMsg = String(e);
      } finally {
        this.dbStudioBusy = false;
      }
    },

    async selectDbTable(tableName) {
      if (!this.selDbConn || !tableName) return;
      this.selDbTable = tableName;
      try {
        const res = await fetch('/api/db/table/preview', {
          method: 'POST',
          headers: this.authHeaders({ 'Content-Type': 'application/json' }),
          body: JSON.stringify({ name: this.selDbConn, table: tableName, limit: 50 })
        });
        const data = await res.json();
        if (data.ok) {
          this.dbPreviewCols = data.columns || [];
          this.dbPreviewRows = data.rows || [];
        }
      } catch (e) {}
    },

    filteredDbPreviewRows() {
      const rows = Array.isArray(this.dbPreviewRows) ? this.dbPreviewRows : [];
      const q = (this.dbRowFilter || '').trim().toLowerCase();
      if (!q) return rows;
      return rows.filter(r => {
        if (!r || typeof r !== 'object') return false;
        return Object.values(r).some(v => String(v ?? '').toLowerCase().includes(q));
      });
    },

    async exportDbTableCsv() {
      const conn = this.selDbConn || 'local_historian';
      const tbl = this.selDbTable || 'sensor_telemetry';
      const url = `/api/db/table/export_csv?name=${encodeURIComponent(conn)}&table=${encodeURIComponent(tbl)}&limit=5000`;
      try {
        const hdrs = typeof this.authHeaders === 'function' ? this.authHeaders() : {};
        const r = await fetch(url, { headers: hdrs });
        if (!r.ok) {
          let errMsg = `CSV export failed (HTTP ${r.status})`;
          try { const j = await r.json(); if (j && j.error) errMsg = j.error; } catch (_) {}
          return this.showToast(errMsg, 'error');
        }
        const blob = await r.blob();
        const objUrl = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = objUrl;
        a.download = `${conn}_${tbl}.csv`;
        document.body.appendChild(a);
        a.click();
        document.body.removeChild(a);
        setTimeout(() => URL.revokeObjectURL(objUrl), 3000);
        this.showToast(`Exported ${conn}::${tbl} CSV`, 'cyan');
      } catch (e) {
        this.showToast('CSV export failed', 'error');
      }
    },

    truncateDbTable() {
      const conn = this.selDbConn || 'local_historian';
      const tbl = this.selDbTable;
      if (!tbl) return this.showToast('Select a table to clear/truncate first.', 'error');
      this.askConfirm(
        `Clear / truncate all rows in '${conn}::${tbl}'? The table schema will be preserved.`,
        async () => {
          const res = await this.apiPost('/api/db/table/truncate', { name: conn, table: tbl });
          if (!res.ok) return this.showToast(res.error || 'Truncate failed.', 'error');
          this.dbStudioMsg = `Cleared table '${tbl}'`;
          this.showToast(`Cleared all rows from ${conn}::${tbl}`, 'amber');
          await this.loadDbTables(conn);
        },
        'CLEAR / TRUNCATE TABLE',
        'Truncate Table'
      );
    },

    syncHistorianFormFromState() {
      const h = (this.state && this.state.historian) ? this.state.historian : null;
      if (!h) return;
      this.historianForm = {
        enabled: h.enabled !== undefined ? Boolean(h.enabled) : true,
        connector: h.connector || 'local_historian',
        table: h.table || 'sensor_telemetry',
        interval_mode: h.interval_mode || '5s',
        retention_limit: Number(h.retention_limit || 10000),
        tags: Array.isArray(h.tags) ? [...h.tags] : ['temp_f', 'humidity', 'pressure_inhg', 'heater_active']
      };
    },

    formatScopedGlobalRef(g) {
      if (!g || !g.name) return '';
      const fam = String(g.family || 'GENERAL').trim().toLowerCase();
      return `${fam}.${g.name}`;
    },

    isHistorianTagSelected(gOrName) {
      if (!Array.isArray(this.historianForm.tags)) return false;
      if (typeof gOrName === 'string') {
        const low = gOrName.trim().toLowerCase();
        return this.historianForm.tags.some(t => String(t).trim().toLowerCase() === low);
      }
      if (!gOrName || !gOrName.name) return false;
      const scoped = this.formatScopedGlobalRef(gOrName).toLowerCase();
      const famUp = String(gOrName.family || 'GENERAL').trim().toUpperCase();
      const bareLow = String(gOrName.name).trim().toLowerCase();
      const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      const sameNameCount = globs.filter(x => x && String(x.name || '').toLowerCase() === bareLow).length;
      return this.historianForm.tags.some(t => {
        let s = String(t || '').trim().toLowerCase();
        if (s.startsWith('g.')) s = s.slice(2).trim();
        if (s === scoped) return true;
        if (!s.includes('.') && s === bareLow && (famUp === 'GENERAL' || sameNameCount <= 1)) return true;
        return false;
      });
    },

    toggleHistorianTag(gOrName) {
      if (!Array.isArray(this.historianForm.tags)) this.historianForm.tags = [];
      const isObj = gOrName && typeof gOrName === 'object';
      const scoped = isObj ? this.formatScopedGlobalRef(gOrName) : String(gOrName || '').trim();
      if (!scoped) return;
      const scopedLow = scoped.toLowerCase();
      const famUp = isObj ? String(gOrName.family || 'GENERAL').trim().toUpperCase() : '';
      const bareLow = isObj ? String(gOrName.name || '').trim().toLowerCase() : scopedLow;
      const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
      const sameNameCount = isObj ? globs.filter(x => x && String(x.name || '').toLowerCase() === bareLow).length : 1;
      const existingIdx = this.historianForm.tags.findIndex(t => {
        let s = String(t || '').trim().toLowerCase();
        if (s.startsWith('g.')) s = s.slice(2).trim();
        if (s === scopedLow) return true;
        if (isObj && !s.includes('.') && s === bareLow && (famUp === 'GENERAL' || sameNameCount <= 1)) return true;
        return false;
      });
      if (existingIdx >= 0) {
        this.historianForm.tags.splice(existingIdx, 1);
      } else {
        this.historianForm.tags.push(scoped);
      }
    },

    async saveHistorianConfig() {
      this.historianBusy = true;
      try {
        const res = await this.apiPost('/api/db/historian/config', this.historianForm);
        if (!res.ok) return this.showToast(res.error || 'Failed to save Auto-Historian config.', 'error');
        if (res.historian) {
          this.state.historian = res.historian;
          this.syncHistorianFormFromState();
        }
        this.historianMsg = `Saved Auto-Historian (${this.historianForm.enabled ? 'ACTIVE @ ' + this.historianForm.interval_mode : 'PAUSED'}, keep latest ${this.historianForm.retention_limit} rows)`;
        this.showToast('Auto-Historian Logger configuration saved!', 'green');
        if (this.selDbConn) await this.loadDbTables(this.selDbConn);
      } finally {
        this.historianBusy = false;
      }
    },

    async triggerHistorianSnapshot() {
      this.historianBusy = true;
      try {
        const res = await this.apiPost('/api/db/historian/snapshot', {});
        if (!res.ok) return this.showToast(res.error || 'Failed to record snapshot.', 'error');
        if (res.historian) {
          this.state.historian = res.historian;
        }
        this.historianMsg = `Recorded ${res.inserted || 0} tag(s) to ${this.historianForm.connector}::${this.historianForm.table} at ${(res.historian && res.historian.last_logged_at) || 'NOW'}`;
        this.showToast(`Recorded ${res.inserted || 0} live global tags to sensor_telemetry!`, 'green');
        if (this.selDbConn) await this.loadDbTables(this.selDbConn);
      } finally {
        this.historianBusy = false;
      }
    },

    async runDbSqlQuery(presetSql = null) {
      if (presetSql) this.dbSqlQuery = presetSql;
      const conn = this.selDbConn || 'local_historian';
      const sql = (this.dbSqlQuery || '').trim();
      if (!sql) return this.showToast('Enter a SQL query to execute.', 'error');
      this.dbSqlBusy = true;
      this.dbSqlMsg = '';
      try {
        const res = await fetch('/api/db/query', {
          method: 'POST',
          headers: this.authHeaders({ 'Content-Type': 'application/json' }),
          body: JSON.stringify({ name: conn, sql })
        });
        const data = await res.json();
        if (!data.ok) {
          this.dbSqlMsg = `SQL Error: ${data.error || 'Execution failed'}`;
          this.showToast(this.dbSqlMsg, 'error');
          return;
        }
        this.dbSqlResultCols = data.columns || [];
        this.dbSqlResultRows = data.rows || [];
        this.dbSqlRowCount = data.row_count || 0;
        this.dbSqlMsg = `Executed on dev.${conn} in ${data.elapsed_ms || 0} ms • ${this.dbSqlRowCount} row(s) returned`;
        await this.loadDbTables(conn);
      } catch (e) {
        this.dbSqlMsg = `SQL Error: ${String(e)}`;
      } finally {
        this.dbSqlBusy = false;
      }
    },

    addDbNewColRow() {
      const idx = (this.dbNewTableCols || []).length + 1;
      this.dbNewTableCols.push({ name: `col_${idx}`, type: 'REAL' });
    },

    removeDbNewColRow(idx) {
      this.dbNewTableCols.splice(idx, 1);
    },

    async createDbTableVisual() {
      if (!this.selDbConn) return this.showToast('Select a Database Connector first.', 'error');
      const tname = (this.dbNewTableName || '').trim();
      if (!tname) return this.showToast('Enter a Table Name.', 'error');
      const res = await this.apiPost('/api/db/table/create', {
        name: this.selDbConn,
        table: tname,
        columns: this.dbNewTableCols
      });
      if (!res.ok) return this.showToast(res.error || 'Failed to create table.', 'error');
      this.dbNewTableName = '';
      this.dbNewTableOpen = false;
      this.selDbTable = res.table || tname;
      this.dbStudioMsg = res.warning ? `Created '${this.selDbTable}' in local failover (${res.warning})` : `Created table '${this.selDbTable}'`;
      await this.loadDbTables(this.selDbConn);
    },

    async pushTestRowToDb() {
      if (!this.selDbConn) return this.showToast('Select a Database Connector first.', 'error');
      const tname = this.selDbTable || this.dbNewTableName || 'telemetry_log';
      let payloadData = {};
      if (this.dbPushGlobalName) {
        const gObj = (this.state.globals || []).find(g => g.name === this.dbPushGlobalName);
        const val = gObj ? (gObj.live_value !== undefined ? gObj.live_value : gObj.value_str) : '';
        payloadData = { global_var: `g.${this.dbPushGlobalName}`, [this.dbPushGlobalName]: val };
      } else {
        const raw = (this.dbPushCustomJson || '').trim();
        if (raw.startsWith('{') || raw.startsWith('[')) {
          try {
            payloadData = JSON.parse(raw);
          } catch (e) {
            return this.showToast('Invalid JSON in Quick Push payload: ' + e.message, 'error');
          }
        } else if (!isNaN(Number(raw)) && raw !== '') {
          payloadData = { value: Number(raw) };
        } else {
          payloadData = { value: raw };
        }
      }
      const res = await this.apiPost('/api/db/table/push_test', {
        name: this.selDbConn,
        table: tname,
        data: payloadData
      });
      if (!res.ok) return this.showToast(res.error || 'Push failed.', 'error');
      if (res.spooled) {
        this.dbStudioMsg = `SPOOLED_LOCAL: Remote unreachable — row safely spooled to ${res.failover_file} (${res.spooled_count} queued)`;
      } else {
        this.dbStudioMsg = `Pushed ${res.inserted} row(s) to ${this.selDbConn}::${res.table} (${res.latency_ms} ms)`;
      }
      this.selDbTable = res.table || tname;
      await this.loadDbTables(this.selDbConn);
    },

    async pingDbConnector(d) {
      const res = await this.apiPost('/api/device/ping', { name: d.name });
      if (this.selDbConn === d.name) {
        await this.loadDbTables(d.name);
      }
      if (res.ok) {
        this.dbStudioMsg = `${d.name} ONLINE (${res.latency_ms} ms)`;
      } else {
        this.dbStudioMsg = res.error ? `${d.name}: ${res.error}` : `${d.name} OFFLINE`;
      }
    },

    async flushDbSpool(d) {
      const res = await this.apiPost('/api/db/spool/flush', { name: d.name });
      if (res.ok) {
        this.dbStudioMsg = `Synced ${res.synced_rows} spooled row(s) to remote '${d.name}' (Remaining: ${res.remaining_spooled})`;
        if (this.selDbConn === d.name) await this.loadDbTables(d.name);
      } else {
        this.showToast(res.error || 'Failed to sync spool.', 'error');
      }
    },

    formatDbCell(val) {
      if (val === null || val === undefined) return 'NULL';
      if (typeof val === 'object') {
        try { return JSON.stringify(val); } catch (e) { return String(val); }
      }
      return String(val);
    },

    copyNodeUuid() {
      const uuid = (this.state && this.state.node_uuid) ? String(this.state.node_uuid).trim() : '';
      if (!uuid) return;
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(uuid).catch(() => {});
      }
      if (typeof this.showToast === 'function') {
        this.showToast(`Copied Node UUID: ${uuid}`, 'cyan');
      }
    },

    async exportFleetSnapshot() {
      try {
        const hdrs = typeof this.authHeaders === 'function' ? this.authHeaders() : {};
        const r = await fetch('/api/fleet/snapshot/export?download=1', { headers: hdrs });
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
        if (typeof this.showToast === 'function') {
          this.showToast('Exported Cartridge Snapshot JSON', 'cyan');
        }
      } catch (e) {
        if (typeof this.showToast === 'function') {
          this.showToast('Snapshot export failed', 'error');
        }
      }
    },

    async importFleetSnapshotFile(e) {
      const file = e && e.target && e.target.files && e.target.files[0];
      if (!file) return;
      const fname = file.name;
      e.target.value = '';
      try {
        const text = await file.text();
        const payload = JSON.parse(text);
        this.askConfirm(`Deploy Cartridge Snapshot '${fname}' into this node? (Current DB will be backed up to mech_studio.db.bak and all blocks recompiled)`, async () => {
          const res = await this.apiPost('/api/fleet/snapshot/deploy', payload);
          if (res && res.ok) {
            await this.fetchFullState(false);
            if (typeof this.refreshActiveEditorsAfterMount === 'function') {
              this.refreshActiveEditorsAfterMount();
            }
            const c = res.counts || {};
            if (typeof this.showToast === 'function') {
              this.showToast(`Deployed '${fname}' (${c.globals || 0} globals, ${c.blocks || 0} blocks, ${c.tasks || 0} tasks)`, 'emerald');
            }
          } else if (typeof this.showToast === 'function') {
            this.showToast((res && res.error) || 'Snapshot deployment failed', 'error');
          }
        }, 'DEPLOY CARTRIDGE SNAPSHOT', 'Deploy Snapshot');
      } catch (err) {
        if (typeof this.showToast === 'function') {
          this.showToast('Invalid snapshot JSON file: ' + (err && err.message ? err.message : err), 'error');
        }
      }
    },

    // --- ETHERNET PORT ROLES & STATELESS DEDICATED LOCAL I/O RACK ---
    nicRolesList() {
      if (this.state && Array.isArray(this.state.nic_roles) && this.state.nic_roles.length) {
        return this.state.nic_roles;
      }
      const hw = (this.state && this.state.system_hw) ? this.state.system_hw : {};
      return Array.isArray(hw.physical_nics) ? hw.physical_nics : [];
    },

    draftRoleForNic(nic) {
      if (!nic) return 'UNASSIGNED';
      const ifn = nic.ifname || nic.iface || '';
      if (nic.locked) return 'WAN_UPLINK';
      if (this.nicRoleDrafts && this.nicRoleDrafts[ifn]) return this.nicRoleDrafts[ifn];
      return nic.role || 'UNASSIGNED';
    },

    defaultCidrForNicRole(nic, roleVal) {
      const ifn = (nic && (nic.ifname || nic.iface)) || '';
      const role = String(roleVal || 'UNASSIGNED').toUpperCase();
      if (role === 'WAN_UPLINK') {
        return (nic && (nic.ipv4_cidr || (nic.ipv4 ? `${nic.ipv4}/24` : ''))) || 'DHCP / Plant LAN';
      }
      if (role === 'DEDICATED_LOCAL_IO') {
        if (nic && nic.ipv4_cidr && (nic.ipv4_cidr.startsWith('192.168.77.') || nic.ipv4_cidr.startsWith('192.168.78.'))) {
          return nic.ipv4_cidr;
        }
        const used77 = this.nicRolesList().some(x => {
          const k = x && (x.ifname || x.iface);
          if (!k || k === ifn) return false;
          const r = this.draftRoleForNic(x);
          const linkActive = (typeof x.carrier === 'number')
            ? (x.carrier === 1)
            : Boolean(x.link_up || x.operstate === 'up');
          const c = String((this.nicCidrDrafts && this.nicCidrDrafts[k]) || x.ipv4_cidr || x.ipv4 || '');
          return r === 'DEDICATED_LOCAL_IO' && linkActive && c.startsWith('192.168.77.');
        });
        return used77 ? '192.168.78.1/24' : '192.168.77.1/24';
      }
      if (role === 'MACHINE_LAN') {
        const wanPrefixes = this.nicRolesList()
          .filter(x => x && (x.wan_protected || String(x.role || '').toUpperCase() === 'WAN_UPLINK'))
          .map(x => {
            const ip = String(x.ipv4 || String(x.ipv4_cidr || '').split('/')[0] || '').trim();
            const parts = ip.split('.');
            return parts.length === 4 ? (parts.slice(0, 3).join('.') + '.') : '';
          })
          .filter(Boolean);
        const conflictsWan = Boolean(nic && nic.ipv4_cidr && wanPrefixes.some(p => nic.ipv4_cidr.startsWith(p)));
        if (nic && nic.ipv4_cidr &&
            !nic.wan_protected &&
            !conflictsWan &&
            !nic.ipv4_cidr.startsWith('192.168.77.') &&
            !nic.ipv4_cidr.startsWith('192.168.78.') &&
            !nic.ipv4_cidr.startsWith('10.77.')) {
          return nic.ipv4_cidr;
        }
        return '192.168.50.1/24';
      }
      return '';
    },

    isNicOsIpMissing(nic) {
      if (!nic) return false;
      const role = String(nic.role || '').toUpperCase();
      if (role !== 'DEDICATED_LOCAL_IO' && role !== 'MACHINE_LAN') return false;
      if (typeof nic.os_ip_bound === 'boolean') return !nic.os_ip_bound;
      const exp = String(nic.expected_ip || String(nic.ipv4_cidr || '').split('/')[0] || '').trim();
      if (!exp) return !nic.ipv4;
      const liveIps = (Array.isArray(nic.ips) && nic.ips.length) ? nic.ips : (nic.ipv4 ? [nic.ipv4] : []);
      return !liveIps.includes(exp);
    },

    dedicatedLocalIoNics() {
      return this.nicRolesList().filter(n => n && String(n.role || '').toUpperCase() === 'DEDICATED_LOCAL_IO');
    },

    mechMiniBusStats() {
      const ml = (this.state && this.state.mechlink) || null;
      const mm = (this.state && this.state.mech_mini) || {};
      const src = (ml && ml.udp_port) ? ml : mm;
      return {
        udp_port: Number(src.udp_port || mm.udp_port || 12077),
        rx_pkts: Number(src.udp_rx_packets || mm.udp_rx_packets || 0),
        tx_pkts: Number(src.udp_tx_packets || mm.udp_tx_packets || 0),
        dropped_pkts: Number(src.dropped_non_io_packets || mm.dropped_non_io_packets || 0),
        active_nics: Array.isArray(src.dedicated_io_nics) ? src.dedicated_io_nics : (Array.isArray(mm.dedicated_io_nics) ? mm.dedicated_io_nics : [])
      };
    },

    draftCidrForNic(nic) {
      if (!nic) return '';
      const ifn = nic.ifname || nic.iface || '';
      if (this.nicCidrDrafts && this.nicCidrDrafts[ifn] !== undefined) {
        return this.nicCidrDrafts[ifn];
      }
      const role = this.draftRoleForNic(nic);
      if (role === 'UNASSIGNED') return '';
      return nic.ipv4_cidr || this.defaultCidrForNicRole(nic, role);
    },

    onDraftNicRoleChange(nic, newRole) {
      if (!nic) return;
      const ifn = nic.ifname || nic.iface || '';
      if (!ifn || nic.locked) return;
      if (!this.nicRoleDrafts) this.nicRoleDrafts = {};
      this.nicRoleDrafts = { ...this.nicRoleDrafts, [ifn]: newRole };
      const suggested = this.defaultCidrForNicRole(nic, newRole);
      this.nicCidrDrafts = { ...this.nicCidrDrafts, [ifn]: suggested };
    },

    async applyDeviceTabNicRole(nic) {
      if (!nic) return;
      const ifname = nic.ifname || nic.iface || '';
      if (!ifname) return;
      if (nic.locked) {
        return this.showToast(`${ifname} is the locked WAN / Plant Uplink and cannot be modified.`, 'warn');
      }
      const role = this.draftRoleForNic(nic);
      const cidr = String(this.draftCidrForNic(nic) || '').trim();
      this.nicRoleSavingIf = ifname;
      try {
        const res = await this.apiPost('/api/hal/nic_roles', {
          ifname,
          role,
          ipv4_cidr: role === 'UNASSIGNED' ? '' : cidr
        });
        if (res && res.ok) {
          const updated = res.nic_roles || res.physical_nics || [];
          if (this.state) {
            this.state.nic_roles = updated;
            if (this.state.system_hw) this.state.system_hw.physical_nics = updated;
          }
          // Sync drafts to authoritative backend role table (e.g. if conflicting subnet moved from another NIC)
          const nextRoleDrafts = { ...(this.nicRoleDrafts || {}) };
          const nextCidrDrafts = { ...(this.nicCidrDrafts || {}) };
          updated.forEach(u => {
            const k = u && (u.ifname || u.iface);
            if (k) {
              nextRoleDrafts[k] = u.role || 'UNASSIGNED';
              nextCidrDrafts[k] = u.ipv4_cidr || '';
            }
          });
          this.nicRoleDrafts = nextRoleDrafts;
          this.nicCidrDrafts = nextCidrDrafts;
          await this.fetchFullState(false);
          const appliedRec = updated.find(u => (u.ifname || u.iface) === ifname);
          const shownCidr = (appliedRec && appliedRec.ipv4_cidr) || cidr;
          this.showToast(`✓ Configured ${ifname} as ${role}${shownCidr && role !== 'UNASSIGNED' ? ' (' + shownCidr + ')' : ''}`, 'green');
        } else {
          const updated = (res && (res.nic_roles || res.physical_nics)) || null;
          if (updated && this.state) {
            this.state.nic_roles = updated;
            if (this.state.system_hw) this.state.system_hw.physical_nics = updated;
          }
          await this.fetchFullState(false);
          this.showToast((res && res.error) || `Failed to apply OS role on ${ifname}`, 'error');
        }
      } catch (err) {
        this.showToast((err && err.message) || `Network error applying role on ${ifname}`, 'error');
      } finally {
        this.nicRoleSavingIf = '';
      }
    },

    isMechMiniDevice(d) {
      if (!d) return false;
      return String(d.protocol || '').toUpperCase() === 'MECH_MINI' ||
             String(d.sub_protocol || '').toUpperCase() === 'MECH_MINI';
    },

    isMechLinkDevice(d) {
      if (!d) return false;
      return String(d.protocol || '').toUpperCase() === 'MECHLINK' ||
             String(d.sub_protocol || '').toUpperCase() === 'MECHLINK';
    },

    discoveredMechMiniList() {
      return (this.state && this.state.mech_mini && Array.isArray(this.state.mech_mini.discovered))
        ? this.state.mech_mini.discovered.filter(d => d && d.online === true)
        : [];
    },

    discoveredMechLinkList() {
      return (this.state && this.state.mechlink && Array.isArray(this.state.mechlink.discovered))
        ? this.state.mechlink.discovered.filter(d => d && d.online === true)
        : [];
    },

    adoptedMechLinkList() {
      return (this.state && this.state.mechlink && Array.isArray(this.state.mechlink.adopted))
        ? this.state.mechlink.adopted
        : [];
    },

    totalDiscoveredLocalIoCount() {
      return this.discoveredMechLinkList().length + this.discoveredMechMiniList().length;
    },

    totalAdoptedLocalIoCount() {
      return this.adoptedMechLinkList().length + this.adoptedMechMiniList().length;
    },

    unassignedPortBeacons() {
      const mlList = (this.state && this.state.mechlink && Array.isArray(this.state.mechlink.unassigned_port_beacons))
        ? this.state.mechlink.unassigned_port_beacons
        : [];
      const mmList = (this.state && this.state.mech_mini && Array.isArray(this.state.mech_mini.unassigned_port_beacons))
        ? this.state.mech_mini.unassigned_port_beacons
        : [];
      const seen = new Set();
      const out = [];
      [...mlList, ...mmList].forEach(b => {
        if (!b || !b.ifname) return;
        const k = `${b.ifname}_${b.uid_hex || ''}`;
        if (!seen.has(k)) {
          seen.add(k);
          out.push(b);
        }
      });
      return out;
    },

    async switchDedicatedLocalIoToPort(ifname) {
      const clean = String(ifname || '').trim();
      if (!clean) return;
      this.nicRoleSavingIf = clean;
      try {
        const res = await this.apiPost('/api/hal/nic_roles', {
          ifname: clean,
          role: 'DEDICATED_LOCAL_IO',
          ipv4_cidr: ''
        });
        if (res && res.ok) {
          const updated = res.nic_roles || res.physical_nics || [];
          if (this.state) {
            this.state.nic_roles = updated;
            if (this.state.system_hw) this.state.system_hw.physical_nics = updated;
          }
          const nextRoleDrafts = { ...(this.nicRoleDrafts || {}) };
          const nextCidrDrafts = { ...(this.nicCidrDrafts || {}) };
          updated.forEach(u => {
            const k = u && (u.ifname || u.iface);
            if (k) {
              nextRoleDrafts[k] = u.role || 'UNASSIGNED';
              nextCidrDrafts[k] = u.ipv4_cidr || '';
            }
          });
          this.nicRoleDrafts = nextRoleDrafts;
          this.nicCidrDrafts = nextCidrDrafts;
          await this.fetchFullState(false);
          const appliedRec = updated.find(u => (u.ifname || u.iface) === clean);
          const shownCidr = (appliedRec && appliedRec.ipv4_cidr) || '192.168.77.1/24';
          this.showToast(`✓ Switched Dedicated Local I/O to ${clean} (${shownCidr})`, 'green');
        } else {
          await this.fetchFullState(false);
          this.showToast((res && res.error) || `Failed to switch Dedicated Local I/O to ${clean}`, 'error');
        }
      } catch (err) {
        this.showToast((err && err.message) || `Network error switching Dedicated Local I/O to ${clean}`, 'error');
      } finally {
        this.nicRoleSavingIf = '';
      }
    },

    adoptedMechMiniList() {
      return (this.state && this.state.mech_mini && Array.isArray(this.state.mech_mini.adopted))
        ? this.state.mech_mini.adopted
        : [];
    },

    activeMechMiniForDevice(d) {
      if (!d || !d.name) return null;
      const target = String(d.name).trim().toLowerCase();
      return this.adoptedMechMiniList().find(mm => String(mm.alias_name || '').toLowerCase() === target) || null;
    },

    mechMiniDiag(d) {
      const mm = this.activeMechMiniForDevice(d);
      const epFallback = (d && this.inferCommMethod(d) === 'USB')
        ? (d.address || '/dev/ttyACM0')
        : `${this.cleanPeerHost(d && d.address)}:${(d && d.port) || 12077}`;
      const mmEp = mm
        ? (mm.transport === 'USB_COBS' ? mm.endpoint : `${mm.endpoint}:${mm.udp_port || 12077}`)
        : '';
      return {
        slot_num: Number((d && d.slot_num) || (mm && mm.slot_num) || 0),
        io_ifname: String((d && d.io_ifname) || (mm && mm.io_ifname) || ''),
        assigned_ip: String((d && d.assigned_ip) || (mm && mm.assigned_ip) || ''),
        endpoint: (d && d.endpoint) || mmEp || epFallback,
        rtt_ms: Number((d && d.rtt_ms !== undefined) ? d.rtt_ms : ((mm && mm.rtt_ms !== undefined) ? mm.rtt_ms : ((d && d.last_latency_ms) || 0))),
        rx_ok_count: Number((d && d.rx_ok_count !== undefined) ? d.rx_ok_count : ((mm && mm.rx_ok_count) || 0)),
        crc_err_count: Number((d && d.crc_err_count !== undefined) ? d.crc_err_count : ((mm && mm.crc_err_count) || 0)),
        timeout_count: Number((d && d.timeout_count !== undefined) ? d.timeout_count : ((mm && mm.timeout_count) || 0)),
        watchdog_state: String((d && d.watchdog_state) || (mm && mm.watchdog_state) || 'OFFLINE')
      };
    },

    nextFreeMechMiniSlot() {
      const used = new Set([
        ...this.adoptedMechMiniList().map(x => Number(x.slot_num || 0)),
        ...this.adoptedMechLinkList().map(x => Number(x.slot_num || 0))
      ].filter(n => n > 0));
      for (let s = 1; s <= 64; s++) {
        if (!used.has(s)) return s;
      }
      return 1;
    },

    defaultMechMiniAlias(mm) {
      if (!mm || !mm.uid_hex) return 'saw_cell';
      if (this.mmAdoptAliases[mm.uid_hex] !== undefined) {
        return this.mmAdoptAliases[mm.uid_hex];
      }
      const b = String(mm.board_name || '').toUpperCase();
      let base = 'io_slot';
      if (b.includes('P1AM')) base = 'p1am_rack';
      else if (b.includes('CONTROLLINO')) base = 'saw_cell';
      else if (b.includes('OPTA')) base = 'opta_io';
      const used = new Set(this.adoptedMechMiniList().map(x => String(x.alias_name || '').toLowerCase()));
      if (!used.has(base)) return base;
      const slot = this.nextFreeMechMiniSlot();
      const cand = `${base}_${slot}`;
      if (!used.has(cand)) return cand;
      return `${base}_${String(mm.uid_hex).slice(-4).toLowerCase()}`;
    },

    matchingReplaceSlotsForBoard(mm) {
      if (!mm) return [];
      const sameModel = this.adoptedMechMiniList().filter(x => Number(x.board_model) === Number(mm.board_model));
      // Offline slots first, then by slot_num ascending
      return sameModel.slice().sort((a, b) => {
        if (Boolean(a.online) !== Boolean(b.online)) return a.online ? 1 : -1;
        return Number(a.slot_num || 0) - Number(b.slot_num || 0);
      });
    },

    selectedReplaceSlotNumForBoard(mm) {
      if (!mm || !mm.uid_hex) return 0;
      if (this.mmReplaceSlotSel && this.mmReplaceSlotSel[mm.uid_hex]) {
        return Number(this.mmReplaceSlotSel[mm.uid_hex]);
      }
      const candidates = this.matchingReplaceSlotsForBoard(mm);
      return candidates.length ? Number(candidates[0].slot_num || 0) : 0;
    },

    groupMechMiniTerminals(mm) {
      const chans = (mm && Array.isArray(mm.channels)) ? mm.channels : [];
      if (!chans.length) return [];
      const boardUp = String((mm && mm.board_name) || '').toUpperCase();
      if (boardUp.includes('CONTROLLINO')) {
        const relays = [];
        const digitals = [];
        const analogs = [];
        const interrupts = [];
        const others = [];
        chans.forEach(ch => {
          const lbl = String(ch.term_label || '').toUpperCase();
          if (lbl.startsWith('R') || ch.is_relay) relays.push(ch);
          else if (lbl.startsWith('IN')) interrupts.push(ch);
          else if (lbl.startsWith('D')) digitals.push(ch);
          else if (lbl.startsWith('A')) analogs.push(ch);
          else others.push(ch);
        });
        const groups = [];
        if (relays.length) groups.push({ key: 'relays', title: `Relays R0–R${relays.length - 1}`, badge: '250VAC / 24VDC RELAY', channels: relays });
        if (digitals.length) groups.push({ key: 'digitals', title: `Digital / PWM / Stepper D0–D${digitals.length - 1}`, badge: '24VDC DO / PWM / PUL-DIR', channels: digitals });
        if (analogs.length) groups.push({ key: 'analogs', title: `Analog / Digital Inputs A0–A${analogs.length - 1}`, badge: '0–24V AI / DI', channels: analogs });
        if (interrupts.length) groups.push({ key: 'interrupts', title: `Interrupt Inputs IN0–IN${interrupts.length - 1}`, badge: 'EXT INT DI', channels: interrupts });
        if (others.length) groups.push({ key: 'others', title: 'Auxiliary Terminals', badge: 'AUX', channels: others });
        return groups;
      }

      const slotsMeta = {};
      ((mm && mm.slots) || []).forEach(s => {
        slotsMeta[Number(s.slot_index || 0)] = s;
      });
      const bySlot = {};
      chans.forEach(ch => {
        const si = Number(ch.slot_index || 0);
        if (!bySlot[si]) bySlot[si] = [];
        bySlot[si].push(ch);
      });
      return Object.keys(bySlot).map(Number).sort((a, b) => a - b).map(si => {
        const sm = slotsMeta[si];
        const model = (sm && sm.model_name) ? sm.model_name : (si === 0 ? mm.board_name : `Slot ${si}`);
        const ioSummary = sm ? `${sm.di_count || 0}DI/${sm.do_count || 0}DO/${sm.ai_count || 0}AI/${sm.ao_count || 0}AO` : `${bySlot[si].length} ch`;
        return {
          key: `slot_${si}`,
          title: si === 0 ? `Base Unit: ${model}` : `Expansion Slot ${si}: ${model}`,
          badge: ioSummary,
          channels: bySlot[si]
        };
      });
    },

    async probeMechMiniHardware() {
      const res = await this.apiPost('/api/mech_mini/probe', {});
      if (res && res.ok) {
        this.state.mech_mini = res;
        if (res.mechlink) this.state.mechlink = res.mechlink;
        const dCnt = (Array.isArray(res.discovered) ? res.discovered.length : 0) +
                     (res.mechlink && Array.isArray(res.mechlink.discovered) ? res.mechlink.discovered.length : 0);
        const aCnt = (Array.isArray(res.adopted) ? res.adopted.length : 0) +
                     (res.mechlink && Array.isArray(res.mechlink.adopted) ? res.mechlink.adopted.length : 0);
        this.showToast(`📡 Dedicated Local I/O scan complete: ${dCnt} unassigned, ${aCnt} committed slot(s)`, dCnt > 0 ? 'emerald' : 'cyan');
      } else {
        this.showToast((res && res.error) || 'Dedicated Local I/O scan failed', 'error');
      }
    },

    async adoptMechMini(mm) {
      if (!mm || !mm.uid_hex) return;
      const rawAlias = (this.mmAdoptAliases[mm.uid_hex] !== undefined ? this.mmAdoptAliases[mm.uid_hex] : this.defaultMechMiniAlias(mm));
      const alias = String(rawAlias || '').trim();
      if (!alias) {
        return this.showToast('Enter a slot alias (e.g., saw_cell) before assigning.', 'warn');
      }
      const reqSlot = Number((this.mmAdoptSlotNums && this.mmAdoptSlotNums[mm.uid_hex]) || this.nextFreeMechMiniSlot());
      this.mmBusyUid = mm.uid_hex;
      try {
        const res = await this.apiPost('/api/mech_mini/adopt', {
          uid_hex: mm.uid_hex,
          alias_name: alias,
          slot_num: reqSlot
        });
        if (res && res.ok) {
          this.state.mech_mini = res;
          await this.fetchFullState(false);
          const adoptedRec = this.adoptedMechMiniList().find(x => x.uid_hex === mm.uid_hex);
          const finalAlias = adoptedRec ? adoptedRec.alias_name : alias;
          const finalSlot = adoptedRec ? adoptedRec.slot_num : reqSlot;
          const chCount = (adoptedRec && Array.isArray(adoptedRec.channels)) ? adoptedRec.channels.length : 0;
          this.showToast(`✓ Assigned ${mm.board_name} to Slot ${finalSlot} ('${finalAlias}' · ${adoptedRec ? (adoptedRec.assigned_ip || adoptedRec.endpoint) : ''}) — ${chCount} terminals mapped to g.${finalAlias}.*`, 'emerald');
        } else {
          this.showToast((res && res.error) || 'Failed to assign hardware to slot', 'error');
        }
      } finally {
        this.mmBusyUid = '';
      }
    },

    async replaceMechMiniSlotAction(mm) {
      if (!mm || !mm.uid_hex) return;
      const slotNum = this.selectedReplaceSlotNumForBoard(mm);
      if (!slotNum) {
        return this.showToast('Select a committed slot of the same board family to replace.', 'warn');
      }
      this.mmBusyUid = mm.uid_hex;
      try {
        const res = await this.apiPost('/api/mech_mini/replace_slot', {
          slot_num: slotNum,
          new_uid_hex: mm.uid_hex
        });
        if (res && res.ok) {
          this.state.mech_mini = res;
          await this.fetchFullState(false);
          const adoptedRec = this.adoptedMechMiniList().find(x => x.uid_hex === mm.uid_hex);
          const alias = adoptedRec ? adoptedRec.alias_name : `slot_${slotNum}`;
          this.showToast(`⇄ Replaced Slot ${slotNum} ('${alias}') with ${mm.board_name} UID ${mm.uid_hex} — all pin modes & g.${alias}.* tags preserved!`, 'emerald');
        } else {
          this.showToast((res && res.error) || 'Slot replacement failed', 'error');
        }
      } finally {
        this.mmBusyUid = '';
      }
    },

    releaseMechMiniSlot(mm, closeWorkspaceAfter = false) {
      if (!mm || !mm.alias_name) return;
      const alias = mm.alias_name;
      const devPrefix = this.deviceGlobalPrefixStr(alias) || alias.toLowerCase();
      const tagCnt = this.countDeviceGlobalsUI(alias);
      const countSuffix = tagCnt > 0 ? ` [${tagCnt} tag${tagCnt === 1 ? '' : 's'}]` : '';
      this.askConfirm(
        `De-energize outputs (SAFE_OFF) and release Slot ${mm.slot_num || ''} ('${alias}') back to the Unassigned pool?`,
        async ({ checkboxChecked } = {}) => {
          const purgeGlobals = checkboxChecked !== undefined ? Boolean(checkboxChecked) : true;
          const res = await this.apiPost('/api/mech_mini/release_slot', {
            alias_name: alias,
            delete_device_globals: purgeGlobals
          });
          if (res && res.ok) {
            this.state.mech_mini = res;
            if (closeWorkspaceAfter && typeof this.closeDeviceWorkspace === 'function') {
              this.closeDeviceWorkspace();
            }
            await this.fetchFullState(false);
            const delN = Number(res.deleted_globals_count || 0);
            this.showToast(
              delN > 0
                ? `Released Slot ${mm.slot_num || ''} ('${alias}') and deleted ${delN} '${devPrefix}.*' global(s)`
                : `Released Slot ${mm.slot_num || ''} ('${alias}') back to Unassigned Staging Pool`,
              'cyan'
            );
          } else {
            this.showToast((res && res.error) || 'Failed to release slot', 'error');
          }
        },
        'RELEASE MECH-MINI SLOT',
        'Release Slot',
        {
          checkboxLabel: `Also delete globals created by this device (${devPrefix}.*)${countSuffix}`,
          checkboxChecked: true
        }
      );
    },

    async saveMechMiniChannelTagAlias(mm, ch, rawVal) {
      if (!mm || !ch) return;
      const clean = String(rawVal || '').trim();
      if (!clean || clean === ch.tag_name) return;
      await this.updateMechMiniChannel(mm, ch, { tag_alias: clean });
    },

    async updateMechMiniChannel(mm, ch, patch = {}) {
      if (!mm || !mm.uid_hex || !ch) return;
      const payload = {
        uid_hex: mm.uid_hex,
        chan_index: Number(ch.chan_index),
        mode: patch.mode !== undefined ? patch.mode : ch.mode,
        safe_val: patch.safe_val !== undefined ? Number(patch.safe_val) : Number(ch.safe_val || 0)
      };
      if (patch.tag_alias !== undefined) {
        payload.tag_alias = String(patch.tag_alias || '').trim();
      }
      if (patch.forced !== undefined || patch.forced_val !== undefined) {
        payload.forced = patch.forced !== undefined ? Boolean(patch.forced) : Boolean(ch.forced);
        payload.forced_val = patch.forced_val !== undefined ? Number(patch.forced_val) : Number(ch.forced_val || 0);
      }
      const res = await this.apiPost('/api/mech_mini/channel_config', payload);
      if (res && res.ok) {
        this.state.mech_mini = res;
        if (patch.tag_alias !== undefined) {
          await this.fetchFullState(false);
          this.showToast(`✓ Bound ${mm.alias_name} [${ch.term_label}] → g.${mm.alias_name}.${payload.tag_alias}`, 'emerald');
        } else {
          this.showToast(`✓ Updated ${mm.alias_name} [${ch.term_label}] (${payload.mode}, safe=${payload.safe_val})`, 'emerald');
        }
      } else {
        this.showToast((res && res.error) || 'Failed to push PIN_CONFIG', 'error');
      }
    },

    async updateMechMiniLease(mm, leaseMs) {
      if (!mm || !mm.uid_hex) return;
      const ms = Math.max(50, Math.min(5000, Number(leaseMs || 250)));
      const res = await this.apiPost('/api/mech_mini/channel_config', {
        uid_hex: mm.uid_hex,
        chan_index: -1,
        comm_lease_ms: ms
      });
      if (res && res.ok) {
        this.state.mech_mini = res;
        this.showToast(`✓ Set Slot ${mm.slot_num || ''} (${mm.alias_name}) comm-lease watchdog to ${ms} ms`, 'cyan');
      } else {
        this.showToast((res && res.error) || 'Failed to update comm lease', 'error');
      }
    },

    async triggerMechMiniSafeOff() {
      const res = await this.apiPost('/api/mech_mini/safe_off', {});
      if (res && res.ok) {
        this.state.mech_mini = res;
        if (res.mechlink) this.state.mechlink = res.mechlink;
        this.showToast('🛑 Asserted SAFE_OFF across all committed Local I/O & MechLink slots', 'amber');
      } else {
        this.showToast((res && res.error) || 'SAFE_OFF request failed', 'error');
      }
    },

    // =========================================================================
    // MECHLINK v1 PURE-ETHERNET SMART EDGE RACKS (P1AM-200 / P1AM-100 / EGW-3001)
    // =========================================================================

    activeMechLinkForDevice(d) {
      if (!d || !d.name) return null;
      const target = String(d.name).trim().toLowerCase();
      return this.adoptedMechLinkList().find(ml => String(ml.alias_name || '').toLowerCase() === target) || null;
    },

    mechLinkDiag(d) {
      const ml = this.activeMechLinkForDevice(d);
      const epFallback = `${this.cleanPeerHost(d && d.address)}:${(d && d.port) || 12077}`;
      const mlEp = ml ? `${ml.endpoint || ml.assigned_ip}:${ml.udp_port || 12077}` : '';
      return {
        slot_num: Number((d && d.slot_num) || (ml && ml.slot_num) || 0),
        io_ifname: String((d && d.io_ifname) || (ml && ml.io_ifname) || ''),
        assigned_ip: String((d && d.assigned_ip) || (ml && ml.assigned_ip) || ''),
        endpoint: (d && d.endpoint) || mlEp || epFallback,
        rtt_ms: Number((d && d.rtt_ms !== undefined) ? d.rtt_ms : ((ml && ml.rtt_ms !== undefined) ? ml.rtt_ms : ((d && d.last_latency_ms) || 0))),
        rx_ok_count: Number((d && d.rx_ok_count !== undefined) ? d.rx_ok_count : ((ml && ml.rx_ok_count) || 0)),
        crc_err_count: Number((d && d.crc_err_count !== undefined) ? d.crc_err_count : ((ml && ml.crc_err_count) || 0)),
        timeout_count: Number((d && d.timeout_count !== undefined) ? d.timeout_count : ((ml && ml.timeout_count) || 0)),
        watchdog_state: String((d && d.watchdog_state) || (ml && ml.watchdog_state) || 'OFFLINE'),
        scan_us: Number((d && d.scan_us !== undefined) ? d.scan_us : ((ml && ml.scan_us) || 0)),
        base_24v_ok: Boolean((d && d.base_24v_ok !== undefined) ? d.base_24v_ok : (ml && ml.base_24v_active))
      };
    },

    defaultMechLinkAlias(ml) {
      if (!ml || !ml.uid_hex) return 'p1am_rack';
      if (this.mlAdoptAliases && this.mlAdoptAliases[ml.uid_hex] !== undefined) {
        return this.mlAdoptAliases[ml.uid_hex];
      }
      const m = String(ml.node_model || '').toUpperCase();
      let base = 'edge_rack';
      if (m.includes('P1AM')) base = 'p1am_rack';
      else if (m.includes('3001') || m.includes('DELL') || m.includes('EGW')) base = 'egw_node';
      const used = new Set([
        ...this.adoptedMechMiniList().map(x => String(x.alias_name || '').toLowerCase()),
        ...this.adoptedMechLinkList().map(x => String(x.alias_name || '').toLowerCase())
      ]);
      if (!used.has(base)) return base;
      const slot = this.nextFreeMechMiniSlot();
      const cand = `${base}_${slot}`;
      if (!used.has(cand)) return cand;
      return `${base}_${String(ml.uid_hex).slice(-4).toLowerCase()}`;
    },

    async adoptMechLink(ml) {
      if (!ml || !ml.uid_hex) return;
      const rawAlias = (this.mlAdoptAliases && this.mlAdoptAliases[ml.uid_hex] !== undefined)
        ? this.mlAdoptAliases[ml.uid_hex]
        : this.defaultMechLinkAlias(ml);
      const alias = String(rawAlias || '').trim();
      if (!alias) {
        return this.showToast('Enter a rack alias (e.g., p1am_rack) before assigning.', 'warn');
      }
      const reqSlot = Number((this.mlAdoptSlotNums && this.mlAdoptSlotNums[ml.uid_hex]) || this.nextFreeMechMiniSlot());
      this.mlBusyUid = ml.uid_hex;
      try {
        const res = await this.apiPost('/api/mechlink/adopt', {
          uid_hex: ml.uid_hex,
          alias_name: alias,
          slot_num: reqSlot
        });
        if (res && res.ok) {
          this.state.mechlink = res;
          await this.fetchFullState(false);
          const adoptedRec = this.adoptedMechLinkList().find(x => x.uid_hex === ml.uid_hex);
          const finalAlias = adoptedRec ? adoptedRec.alias_name : alias;
          const finalSlot = adoptedRec ? adoptedRec.slot_num : reqSlot;
          const chCount = (adoptedRec && Array.isArray(adoptedRec.channels)) ? adoptedRec.channels.length : 0;
          this.showToast(`✓ Assigned ${ml.node_model} to Slot ${finalSlot} ('${finalAlias}' · ${adoptedRec ? adoptedRec.assigned_ip : ''}) — ${chCount} channels bound to g.${finalAlias}.*`, 'emerald');
        } else {
          this.showToast((res && res.error) || 'Failed to adopt MechLink node', 'error');
        }
      } finally {
        this.mlBusyUid = '';
      }
    },

    releaseMechLinkSlot(ml) {
      if (!ml || !ml.alias_name) return;
      const alias = ml.alias_name;
      const devPrefix = this.deviceGlobalPrefixStr(alias) || alias.toLowerCase();
      const tagCnt = this.countDeviceGlobalsUI(alias);
      const countSuffix = tagCnt > 0 ? ` [${tagCnt} tag${tagCnt === 1 ? '' : 's'}]` : '';
      this.askConfirm(
        `De-energize outputs (SAFE_OFF) and un-adopt MechLink Slot ${ml.slot_num || ''} ('${alias}')?`,
        async ({ checkboxChecked } = {}) => {
          const purgeGlobals = checkboxChecked !== undefined ? Boolean(checkboxChecked) : true;
          const res = await this.apiPost('/api/mechlink/release_slot', {
            alias_name: alias,
            delete_device_globals: purgeGlobals
          });
          if (res && res.ok) {
            this.state.mechlink = res;
            await this.fetchFullState(false);
            const delN = Number(res.deleted_globals_count || 0);
            this.showToast(
              delN > 0
                ? `Released MechLink Slot ${ml.slot_num || ''} ('${alias}') and deleted ${delN} '${devPrefix}.*' global(s)`
                : `Released MechLink Slot ${ml.slot_num || ''} ('${alias}')`,
              'cyan'
            );
          } else {
            this.showToast((res && res.error) || 'Failed to release MechLink slot', 'error');
          }
        },
        'UN-ADOPT MECHLINK RACK',
        'Release Slot',
        {
          checkboxLabel: `Also delete globals created by this device (${devPrefix}.*)${countSuffix}`,
          checkboxChecked: true
        }
      );
    },

    async updateMechLinkLease(ml, leaseMs) {
      if (!ml || !ml.uid_hex) return;
      const ms = Math.max(50, Math.min(5000, Number(leaseMs || 250)));
      const res = await this.apiPost('/api/mechlink/channel_config', {
        uid_hex: ml.uid_hex,
        chan_id: -1,
        lease_timeout_ms: ms
      });
      if (res && res.ok) {
        this.state.mechlink = res;
        this.showToast(`✓ Set Slot ${ml.slot_num || ''} (${ml.alias_name}) dead-man lease to ${ms} ms`, 'cyan');
      } else {
        this.showToast((res && res.error) || 'Failed to update MechLink lease', 'error');
      }
    },

    groupMechLinkSlots(ml) {
      if (!ml) return [];
      const slotsArr = Array.isArray(ml.slots) ? ml.slots : [];
      const chansArr = Array.isArray(ml.channels) ? ml.channels : [];
      const paramsArr = Array.isArray(ml.params) ? ml.params : [];

      const bySlot = {};
      slotsArr.forEach(s => {
        const si = Number(s.slot_idx || 0);
        bySlot[si] = {
          key: `ml_slot_${ml.uid_hex}_${si}`,
          slot_idx: si,
          module_name: s.module_name || `Slot ${si}`,
          module_kind: s.module_kind || 'GENERIC',
          module_code: s.module_code || '',
          channels: [],
          params: []
        };
      });

      chansArr.forEach(ch => {
        const si = Number(ch.slot_idx || 0);
        if (!bySlot[si]) {
          bySlot[si] = {
            key: `ml_slot_${ml.uid_hex}_${si}`,
            slot_idx: si,
            module_name: si === 0 ? `${ml.node_model || 'Base'} CPU` : `Slot ${si}`,
            module_kind: si === 0 ? 'CPU_GATEWAY' : 'GENERIC',
            module_code: '',
            channels: [],
            params: []
          };
        }
        bySlot[si].channels.push(ch);
      });

      paramsArr.forEach(p => {
        const si = Number(p.slot_idx || 0);
        if (!bySlot[si]) {
          bySlot[si] = {
            key: `ml_slot_${ml.uid_hex}_${si}`,
            slot_idx: si,
            module_name: si === 0 ? `${ml.node_model || 'Base'} CPU` : `Slot ${si}`,
            module_kind: si === 0 ? 'CPU_GATEWAY' : 'GENERIC',
            module_code: '',
            channels: [],
            params: []
          };
        }
        bySlot[si].params.push(p);
      });

      return Object.keys(bySlot).map(Number).sort((a, b) => a - b).map(si => bySlot[si]);
    },

    formatMechLinkVal(ch) {
      if (!ch) return '0';
      const dt = String(ch.data_type || '');
      const v = Number(ch.live_val || 0);
      if (dt.startsWith('BOOL')) {
        return v !== 0 ? 'ON (1)' : 'OFF (0)';
      }
      const u = ch.unit_str ? ` ${ch.unit_str}` : '';
      if (dt.startsWith('INT32') || dt.startsWith('UINT32')) {
        return `${Math.round(v)}${u}`;
      }
      return `${v.toFixed(2)}${u}`;
    },

    mechLinkForceDraftForChan(ml, ch) {
      if (!ml || !ch) return 0;
      const k = `${ml.uid_hex}_${ch.chan_id}`;
      if (this.mlForceDrafts && this.mlForceDrafts[k] !== undefined) {
        return this.mlForceDrafts[k];
      }
      return ch.forced ? Number(ch.forced_val || 0) : Number(ch.live_val || 0);
    },

    async saveMechLinkChannelTagAlias(ml, ch, rawVal) {
      if (!ml || !ch) return;
      const clean = String(rawVal || '').trim();
      if (!clean || clean === ch.tag_name) return;
      await this.updateMechLinkChannel(ml, ch, { tag_alias: clean });
    },

    async updateMechLinkChannel(ml, ch, patch = {}) {
      if (!ml || !ml.uid_hex || !ch) return;
      const payload = {
        uid_hex: ml.uid_hex,
        chan_id: Number(ch.chan_id)
      };
      if (patch.tag_alias !== undefined) {
        payload.tag_alias = String(patch.tag_alias || '').trim();
      }
      if (patch.safe_val !== undefined) {
        payload.safe_val = Number(patch.safe_val || 0);
      }
      if (patch.forced !== undefined || patch.forced_val !== undefined) {
        payload.forced = patch.forced !== undefined ? Boolean(patch.forced) : Boolean(ch.forced);
        payload.forced_val = patch.forced_val !== undefined ? Number(patch.forced_val) : Number(ch.forced_val || 0);
      }
      const res = await this.apiPost('/api/mechlink/channel_config', payload);
      if (res && res.ok) {
        this.state.mechlink = res;
        if (patch.tag_alias !== undefined || patch.forced !== undefined || patch.forced_val !== undefined) {
          await this.fetchFullState(false);
        }
        if (patch.tag_alias !== undefined) {
          this.showToast(`✓ Bound ${ml.alias_name} [Ch ${ch.chan_id}] → g.${ml.alias_name}.${payload.tag_alias}`, 'emerald');
        } else {
          this.showToast(`✓ Updated ${ml.alias_name} [${ch.default_name || ('Ch ' + ch.chan_id)}]`, 'emerald');
        }
      } else {
        this.showToast((res && res.error) || 'Failed to update MechLink channel', 'error');
      }
    },

    parseMechLinkEnumOptions(csv) {
      const s = String(csv || '').trim();
      if (!s) return [];
      return s.split(',').map(part => {
        const eq = part.indexOf('=');
        if (eq > 0) {
          return {
            val: Number(part.slice(0, eq).trim()),
            label: part.slice(eq + 1).trim()
          };
        }
        return null;
      }).filter(Boolean);
    },

    openMechLinkParamModal(ml, slotGroup = null) {
      if (!ml || !ml.uid_hex) return;
      const si = slotGroup ? Number(slotGroup.slot_idx) : -1;
      const params = Array.isArray(ml.params) ? ml.params : [];
      const drafts = {};
      params.forEach(p => {
        if (si < 0 || Number(p.slot_idx) === si) {
          drafts[p.param_id] = Number(p.current_val !== undefined ? p.current_val : p.default_val);
        }
      });
      this.mlParamModalUid = ml.uid_hex;
      this.mlParamModalSlotIdx = si;
      this.mlParamModalTitle = slotGroup
        ? `${ml.alias_name || ml.node_model} // Slot ${slotGroup.slot_idx}: ${slotGroup.module_name}`
        : `${ml.alias_name || ml.node_model} // All Edge Slice Parameters`;
      this.mlParamDrafts = drafts;
      this.mlParamClearTrips = false;
      this.mlParamModalOpen = true;
    },

    activeMechLinkParamList() {
      const ml = this.adoptedMechLinkList().find(x => x.uid_hex === this.mlParamModalUid) ||
                 this.discoveredMechLinkList().find(x => x.uid_hex === this.mlParamModalUid);
      if (!ml || !Array.isArray(ml.params)) return [];
      if (this.mlParamModalSlotIdx < 0) return ml.params;
      return ml.params.filter(p => Number(p.slot_idx) === Number(this.mlParamModalSlotIdx));
    },

    async saveMechLinkParams() {
      if (!this.mlParamModalUid) return;
      this.mlParamSaving = true;
      try {
        const res = await this.apiPost('/api/mechlink/configure', {
          uid_hex: this.mlParamModalUid,
          clear_trips: Boolean(this.mlParamClearTrips),
          params: this.mlParamDrafts || {}
        });
        if (res && res.ok) {
          this.state.mechlink = res;
          this.mlParamModalOpen = false;
          this.showToast('✓ Pushed edge slice parameters (ML_OP_CONFIGURE_ACK verified)', 'emerald');
        } else {
          this.showToast((res && res.error) || 'Failed to push MechLink parameters', 'error');
        }
      } finally {
        this.mlParamSaving = false;
      }
    },

    defaultMechLinkRpcArg(rpc, argIdx) {
      const nm = String((rpc && rpc.name) || '').toLowerCase();
      if (nm.startsWith('axis_')) {
        if (argIdx === 0) return 1;
        if (nm === 'axis_jog' && argIdx === 1) return 25;
        if (nm === 'axis_jog' && argIdx === 2) return 250;
      }
      if (nm.includes('burst')) {
        if (argIdx === 0) return 0;
        if (argIdx === 1) return 200;
        if (argIdx === 2) return 64;
      }
      if (nm.includes('hsc')) {
        if (argIdx === 0) return 1;
        if (argIdx === 1) return 1;
      }
      return 0;
    },

    mechLinkRpcArgPlaceholder(rpc, argIdx, ml = null) {
      const nm = String((rpc && rpc.name) || '').toLowerCase();
      const at = (rpc && Array.isArray(rpc.arg_types) && rpc.arg_types[argIdx]) || 'INT32';
      const axNums = ml ? this.mechLinkAxisNumbers(ml) : [];
      const maxAx = axNums.length > 0 ? axNums[axNums.length - 1] : 4;
      const axHint = `axis (1..${maxAx})`;
      if (nm === 'axis_move_to') {
        if (argIdx === 0) return axHint;
        if (argIdx === 1) return 'target_pos';
        if (argIdx === 2) return 'max_duty %';
        return 'reserved (0)';
      }
      if (nm === 'axis_jog') {
        if (argIdx === 0) return axHint;
        if (argIdx === 1) return 'duty % (+/-)';
        if (argIdx === 2) return 'ms (50..1000)';
        return 'reserved (0)';
      }
      if (nm === 'axis_zero_here') {
        if (argIdx === 0) return axHint;
        if (argIdx === 1) return 'preset_pos';
        return 'reserved (0)';
      }
      if (nm === 'axis_home' || nm === 'axis_stop_clear') {
        if (argIdx === 0) return axHint;
        return 'reserved (0)';
      }
      if (nm.includes('burst')) {
        if (argIdx === 0) return 'chan_id';
        if (argIdx === 1) return 'us (e.g. 200)';
        if (argIdx === 2) return 'samples (64)';
      }
      if (nm.includes('hsc')) {
        if (argIdx === 0) return 'slot (1..15)';
        if (argIdx === 1) return 'ch (1..2)';
        if (argIdx === 2) return 'counts';
      }
      return `arg${argIdx + 1}:${at}`;
    },

    getMechLinkRpcArgVal(ml, rpc, argIdx) {
      if (!ml || !rpc) return 0;
      const k = `${ml.uid_hex}_${rpc.rpc_id}_${argIdx}`;
      if (this.mlRpcArgDrafts && this.mlRpcArgDrafts[k] !== undefined) {
        return this.mlRpcArgDrafts[k];
      }
      return this.defaultMechLinkRpcArg(rpc, argIdx);
    },

    setMechLinkRpcArgVal(ml, rpc, argIdx, rawVal) {
      if (!ml || !rpc) return;
      const k = `${ml.uid_hex}_${rpc.rpc_id}_${argIdx}`;
      this.mlRpcArgDrafts = { ...(this.mlRpcArgDrafts || {}), [k]: rawVal };
    },

    async invokeMechLinkRpcAction(ml, rpc) {
      if (!ml || !ml.uid_hex || !rpc) return;
      const busyKey = `${ml.uid_hex}_${rpc.rpc_id}`;
      const argCnt = Math.min(4, Math.max(0, Number(rpc.arg_count || 0)));
      const args = [];
      for (let i = 0; i < argCnt; i++) {
        args.push(Number(this.getMechLinkRpcArgVal(ml, rpc, i) || 0));
      }
      this.mlRpcBusyKey = busyKey;
      try {
        const res = await this.apiPost('/api/mechlink/rpc', {
          uid_hex: ml.uid_hex,
          rpc_id: Number(rpc.rpc_id),
          args
        });
        if (res && res.mechlink) {
          this.state.mechlink = res.mechlink;
        }
        if (res && res.ok) {
          this.mlRpcLastResp = { ...(this.mlRpcLastResp || {}), [ml.uid_hex]: res };
          this.showToast(`⚡ RPC ${rpc.name}: ${res.msg || ('i32=' + res.result_i32)}`, 'emerald');
        } else {
          this.showToast((res && (res.error || res.msg)) || `RPC ${rpc.name} failed`, 'error');
        }
      } finally {
        this.mlRpcBusyKey = '';
      }
    },

    mechLinkBurstStats(burst) {
      const samples = (burst && Array.isArray(burst.samples)) ? burst.samples : [];
      if (!samples.length) {
        return { count: 0, min: 0, max: 0, spanMs: 0, rateKhz: 0, points: '' };
      }
      let minV = Infinity;
      let maxV = -Infinity;
      samples.forEach(v => {
        const n = Number(v || 0);
        if (n < minV) minV = n;
        if (n > maxV) maxV = n;
      });
      if (!Number.isFinite(minV)) minV = 0;
      if (!Number.isFinite(maxV)) maxV = 0;
      const width = 560;
      const height = 96;
      const padY = 8;
      const spanV = (maxV - minV) > 1e-6 ? (maxV - minV) : 1.0;
      const pts = samples.map((v, idx) => {
        const x = samples.length > 1 ? (idx / (samples.length - 1)) * width : width / 2;
        const norm = (maxV - minV) > 1e-6 ? ((Number(v || 0) - minV) / spanV) : 0.5;
        const y = (height - padY) - norm * (height - padY * 2);
        return `${x.toFixed(1)},${y.toFixed(1)}`;
      }).join(' ');
      const spanUs = Number(burst.actual_span_us || (samples.length * Number(burst.sample_interval_us || 0)));
      const ivUs = Number(burst.sample_interval_us || 0);
      return {
        count: samples.length,
        min: minV,
        max: maxV,
        spanMs: spanUs / 1000.0,
        rateKhz: ivUs > 0 ? (1000.0 / ivUs) : 0,
        points: pts
      };
    },

    // =========================================================================
    // P1-AXIS (1..4CH) ON-RACK CLOSED-LOOP AXIS POSITIONER & SETUP DRAWER
    // =========================================================================

    mechLinkMotionSlot(ml) {
      if (!ml || !Array.isArray(ml.slots)) return null;
      return ml.slots.find(s =>
        String(s.module_kind || '').toUpperCase() === 'MOTION' ||
        String(s.module_name || '').toUpperCase().startsWith('P1-AXIS-')
      ) || null;
    },

    hasMechLinkMotionSlot(ml) {
      return Boolean(this.mechLinkMotionSlot(ml));
    },

    mechLinkMotionSlotName(ml) {
      const ms = this.mechLinkMotionSlot(ml);
      if (ms && ms.module_name) return String(ms.module_name);
      const nums = this.mechLinkAxisNumbers(ml);
      return `P1-AXIS-${nums.length || 2}CH`;
    },

    mechLinkAxisNumbers(ml) {
      const ms = this.mechLinkMotionSlot(ml);
      if (!ms) return [];
      const found = new Set();
      const rx = /^ax(\d+)_/;
      (ml.params || []).forEach(p => {
        const m = rx.exec(String(p.name || ''));
        if (m) {
          const n = Number(m[1]);
          if (n >= 1 && n <= 8) found.add(n);
        }
      });
      (ml.channels || []).forEach(ch => {
        const m = rx.exec(String(ch.default_name || ch.tag_name || ''));
        if (m) {
          const n = Number(m[1]);
          if (n >= 1 && n <= 8) found.add(n);
        }
      });
      if (found.size > 0) {
        return Array.from(found).sort((a, b) => a - b);
      }
      const nameMatch = /^P1-AXIS-(\d+)CH$/i.exec(String(ms.module_name || ''));
      if (nameMatch) {
        const cnt = Math.max(1, Math.min(8, Number(nameMatch[1])));
        return Array.from({ length: cnt }, (_, i) => i + 1);
      }
      const chCnt = Math.round(Number(ms.channel_count || 0));
      if (chCnt >= 10) {
        const cnt = Math.max(1, Math.min(8, Math.floor(chCnt / 10)));
        return Array.from({ length: cnt }, (_, i) => i + 1);
      }
      return [1, 2];
    },

    canInvokeMechLinkRpc(rpc) {
      if (!rpc) return false;
      const nm = String(rpc.name || '').toLowerCase();
      if (Number(rpc.rpc_id) === 1 || nm === 'reinit_backplane') {
        return this.canEdit();
      }
      return this.canOperate();
    },

    mechLinkAxisStateMeta(stateCode) {
      const st = Math.round(Number(stateCode || 0));
      const map = {
        0:  { label: 'DISABLED',     cls: 'bg-[#090d14] border-gh-border text-gh-muted' },
        1:  { label: 'IDLE',         cls: 'bg-cyan-500/15 border-cyan-500/40 text-gh-cyan' },
        2:  { label: 'HOMING',       cls: 'bg-amber-500/20 border-amber-500/50 text-gh-amber animate-pulse' },
        3:  { label: 'ACCEL',        cls: 'bg-sky-500/20 border-sky-400/55 text-gh-cyan' },
        4:  { label: 'CRUISE',       cls: 'bg-cyan-500/25 border-cyan-400/65 text-gh-cyan' },
        5:  { label: 'DECEL',        cls: 'bg-sky-500/20 border-sky-400/55 text-gh-cyan' },
        6:  { label: 'CREEP',        cls: 'bg-emerald-500/15 border-emerald-400/45 text-gh-green' },
        7:  { label: 'IN POS',       cls: 'bg-emerald-500/25 border-emerald-400/65 text-gh-green shadow-[0_0_8px_rgba(63,185,80,0.28)]' },
        8:  { label: 'JOG',          cls: 'bg-purple-500/25 border-purple-400/65 text-gh-purple' },
        9:  { label: 'FAULT: STALL', cls: 'bg-red-500/25 border-red-500/65 text-gh-coral animate-pulse' },
        10: { label: 'FAULT: LIMIT', cls: 'bg-red-500/25 border-red-500/65 text-gh-coral animate-pulse' },
        11: { label: 'FAULT: CFG',   cls: 'bg-red-500/20 border-red-500/55 text-gh-coral' },
        12: { label: 'SAFE OFF',     cls: 'bg-amber-500/20 border-amber-500/55 text-gh-amber' }
      };
      return { code: st, ...(map[st] || { label: `STATE ${st}`, cls: 'bg-[#090d14] border-gh-border text-gh-muted' }) };
    },

    _mechLinkAxisParamDefaults(axNum, ml = null) {
      const idx = Math.max(0, Math.round(Number(axNum || 1)) - 1);
      const slots = (ml && Array.isArray(ml.slots)) ? ml.slots : [];
      const hscSlots = slots
        .filter(s => String(s.module_kind || '').toUpperCase() === 'HSC')
        .map(s => Math.round(Number(s.slot_idx || 0)))
        .filter(si => si > 0)
        .sort((a, b) => a - b);
      const pwmSlots = slots
        .filter(s => String(s.module_kind || '').toUpperCase() === 'PWM')
        .map(s => Math.round(Number(s.slot_idx || 0)))
        .filter(si => si > 0)
        .sort((a, b) => a - b);

      const defHscSlot = hscSlots.length > 0 ? hscSlots[Math.min(hscSlots.length - 1, Math.floor(idx / 2))] : 1;
      const defHscCh = (idx % 2) + 1;
      const defPwmSlot = pwmSlots.length > 0 ? pwmSlots[Math.min(pwmSlots.length - 1, Math.floor(idx / 4))] : 1;
      const defPwmCh = (idx % 4) + 1;

      return {
        enable: 0,
        hsc_slot: defHscSlot,
        hsc_ch: defHscCh,
        hsc_mode: 0,
        invert_enc: 0,
        pwm_slot: defPwmSlot,
        pwm_ch: defPwmCh,
        pwm_hz: 16000,
        dir_mode: 0,
        dir_slot: 0,
        dir_ch: 1,
        invert_dir: 0,
        home_slot: 0,
        home_ch: 1,
        home_nc: 0,
        min_lim_slot: 0,
        min_lim_ch: 1,
        min_lim_nc: 0,
        max_lim_slot: 0,
        max_lim_ch: 1,
        max_lim_nc: 0,
        steps_per_unit: 400.0,
        home_pos: 0.0,
        soft_min: 0.0,
        soft_max: 96.0,
        require_home: 1,
        min_duty: 12.0,
        max_duty: 85.0,
        accel_rate: 200.0,
        decel_dist: 2.5,
        creep_dist: 0.25,
        creep_duty: 15.0,
        deadband: 0.01,
        home_dir: 0,
        home_duty: 25.0,
        stall_ms: 500,
        stall_min_travel: 0.05
      };
    },

    _getMechLinkAxisParams(ml, axNum) {
      const out = this._mechLinkAxisParamDefaults(axNum, ml);
      if (!ml || !Array.isArray(ml.params)) return out;
      const prefix = `ax${axNum}_`;
      ml.params.forEach(p => {
        const nm = String(p.name || '');
        if (nm.startsWith(prefix)) {
          const suffix = nm.slice(prefix.length);
          const v = p.current_val !== undefined ? Number(p.current_val) : Number(p.default_val);
          if (Number.isFinite(v)) out[suffix] = v;
        }
      });
      return out;
    },

    mechLinkAxisConflictsForMap(ml, paramByAxis) {
      const result = { list: [], byAxis: {}, pinConflicts: new Set() };
      if (!ml || !paramByAxis) return result;
      const claims = new Map();
      const addClaim = (pinKey, pinLabel, axNum, roleLabel) => {
        if (!claims.has(pinKey)) claims.set(pinKey, { pinLabel, entries: [] });
        claims.get(pinKey).entries.push({ axNum, roleLabel });
      };

      Object.keys(paramByAxis).map(Number).sort((a, b) => a - b).forEach(axNum => {
        const pm = paramByAxis[axNum];
        if (!pm || Math.round(Number(pm.enable || 0)) !== 1) return;

        const hscSlot = Math.round(Number(pm.hsc_slot || 0));
        const hscCh = Math.round(Number(pm.hsc_ch || 0));
        if (hscSlot > 0 && hscCh > 0) {
          addClaim(`HSC:${hscSlot}:${hscCh}`, `HSC Slot ${hscSlot} Counter ${hscCh}`, axNum, `Axis ${axNum} ENC`);
        }

        const pwmSlot = Math.round(Number(pm.pwm_slot || 0));
        const pwmCh = Math.round(Number(pm.pwm_ch || 0));
        if (pwmSlot > 0 && pwmCh > 0) {
          addClaim(`OUT:${pwmSlot}:${pwmCh}`, `Slot ${pwmSlot} Ch ${pwmCh}`, axNum, `Axis ${axNum} PWM`);
        }

        const dirMode = Math.round(Number(pm.dir_mode || 0));
        const dirSlot = Math.round(Number(pm.dir_slot || 0));
        const dirCh = Math.round(Number(pm.dir_ch || 0));
        if (dirMode === 1 && dirSlot > 0 && dirCh > 0) {
          addClaim(`OUT:${dirSlot}:${dirCh}`, `Slot ${dirSlot} DO ${dirCh}`, axNum, `Axis ${axNum} DIR`);
        } else if (dirMode === 2 && dirSlot > 0 && dirCh > 0) {
          addClaim(`OUT:${dirSlot}:${dirCh}`, `Slot ${dirSlot} Ch ${dirCh}`, axNum, `Axis ${axNum} DIR (0x06)`);
        }
      });

      claims.forEach((info, pinKey) => {
        if (info.entries.length > 1) {
          result.pinConflicts.add(pinKey);
          const who = info.entries.map(e => e.roleLabel).join(' & ');
          const msg = `${info.pinLabel} claimed simultaneously by ${who} — conflicting axes latch FAULT: CFG (PWM 0.0%).`;
          result.list.push(msg);
          info.entries.forEach(e => {
            if (!result.byAxis[e.axNum]) result.byAxis[e.axNum] = [];
            if (!result.byAxis[e.axNum].includes(msg)) {
              result.byAxis[e.axNum].push(msg);
            }
          });
        }
      });
      return result;
    },

    mechLinkRackAxisConflicts(ml) {
      if (!this.hasMechLinkMotionSlot(ml)) {
        return { list: [], byAxis: {}, pinConflicts: new Set() };
      }
      const paramByAxis = {};
      this.mechLinkAxisNumbers(ml).forEach(axNum => {
        paramByAxis[axNum] = this._getMechLinkAxisParams(ml, axNum);
      });
      return this.mechLinkAxisConflictsForMap(ml, paramByAxis);
    },

    mechLinkDraftAxisConflicts() {
      const ml = this.activeMechLinkAxisNode();
      if (!ml || !this.hasMechLinkMotionSlot(ml)) return [];
      const curAx = Math.max(1, Math.round(Number(this.mlAxisSetupNum || 1)));
      const paramByAxis = {};
      this.mechLinkAxisNumbers(ml).forEach(axNum => {
        paramByAxis[axNum] = (axNum === curAx)
          ? { ...this._mechLinkAxisParamDefaults(axNum, ml), ...(this.mlAxisDrafts || {}) }
          : this._getMechLinkAxisParams(ml, axNum);
      });
      const res = this.mechLinkAxisConflictsForMap(ml, paramByAxis);
      return res.byAxis[curAx] || res.list || [];
    },

    _getMechLinkAxisChans(ml, axNum) {
      const bySuffix = {};
      if (!ml || !Array.isArray(ml.channels)) return bySuffix;
      const prefix = `ax${axNum}_`;
      ml.channels.forEach(ch => {
        const dn = String(ch.default_name || ch.tag_name || '');
        if (dn.startsWith(prefix)) {
          bySuffix[dn.slice(prefix.length)] = ch;
        }
      });
      return bySuffix;
    },

    mechLinkAxisSummaries(ml) {
      if (!this.hasMechLinkMotionSlot(ml)) return [];
      const conflicts = this.mechLinkRackAxisConflicts(ml);
      return this.mechLinkAxisNumbers(ml).map(axNum => {
        const pm = this._getMechLinkAxisParams(ml, axNum);
        const cm = this._getMechLinkAxisChans(ml, axNum);
        const enabled = Math.round(Number(pm.enable || 0)) === 1;
        const pos = Number((cm.pos && cm.pos.live_val) || 0);
        const err = Number((cm.err && cm.err.live_val) || 0);
        const duty = Number((cm.duty && cm.duty.live_val) || 0);
        const axisConflicts = conflicts.byAxis[axNum] || [];
        const rawStateCode = enabled ? Math.round(Number((cm.state && cm.state.live_val) || 0)) : 0;
        const stateCode = (enabled && axisConflicts.length > 0 && rawStateCode === 0) ? 11 : rawStateCode;
        const sm = this.mechLinkAxisStateMeta(stateCode);
        const homed = Boolean(cm.homed && Number(cm.homed.live_val) !== 0);
        const inPos = Boolean(cm.in_pos && Number(cm.in_pos.live_val) !== 0);
        const moving = Boolean(cm.moving && Number(cm.moving.live_val) !== 0);
        const fault = Boolean(cm.fault && Number(cm.fault.live_val) !== 0) || [9, 10, 11].includes(stateCode) || axisConflicts.length > 0;

        const softMin = Number(pm.soft_min || 0);
        const softMax = Number(pm.soft_max !== undefined ? pm.soft_max : 96);
        const span = (softMax - softMin) > 1e-6 ? (softMax - softMin) : 1.0;
        const posPct = Math.max(0, Math.min(100, ((pos - softMin) / span) * 100));

        let dirBadge = 'DIR: None';
        if (Math.round(pm.dir_mode) === 1 && pm.dir_slot > 0) {
          dirBadge = `DIR S${Math.round(pm.dir_slot)}:DO${Math.round(pm.dir_ch)}${pm.invert_dir ? ' (INV)' : ''}`;
        } else if (Math.round(pm.dir_mode) === 2 && pm.dir_slot > 0) {
          dirBadge = `DIR S${Math.round(pm.dir_slot)}:PWM${Math.round(pm.dir_ch)} [0x06${pm.invert_dir ? ' INV' : ''}]`;
        }
        const pinSummary = `ENC S${Math.round(pm.hsc_slot)}:CNT${Math.round(pm.hsc_ch)}${pm.invert_enc ? ' (INV)' : ''} · PWM S${Math.round(pm.pwm_slot)}:CH${Math.round(pm.pwm_ch)} (${(Number(pm.pwm_hz || 16000) / 1000).toFixed(1)} kHz) · ${dirBadge}`;

        return {
          axisNum: axNum,
          enabled,
          pos,
          err,
          duty,
          state: stateCode,
          stateLabel: sm.label,
          stateCls: sm.cls,
          homed,
          inPos,
          moving,
          fault,
          conflictMsgs: axisConflicts,
          softMin,
          softMax,
          homePos: Number(pm.home_pos || 0),
          minDuty: Number(pm.min_duty || 12),
          maxDuty: Number(pm.max_duty || 85),
          homeDuty: Number(pm.home_duty || 25),
          requireHome: Math.round(Number(pm.require_home || 0)) === 1,
          hasHomeSwitch: Math.round(Number(pm.home_slot || 0)) > 0,
          stepsPerUnit: Number(pm.steps_per_unit || 400),
          deadband: Number(pm.deadband || 0.01),
          posPct,
          pinSummary,
          posTag: (cm.pos && cm.pos.tag_name) || `ax${axNum}_pos`,
          inPosTag: (cm.in_pos && cm.in_pos.tag_name) || `ax${axNum}_in_pos`
        };
      });
    },

    mechLinkChannelAxisOwners(ml, ch) {
      if (!ml || !ch || !this.hasMechLinkMotionSlot(ml)) return [];
      const chSlot = Math.round(Number(ch.slot_idx || 0));
      const chPhys = Math.round(Number(ch.phys_ch || 0));
      if (chSlot <= 0) return [];
      const slotObj = (ml.slots || []).find(s => Math.round(Number(s.slot_idx || 0)) === chSlot);
      const slotKind = String((slotObj && slotObj.module_kind) || '').toUpperCase();
      if (slotKind === 'MOTION') return [];

      const conflicts = this.mechLinkRackAxisConflicts(ml);
      const dt = String(ch.data_type || '');
      const owners = [];
      for (const axNum of this.mechLinkAxisNumbers(ml)) {
        const pm = this._getMechLinkAxisParams(ml, axNum);
        if (Math.round(Number(pm.enable || 0)) !== 1) continue;

        if (slotKind === 'HSC' && chSlot === Math.round(pm.hsc_slot) && chPhys === Math.round(pm.hsc_ch) && dt !== 'BOOL_IN') {
          const isConflict = conflicts.pinConflicts.has(`HSC:${chSlot}:${chPhys}`);
          owners.push({ key: `ax${axNum}_enc`, axisNum: axNum, label: `Axis ${axNum} · ENC${isConflict ? ' ⚠' : ''}`, isOutputClaim: false, isConflict });
        }
        if (slotKind === 'PWM' && chSlot === Math.round(pm.pwm_slot) && chPhys === Math.round(pm.pwm_ch) && ch.is_output) {
          const isConflict = conflicts.pinConflicts.has(`OUT:${chSlot}:${chPhys}`);
          owners.push({ key: `ax${axNum}_pwm`, axisNum: axNum, label: `Axis ${axNum} · PWM${isConflict ? ' ⚠' : ''}`, isOutputClaim: true, isConflict });
        }

        const dirMode = Math.round(Number(pm.dir_mode || 0));
        if (dirMode === 1 && chSlot === Math.round(pm.dir_slot) && chPhys === Math.round(pm.dir_ch) && dt === 'BOOL_OUT') {
          const isConflict = conflicts.pinConflicts.has(`OUT:${chSlot}:${chPhys}`);
          owners.push({ key: `ax${axNum}_dir`, axisNum: axNum, label: `Axis ${axNum} · DIR${isConflict ? ' ⚠' : ''}`, isOutputClaim: true, isConflict });
        } else if (dirMode === 2 && slotKind === 'PWM' && chSlot === Math.round(pm.dir_slot) && chPhys === Math.round(pm.dir_ch) && ch.is_output) {
          const isConflict = conflicts.pinConflicts.has(`OUT:${chSlot}:${chPhys}`);
          owners.push({ key: `ax${axNum}_dir06`, axisNum: axNum, label: `Axis ${axNum} · DIR (0x06)${isConflict ? ' ⚠' : ''}`, isOutputClaim: true, isConflict });
        }

        if (dt === 'BOOL_IN') {
          if (Math.round(pm.home_slot) > 0 && chSlot === Math.round(pm.home_slot) && chPhys === Math.round(pm.home_ch)) {
            owners.push({ key: `ax${axNum}_home`, axisNum: axNum, label: `Axis ${axNum} · HOME (${pm.home_nc ? 'NC' : 'NO'})`, isOutputClaim: false, isConflict: false });
          }
          if (Math.round(pm.min_lim_slot) > 0 && chSlot === Math.round(pm.min_lim_slot) && chPhys === Math.round(pm.min_lim_ch)) {
            owners.push({ key: `ax${axNum}_min`, axisNum: axNum, label: `Axis ${axNum} · MIN LIM (${pm.min_lim_nc ? 'NC' : 'NO'})`, isOutputClaim: false, isConflict: false });
          }
          if (Math.round(pm.max_lim_slot) > 0 && chSlot === Math.round(pm.max_lim_slot) && chPhys === Math.round(pm.max_lim_ch)) {
            owners.push({ key: `ax${axNum}_max`, axisNum: axNum, label: `Axis ${axNum} · MAX LIM (${pm.max_lim_nc ? 'NC' : 'NO'})`, isOutputClaim: false, isConflict: false });
          }
        }
      }
      return owners;
    },

    mechLinkChannelClaimedOutputOwner(ml, ch) {
      const owners = this.mechLinkChannelAxisOwners(ml, ch);
      return owners.find(o => o.isOutputClaim) || null;
    },

    getMechLinkAxisTargetDraft(ml, ax) {
      if (!ml || !ax) return 0;
      const k = `${ml.uid_hex}_${ax.axisNum}`;
      if (this.mlAxisTargetDrafts && this.mlAxisTargetDrafts[k] !== undefined) {
        return this.mlAxisTargetDrafts[k];
      }
      return Number(ax.pos || 0).toFixed(3);
    },

    setMechLinkAxisTargetDraft(ml, axNum, val) {
      if (!ml) return;
      this.mlAxisTargetDrafts = { ...(this.mlAxisTargetDrafts || {}), [`${ml.uid_hex}_${axNum}`]: val };
    },

    getMechLinkAxisDutyOvrDraft(ml, ax) {
      if (!ml || !ax) return '';
      const k = `${ml.uid_hex}_${ax.axisNum}`;
      if (this.mlAxisDutyOvrDrafts && this.mlAxisDutyOvrDrafts[k] !== undefined) {
        return this.mlAxisDutyOvrDrafts[k];
      }
      return '';
    },

    setMechLinkAxisDutyOvrDraft(ml, axNum, val) {
      if (!ml) return;
      this.mlAxisDutyOvrDrafts = { ...(this.mlAxisDutyOvrDrafts || {}), [`${ml.uid_hex}_${axNum}`]: val };
    },

    getMechLinkAxisJogDutyDraft(ml, ax) {
      if (!ml || !ax) return 25;
      const k = `${ml.uid_hex}_${ax.axisNum}`;
      if (this.mlAxisJogDutyDrafts && this.mlAxisJogDutyDrafts[k] !== undefined) {
        return this.mlAxisJogDutyDrafts[k];
      }
      return Math.min(Number(ax.maxDuty || 85), Math.max(Number(ax.minDuty || 12), Number(ax.homeDuty || 25)));
    },

    setMechLinkAxisJogDutyDraft(ml, axNum, val) {
      if (!ml) return;
      this.mlAxisJogDutyDrafts = { ...(this.mlAxisJogDutyDrafts || {}), [`${ml.uid_hex}_${axNum}`]: val };
    },

    getMechLinkAxisZeroPresetDraft(ml, ax) {
      if (!ml || !ax) return 0;
      const k = `${ml.uid_hex}_${ax.axisNum}`;
      if (this.mlAxisZeroPresetDrafts && this.mlAxisZeroPresetDrafts[k] !== undefined) {
        return this.mlAxisZeroPresetDrafts[k];
      }
      return Number(ax.homePos || 0);
    },

    setMechLinkAxisZeroPresetDraft(ml, axNum, val) {
      if (!ml) return;
      this.mlAxisZeroPresetDrafts = { ...(this.mlAxisZeroPresetDrafts || {}), [`${ml.uid_hex}_${axNum}`]: val };
    },

    async invokeMechLinkAxisRpc(ml, rpcName, args, silentToast = false) {
      if (!ml || !ml.uid_hex) return null;
      const rpc = (ml.rpcs || []).find(r => String(r.name || '').toLowerCase() === String(rpcName).toLowerCase());
      const payload = {
        uid_hex: ml.uid_hex,
        rpc_id: rpc ? Number(rpc.rpc_id) : 0,
        rpc_name: rpcName,
        args: Array.isArray(args) ? args.map(x => Number(x || 0)) : []
      };
      const res = await this.apiPost('/api/mechlink/rpc', payload);
      if (res && res.mechlink) {
        this.state.mechlink = res.mechlink;
      }
      if (!silentToast) {
        if (res && res.ok) {
          this.showToast(`⚡ ${rpcName}: ${res.msg || 'OK'}`, 'emerald');
        } else {
          this.showToast((res && (res.error || res.msg)) || `${rpcName} failed`, 'error');
        }
      }
      return res;
    },

    async mechLinkAxisMoveTo(ml, ax) {
      if (!ml || !ax || !this.canOperate()) return;
      const tgt = Number(this.getMechLinkAxisTargetDraft(ml, ax));
      if (!Number.isFinite(tgt)) {
        return this.showToast('Enter a numeric target position.', 'warn');
      }
      const rawOvr = String(this.getMechLinkAxisDutyOvrDraft(ml, ax) ?? '').trim();
      const dutyOvr = rawOvr !== '' && Number(rawOvr) > 0 ? Number(rawOvr) : 0;
      await this.invokeMechLinkAxisRpc(ml, 'axis_move_to', [ax.axisNum, tgt, dutyOvr, 0], false);
    },

    async mechLinkAxisHome(ml, ax) {
      if (!ml || !ax || !this.canOperate()) return;
      await this.invokeMechLinkAxisRpc(ml, 'axis_home', [ax.axisNum, 0, 0, 0], false);
    },

    async mechLinkAxisZeroHere(ml, ax) {
      if (!ml || !ax || !this.canOperate()) return;
      const preset = Number(this.getMechLinkAxisZeroPresetDraft(ml, ax) || 0);
      await this.invokeMechLinkAxisRpc(ml, 'axis_zero_here', [ax.axisNum, Number.isFinite(preset) ? preset : 0, 0, 0], false);
    },

    async mechLinkAxisStopClear(ml, axNum, silent = false) {
      if (!ml || !this.canOperate()) return;
      const timerKey = `${ml.uid_hex}_${axNum}`;
      if (this._mlAxisJogTimers && this._mlAxisJogTimers[timerKey]) {
        clearInterval(this._mlAxisJogTimers[timerKey]);
        delete this._mlAxisJogTimers[timerKey];
      }
      if (this.mlAxisActiveJogKey && this.mlAxisActiveJogKey.startsWith(`${timerKey}_`)) {
        this.mlAxisActiveJogKey = '';
      }
      await this.invokeMechLinkAxisRpc(ml, 'axis_stop_clear', [Number(axNum), 0, 0, 0], silent);
    },

    startMechLinkAxisJog(ml, ax, dirSign) {
      if (!ml || !ax || !this.canOperate()) return;
      this.stopAllMechLinkAxisJogs();
      const axNum = Number(ax.axisNum);
      const rawDuty = Math.abs(Number(this.getMechLinkAxisJogDutyDraft(ml, ax) || 25));
      const clampedDuty = Math.max(1, Math.min(100, rawDuty));
      const signedDuty = dirSign < 0 ? -clampedDuty : clampedDuty;
      const timerKey = `${ml.uid_hex}_${axNum}`;
      const activeKey = `${timerKey}_${dirSign < 0 ? 'neg' : 'pos'}`;
      this.mlAxisActiveJogKey = activeKey;

      const sendPulse = async (isFirst) => {
        if (this.mlAxisActiveJogKey !== activeKey) return;
        if (this.activeTab !== 'devices') {
          this.stopMechLinkAxisJog(ml, axNum);
          return;
        }
        if (this._mlAxisJogInFlight[timerKey]) return;
        this._mlAxisJogInFlight[timerKey] = true;
        try {
          const res = await this.invokeMechLinkAxisRpc(ml, 'axis_jog', [axNum, signedDuty, 250, 0], true);
          if (res && !res.ok) {
            if (isFirst) {
              this.showToast(res.error || res.msg || 'Jog rejected', 'error');
            }
            this.stopMechLinkAxisJog(ml, axNum, true);
          }
        } finally {
          this._mlAxisJogInFlight[timerKey] = false;
        }
      };

      sendPulse(true);
      this._mlAxisJogTimers[timerKey] = setInterval(() => {
        sendPulse(false);
      }, 140);
    },

    stopMechLinkAxisJog(ml, axNum, skipStopRpc = false) {
      if (!ml) return;
      const timerKey = `${ml.uid_hex}_${axNum}`;
      const hadTimer = Boolean(this._mlAxisJogTimers && this._mlAxisJogTimers[timerKey]);
      const wasActive = Boolean(this.mlAxisActiveJogKey && this.mlAxisActiveJogKey.startsWith(`${timerKey}_`));
      if (hadTimer) {
        clearInterval(this._mlAxisJogTimers[timerKey]);
        delete this._mlAxisJogTimers[timerKey];
      }
      if (wasActive) {
        this.mlAxisActiveJogKey = '';
      }
      if ((hadTimer || wasActive) && !skipStopRpc && this.canOperate()) {
        this.invokeMechLinkAxisRpc(ml, 'axis_stop_clear', [Number(axNum), 0, 0, 0], true);
      }
    },

    stopAllMechLinkAxisJogs() {
      if (!this.mlAxisActiveJogKey && (!this._mlAxisJogTimers || Object.keys(this._mlAxisJogTimers).length === 0)) {
        return;
      }
      const keys = Object.keys(this._mlAxisJogTimers || {});
      keys.forEach(tk => {
        clearInterval(this._mlAxisJogTimers[tk]);
        delete this._mlAxisJogTimers[tk];
      });
      const prevActive = String(this.mlAxisActiveJogKey || '');
      this.mlAxisActiveJogKey = '';
      if (prevActive && this.canOperate()) {
        const parts = prevActive.split('_');
        if (parts.length >= 3) {
          const uidHex = parts[0];
          const axNum = Number(parts[1]);
          const ml = this.adoptedMechLinkList().find(x => x.uid_hex === uidHex);
          if (ml && axNum >= 1 && axNum <= 8) {
            this.invokeMechLinkAxisRpc(ml, 'axis_stop_clear', [axNum, 0, 0, 0], true);
          }
        }
      }
    },

    activeMechLinkAxisNode() {
      if (!this.mlAxisSetupUid) return null;
      return this.adoptedMechLinkList().find(x => x.uid_hex === this.mlAxisSetupUid) ||
             this.discoveredMechLinkList().find(x => x.uid_hex === this.mlAxisSetupUid) || null;
    },

    _mechLinkOtherEnabledAxisPinClaims(ml, excludeAxNum) {
      const hscMap = new Map();
      const outMap = new Map();
      if (!ml) return { hscMap, outMap };
      this.mechLinkAxisNumbers(ml).forEach(axNum => {
        if (axNum === excludeAxNum) return;
        const pm = this._getMechLinkAxisParams(ml, axNum);
        if (Math.round(Number(pm.enable || 0)) !== 1) return;
        const hs = Math.round(Number(pm.hsc_slot || 0));
        const hc = Math.round(Number(pm.hsc_ch || 0));
        if (hs > 0 && hc > 0) {
          const k = `${hs}:${hc}`;
          hscMap.set(k, [...(hscMap.get(k) || []), `Axis ${axNum}`]);
        }
        const ps = Math.round(Number(pm.pwm_slot || 0));
        const pc = Math.round(Number(pm.pwm_ch || 0));
        if (ps > 0 && pc > 0) {
          const k = `${ps}:${pc}`;
          outMap.set(k, [...(outMap.get(k) || []), `Axis ${axNum} PWM`]);
        }
        const dm = Math.round(Number(pm.dir_mode || 0));
        const ds = Math.round(Number(pm.dir_slot || 0));
        const dc = Math.round(Number(pm.dir_ch || 0));
        if (dm > 0 && ds > 0 && dc > 0) {
          const k = `${ds}:${dc}`;
          outMap.set(k, [...(outMap.get(k) || []), `Axis ${axNum} DIR`]);
        }
      });
      return { hscMap, outMap };
    },

    openMechLinkAxisSetup(ml, axNum = 1) {
      if (!ml || !ml.uid_hex) return;
      const validNums = this.mechLinkAxisNumbers(ml);
      const reqNum = Math.max(1, Math.round(Number(axNum) || 1));
      const num = validNums.includes(reqNum) ? reqNum : (validNums[0] || 1);
      const pm = this._getMechLinkAxisParams(ml, num);

      // Ensure HSC & PWM slots point to valid physical HSC / P1-04PWM modules when opening a disabled axis
      if (Math.round(Number(pm.enable || 0)) === 0) {
        const slots = Array.isArray(ml.slots) ? ml.slots : [];
        const hscSlots = slots.filter(s => String(s.module_kind || '').toUpperCase() === 'HSC');
        const pwmSlots = slots.filter(s => String(s.module_kind || '').toUpperCase() === 'PWM');
        const curHscObj = hscSlots.find(s => Number(s.slot_idx) === Math.round(pm.hsc_slot));
        if (!curHscObj && hscSlots.length > 0) {
          const pickHsc = hscSlots[Math.min(hscSlots.length - 1, Math.floor((num - 1) / 2))];
          pm.hsc_slot = Number(pickHsc.slot_idx);
          pm.hsc_ch = ((num - 1) % 2) + 1;
        }
        const curPwmObj = pwmSlots.find(s => Number(s.slot_idx) === Math.round(pm.pwm_slot));
        if (!curPwmObj && pwmSlots.length > 0) {
          const pickPwm = pwmSlots[Math.min(pwmSlots.length - 1, Math.floor((num - 1) / 4))];
          pm.pwm_slot = Number(pickPwm.slot_idx);
          pm.pwm_ch = ((num - 1) % 4) + 1;
        }
      }

      this.mlAxisSetupUid = ml.uid_hex;
      this.mlAxisSetupNum = num;
      this.mlAxisDrafts = { ...pm };
      this.mlAxisTapeCalc = { commanded: 10, measured: 10 };
      this.mlAxisSetupOpen = true;
    },

    mechLinkAxisHscOptions() {
      const ml = this.activeMechLinkAxisNode();
      const curAx = Math.max(1, Math.round(Number(this.mlAxisSetupNum || 1)));
      const { hscMap } = this._mechLinkOtherEnabledAxisPinClaims(ml, curAx);
      const opts = [];
      const seen = new Set();
      if (ml && Array.isArray(ml.slots)) {
        const sortedSlots = [...ml.slots].sort((a, b) => Number(a.slot_idx || 0) - Number(b.slot_idx || 0));
        sortedSlots.forEach(s => {
          if (String(s.module_kind || '').toUpperCase() === 'HSC') {
            const si = Math.round(Number(s.slot_idx || 0));
            [1, 2].forEach(ch => {
              const key = `${si}:${ch}`;
              seen.add(key);
              const claimed = hscMap.get(key);
              const claimSuffix = claimed ? ` [Claimed: ${claimed.join(', ')}]` : '';
              opts.push({
                key,
                slot: si,
                ch,
                label: `Slot ${si} (${s.module_name || 'P1-02HSC'}) · Counter ${ch}${claimSuffix}`
              });
            });
          }
        });
      }
      const curSlot = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.hsc_slot) || 1));
      const curCh = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.hsc_ch) || 1));
      const curKey = `${curSlot}:${curCh}`;
      if (curSlot > 0 && !seen.has(curKey)) {
        opts.push({ key: curKey, slot: curSlot, ch: curCh, label: `Slot ${curSlot} · Counter ${curCh} (Saved)` });
      }
      return opts;
    },

    mechLinkAxisPwmOptions() {
      const ml = this.activeMechLinkAxisNode();
      const curAx = Math.max(1, Math.round(Number(this.mlAxisSetupNum || 1)));
      const { outMap } = this._mechLinkOtherEnabledAxisPinClaims(ml, curAx);
      const opts = [];
      const seen = new Set();
      if (ml && Array.isArray(ml.slots)) {
        const sortedSlots = [...ml.slots].sort((a, b) => Number(a.slot_idx || 0) - Number(b.slot_idx || 0));
        sortedSlots.forEach(s => {
          if (String(s.module_kind || '').toUpperCase() === 'PWM') {
            const si = Math.round(Number(s.slot_idx || 0));
            [1, 2, 3, 4].forEach(ch => {
              const key = `${si}:${ch}`;
              seen.add(key);
              const claimed = outMap.get(key);
              const claimSuffix = claimed ? ` [Claimed: ${claimed.join(', ')}]` : '';
              opts.push({
                key,
                slot: si,
                ch,
                label: `Slot ${si} (${s.module_name || 'P1-04PWM'}) · PWM Ch ${ch}${claimSuffix}`
              });
            });
          }
        });
      }
      const curSlot = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.pwm_slot) || 1));
      const curCh = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.pwm_ch) || 1));
      const curKey = `${curSlot}:${curCh}`;
      if (curSlot > 0 && !seen.has(curKey)) {
        opts.push({ key: curKey, slot: curSlot, ch: curCh, label: `Slot ${curSlot} · Ch ${curCh} (Saved)` });
      }
      return opts;
    },

    mechLinkAxisDirOptions() {
      const ml = this.activeMechLinkAxisNode();
      const dirMode = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.dir_mode) || 0));
      if (dirMode === 0) {
        return [{ key: '0:1', slot: 0, ch: 1, label: 'None (Unidirectional)' }];
      }
      const curAx = Math.max(1, Math.round(Number(this.mlAxisSetupNum || 1)));
      const { outMap } = this._mechLinkOtherEnabledAxisPinClaims(ml, curAx);
      const opts = [];
      const seen = new Set();
      if (ml && Array.isArray(ml.slots)) {
        const slotMap = {};
        const sortedSlots = [...ml.slots].sort((a, b) => Number(a.slot_idx || 0) - Number(b.slot_idx || 0));
        sortedSlots.forEach(s => { slotMap[Math.round(Number(s.slot_idx || 0))] = s; });

        if (dirMode === 2) {
          sortedSlots.forEach(s => {
            if (String(s.module_kind || '').toUpperCase() === 'PWM') {
              const si = Math.round(Number(s.slot_idx || 0));
              [1, 2, 3, 4].forEach(ch => {
                const key = `${si}:${ch}`;
                seen.add(key);
                const claimed = outMap.get(key);
                const selfPwm = (Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.pwm_slot) || 0)) === si &&
                                 Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.pwm_ch) || 0)) === ch);
                const notes = [...(selfPwm ? [`Axis ${curAx} PWM`] : []), ...(claimed || [])];
                const claimSuffix = notes.length > 0 ? ` [Claimed: ${notes.join(', ')}]` : '';
                opts.push({
                  key,
                  slot: si,
                  ch,
                  label: `Slot ${si} (${s.module_name || 'P1-04PWM'}) · Ch ${ch} [Native 0x06 DIR]${claimSuffix}`
                });
              });
            }
          });
        } else if (dirMode === 1) {
          (ml.channels || []).forEach(c => {
            const si = Math.round(Number(c.slot_idx || 0));
            const ch = Math.round(Number(c.phys_ch || 0));
            const s = slotMap[si];
            const kind = String((s && s.module_kind) || '').toUpperCase();
            if (si > 0 && kind !== 'MOTION' && String(c.data_type) === 'BOOL_OUT') {
              const key = `${si}:${ch}`;
              if (!seen.has(key)) {
                seen.add(key);
                const claimed = outMap.get(key);
                const claimSuffix = claimed ? ` [Claimed: ${claimed.join(', ')}]` : '';
                opts.push({
                  key,
                  slot: si,
                  ch,
                  label: `Slot ${si} (${(s && s.module_name) || 'DO'}) · DO ${ch} (g.${ml.alias_name || 'rack'}.${c.tag_name})${claimSuffix}`
                });
              }
            }
          });
        }
      }
      const curSlot = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.dir_slot) || 0));
      const curCh = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.dir_ch) || 1));
      const curKey = `${curSlot}:${curCh}`;
      if (curSlot > 0 && !seen.has(curKey)) {
        opts.push({ key: curKey, slot: curSlot, ch: curCh, label: `Slot ${curSlot} · Ch ${curCh} (Saved)` });
      } else if (curSlot === 0 && opts.length > 0) {
        opts.unshift({ key: '0:1', slot: 0, ch: 1, label: '— Select Direction Output Pin —' });
      }
      return opts;
    },

    mechLinkAxisDiSwitchOptions(slotField, chField) {
      const ml = this.activeMechLinkAxisNode();
      const opts = [{ key: '0:1', slot: 0, ch: 1, label: 'Disabled (Not Wired)' }];
      const seen = new Set(['0:1']);
      if (ml && Array.isArray(ml.channels)) {
        const slotMap = {};
        (ml.slots || []).forEach(s => { slotMap[Math.round(Number(s.slot_idx || 0))] = s; });
        ml.channels.forEach(c => {
          const si = Math.round(Number(c.slot_idx || 0));
          const ch = Math.round(Number(c.phys_ch || 0));
          const s = slotMap[si];
          const kind = String((s && s.module_kind) || '').toUpperCase();
          if (si > 0 && kind !== 'MOTION' && String(c.data_type) === 'BOOL_IN') {
            const key = `${si}:${ch}`;
            if (!seen.has(key)) {
              seen.add(key);
              opts.push({
                key,
                slot: si,
                ch,
                label: `Slot ${si} (${(s && s.module_name) || 'DI'}) · In ${ch} (g.${ml.alias_name || 'rack'}.${c.tag_name})`
              });
            }
          }
        });
      }
      const curSlot = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts[slotField]) || 0));
      const curCh = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts[chField]) || 1));
      const curKey = curSlot <= 0 ? '0:1' : `${curSlot}:${curCh}`;
      if (!seen.has(curKey)) {
        opts.push({ key: curKey, slot: curSlot, ch: curCh, label: `Slot ${curSlot} · In ${curCh} (Saved)` });
      }
      return opts;
    },

    setMechLinkAxisPinPair(slotField, chField, rawKey) {
      const parts = String(rawKey || '0:1').split(':');
      const s = Math.round(Number(parts[0] || 0));
      const c = Math.max(1, Math.round(Number(parts[1] || 1)));
      this.mlAxisDrafts = {
        ...(this.mlAxisDrafts || {}),
        [slotField]: s,
        [chField]: s <= 0 ? 1 : c
      };
    },

    onMechLinkAxisDirModeChange(rawMode) {
      const mode = Math.round(Number(rawMode || 0));
      let nextSlot = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.dir_slot) || 0));
      let nextCh = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.dir_ch) || 1));
      const ml = this.activeMechLinkAxisNode();
      const curAx = Math.max(1, Math.round(Number(this.mlAxisSetupNum || 1)));
      const { outMap } = this._mechLinkOtherEnabledAxisPinClaims(ml, curAx);

      if (mode === 0) {
        nextSlot = 0;
        nextCh = 1;
      } else if (ml && Array.isArray(ml.slots)) {
        if (mode === 2) {
          const pwmSlots = ml.slots
            .filter(s => String(s.module_kind || '').toUpperCase() === 'PWM')
            .sort((a, b) => Number(a.slot_idx || 0) - Number(b.slot_idx || 0));
          const selfPwmSlot = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.pwm_slot) || 0));
          const selfPwmCh = Math.round(Number((this.mlAxisDrafts && this.mlAxisDrafts.pwm_ch) || 0));
          const orderedPwm = [
            ...pwmSlots.filter(s => Math.round(Number(s.slot_idx)) === selfPwmSlot),
            ...pwmSlots.filter(s => Math.round(Number(s.slot_idx)) !== selfPwmSlot)
          ];
          let picked = false;
          for (const ps of orderedPwm) {
            const si = Math.round(Number(ps.slot_idx));
            for (const ch of [1, 2, 3, 4]) {
              if (si === selfPwmSlot && ch === selfPwmCh) continue;
              if (!outMap.has(`${si}:${ch}`)) {
                nextSlot = si;
                nextCh = ch;
                picked = true;
                break;
              }
            }
            if (picked) break;
          }
          if (!picked && orderedPwm.length > 0) {
            nextSlot = Math.round(Number(orderedPwm[0].slot_idx));
            nextCh = (nextSlot === selfPwmSlot && selfPwmCh === 1) ? 2 : 1;
          }
        } else if (mode === 1) {
          const doChans = (ml.channels || []).filter(c => Number(c.slot_idx) > 0 && String(c.data_type) === 'BOOL_OUT');
          const freeDo = doChans.find(c => !outMap.has(`${Math.round(Number(c.slot_idx))}:${Math.round(Number(c.phys_ch || 1))}`)) || doChans[0];
          if (freeDo) {
            nextSlot = Math.round(Number(freeDo.slot_idx));
            nextCh = Math.round(Number(freeDo.phys_ch || 1));
          }
        }
      }
      this.mlAxisDrafts = {
        ...(this.mlAxisDrafts || {}),
        dir_mode: mode,
        dir_slot: nextSlot,
        dir_ch: nextCh
      };
    },

    computedMechLinkTapeScale() {
      const oldScale = Number((this.mlAxisDrafts && this.mlAxisDrafts.steps_per_unit) || 0);
      const cmd = Math.abs(Number((this.mlAxisTapeCalc && this.mlAxisTapeCalc.commanded) || 0));
      const meas = Math.abs(Number((this.mlAxisTapeCalc && this.mlAxisTapeCalc.measured) || 0));
      if (!Number.isFinite(oldScale) || oldScale <= 0.001 || cmd <= 0 || meas <= 0) return null;
      return (oldScale * cmd) / meas;
    },

    applyMechLinkTapeScale() {
      const next = this.computedMechLinkTapeScale();
      if (next === null || !Number.isFinite(next) || next <= 0.001) {
        return this.showToast('Enter positive Commanded and Measured distances first.', 'warn');
      }
      const rounded = Number(next.toFixed(4));
      this.mlAxisDrafts = { ...(this.mlAxisDrafts || {}), steps_per_unit: rounded };
      this.showToast(`✓ Updated steps_per_unit → ${rounded} cnt/unit`, 'cyan');
    },

    async saveMechLinkAxisSetup() {
      const ml = this.activeMechLinkAxisNode();
      if (!ml || !ml.uid_hex || !this.canEdit()) return;
      const validNums = this.mechLinkAxisNumbers(ml);
      const reqNum = Math.max(1, Math.round(Number(this.mlAxisSetupNum) || 1));
      const axNum = validNums.includes(reqNum) ? reqNum : (validNums[0] || 1);
      const d = this.mlAxisDrafts || {};

      if (Math.round(Number(d.enable || 0)) === 1) {
        if (Number(d.steps_per_unit || 0) <= 0.001) {
          return this.showToast('steps_per_unit must be > 0.001.', 'error');
        }
        if (Number(d.soft_max) <= Number(d.soft_min)) {
          return this.showToast('Soft Max travel limit must be greater than Soft Min.', 'error');
        }
        if (Math.round(Number(d.dir_mode)) === 2 &&
            Math.round(Number(d.dir_slot)) === Math.round(Number(d.pwm_slot)) &&
            Math.round(Number(d.dir_ch)) === Math.round(Number(d.pwm_ch))) {
          return this.showToast('PWM output and Native 0x06 DIR output cannot use the same P1-04PWM channel.', 'error');
        }
        if (Math.round(Number(d.dir_mode)) > 0 && Math.round(Number(d.dir_slot || 0)) <= 0) {
          return this.showToast('Select a valid Direction output pin or set Direction Mode to None.', 'error');
        }
      }

      const draftConflicts = this.mechLinkDraftAxisConflicts();
      const prefix = `ax${axNum}_`;
      const paramUpdates = {};
      (ml.params || []).forEach(p => {
        const nm = String(p.name || '');
        if (nm.startsWith(prefix)) {
          const suffix = nm.slice(prefix.length);
          if (d[suffix] !== undefined && Number.isFinite(Number(d[suffix]))) {
            paramUpdates[p.param_id] = Number(d[suffix]);
          }
        }
      });

      this.mlAxisSetupSaving = true;
      try {
        const res = await this.apiPost('/api/mechlink/configure', {
          uid_hex: ml.uid_hex,
          clear_trips: false,
          params: paramUpdates
        });
        if (res && res.ok) {
          this.state.mechlink = res;
          this.mlAxisSetupOpen = false;
          if (draftConflicts.length > 0 && Math.round(Number(d.enable || 0)) === 1) {
            this.showToast(`⚠ Saved Axis ${axNum} — cross-axis pin conflict active (FAULT_CONFIG until resolved)`, 'warn');
          } else {
            this.showToast(`✓ Saved Axis ${axNum} configuration to ${ml.alias_name || ml.node_model}`, 'emerald');
          }
        } else {
          this.showToast((res && res.error) || `Failed to configure Axis ${axNum}`, 'error');
        }
      } finally {
        this.mlAxisSetupSaving = false;
      }
    },

    // =========================================================================
    // LIVE PORT DEBUGGER / WIRE SNIFFER (:12077 TAP, SERIAL UART & RAW UDP)
    // =========================================================================

    _stopSnifferTimer() {
      if (this._snifferPollTimer) {
        clearInterval(this._snifferPollTimer);
        this._snifferPollTimer = null;
      }
    },

    _ensureSnifferTimer() {
      this._stopSnifferTimer();
      if (!this.snifferDrawerOpen || !this.snifferState || !this.snifferState.active) return;
      this._snifferPollTimer = setInterval(() => {
        if (!this.snifferDrawerOpen || this.activeTab !== 'devices') {
          this._stopSnifferTimer();
          return;
        }
        this.pollPortSnifferOnce(false);
      }, 280);
    },

    async togglePortSnifferDrawer() {
      this.snifferDrawerOpen = !this.snifferDrawerOpen;
      if (this.snifferDrawerOpen) {
        await this.pollPortSnifferOnce(true);
        if (this.snifferState && this.snifferState.active) {
          this._ensureSnifferTimer();
        }
      } else {
        this._stopSnifferTimer();
      }
    },

    _applySnifferSnapshot(res, resetFrames = false) {
      if (!res || typeof res !== 'object') return;
      this.snifferState = {
        active: Boolean(res.active),
        mode: String(res.mode || 'STOPPED'),
        target: String(res.target || ''),
        rx_frames: Number(res.rx_frames || 0),
        tx_frames: Number(res.tx_frames || 0),
        rx_bytes: Number(res.rx_bytes || 0),
        tx_bytes: Number(res.tx_bytes || 0),
        latest_seq: Number(res.latest_seq || 0)
      };
      const incoming = Array.isArray(res.frames) ? res.frames : [];
      if (resetFrames) {
        this.snifferFrames = incoming.slice(-256);
      } else if (incoming.length > 0) {
        const merged = [...(this.snifferFrames || []), ...incoming];
        this.snifferFrames = merged.length > 256 ? merged.slice(merged.length - 256) : merged;
      }
      if (this.snifferAutoScroll && incoming.length > 0) {
        setTimeout(() => {
          const box = document.getElementById('port-sniffer-scroll-box');
          if (box) box.scrollTop = box.scrollHeight;
        }, 15);
      }
    },

    async pollPortSnifferOnce(fullSync = false) {
      if (this._snifferFetchInFlight) return;
      this._snifferFetchInFlight = true;
      try {
        const since = fullSync ? 0 : Number((this.snifferState && this.snifferState.latest_seq) || 0);
        const res = await this.apiGet(`/api/hal/sniffer/read?since_seq=${since}`);
        if (res && res.ok) {
          this._applySnifferSnapshot(res, fullSync);
          if (!res.active) this._stopSnifferTimer();
        }
      } catch (e) {
      } finally {
        this._snifferFetchInFlight = false;
      }
    },

    async startPortSnifferUi() {
      this.snifferBusy = true;
      try {
        const res = await this.apiPost('/api/hal/sniffer/start', {
          mode: this.snifferForm.mode,
          target: this.snifferForm.target,
          baud_rate: Number(this.snifferForm.baud_rate || 115200),
          framing: this.snifferForm.framing || '8N1',
          udp_port: Number(this.snifferForm.udp_port || 12077),
          reset: true
        });
        if (res && res.ok) {
          this._applySnifferSnapshot(res, true);
          this._ensureSnifferTimer();
          this.showToast(`🔬 Live Sniffer attached to ${this.snifferState.target}`, 'cyan');
        } else {
          this.showToast((res && res.error) || 'Failed to start port sniffer', 'error');
        }
      } finally {
        this.snifferBusy = false;
      }
    },

    async stopPortSnifferUi() {
      this._stopSnifferTimer();
      const res = await this.apiPost('/api/hal/sniffer/stop', {});
      if (res && res.ok) {
        this._applySnifferSnapshot(res, false);
        this.showToast('Stopped Live Port Sniffer', 'amber');
      }
    },

    async clearPortSnifferUi() {
      const res = await this.apiPost('/api/hal/sniffer/clear', {});
      if (res && res.ok) {
        this.snifferFrames = [];
        this._applySnifferSnapshot(res, true);
      }
    },

    async sendPortSnifferTxUi() {
      const pl = String((this.snifferTxForm && this.snifferTxForm.payload) || '').trim();
      if (!pl) {
        return this.showToast('Enter a HEX or ASCII frame payload to transmit.', 'warn');
      }
      this.snifferBusy = true;
      try {
        const res = await this.apiPost('/api/hal/sniffer/tx', {
          format: this.snifferTxForm.format || 'HEX',
          payload: pl,
          dest_ip: this.snifferTxForm.dest_ip || '255.255.255.255',
          dest_port: Number(this.snifferTxForm.dest_port || 12077)
        });
        if (res && res.ok) {
          this._applySnifferSnapshot(res, true);
          this.showToast('⚡ Transmitted frame onto active sniffer target', 'emerald');
        } else {
          this.showToast((res && res.error) || 'Sniffer TX failed', 'error');
        }
      } finally {
        this.snifferBusy = false;
      }
    }
};
