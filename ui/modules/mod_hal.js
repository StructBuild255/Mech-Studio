window.MechModHal = {
  selectedHwProfile: 'NONE',
  halIoTargetProfile: 'NONE',
  applianceSettingsModalOpen: false,
  halCustomBoardOpen: false,
  halSettingsSelectedProfile: 'NONE',
  halInitializingBusy: false,
  halDiagLogLines: [],
  halDiagLogText: '',
  halImportUrl: '',
  halImportId: '',
  halImportCode: '',
  halImportActivate: false,
  halImportBusy: false,
  wgIpInput: '',
  nicRoleDrafts: {},
  halHoverInfo: 'Hover over any Ethernet NIC, Serial UART, USB device, or TCP socket below to inspect live kernel telemetry, or click any badge to bind it.',
  halTestArgs: '180.0, 77.9, 1.5',
  halTestFunc: '',
  ioChannelModalOpen: false,
  ioChannelEditMode: false,
  newIoForm: {
    point: 'DO_4',
    io_type: 'DO',
    label: 'Auxiliary Relay Output',
    driver_mode: 'KARBON_DIO',
    bcm_pin: 'VIRTUAL',
    target_block: '',
    target_hal_driver: '',
    target_hal_fn: '',
    target_device: 'env_sensor_bus',
    on_payload: '{"heater":1}\\n',
    off_payload: '{"heater":0}\\n',
    hw_address: '/dev/ttyACM0:DO_4',
    mirror_global: '',
    fail_safe_mode: 'FORCE_OFF',
    watchdog_global: '',
    active_low: false,
    unit: ''
  },

  halDriverModeOptions: [
    { value: 'KARBON_DIO', label: 'KARBON_DIO (OnLogic Karbon 300 STM32 /dev/ttyACM0)' },
    { value: 'BECKHOFF_CX2030', label: 'BECKHOFF_CX2030 (Beckhoff CX2030 + CX2100-0004 CCAT 0x15ec:0x5000 Side Rail)' },
    { value: 'DELL_GATEWAY_3001', label: 'DELL_GATEWAY_3001 (Dell Edge Gateway 3001 GPIO)' },
    { value: 'DELL_LATITUDE_7212', label: 'DELL_LATITUDE_7212 (Dell Latitude 7212 Rugged Extreme Tablet — Micro-RS232 • Dual Hot-Swap Bat • Bezel Keys)' },
    { value: 'PANASONIC_FZ_G1', label: 'PANASONIC_FZ_G1 (Panasonic Toughpad FZ-G1 MK5 — Bezel A1/A2 • Vol/Rot/Home • Battery/AC • USB Arduino)' },
    { value: 'ONLOGIC_CL210', label: 'ONLOGIC_CL210 (OnLogic CL210 Opto-Isolated DIO)' },
    { value: 'GENERIC_LINUX_X86', label: 'Generic x86 PC / Tower (Auto-Scanner: Parallel Port ppdev + Comedi PCI/PCIe + NICs)' },
    { value: 'OPTIPLEX_NODE', label: 'OPTIPLEX_NODE (x86_64 Industrial PC / 7212 / FZ-G1 Bus)' },
    { value: 'FUNCTION_BLOCK', label: 'FUNCTION_BLOCK (Native Dlang/C++ Function Block)' },
    { value: 'HAL_DRIVER', label: 'HAL_DRIVER (Compiled Dlang/C++ .so)' },
    { value: 'FIELD_DEVICE', label: 'FIELD_DEVICE (Serial / TCP Payload)' },
    { value: 'LINUX_SYSFS_I2C', label: 'LINUX_SYSFS_I2C (gpiochip / sysfs / I2C)' }
  ],

  beckhoffLcdLine1Input: 'MECH STUDIO RT',
  beckhoffLcdLine2Input: 'CX2030 READY',

  halBcmPinOptions: [
    { pin: 17, label: 'BCM 17 (Header Pin 11)' },
    { pin: 27, label: 'BCM 27 (Header Pin 13)' },
    { pin: 22, label: 'BCM 22 (Header Pin 15)' },
    { pin: 23, label: 'BCM 23 (Header Pin 16)' },
    { pin: 24, label: 'BCM 24 (Header Pin 18)' },
    { pin: 25, label: 'BCM 25 (Header Pin 22)' },
    { pin: 5,  label: 'BCM 5 (Header Pin 29)' },
    { pin: 6,  label: 'BCM 6 (Header Pin 31)' },
    { pin: 12, label: 'BCM 12 (Header Pin 32)' },
    { pin: 13, label: 'BCM 13 (Header Pin 33)' },
    { pin: 19, label: 'BCM 19 (Header Pin 35)' },
    { pin: 16, label: 'BCM 16 (Header Pin 36)' },
    { pin: 26, label: 'BCM 26 (Header Pin 37)' },
    { pin: 20, label: 'BCM 20 (Header Pin 38)' },
    { pin: 21, label: 'BCM 21 (Header Pin 40)' },
    { pin: 4,  label: 'BCM 4 (Header Pin 7)' },
    { pin: 18, label: 'BCM 18 (Header Pin 12)' }
  ],

  halDoPoints() {
    const pts = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    return pts.filter(p => (p.io_type || (p.direction === 'OUT' ? 'DO' : 'DI')).toUpperCase() === 'DO');
  },

  halDiPoints() {
    const pts = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    return pts.filter(p => (p.io_type || (p.direction === 'OUT' ? 'DO' : 'DI')).toUpperCase() === 'DI');
  },

  halAnalogPoints() {
    const pts = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    return pts.filter(p => ['AI', 'AO'].includes((p.io_type || '').toUpperCase()));
  },

  halFilteredIoPoints(catOverride = null) {
    const cat = (catOverride || this.dioCategoryFilter || 'ALL').toUpperCase();
    const pts = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    if (cat === 'OUT' || cat === 'DO') return this.halDoPoints();
    if (cat === 'IN' || cat === 'DI') return this.halDiPoints();
    if (cat === 'ANALOG' || cat === 'AI_AO') return this.halAnalogPoints();
    return pts;
  },

  halFieldDevicesList() {
    const dbAndPeers = ['LOCAL_SQLITE', 'MARIADB_MYSQL', 'POSTGRESQL', 'VALKEY_REDIS', 'MECH_PEER'];
    return (this.state.devices || []).filter(d => !dbAndPeers.includes((d.protocol || '').toUpperCase()));
  },

  openAddIoChannelModal() {
    const pts = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    const cat = (this.dioCategoryFilter || 'ALL').toUpperCase();
    const defaultType = cat === 'IN' ? 'DI' : (cat === 'ANALOG' ? 'AI' : 'DO');
    const existingIds = new Set(pts.map(p => (p.point || '').toUpperCase()));
    let idx = 0;
    while (existingIds.has(`${defaultType}_${idx}`)) idx++;
    const blocks = (this.state.blocks || []);
    const devs = this.halFieldDevicesList();
    this.ioChannelEditMode = false;
    this.newIoForm = {
      point: `${defaultType}_${idx}`,
      io_type: defaultType,
      label: defaultType === 'DO' ? `Aux Relay Output ${idx}` : (defaultType === 'DI' ? `Digital Sensor Input ${idx}` : (defaultType === 'AI' ? `Analog 4-20mA Input ${idx}` : `Analog 0-10V Output ${idx}`)),
      driver_mode: 'KARBON_DIO',
      bcm_pin: 'VIRTUAL',
      target_block: blocks.length ? blocks[0].name : '',
      target_hal_driver: (this.state.hal_primitives && this.state.hal_primitives[0]) ? this.state.hal_primitives[0].name : 'karbon300_mcu_dio',
      target_hal_fn: 'set_do',
      target_device: devs.length ? devs[0].name : 'env_sensor_bus',
      on_payload: '{"heater":1}\\n',
      off_payload: '{"heater":0}\\n',
      hw_address: defaultType === 'AI' || defaultType === 'AO' ? '/dev/ttyS0:' + `${defaultType}_${idx}` : '/dev/ttyACM0:' + `${defaultType}_${idx}`,
      mirror_global: '',
      fail_safe_mode: 'FORCE_OFF',
      watchdog_global: '',
      active_low: false,
      unit: defaultType === 'AI' ? 'mA' : (defaultType === 'AO' ? 'V' : '')
    };
    this.ioChannelModalOpen = true;
  },

  formatIoGlobalSpec(g) {
    if (!g || !g.name) return '';
    const fam = String(g.family || 'GENERAL').trim().toLowerCase();
    const nm = String(g.name || '').trim();
    const vt = String(g.var_type || g.type || 'float').trim().toLowerCase();
    return `g.${fam}.${nm} (${vt})`;
  },

  normalizeIoGlobalRef(raw) {
    if (!raw) return '';
    let s = String(raw).trim();
    if (!s) return '';
    const parenIdx = s.indexOf('(');
    if (parenIdx >= 0) s = s.slice(0, parenIdx).trim();
    if (s.toLowerCase().startsWith('g.')) s = s.slice(2).trim();
    if (!s) return '';
    const dotIdx = s.indexOf('.');
    if (dotIdx > 0) {
      const fam = s.slice(0, dotIdx).trim().toUpperCase();
      const nm = s.slice(dotIdx + 1).trim();
      return nm ? `${fam}.${nm}` : '';
    }
    const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
    const match = globs.find(x => String(x.name || '').trim().toLowerCase() === s.toLowerCase() && String(x.family || 'GENERAL').trim().toUpperCase() === 'GENERAL')
      || globs.find(x => String(x.name || '').trim().toLowerCase() === s.toLowerCase());
    const fam = match ? String(match.family || 'GENERAL').trim().toUpperCase() : 'GENERAL';
    return `${fam}.${match ? match.name : s}`;
  },

  formatIoGlobalDisplay(raw) {
    if (!raw) return '';
    let s = String(raw).trim();
    if (!s) return '';
    let explicitType = '';
    const parenIdx = s.indexOf('(');
    if (parenIdx >= 0) {
      const closeIdx = s.indexOf(')', parenIdx);
      if (closeIdx > parenIdx) {
        explicitType = s.slice(parenIdx + 1, closeIdx).trim().toLowerCase();
      }
      s = s.slice(0, parenIdx).trim();
    }
    if (s.toLowerCase().startsWith('g.')) s = s.slice(2).trim();
    let fam = '';
    let nm = s;
    const dotIdx = s.indexOf('.');
    if (dotIdx > 0) {
      fam = s.slice(0, dotIdx).trim().toUpperCase();
      nm = s.slice(dotIdx + 1).trim();
    }
    const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
    let match = null;
    if (fam) {
      match = globs.find(x => String(x.family || 'GENERAL').trim().toUpperCase() === fam && String(x.name || '').trim().toLowerCase() === nm.toLowerCase());
    }
    if (!match) {
      match = globs.find(x => String(x.name || '').trim().toLowerCase() === nm.toLowerCase() && String(x.family || 'GENERAL').trim().toUpperCase() === 'GENERAL')
           || globs.find(x => String(x.name || '').trim().toLowerCase() === nm.toLowerCase());
    }
    if (match) {
      return this.formatIoGlobalSpec(match);
    }
    const finalFam = (fam || 'GENERAL').toLowerCase();
    const finalType = explicitType || 'bool';
    return `g.${finalFam}.${nm} (${finalType})`;
  },

  jumpToGlobalFromIo(raw) {
    if (!raw) return;
    let s = String(raw).trim();
    const parenIdx = s.indexOf('(');
    if (parenIdx >= 0) s = s.slice(0, parenIdx).trim();
    if (s.toLowerCase().startsWith('g.')) s = s.slice(2).trim();
    let fam = '';
    let nm = s;
    const dotIdx = s.indexOf('.');
    if (dotIdx > 0) {
      fam = s.slice(0, dotIdx).trim().toUpperCase();
      nm = s.slice(dotIdx + 1).trim();
    }
    const globs = (this.state && Array.isArray(this.state.globals)) ? this.state.globals : [];
    const match = (fam && globs.find(x => String(x.family || 'GENERAL').toUpperCase() === fam && String(x.name || '').toLowerCase() === nm.toLowerCase()))
      || globs.find(x => String(x.name || '').toLowerCase() === nm.toLowerCase());
    if (match) {
      this.selectedGlobalName = match.name;
      this.selectedGvlFamily = String(match.family || 'GENERAL').toUpperCase();
    }
    if (typeof this.switchTab === 'function') this.switchTab('gvl'); else this.activeTab = 'gvl';
  },

  openEditIoChannelModal(pt) {
    if (!pt) return;
    this.ioChannelEditMode = true;
    const iot = (pt.io_type || (pt.direction === 'OUT' ? 'DO' : 'DI')).toUpperCase();
    const dm = (!pt.driver_mode || pt.driver_mode === 'RPI_BCM') ? 'KARBON_DIO' : pt.driver_mode;
    this.newIoForm = {
      point: pt.point,
      io_type: iot,
      label: pt.label || pt.description || pt.point,
      driver_mode: dm,
      bcm_pin: (pt.bcm_pin === null || pt.bcm_pin === undefined || pt.bcm_pin === '') ? 'VIRTUAL' : pt.bcm_pin,
      target_block: pt.target_block || '',
      target_hal_driver: pt.target_hal_driver || 'karbon300_mcu_dio',
      target_hal_fn: pt.target_hal_fn || 'set_do',
      target_device: pt.target_device || 'env_sensor_bus',
      on_payload: (pt.on_payload || '{"heater":1}\n').replace(/\n/g, '\\n'),
      off_payload: (pt.off_payload || '{"heater":0}\n').replace(/\n/g, '\\n'),
      hw_address: pt.hw_address || `/dev/ttyACM0:${pt.point}`,
      mirror_global: pt.mirror_global ? this.formatIoGlobalDisplay(pt.mirror_global) : '',
      fail_safe_mode: pt.fail_safe_mode || 'FORCE_OFF',
      watchdog_global: pt.watchdog_global ? this.formatIoGlobalDisplay(pt.watchdog_global) : '',
      active_low: Boolean(pt.active_low),
      unit: pt.unit || ''
    };
    this.ioChannelModalOpen = true;
  },

  async provisionIoTargetProfile() {
    const target = this.halIoTargetProfile || 'KARBON_300';
    const res = await this.apiPost('/api/hal/io/provision_target', { target });
    if (res && res.ok) {
      if (res.hal_io) this.state.hal_io = res.hal_io;
      this.showToast(`Provisioned Fleet I/O Profile: ${target}`, 'emerald');
    }
  },

  onNewIoTypeChange() {
    const t = (this.newIoForm.io_type || 'DO').toUpperCase();
    const pts = (this.state.hal_io && Array.isArray(this.state.hal_io.points)) ? this.state.hal_io.points : [];
    const existingIds = new Set(pts.map(p => (p.point || '').toUpperCase()));
    let idx = 0;
    while (existingIds.has(`${t}_${idx}`)) idx++;
    this.newIoForm.point = `${t}_${idx}`;
    this.newIoForm.label = t === 'DO' ? `Aux Relay Output ${idx}` : (t === 'DI' ? `Digital Sensor Input ${idx}` : (t === 'AI' ? `Analog Sensor Input ${idx}` : `Analog DAC Output ${idx}`));
    if (t === 'AI') this.newIoForm.unit = 'mA';
    else if (t === 'AO') this.newIoForm.unit = 'V';
    else this.newIoForm.unit = '';
  },

  async submitAddIoChannel() {
    const payload = { ...this.newIoForm };
    payload.mirror_global = this.normalizeIoGlobalRef(payload.mirror_global);
    payload.watchdog_global = this.normalizeIoGlobalRef(payload.watchdog_global);
    payload.on_payload = (payload.on_payload || '').replace(/\\n/g, '\n');
    payload.off_payload = (payload.off_payload || '').replace(/\\n/g, '\n');
    const endpoint = this.ioChannelEditMode ? '/api/hal/io/map' : '/api/hal/io/add';
    const res = await this.apiPost(endpoint, payload);
    if (res && res.ok) {
      if (res.hal_io) this.state.hal_io = res.hal_io;
      this.ioChannelModalOpen = false;
      this.showToast(this.ioChannelEditMode ? `Saved I/O channel ${payload.point}` : `Created I/O channel ${payload.point} (${payload.io_type})`, 'info');
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },

  deleteHalIoPoint(pt) {
    if (!pt || !pt.point) return;
    this.askConfirm(`Delete I/O channel '${pt.point}'?`, async () => {
      const res = await this.apiPost('/api/hal/io/delete', { point: pt.point });
      if (res && res.ok) {
        if (res.hal_io) this.state.hal_io = res.hal_io;
        this.showToast(`Deleted I/O channel ${pt.point}`, 'warn');
      } else if (res && res.error) {
        this.showToast(res.error, 'error');
      }
    }, 'DELETE I/O CHANNEL', 'Delete Channel');
  },

  async setHalAnalogValue(pt, rawVal) {
    if (!pt || !pt.point) return;
    const val = parseFloat(rawVal);
    if (Number.isNaN(val)) return;
    const res = await this.apiPost('/api/hal/io/simulate', { point: pt.point, value: val });
    if (res && res.ok) {
      if (res.hal_io) this.state.hal_io = res.hal_io;
      this.showToast(`Set ${pt.point} = ${val}${pt.unit ? ' ' + pt.unit : ''}`, 'info');
    }
  },

  hwMatrixItems(catOverride = null) {
    const cat = (catOverride || this.hwMatrixCategory || 'ALL').toUpperCase();
    const hw = this.state.system_hw || {};
    const items = [];

    if (cat === 'ALL' || cat === 'NIC') {
      const bk = this.beckhoffStatus();
      if (this.halIoTargetProfile === 'BECKHOFF_CX2030' || (this.state.hal_io && this.state.hal_io.mode === 'BECKHOFF_CX2030') || bk.ccat_detected) {
        items.push({
          key: 'ccat_fpga_0x15ec_0x5000',
          category: 'NIC',
          badge: 'BECKHOFF CCAT FPGA (0x15ec:0x5000)',
          badgeClass: 'bg-red-500/20 border-red-500/50 text-gh-coral',
          rtype: 'ETHERNET_NIC',
          ident: bk.ecat_iface || 'ccat0',
          title: `Beckhoff CX2030 CCAT Side-Rail Bus (${bk.ecat_iface || 'ccat0'}) + CX2100-0004`,
          pathInfo: `PCIe: ${bk.ccat_pci_bdf || '0000:01:00.0'} • BAR0: ${bk.ccat_bar0 || '0xdf000000'} • MAC: ${bk.ecat_mac || 'none'}`,
          driverSpeed: `EtherCAT 0x88A4 (${bk.rail_mode || 'SIMULATED'} • ${bk.rail_state || 'OP'} • ${bk.rail_count || 4} Slices)`,
          stateOk: true,
          stateLabel: bk.rail_state || 'OP',
          boundRole: 'ECAT_SIDE_RAIL',
          allocId: null,
          defaultRole: 'ECAT_SIDE_RAIL',
          defaultNotes: 'Beckhoff CX2030 + CX2100-0004 E-Bus/K-Bus Side Rail'
        });
      }
      (hw.interfaces || []).forEach(n => {
        const al = this.halFindAlloc(n.name);
        items.push({
          key: 'nic_' + n.name,
          category: 'NIC',
          badge: 'ETHERNET / WI-FI',
          badgeClass: 'bg-blue-500/15 border-blue-500/35 text-gh-cyan',
          rtype: 'ETHERNET_NIC',
          ident: n.name,
          title: n.label || n.name,
          pathInfo: `IP: ${n.ips || 'unassigned'} • MAC: ${n.mac || 'N/A'}`,
          driverSpeed: `Link: ${n.state || 'UP'} • Speed: ${n.speed || '1Gbps'}`,
          stateOk: n.state === 'UP',
          stateLabel: n.state || 'UP',
          boundRole: al ? al.assigned_role : '',
          allocId: al ? al.id : null,
          defaultRole: n.name === 'eno1' || n.name === 'eth0' ? 'PRIMARY_LAN' : 'FIELD_LAN',
          defaultNotes: `Speed: ${n.speed || '1Gbps'} | MAC: ${n.mac || ''}`
        });
      });
    }

    if (cat === 'ALL' || cat === 'SERIAL') {
      (hw.serial_devices || []).forEach(s => {
        const al = this.halFindAlloc(s.dev);
        items.push({
          key: 'ser_' + s.dev,
          category: 'SERIAL',
          badge: s.type || 'SERIAL UART',
          badgeClass: 'bg-amber-500/15 border-amber-500/35 text-gh-amber',
          rtype: 'SERIAL_BUS',
          ident: s.dev,
          title: s.label || s.dev,
          pathInfo: `Kernel Node: ${s.dev}`,
          driverSpeed: `Baud: ${s.baud || '9600/115200'} • ${s.type || 'UART'}`,
          stateOk: true,
          stateLabel: 'DETECTED',
          boundRole: al ? al.assigned_role : '',
          allocId: al ? al.id : null,
          defaultRole: 'MODBUS_RS485',
          defaultNotes: s.label || s.dev
        });
      });
    }

    if (cat === 'ALL' || cat === 'USB') {
      (hw.usb_devices || []).forEach(u => {
        const al = this.halFindAlloc(u.dev);
        items.push({
          key: 'usb_' + u.dev + '_' + (u.vid_pid || ''),
          category: 'USB',
          badge: 'USB PERIPHERAL',
          badgeClass: 'bg-purple-500/15 border-purple-500/35 text-gh-purple',
          rtype: 'USB_BUS',
          ident: u.dev,
          title: u.product || u.dev,
          pathInfo: `Bus Device: ${u.dev} ${u.vid_pid ? '• VID:PID ' + u.vid_pid : ''}`,
          driverSpeed: `Bus Speed: ${u.speed || '480M'}`,
          stateOk: true,
          stateLabel: 'ATTACHED',
          boundRole: al ? al.assigned_role : '',
          allocId: al ? al.id : null,
          defaultRole: 'USB_PERIPHERAL',
          defaultNotes: `${u.product || ''} ${u.vid_pid || ''}`.trim()
        });
      });
    }

    if (cat === 'ALL' || cat === 'TCP') {
      (hw.listening_ports || []).forEach(p => {
        const portStr = String(p.port);
        const al = this.halFindAlloc(portStr);
        items.push({
          key: 'tcp_' + p.address + '_' + portStr,
          category: 'TCP',
          badge: 'TCP SOCKET',
          badgeClass: 'bg-emerald-500/15 border-emerald-500/35 text-gh-green',
          rtype: 'TCP_PORT',
          ident: portStr,
          title: `TCP :${portStr} — ${p.label || 'Daemon'}`,
          pathInfo: `Bind Address: ${p.address}`,
          driverSpeed: p.process ? `Process: ${p.process}` : 'Active Listener',
          stateOk: true,
          stateLabel: 'LISTENING',
          boundRole: al ? al.assigned_role : '',
          allocId: al ? al.id : null,
          defaultRole: (p.label || 'TCP_SERVICE').toUpperCase().replace(/[^A-Z0-9]+/g, '_'),
          defaultNotes: `Address: ${p.address}`
        });
      });
    }

    if (cat === 'BOUND') {
      (this.state.allocations || []).forEach(a => {
        items.push({
          key: 'alloc_' + a.id,
          category: 'BOUND',
          badge: a.resource_type || 'PORT_BINDING',
          badgeClass: 'bg-emerald-500/15 border-emerald-500/35 text-gh-green',
          rtype: a.resource_type,
          ident: a.identifier,
          title: `${a.identifier} → ${a.assigned_role}`,
          pathInfo: `Resource: ${a.resource_type} • ID: ${a.identifier}`,
          driverSpeed: a.notes || 'Bound Hardware Resource',
          stateOk: true,
          stateLabel: 'BOUND',
          boundRole: a.assigned_role,
          allocId: a.id,
          defaultRole: a.assigned_role,
          defaultNotes: a.notes || ''
        });
      });
    }

    return items;
  },

  async mapHalIoPoint(point, patch = {}) {
    const normPatch = { ...patch };
    if (normPatch.mirror_global !== undefined) normPatch.mirror_global = this.normalizeIoGlobalRef(normPatch.mirror_global);
    if (normPatch.watchdog_global !== undefined) normPatch.watchdog_global = this.normalizeIoGlobalRef(normPatch.watchdog_global);
    const res = await this.apiPost('/api/hal/io/map', { point, ...normPatch });
    if (res && res.ok) {
      if (res.hal_io) this.state.hal_io = res.hal_io;
      this.showToast(`Updated I/O mapping for ${point}`, 'info');
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },

  async toggleHalIoPoint(pt) {
    if (!pt) return;
    const point = pt.point || pt.channel;
    const nextState = (pt.state || pt.value) ? 0 : 1;
    const res = await this.apiPost('/api/hal/io/simulate', { point, state: nextState });
    if (res && res.ok) {
      if (res.hal_io) this.state.hal_io = res.hal_io;
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },

  async setHalPinMode(pt, mode) {
    if (!pt || !pt.point) return;
    const res = await this.apiPost('/api/hal/io/pin_mode', { point: pt.point, pin_mode: mode });
    if (res && res.ok) {
      if (res.hal_io) this.state.hal_io = res.hal_io;
      this.showToast(`${pt.point} mode switched to ${mode}`, 'emerald');
    } else if (res && res.error) {
      this.showToast(res.error, 'error');
    }
  },

  async forceHalSafeState() {
    const res = await this.apiPost('/api/hal/force_safe_state', {});
    if (res && res.ok) {
      if (res.hal_io) this.state.hal_io = res.hal_io;
      this.showToast('All Digital & Analog Outputs forced to Safe State (0 / 0.00V)', 'warn');
    }
  },

  getHwProfileObj() {
    const hw = this.state.system_hw || {};
    const profiles = hw.profiles || {};
    const hostTitle = hw.board_model || (hw.host_model && hw.host_model.full_name) || hw.hostname || 'Linux Host';
    return profiles[this.selectedHwProfile] || {
      id: this.selectedHwProfile,
      name: hostTitle,
      full_title: hostTitle,
      chassis: (hw.host_model && hw.host_model.chassis_type) || `${hw.cpu_arch || 'Linux'} Host`,
      is_local: true,
      gpio_present: Boolean(hw.gpio && hw.gpio.has_onboard_gpio),
      gpio_desc: hw.gpio_mode || (hw.gpio && hw.gpio.status) || 'VIRTUAL_HAL',
      ports_summary: '',
      snippets: []
    };
  },

  onHwProfileChange() {
    const prof = this.getHwProfileObj();
    this.halHoverInfo = `Switched Target Profile: ${prof.full_title} — ${prof.chassis}. Click any port badge to bind or test.`;
  },

  halFindAlloc(ident) {
    if (!ident) return null;
    return (this.state.allocations || []).find(a => (a.identifier || '').toLowerCase() === ident.toLowerCase()) || null;
  },

  halInspectPort(type, ident, detail) {
    const al = this.halFindAlloc(ident);
    const role = al ? `[BOUND: ${al.assigned_role}]` : '[UNBOUND — CLICK TO BIND]';
    this.halHoverInfo = `${type} // ${ident} — ${detail} ${role}`;
  },

  loadHalSnippet(snippet) {
    if (!snippet) return;
    this.halForm.name = snippet.name;
    this.halForm.signature = snippet.sig;
    this.halForm.hw_target = snippet.target;
    this.halForm.description = snippet.desc;
    if (halCM) {
      halCM.setValue(snippet.code);
      halCM.clearHistory();
      setTimeout(() => halCM.refresh(), 20);
    }
  },

  halFfiSnippet(h) {
    const drv = h || this.halForm || {};
    const name = (drv.name || 'Karbon_300').trim();
    const low = name.toLowerCase();
    if (low === 'karbon_300') {
      return `digitalRead(0); digitalWrite(0, HIGH); serial0.send(""); eth0.send("127.0.0.1", ""); can0.send(0x100, [0x01, 0x00]);`;
    }
    if (low === 'dell_edge_gateway_3001') {
      return `digitalRead(0); analogRead(0); analogWrite(0, 2.50); serial0.send(""); eth0.send("127.0.0.1", ""); can0.send(0x100, [0x01, 0x00]);`;
    }
    if (low === 'dell_latitude_7212') {
      return `digitalRead(P1); digitalRead(WIN_KEY); screen.on(); screen.off(); screen.brightness(80.0); analogRead(BAT1); serial0.send(""); eth0.send("127.0.0.1", ""); can0.send(0x100, [0x01, 0x00]);`;
    }
    let exported = drv.exported_funcs || [];
    if ((!exported || !exported.length) && drv.exported_funcs_json) {
      try { exported = JSON.parse(drv.exported_funcs_json); } catch (e) { exported = []; }
    }
    const fn = (exported && exported[0] && exported[0].name) ? exported[0].name : 'init';
    return `hal.call("${name}", "${fn}", 0.0)`;
  },

  equipmentCapabilityRegistry: {
    Karbon_300: {
      id: 'Karbon_300',
      profileKey: 'KARBON_300',
      shortTitle: 'Karbon_300',
      fullTitle: 'OnLogic Karbon 300 (8× DI / 4× DO • COM1/COM2/USB • 3× LAN/WAN • CAN)',
      badgeTone: 'green',
      groups: [
        {
          id: 'io_pins',
          title: 'I/O Pins',
          subtitle: '8× DI / 4× DO • VIN ADC (AI_0)',
          tone: 'cyan',
          calls: [
            { label: 'digitalRead(0)', code: 'digitalRead(0)', desc: 'Read Digital Input DI_0..DI_3 (HIGH=1 / LOW=0)' },
            { label: 'digitalRead(6)', code: 'digitalRead(6)', desc: 'Read Karbon 300 Automotive Ignition Sense (IGN) on DI_6' },
            { label: 'analogRead(0)', code: 'analogRead(0)', desc: 'Read Karbon 300 DC Supply Voltage (9-36VDC) on AI_0' },
            { label: 'digitalWrite(0, HIGH);', code: 'digitalWrite(0, HIGH);', desc: 'Energize Digital Output DO_0..DO_3 (HIGH)' },
            { label: 'digitalWrite(0, LOW);', code: 'digitalWrite(0, LOW);', desc: 'De-energize Digital Output DO_0..DO_3 (LOW)' },
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Read active global appliance hardware profile ID ("ONLOGIC_KARBON_300")' }
          ]
        },
        {
          id: 'serial_usb',
          title: 'Serial & USB',
          subtitle: 'COM1 ttyS0, COM2 ttyS1, usb0',
          tone: 'green',
          calls: [
            { label: 'serial0.send(...)', code: 'serial0.send("");', desc: 'Transmit string over COM1 (/dev/ttyS0)' },
            { label: 'serial0.readLine()', code: 'serial0.readLine()', desc: 'Non-blocking line read from COM1 (/dev/ttyS0)' },
            { label: 'serial1.send(...)', code: 'serial1.send("");', desc: 'Transmit string over COM2 (/dev/ttyS1)' },
            { label: 'serial1.readLine()', code: 'serial1.readLine()', desc: 'Non-blocking line read from COM2 (/dev/ttyS1)' },
            { label: 'usb0.begin(115200);', code: 'usb0.begin(115200);', desc: 'Open Arduino USB Serial (/dev/ttyACM0 or /dev/ttyUSB0 auto-detect)' },
            { label: 'usb0.send(...)', code: 'usb0.send("");', desc: 'Transmit string over USB Serial (/dev/ttyACM0 or /dev/ttyUSB0)' },
            { label: 'usb0.read()', code: 'usb0.read()', desc: 'Non-blocking line read from USB Serial (/dev/ttyACM0 or /dev/ttyUSB0)' },
            { label: 'jsonGetFloat(rx, "temperature", g.temperature)', code: 'jsonGetFloat(rx, "temperature", g.temperature)', desc: '1-Line Safe JSON Float Extractor (Arduino Serial JSON)' },
            { label: 'jsonGetStr(rx, "status", "")', code: 'jsonGetStr(rx, "status", "")', desc: '1-Line Safe JSON String Extractor (Arduino Serial JSON)' }
          ]
        },
        {
          id: 'eth_wan',
          title: 'Ethernet & WAN',
          subtitle: 'eth0, eth1, eth2, wan0',
          tone: 'purple',
          calls: [
            { label: 'eth0.send(...)', code: 'eth0.send("127.0.0.1", "");', desc: 'Send packet over LAN1 (eth0)' },
            { label: 'eth0.read()', code: 'eth0.read()', desc: 'Read latest UDP/TCP payload on LAN1 (eth0)' },
            { label: 'eth1.send(...)', code: 'eth1.send("127.0.0.1", "");', desc: 'Send packet over LAN2 (eth1)' },
            { label: 'eth1.read()', code: 'eth1.read()', desc: 'Read latest UDP/TCP payload on LAN2 (eth1)' },
            { label: 'eth2.send(...)', code: 'eth2.send("127.0.0.1", "");', desc: 'Send packet over LAN3 (eth2)' },
            { label: 'eth2.read()', code: 'eth2.read()', desc: 'Read latest UDP/TCP payload on LAN3 (eth2)' },
            { label: 'wan0.send(...)', code: 'wan0.send("127.0.0.1", "");', desc: 'Send packet over Cellular WAN (wan0)' },
            { label: 'wan0.read()', code: 'wan0.read()', desc: 'Read latest UDP/TCP payload on Cellular WAN (wan0)' },
            { label: 'net.discord(g.discord_webhook, "Alert message")', code: 'net.discord(g.discord_webhook, "Alert message");', desc: 'Send asynchronous Discord webhook alert (2s cooldown)' }
          ]
        },
        {
          id: 'can_bus',
          title: 'CAN Bus',
          subtitle: 'can0 SocketCAN',
          tone: 'amber',
          calls: [
            { label: 'can0.send(id, data)', code: 'can0.send(0x100, [0x01, 0x00]);', desc: 'Transmit CAN 2.0A/B frame on can0' },
            { label: 'can0.read()', code: 'can0.read()', desc: 'Read next available CanFrame from can0' },
            { label: 'can0.read(id)', code: 'can0.read(0x100)', desc: 'Read latest CanFrame matching CAN ID 0x100' }
          ]
        }
      ]
    },
    Dell_Edge_Gateway_3001: {
      id: 'Dell_Edge_Gateway_3001',
      profileKey: 'DELL_GATEWAY_3001',
      shortTitle: 'Dell_Edge_Gateway_3001',
      fullTitle: 'Dell Edge Gateway 3001 — AD5593R (8× 12-Bit AI/AO/DIO • 0.000V–5.000V)',
      badgeTone: 'cyan',
      groups: [
        {
          id: 'io_pins',
          title: 'I/O Pins',
          subtitle: '0.000V – 5.000V on IO_0..IO_7',
          tone: 'cyan',
          calls: [
            { label: 'digitalRead(0)', code: 'digitalRead(0)', desc: 'Read Digital Input on AD5593R IO_0..IO_7' },
            { label: 'digitalWrite(0, HIGH);', code: 'digitalWrite(0, HIGH);', desc: 'Drive Digital Output HIGH on IO_0..IO_7' },
            { label: 'digitalWrite(0, LOW);', code: 'digitalWrite(0, LOW);', desc: 'Drive Digital Output LOW on IO_0..IO_7' },
            { label: 'analogRead(0)', code: 'analogRead(0)', desc: 'Read 12-Bit ADC Voltage (0.000V–5.000V) on IO_0..IO_7' },
            { label: 'analogWrite(0, 2.50);', code: 'analogWrite(0, 2.50);', desc: 'Write 12-Bit DAC Voltage (0.000V–5.000V) on IO_0..IO_7' },
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Read active global appliance hardware profile ID ("DELL_GATEWAY_3001")' }
          ]
        },
        {
          id: 'serial_usb',
          title: 'Serial & USB',
          subtitle: 'serial0, usb0',
          tone: 'green',
          calls: [
            { label: 'serial0.send(...)', code: 'serial0.send("");', desc: 'Transmit string over RS-232/485 UART (serial0)' },
            { label: 'serial0.readLine()', code: 'serial0.readLine()', desc: 'Non-blocking line read from UART (serial0)' },
            { label: 'usb0.begin(115200);', code: 'usb0.begin(115200);', desc: 'Open Arduino USB Serial (/dev/ttyACM0 or /dev/ttyUSB0 auto-detect)' },
            { label: 'usb0.send(...)', code: 'usb0.send("");', desc: 'Transmit string over USB Serial (usb0)' },
            { label: 'usb0.read()', code: 'usb0.read()', desc: 'Non-blocking line read from USB Serial (usb0)' },
            { label: 'jsonGetFloat(rx, "temperature", g.temperature)', code: 'jsonGetFloat(rx, "temperature", g.temperature)', desc: '1-Line Safe JSON Float Extractor (Arduino Serial JSON)' },
            { label: 'jsonGetStr(rx, "status", "")', code: 'jsonGetStr(rx, "status", "")', desc: '1-Line Safe JSON String Extractor (Arduino Serial JSON)' }
          ]
        },
        {
          id: 'eth_wan',
          title: 'Ethernet & WAN',
          subtitle: 'eth0, eth1, wan0',
          tone: 'purple',
          calls: [
            { label: 'eth0.send(...)', code: 'eth0.send("127.0.0.1", "");', desc: 'Send packet over Primary Ethernet (eth0)' },
            { label: 'eth0.read()', code: 'eth0.read()', desc: 'Read latest UDP/TCP payload on eth0' },
            { label: 'eth1.send(...)', code: 'eth1.send("127.0.0.1", "");', desc: 'Send packet over Secondary Ethernet (eth1)' },
            { label: 'eth1.read()', code: 'eth1.read()', desc: 'Read latest UDP/TCP payload on eth1' },
            { label: 'wan0.send(...)', code: 'wan0.send("127.0.0.1", "");', desc: 'Send packet over Cellular WAN (wan0)' },
            { label: 'wan0.read()', code: 'wan0.read()', desc: 'Read latest UDP/TCP payload on Cellular WAN (wan0)' },
            { label: 'net.discord(g.discord_webhook, "Alert message")', code: 'net.discord(g.discord_webhook, "Alert message");', desc: 'Send asynchronous Discord webhook alert (2s cooldown)' }
          ]
        },
        {
          id: 'can_bus',
          title: 'CAN Bus',
          subtitle: 'can0 SocketCAN',
          tone: 'amber',
          calls: [
            { label: 'can0.send(id, data)', code: 'can0.send(0x100, [0x01, 0x00]);', desc: 'Transmit CAN 2.0A/B frame on can0' },
            { label: 'can0.read()', code: 'can0.read()', desc: 'Read next available CanFrame from can0' },
            { label: 'can0.read(id)', code: 'can0.read(0x100)', desc: 'Read latest CanFrame matching CAN ID 0x100' }
          ]
        }
      ]
    },
    Dell_Latitude_7212: {
      id: 'Dell_Latitude_7212',
      profileKey: 'DELL_LATITUDE_7212',
      shortTitle: 'Dell_Latitude_7212',
      fullTitle: 'Dell Latitude 7212 Rugged Extreme (Bezel P1–P3 & WIN • Screen & Stealth • Dual Bat & Thermal • Micro-RS232)',
      badgeTone: 'amber',
      groups: [
        {
          id: 'bezel_keys',
          title: 'BEZEL KEYS (P1–P3 & WIN)',
          subtitle: 'Bezel P1, P2, P3 & Windows Key',
          tone: 'cyan',
          calls: [
            { label: 'digitalRead(P1)', code: 'digitalRead(P1)', desc: 'Bezel P1' },
            { label: 'digitalRead(P2)', code: 'digitalRead(P2)', desc: 'Bezel P2' },
            { label: 'digitalRead(P3)', code: 'digitalRead(P3)', desc: 'Bezel P3' },
            { label: 'digitalRead(WIN_KEY)', code: 'digitalRead(WIN_KEY)', desc: 'Windows Key' },
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Read active global appliance hardware profile ID ("DELL_LATITUDE_7212")' }
          ]
        },
        {
          id: 'screen_stealth',
          title: 'SCREEN & STEALTH DISPLAY',
          subtitle: 'Wake, Stealth Blank & Backlight %',
          tone: 'amber',
          calls: [
            { label: 'screen.on();', code: 'screen.on();', desc: 'Wake Screen' },
            { label: 'screen.off();', code: 'screen.off();', desc: 'Stealth Blank' },
            { label: 'screen.brightness(80.0);', code: 'screen.brightness(80.0);', desc: 'Backlight %' }
          ]
        },
        {
          id: 'battery_thermal',
          title: 'BATTERY & THERMAL SENSORS',
          subtitle: 'Bat 1 %, Bat 2 %, Bus V, Thermal °C',
          tone: 'green',
          calls: [
            { label: 'analogRead(BAT1)', code: 'analogRead(BAT1)', desc: 'Bat 1 %' },
            { label: 'analogRead(BAT2)', code: 'analogRead(BAT2)', desc: 'Bat 2 %' },
            { label: 'analogRead(BUS_VOLTS)', code: 'analogRead(BUS_VOLTS)', desc: 'Bus V' },
            { label: 'analogRead(CPU_TEMP)', code: 'analogRead(CPU_TEMP)', desc: 'Thermal °C' }
          ]
        },
        {
          id: 'serial_usb',
          title: 'Micro-Serial & USB',
          subtitle: 'Micro-RS232 /dev/ttyS0, usb0',
          tone: 'green',
          calls: [
            { label: 'serial0.send("");', code: 'serial0.send("");', desc: 'Transmit string over Micro-Serial RS-232 (/dev/ttyS0)' },
            { label: 'serial0.readLine()', code: 'serial0.readLine()', desc: 'Non-blocking line read from Micro-Serial RS-232 (/dev/ttyS0)' },
            { label: 'usb0.begin(115200);', code: 'usb0.begin(115200);', desc: 'Open Arduino USB Serial (/dev/ttyACM0 or /dev/ttyUSB0 auto-detect)' },
            { label: 'usb0.send("");', code: 'usb0.send("");', desc: 'Transmit string over Rugged USB Peripheral (usb0)' },
            { label: 'usb0.read()', code: 'usb0.read()', desc: 'Non-blocking line read from Rugged USB Peripheral (usb0)' },
            { label: 'jsonGetFloat(rx, "temperature", g.temperature)', code: 'jsonGetFloat(rx, "temperature", g.temperature)', desc: '1-Line Safe JSON Float Extractor (Arduino Serial JSON)' },
            { label: 'jsonGetStr(rx, "status", "")', code: 'jsonGetStr(rx, "status", "")', desc: '1-Line Safe JSON String Extractor (Arduino Serial JSON)' }
          ]
        },
        {
          id: 'eth_wan',
          title: 'Wi-Fi / Ethernet & WAN',
          subtitle: 'eth0 / wlan0, wan0 / wwan0',
          tone: 'purple',
          calls: [
            { label: 'eth0.send("127.0.0.1", "");', code: 'eth0.send("127.0.0.1", "");', desc: 'Send packet over Wi-Fi / Dock Ethernet (eth0)' },
            { label: 'eth0.read()', code: 'eth0.read()', desc: 'Read latest UDP/TCP payload on eth0' },
            { label: 'wan0.send("127.0.0.1", "");', code: 'wan0.send("127.0.0.1", "");', desc: 'Send packet over LTE Mobile WAN (wan0)' },
            { label: 'wan0.read()', code: 'wan0.read()', desc: 'Read latest UDP/TCP payload on LTE Mobile WAN (wan0)' }
          ]
        },
        {
          id: 'can_bus',
          title: 'CAN Bus',
          subtitle: 'can0 SocketCAN / USB-CAN',
          tone: 'amber',
          calls: [
            { label: 'can0.send(0x100, [0x01, 0x00]);', code: 'can0.send(0x100, [0x01, 0x00]);', desc: 'Transmit CAN 2.0A/B frame on can0' },
            { label: 'can0.read()', code: 'can0.read()', desc: 'Read next available CanFrame from can0' },
            { label: 'can0.read(0x100)', code: 'can0.read(0x100)', desc: 'Read latest CanFrame matching CAN ID 0x100' }
          ]
        }
      ]
    },
    Panasonic_Toughpad_FZG1: {
      id: 'Panasonic_Toughpad_FZG1',
      profileKey: 'PANASONIC_FZ_G1',
      shortTitle: 'Panasonic_Toughpad_FZG1',
      fullTitle: 'Panasonic Toughpad FZ-G1 MK5 (Bezel A1 & A2 Pads • Vol/Rot/Home • Battery/AC • Sunlight Backlight • USB Arduino)',
      badgeTone: 'amber',
      groups: [
        {
          id: 'fzg1_bezel_pads',
          title: 'TOUGHPAD BEZEL PADS (A1 / A2 & KEYS)',
          subtitle: 'DI_0=A1, DI_1=A2, Vol, Rotate, Home, AC',
          tone: 'cyan',
          calls: [
            { label: 'digitalRead(0)', code: 'digitalRead(0)', desc: 'Read Front Bezel A1 Pad (DI_0)' },
            { label: 'digitalRead(1)', code: 'digitalRead(1)', desc: 'Read Front Bezel A2 Pad (DI_1)' },
            { label: 'digitalRead(A1)', code: 'digitalRead(A1)', desc: 'Read Front Bezel A1 Pad via symbolic constant' },
            { label: 'digitalRead(A2)', code: 'digitalRead(A2)', desc: 'Read Front Bezel A2 Pad via symbolic constant' },
            { label: 'digitalRead(VOL_UP)', code: 'digitalRead(VOL_UP)', desc: 'Read Front Volume Up Button (DI_2)' },
            { label: 'digitalRead(VOL_DOWN)', code: 'digitalRead(VOL_DOWN)', desc: 'Read Front Volume Down Button (DI_3)' },
            { label: 'digitalRead(ROTATE_LOCK)', code: 'digitalRead(ROTATE_LOCK)', desc: 'Read Front Rotation Lock Button (DI_4)' },
            { label: 'digitalRead(HOME_BTN)', code: 'digitalRead(HOME_BTN)', desc: 'Read Front Super/Windows Key (DI_5)' },
            { label: 'digitalRead(AC_ONLINE)', code: 'digitalRead(AC_ONLINE)', desc: 'Read Barrel Charger Connected State (DI_6)' },
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Read active global appliance hardware profile ID ("PANASONIC_FZ_G1")' }
          ]
        },
        {
          id: 'fzg1_telemetry_backlight',
          title: 'BATTERY, THERMAL & SUNLIGHT BACKLIGHT',
          subtitle: 'AI_0=Battery %, AI_1=CPU °C, AO_0=Backlight %',
          tone: 'amber',
          calls: [
            { label: 'analogRead(0)', code: 'analogRead(0)', desc: 'Read Toughpad Battery Capacity % (AI_0)' },
            { label: 'analogRead(1)', code: 'analogRead(1)', desc: 'Read Toughpad CPU Thermal Sensor °C (AI_1)' },
            { label: 'analogWrite(0, 80.0);', code: 'analogWrite(0, 80.0);', desc: 'Set Sunlight Display Backlight Level 0-100% (AO_0)' },
            { label: 'screen.on();', code: 'screen.on();', desc: 'Wake Toughpad Display' },
            { label: 'screen.off();', code: 'screen.off();', desc: 'Stealth Blank Display Cutoff' },
            { label: 'screen.brightness(80.0);', code: 'screen.brightness(80.0);', desc: 'Set Sunlight Display Backlight (0-100%)' }
          ]
        },
        {
          id: 'fzg1_usb_arduino',
          title: 'ARDUINO USB SERIAL (/dev/ttyACM1)',
          subtitle: 'Auto-Discovered Arduino Nano 33 BLE',
          tone: 'green',
          calls: [
            { label: 'usb0.readLine()', code: 'usb0.readLine()', desc: 'Non-blocking line read from USB Arduino (/dev/ttyACM1)' },
            { label: 'usb0.begin(115200);', code: 'usb0.begin(115200);', desc: 'Open USB Arduino Serial (/dev/ttyACM1 @ 115200)' },
            { label: 'usb0.send("");', code: 'usb0.send("");', desc: 'Transmit command string to USB Arduino (usb0)' },
            { label: 'serial0.readLine()', code: 'serial0.readLine()', desc: 'Non-blocking line read from serial0' },
            { label: 'jsonGetFloat(rx, "temperature", g.temperature)', code: 'jsonGetFloat(rx, "temperature", g.temperature)', desc: '1-Line Safe JSON Float Extractor (Arduino Serial JSON)' },
            { label: 'jsonGetStr(rx, "status", "")', code: 'jsonGetStr(rx, "status", "")', desc: '1-Line Safe JSON String Extractor (Arduino Serial JSON)' }
          ]
        },
        {
          id: 'fzg1_eth_can',
          title: 'Wi-Fi / Ethernet & CAN',
          subtitle: 'eth0, wan0, can0',
          tone: 'purple',
          calls: [
            { label: 'eth0.send("127.0.0.1", "");', code: 'eth0.send("127.0.0.1", "");', desc: 'Send packet over Wi-Fi / Ethernet (eth0)' },
            { label: 'eth0.read()', code: 'eth0.read()', desc: 'Read latest UDP/TCP payload on eth0' },
            { label: 'can0.send(0x100, [0x01, 0x00]);', code: 'can0.send(0x100, [0x01, 0x00]);', desc: 'Transmit CAN 2.0A/B frame on can0' },
            { label: 'can0.read()', code: 'can0.read()', desc: 'Read next available CanFrame from can0' }
          ]
        }
      ]
    },
    Beckhoff_CX2030: {
      id: 'Beckhoff_CX2030',
      profileKey: 'BECKHOFF_CX2030',
      shortTitle: 'Beckhoff_CX2030',
      fullTitle: 'Beckhoff CX2030 + CX2100-0004 (CCAT 0x15ec:0x5000 • E-Bus/K-Bus Side Rail • 2x16 LCD & 5-Way Nav)',
      badgeTone: 'amber',
      groups: [
        {
          id: 'cx2100_lcd_nav',
          title: 'CX2100-0004 2x16 LCD & NAV',
          subtitle: 'Front 2x16 Display, 5-Way Nav & Rail Status',
          tone: 'amber',
          calls: [
            { label: 'hal.lcd("LINE 1", "LINE 2");', code: 'hal.lcd("MECH STUDIO RT", "BATCH ACTIVE");', desc: 'Write two 16-char lines to the CX2100-0004 front illuminated LCD' },
            { label: 'hal.lcdReset();', code: 'hal.lcdReset();', desc: 'Return CX2100-0004 LCD to automatic telemetry mode' },
            { label: 'hal.navKey()', code: 'hal.navKey()', desc: 'Read CX2100-0004 5-way front nav joystick ("NONE", "UP", "DOWN", "LEFT", "RIGHT", "ENTER")' },
            { label: 'hal.railCount()', code: 'hal.railCount()', desc: 'Return number of active E-Bus/K-Bus side-rail terminals' },
            { label: 'hal.railState()', code: 'hal.railState()', desc: 'Return side-rail EtherCAT AL state ("OP", "SAFE-OP", "PRE-OP", "INIT", "SIM")' }
          ]
        },
        {
          id: 'ebus_slices',
          title: 'SIDE-RAIL E-BUS / K-BUS I/O',
          subtitle: 'EL1008 8×DI, EL2008 8×DO, EL3064 4×AI',
          tone: 'cyan',
          calls: [
            { label: 'digitalRead(0)', code: 'digitalRead(0)', desc: 'Read EL1008 Digital Input Ch 1..8 (DI_0..DI_7)' },
            { label: 'digitalWrite(0, HIGH);', code: 'digitalWrite(0, HIGH);', desc: 'Energize EL2008 24V DC 0.5A Output Ch 1..8 (DO_0..DO_7)' },
            { label: 'digitalWrite(0, LOW);', code: 'digitalWrite(0, LOW);', desc: 'De-energize EL2008 24V DC Output Ch 1..8 (DO_0..DO_7)' },
            { label: 'analogRead(0)', code: 'analogRead(0)', desc: 'Read EL3064 12-Bit 0–10V Analog Input Ch 1..4 (AI_0..AI_3)' },
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Read active global appliance hardware profile ID ("BECKHOFF_CX2030")' }
          ]
        },
        {
          id: 'eth_wan',
          title: 'Dual GbE & Fieldbus RPC',
          subtitle: 'X001 (eth0), X002 (eth1), Discord',
          tone: 'purple',
          calls: [
            { label: 'eth0.send("127.0.0.1", "");', code: 'eth0.send("127.0.0.1", "");', desc: 'Send packet over CX2030 X001 Primary GbE (eth0)' },
            { label: 'eth0.read()', code: 'eth0.read()', desc: 'Read latest UDP/TCP payload on X001 (eth0)' },
            { label: 'eth1.send("127.0.0.1", "");', code: 'eth1.send("127.0.0.1", "");', desc: 'Send packet over CX2030 X002 Secondary GbE (eth1)' },
            { label: 'net.discord(g.discord_webhook, "Alert message")', code: 'net.discord(g.discord_webhook, "Alert message");', desc: 'Send asynchronous Discord webhook alert (2s cooldown)' }
          ]
        }
      ]
    },
    Rpi_Gpio: {
      id: 'Rpi_Gpio',
      profileKey: 'RPI_GPIO',
      shortTitle: 'Rpi_Gpio',
      fullTitle: 'Raspberry Pi 3/4/5 (40-Pin BCM GPIO <linux/gpio.h> ioctl • 14× DI / 10× DO • 1-Wire DS18B20 • I2C-1 • PWM)',
      badgeTone: 'green',
      groups: [
        {
          id: 'rpi_bcm_gpio',
          title: 'RPI 3/4/5 40-PIN HEADER & 1-WIRE',
          subtitle: 'Direct BCM 2..27 Read/Write/Mode, Hardware PWM & DS18B20 1-Wire',
          tone: 'green',
          calls: [
            { label: 'hal.rpiRead(17)', code: 'hal.rpiRead(17)', desc: 'Read boolean state of Raspberry Pi BCM GPIO pin (BCM 2..27)' },
            { label: 'hal.rpiWrite(25, true);', code: 'hal.rpiWrite(25, true);', desc: 'Drive Raspberry Pi BCM GPIO pin HIGH/LOW (auto-switches pin to OUT)' },
            { label: 'hal.rpiMode(17, "IN_PULLUP");', code: 'hal.rpiMode(17, "IN_PULLUP");', desc: 'Configure BCM pin mode ("IN_PULLUP", "IN_PULLDOWN", "IN_FLOAT", "OUT")' },
            { label: 'hal.rpiPwm(0, 50.0);', code: 'hal.rpiPwm(0, 50.0);', desc: 'Set Raspberry Pi Hardware PWM0/PWM1 duty cycle (0.0 to 100.0%)' },
            { label: 'hal.rpiTempF(0)', code: 'hal.rpiTempF(0)', desc: 'Read DS18B20 1-Wire temperature sensor #0..#3 in °F (AI_1..AI_4)' },
            { label: 'digitalRead(0)', code: 'digitalRead(0)', desc: 'Read RPi Mapped Digital Input Bank DI_0..DI_13' },
            { label: 'digitalWrite(0, HIGH);', code: 'digitalWrite(0, HIGH);', desc: 'Drive RPi Mapped Digital Output Bank DO_0..DO_9' },
            { label: 'analogRead(0)', code: 'analogRead(0)', desc: 'Read Pi SoC Core Temperature in °C (AI_0)' },
            { label: 'analogRead(5)', code: 'analogRead(5)', desc: 'Read I2C-1 ADS1115 / AD5593R Analog Input in Volts (AI_5..AI_8)' },
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Read active global appliance hardware profile ID ("RPI_GPIO")' }
          ]
        },
        {
          id: 'serial_usb',
          title: 'UART & USB Serial',
          subtitle: '/dev/ttyAMA0, /dev/ttyACM0, /dev/ttyUSB0',
          tone: 'cyan',
          calls: [
            { label: 'usb0.begin(115200);', code: 'usb0.begin(115200);', desc: 'Open USB Serial (/dev/ttyACM0 or /dev/ttyUSB0)' },
            { label: 'usb0.send("");', code: 'usb0.send("");', desc: 'Transmit string over USB Serial (usb0)' },
            { label: 'usb0.read()', code: 'usb0.read()', desc: 'Non-blocking line read from USB Serial (usb0)' },
            { label: 'serial0.send("");', code: 'serial0.send("");', desc: 'Transmit string over RPi Hardware UART (/dev/ttyAMA0)' },
            { label: 'serial0.readLine()', code: 'serial0.readLine()', desc: 'Non-blocking line read from RPi UART (/dev/ttyAMA0)' }
          ]
        },
        {
          id: 'eth_wan',
          title: 'Ethernet, Wi-Fi & Alerts',
          subtitle: 'eth0, wlan0, net.discord',
          tone: 'purple',
          calls: [
            { label: 'eth0.send("127.0.0.1", "");', code: 'eth0.send("127.0.0.1", "");', desc: 'Send UDP/TCP packet over eth0 / wlan0' },
            { label: 'eth0.read()', code: 'eth0.read()', desc: 'Read latest UDP/TCP payload on eth0' },
            { label: 'net.discord(g.discord_webhook, "Alert message")', code: 'net.discord(g.discord_webhook, "Alert message");', desc: 'Send asynchronous Discord webhook alert (2s cooldown)' }
          ]
        }
      ]
    },
    Generic_Linux_X86: {
      id: 'Generic_Linux_X86',
      profileKey: 'GENERIC_LINUX_X86',
      shortTitle: 'Generic_Linux_X86',
      fullTitle: 'Generic Linux x86_64 Workstation / Server (/dev/shm Virtual Backplane • 4× DI / 4× DO / AI / AO)',
      badgeTone: 'cyan',
      groups: [
        {
          id: 'io_pins',
          title: 'UNIVERSAL BACKPLANE I/O',
          subtitle: '4× DI / 4× DO / 1× AI / 1× AO',
          tone: 'cyan',
          calls: [
            { label: 'digitalRead(0)', code: 'digitalRead(0)', desc: 'Read Backplane Digital Input DI_0..DI_3' },
            { label: 'digitalWrite(0, HIGH);', code: 'digitalWrite(0, HIGH);', desc: 'Drive Backplane Digital Output DO_0..DO_3 HIGH' },
            { label: 'digitalWrite(0, LOW);', code: 'digitalWrite(0, LOW);', desc: 'Drive Backplane Digital Output DO_0..DO_3 LOW' },
            { label: 'analogRead(0)', code: 'analogRead(0)', desc: 'Read Backplane Analog Input AI_0 (0.0–5.0V)' },
            { label: 'analogWrite(0, 2.50);', code: 'analogWrite(0, 2.50);', desc: 'Write Backplane Analog Output AO_0 (0.0–5.0V)' },
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Read active global appliance hardware profile ID' }
          ]
        },
        {
          id: 'serial_usb',
          title: 'Serial & USB',
          subtitle: 'serial0, usb0, JSON helpers',
          tone: 'green',
          calls: [
            { label: 'usb0.begin(115200);', code: 'usb0.begin(115200);', desc: 'Open USB Serial (/dev/ttyACM0 or /dev/ttyUSB0)' },
            { label: 'usb0.send("");', code: 'usb0.send("");', desc: 'Transmit string over USB Serial (usb0)' },
            { label: 'usb0.read()', code: 'usb0.read()', desc: 'Non-blocking line read from USB Serial (usb0)' },
            { label: 'serial0.send("");', code: 'serial0.send("");', desc: 'Transmit string over RS-232/485 UART (serial0)' },
            { label: 'serial0.readLine()', code: 'serial0.readLine()', desc: 'Non-blocking line read from RS-232/485 UART (serial0)' },
            { label: 'jsonGetFloat(rx, "temperature", g.temperature)', code: 'jsonGetFloat(rx, "temperature", g.temperature)', desc: '1-Line Safe JSON Float Extractor' }
          ]
        },
        {
          id: 'eth_wan',
          title: 'Ethernet, Peer RPC & Alerts',
          subtitle: 'eth0, peer.*, net.discord',
          tone: 'purple',
          calls: [
            { label: 'eth0.send("127.0.0.1", "");', code: 'eth0.send("127.0.0.1", "");', desc: 'Send UDP/TCP packet over eth0' },
            { label: 'eth0.read()', code: 'eth0.read()', desc: 'Read latest UDP/TCP payload on eth0' },
            { label: 'net.discord(g.discord_webhook, "Alert message")', code: 'net.discord(g.discord_webhook, "Alert message");', desc: 'Send asynchronous Discord webhook alert (2s cooldown)' }
          ]
        },
        {
          id: 'can_bus',
          title: 'CAN Bus',
          subtitle: 'can0 SocketCAN',
          tone: 'amber',
          calls: [
            { label: 'can0.send(0x100, [0x01, 0x00]);', code: 'can0.send(0x100, [0x01, 0x00]);', desc: 'Transmit CAN 2.0A/B frame on can0' },
            { label: 'can0.read()', code: 'can0.read()', desc: 'Read next available CanFrame from can0' }
          ]
        }
      ]
    }
  },

  normalizeHalProfileKey(raw) {
    const s = String(raw || '').trim().toUpperCase();
    if (!s || s === 'NONE' || s === 'UNCONFIGURED' || s === 'OFF' || s === 'NULL') return 'NONE';
    if (s === 'KARBON_300' || s === 'KARBON_DIO' || s === 'ONLOGIC_KARBON_300') return 'ONLOGIC_KARBON_300';
    if (s === 'BECKHOFF' || s === 'CX2030' || s === 'BECKHOFF_CX2030') return 'BECKHOFF_CX2030';
    if (s === 'LATITUDE_7212' || s === 'DELL_7212' || s === 'DELL_LATITUDE_7212') return 'DELL_LATITUDE_7212';
    if (s === 'PANASONIC_FZ_G1' || s === 'PANASONIC_TOUGHPAD_FZG1' || s === 'TOUGHPAD_FZG1' || s === 'FZ_G1' || s === 'FZG1') return 'PANASONIC_FZ_G1';
    if (s === 'DELL_3001' || s === 'DELL_EDGE_GATEWAY_3001' || s === 'DELL_GATEWAY_3001') return 'DELL_GATEWAY_3001';
    if (s === 'RPI_BCM' || s === 'RPI_GPIO' || s === 'RASPBERRY_PI' || s === 'RASPBERRY_PI_GPIO') return 'RPI_GPIO';
    if (s === 'OPTIPLEX_NODE' || s === 'GENERIC_LINUX' || s === 'GENERIC_LINUX_X86') return 'GENERIC_LINUX_X86';
    return s;
  },

  isHalInitialized() {
    const hio = (this.state && this.state.hal_io) || null;
    if (!hio) return false;
    const prof = this.normalizeHalProfileKey(hio.active_profile || hio.mode || 'NONE');
    if (prof === 'NONE') return false;
    if (typeof hio.hal_initialized === 'boolean') return hio.hal_initialized;
    return true;
  },

  activeHalProfileId() {
    if (!this.isHalInitialized()) return 'NONE';
    const fromState = (this.state && this.state.hal_io && (this.state.hal_io.active_profile || this.state.hal_io.mode)) || 'NONE';
    return this.normalizeHalProfileKey(fromState);
  },

  activeHalNavbarBadgeText() {
    const ecatUp = Boolean(this.state && this.state.ecat_bus_up);
    if (ecatUp) {
      if (!this.isHalInitialized() || this.activeHalProfileId() === 'VIRTUAL_HAL') {
        return 'IO: ECAT';
      }
      return `${this.activeHalProfileId()} + ECAT`;
    }
    if (!this.isHalInitialized()) return 'UNCONFIGURED';
    return this.activeHalProfileId();
  },

  halProfilesList() {
    const list = (this.state && this.state.hal_io && Array.isArray(this.state.hal_io.profiles))
      ? this.state.hal_io.profiles
      : [];
    if (list.length > 0) return list;
    return [
      { id: 'ONLOGIC_KARBON_300', title: 'OnLogic Karbon 300 Rugged Edge IPC', d_filename: 'OnLogic_Karbon_300.d', is_core: true, di_count: 8, do_count: 4, ai_count: 1, ao_count: 0, sdk_snippets: [] },
      { id: 'BECKHOFF_CX2030', title: 'Beckhoff CX2030 + CX2100-0004 Side-Rail IPC', d_filename: 'Beckhoff_CX2030.d', is_core: true, di_count: 8, do_count: 8, ai_count: 4, ao_count: 0, sdk_snippets: [] },
      { id: 'RPI_GPIO', title: 'Raspberry Pi 3/4/5 (40-Pin BCM GPIO)', d_filename: 'Raspberry_Pi_GPIO.d', is_core: true, di_count: 14, do_count: 10, ai_count: 9, ao_count: 2, sdk_snippets: [] },
      { id: 'DELL_LATITUDE_7212', title: 'Dell Latitude 7212 Rugged Extreme Tablet', d_filename: 'Dell_Latitude_7212.d', is_core: true, di_count: 6, do_count: 4, ai_count: 4, ao_count: 1, sdk_snippets: [] },
      { id: 'PANASONIC_FZ_G1', title: 'Panasonic Toughpad FZ-G1 MK5', d_filename: 'Panasonic_Toughpad_FZG1.d', is_core: true, di_count: 7, do_count: 4, ai_count: 2, ao_count: 1, sdk_snippets: [] },
      { id: 'GENERIC_LINUX_X86', title: 'Generic Linux x86_64 Workstation / Server', d_filename: 'Generic_Linux_x86.d', is_core: true, di_count: 4, do_count: 4, ai_count: 1, ao_count: 1, sdk_snippets: [] },
      { id: 'DELL_GATEWAY_3001', title: 'Dell Edge Gateway 3001 (AD5593R I2C)', d_filename: 'Dell_Edge_Gateway_3001.d', is_core: true, di_count: 2, do_count: 2, ai_count: 2, ao_count: 2, sdk_snippets: [] }
    ];
  },

  activeHalProfileEntry() {
    const curId = this.activeHalProfileId();
    if (curId === 'NONE') {
      return {
        id: 'NONE',
        title: 'No Hardware Profile Initialized (Unconfigured)',
        subtitle: 'Zero background hardware probing • Open Settings ⚙ Board Manager & click ⚡ Initialize Hardware to bind a board',
        d_filename: 'NONE',
        is_core: true,
        di_count: 0,
        do_count: 0,
        ai_count: 0,
        ao_count: 0,
        sdk_snippets: []
      };
    }
    const list = this.halProfilesList();
    return list.find(p => p.id === curId) || list[0] || { id: curId, title: curId, is_core: true, di_count: 4, do_count: 4, ai_count: 1, ao_count: 1, sdk_snippets: [] };
  },

  selectedSettingsHalProfileEntry() {
    const selId = this.normalizeHalProfileKey(this.halSettingsSelectedProfile);
    if (selId === 'NONE') {
      return {
        id: 'NONE',
        title: '-- No Hardware Profile Selected (Unconfigured) --',
        subtitle: 'Select a target board cartridge from the dropdown and click ⚡ Initialize Hardware to probe and bind I/O.',
        d_filename: 'NONE',
        is_core: true,
        di_count: 0,
        do_count: 0,
        ai_count: 0,
        ao_count: 0,
        sdk_snippets: []
      };
    }
    const list = this.halProfilesList();
    return list.find(p => p.id === selId) || this.activeHalProfileEntry();
  },

  halDiagConsoleOutput() {
    if (this.halDiagLogText && this.halDiagLogText.trim().length > 0) {
      return this.halDiagLogText;
    }
    const fromState = (this.state && this.state.hal_io && Array.isArray(this.state.hal_io.diag_log))
      ? this.state.hal_io.diag_log
      : [];
    if (fromState.length > 0) return fromState.join('\n');
    if (!this.isHalInitialized()) {
      return '[STATUS] HAL is currently UNCONFIGURED (NONE).\n[INFO] Zero background hardware probing active (no serial/I2C/EtherCAT sockets opened).\n[ACTION] Select a board cartridge above and click "⚡ Initialize Hardware" to compile its .d cartridge and bind physical/simulated I/O.';
    }
    return `[STATUS] Active Hardware Board: ${this.activeHalProfileId()} (Initialized & Running 20ms Cyclic Scan).`;
  },

  toggleSettingsMenu() {
    const now = Date.now();
    if (now - (this._lastMenuToggleMs || 0) < 80) return;
    this._lastMenuToggleMs = now;
    this.sysMenuOpen = !this.sysMenuOpen;
  },

  openSystemSettingsModal() {
    return this.openApplianceSettingsModal();
  },

  openHalBoardManager() {
    return this.openApplianceSettingsModal();
  },

  physicalNicsList() {
    if (this.state && Array.isArray(this.state.nic_roles) && this.state.nic_roles.length) {
      return this.state.nic_roles;
    }
    const hw = (this.state && this.state.system_hw) ? this.state.system_hw : {};
    return Array.isArray(hw.physical_nics) ? hw.physical_nics : [];
  },

  wireguardInfo() {
    const hw = (this.state && this.state.system_hw) ? this.state.system_hw : {};
    if (hw.wireguard && typeof hw.wireguard === 'object') return hw.wireguard;
    return {
      wg_public_key: '',
      wg_ip: '',
      wg_listen_port: '51820',
      wg_enabled: true,
      mech0_up: false
    };
  },

  async saveNicRoleAssignment(ifaceName, roleVal, cidrVal = '') {
    if (!ifaceName || !roleVal) return;
    if (!this.nicRoleDrafts) this.nicRoleDrafts = {};
    this.nicRoleDrafts[ifaceName] = roleVal;
    const payload = {
      ifname: ifaceName,
      role: roleVal
    };
    if (cidrVal) payload.ipv4_cidr = cidrVal;
    try {
      const res = await this.apiPost('/api/hal/nic_roles', payload);
      if (res && res.ok) {
        const updatedNics = res.nic_roles || res.physical_nics || [];
        if (this.state) {
          this.state.nic_roles = updatedNics;
          if (this.state.system_hw) this.state.system_hw.physical_nics = updatedNics;
        }
        await this.fetchFullState(false);
        if (typeof this.showToast === 'function') {
          this.showToast(`✓ Applied Ethernet port role: ${ifaceName} → ${roleVal}`, 'cyan');
        }
      } else {
        const updatedNics = (res && (res.nic_roles || res.physical_nics)) || null;
        if (updatedNics && this.state) {
          this.state.nic_roles = updatedNics;
          if (this.state.system_hw) this.state.system_hw.physical_nics = updatedNics;
        }
        await this.fetchFullState(false);
        this.physicalNicsList().forEach(n => {
          const k = n && (n.ifname || n.iface);
          if (k && this.nicRoleDrafts) this.nicRoleDrafts[k] = n.role || 'UNASSIGNED';
        });
        if (typeof this.showToast === 'function') {
          this.showToast((res && res.error) || `Failed to apply Ethernet port role on ${ifaceName}`, 'error');
        }
      }
    } catch (err) {
      if (typeof this.showToast === 'function') {
        this.showToast((err && err.message) || `Network error applying role on ${ifaceName}`, 'error');
      }
    }
  },

  async saveWireGuardMode(wgEnabledBool, wgIpOverride = null) {
    const curWg = this.wireguardInfo();
    const targetIp = wgIpOverride !== null ? String(wgIpOverride).trim() : String(this.wgIpInput || curWg.wg_ip || '').trim();
    const res = await this.apiPost('/api/network/wg_mode', {
      wg_enabled: Boolean(wgEnabledBool),
      wg_ip: targetIp
    });
    if (res && res.ok) {
      if (this.state && this.state.system_hw && this.state.system_hw.wireguard) {
        this.state.system_hw.wireguard.wg_enabled = Boolean(res.wg_enabled);
        this.state.system_hw.wireguard.wg_ip = res.wg_ip || targetIp;
      }
      this.wgIpInput = (res && res.wg_ip) || targetIp;
      await this.fetchFullState(false);
      if (typeof this.showToast === 'function') {
        this.showToast(res.wg_enabled ? `🔒 WireGuard Mesh ENABLED (${res.wg_ip || 'mech0'})` : '⚠ Switched to BENCH_BYPASS (Unencrypted Direct LAN)', res.wg_enabled ? 'green' : 'amber');
      }
    } else if (res && res.error && typeof this.showToast === 'function') {
      this.showToast(res.error, 'coral');
    }
  },

  async openApplianceSettingsModal() {
    const now = Date.now();
    this.sysMenuOpen = false;
    this.halCustomBoardOpen = false;
    this._userChangedHalSelect = false;
    this.halSettingsSelectedProfile = this.activeHalProfileId();
    this.wgIpInput = this.wireguardInfo().wg_ip || '';
    this.nicRoleDrafts = {};
    this.physicalNicsList().forEach(n => {
      const k = n && (n.ifname || n.iface);
      if (k) this.nicRoleDrafts[k] = n.role || 'UNASSIGNED';
    });
    this.applianceSettingsModalOpen = true;
    window._mechActiveApp = this;
    if (now - (this._lastSettingsOpenMs || 0) < 80) return;
    this._lastSettingsOpenMs = now;
    try {
      const res = await fetch('/api/hal/profiles?refresh=1', { headers: this.authHeaders() });
      if (res.ok) {
        const data = await res.json();
        if (data && data.ok && this.state && this.state.hal_io) {
          this.state.hal_io.profiles = data.profiles || [];
          const act = this.normalizeHalProfileKey(data.active_profile || 'NONE');
          this.state.hal_io.active_profile = act;
          this.state.hal_io.mode = act;
          this.state.hal_io.hal_initialized = Boolean(data.hal_initialized && act !== 'NONE');
          if (!this._userChangedHalSelect) {
            this.halSettingsSelectedProfile = act;
          }
        }
      }
    } catch (e) {}
  },

  async initializeSelectedHalBoard(profIdOverride = null) {
    if (this.halInitializingBusy) return;
    window._mechActiveApp = this;
    const selEl = (typeof document !== 'undefined')
      ? (document.getElementById('sys-hal-board-select') || document.getElementById('sel-global-hal-profile'))
      : null;
    const domVal = (selEl && typeof selEl.value === 'string' && selEl.value.trim().length > 0) ? selEl.value.trim() : '';
    const selectedId = profIdOverride || domVal || this.halSettingsSelectedProfile;
    const target = this.normalizeHalProfileKey(selectedId);
    if (!target || target === 'NONE') {
      return this.deinitializeHalBoard();
    }
    this.halSettingsSelectedProfile = target;
    this.halInitializingBusy = true;
    this.halDiagLogText = `[INIT] Initializing board cartridge '${target}' via /api/hal/initialize...`;
    try {
      const res = await this.apiPost('/api/hal/initialize', { profile: target });
      if (res && res.ok) {
        const applied = this.normalizeHalProfileKey(res.hal_target_profile || res.active_profile || res.target || target);
        this.halIoTargetProfile = applied;
        this.selectedHwProfile = applied;
        this.halSettingsSelectedProfile = applied;
        if (selEl) selEl.value = applied;
        if (Array.isArray(res.diag_log) && res.diag_log.length > 0) {
          this.halDiagLogLines = res.diag_log;
          this.halDiagLogText = res.diag_log.join('\n');
        } else if (res.diag_text) {
          this.halDiagLogText = res.diag_text;
        }
        if (res.hal_io && this.state) {
          this.state.hal_io = res.hal_io;
        }
        if (this.state) {
          this.state.hal_target_profile = applied;
          this.state.hal_initialized = (applied !== 'NONE');
        }
        this.showToast(`⚡ Initialized Hardware Board: ${applied}`, 'green');
      } else if (res && res.error) {
        this.halDiagLogText = `[ERROR] ${res.error}`;
        this.showToast(res.error, 'coral');
      }
    } finally {
      this.halInitializingBusy = false;
    }
  },

  async deinitializeHalBoard() {
    if (this.halInitializingBusy) return;
    window._mechActiveApp = this;
    this.halInitializingBusy = true;
    try {
      const res = await this.apiPost('/api/hal/deinitialize', {});
      if (res && res.ok) {
        this.halIoTargetProfile = 'NONE';
        this.selectedHwProfile = 'NONE';
        this.halSettingsSelectedProfile = 'NONE';
        this._userChangedHalSelect = false;
        const selEl = (typeof document !== 'undefined')
          ? (document.getElementById('sys-hal-board-select') || document.getElementById('sel-global-hal-profile'))
          : null;
        if (selEl) selEl.value = 'NONE';
        if (Array.isArray(res.diag_log) && res.diag_log.length > 0) {
          this.halDiagLogLines = res.diag_log;
          this.halDiagLogText = res.diag_log.join('\n');
        } else if (res.diag_text) {
          this.halDiagLogText = res.diag_text;
        }
        if (res.hal_io && this.state) {
          this.state.hal_io = res.hal_io;
        }
        if (this.state) {
          this.state.hal_target_profile = 'NONE';
          this.state.hal_initialized = false;
        }
        this.showToast('De-Initialized Hardware Board -> NONE (UNCONFIGURED)', 'amber');
      } else if (res && res.error) {
        this.showToast(res.error, 'coral');
      }
    } finally {
      this.halInitializingBusy = false;
    }
  },

  async applyGlobalHalProfile(profIdOverride = null) {
    return this.initializeSelectedHalBoard(profIdOverride);
  },

  exportHalProfileCartridge(profIdOverride = null) {
    const target = this.normalizeHalProfileKey(profIdOverride || this.halSettingsSelectedProfile || this.activeHalProfileId());
    window.open(`/api/hal/profile/export?id=${encodeURIComponent(target)}`, '_blank');
  },

  loadSampleHalProfileTemplate() {
    const sampleId = (this.halImportId || 'CUSTOM_MODBUS_IO').trim().toUpperCase().replace(/[^A-Z0-9_]/g, '_') || 'CUSTOM_MODBUS_IO';
    this.halImportId = sampleId;
    this.halImportCode = `// @hal_profile: {"id":"${sampleId}","title":"Custom Pluggable Field I/O (${sampleId})","description":"Pluggable Dlang HAL Cartridge compiled via ldc2 -shared","di_count":8,"do_count":8,"ai_count":4,"ao_count":4,"sdk_snippets":[{"label":"digitalRead(0)","code":"digitalRead(0)","desc":"Read Custom Digital Input DI_0..DI_7"},{"label":"digitalWrite(0, HIGH);","code":"digitalWrite(0, HIGH);","desc":"Drive Custom Digital Output DO_0..DO_7"},{"label":"analogRead(0)","code":"analogRead(0)","desc":"Read Custom Analog Input AI_0..AI_3"},{"label":"hal.profile()","code":"hal.profile()","desc":"Inspect active host profile (${sampleId})"}]}
module ${sampleId.toLowerCase()};

extern(C) nothrow @nogc:

export int mech_board_init() {
    return 0;
}

export void mech_board_scan(
    ubyte* di_state,
    const(ubyte)* do_state,
    double* ai_val,
    const(double)* ao_val
) {
    // Cyclic I/O hook invoked every PLC scan tick
}

export void mech_board_safe_off() {
    // Called on SIGTERM / de-initialize to force board outputs safe-off
}
`;
  },

  handleHalProfileFileUpload(ev) {
    const file = ev && ev.target && ev.target.files ? ev.target.files[0] : null;
    if (!file) return;
    const reader = new FileReader();
    reader.onload = (e) => {
      const txt = String((e && e.target && e.target.result) || '');
      this.halImportCode = txt;
      const m = txt.match(/@hal_profile\s*:\s*(\{[^\n\r]*\})/);
      if (m && m[1]) {
        try {
          const j = JSON.parse(m[1]);
          if (j && j.id) this.halImportId = String(j.id).toUpperCase();
        } catch (err) {}
      }
      if (!this.halImportId && file.name) {
        this.halImportId = file.name.replace(/\.d$/i, '').toUpperCase().replace(/[^A-Z0-9_]/g, '_');
      }
    };
    reader.readAsText(file);
  },

  async submitHalProfileImport() {
    if (this.halImportBusy) return;
    if (!this.halImportCode.trim() && !this.halImportUrl.trim()) {
      return this.showToast('Provide Dlang cartridge source code (.d) or a raw URL to import.', 'coral');
    }
    this.halImportBusy = true;
    try {
      const res = await this.apiPost('/api/hal/profile/import', {
        id: this.halImportId.trim(),
        url: this.halImportUrl.trim(),
        code: this.halImportCode,
        activate: Boolean(this.halImportActivate)
      });
      if (res && res.ok) {
        if (res.hal_io && this.state) {
          this.state.hal_io = res.hal_io;
        }
        const impId = (res.profile && res.profile.id) || res.active_profile || this.halImportId;
        this.halSettingsSelectedProfile = impId;
        if (this.halImportActivate && res.active_profile) {
          this.halIoTargetProfile = res.active_profile;
          this.selectedHwProfile = res.active_profile;
        }
        this.showToast(`✓ Compiled & registered HAL profile '${impId}'`, 'green');
      } else if (res && res.error) {
        this.showToast(res.error, 'coral');
      }
    } finally {
      this.halImportBusy = false;
    }
  },

  deleteSelectedCustomHalProfile(profIdOverride = null) {
    const target = this.normalizeHalProfileKey(profIdOverride || this.halSettingsSelectedProfile);
    const entry = this.halProfilesList().find(p => p.id === target);
    if (!entry || entry.is_core) {
      return this.showToast('Core baked-in profiles cannot be deleted.', 'coral');
    }
    this.askConfirm(`Delete custom HAL profile '${target}'?`, async () => {
      const res = await this.apiPost('/api/hal/profile/delete', { id: target });
      if (res && res.ok) {
        if (res.hal_io && this.state) {
          this.state.hal_io = res.hal_io;
        }
        this.halSettingsSelectedProfile = res.active_profile || 'GENERIC_LINUX_X86';
        this.halIoTargetProfile = this.halSettingsSelectedProfile;
        this.selectedHwProfile = this.halSettingsSelectedProfile;
        this.showToast(`✓ Deleted custom HAL profile '${target}'`, 'cyan');
      } else if (res && res.error) {
        this.showToast(res.error, 'coral');
      }
    }, 'DELETE HAL PROFILE', 'Delete Profile');
  },

  resolveEquipmentBoardName(raw) {
    const s = String(raw || '').trim().toLowerCase();
    if (s.includes('beckhoff') || s.includes('cx2030') || s.includes('cx2100')) {
      return 'Beckhoff_CX2030';
    }
    if (s.includes('7212') || s.includes('latitude')) {
      return 'Dell_Latitude_7212';
    }
    if (s.includes('fzg1') || s.includes('fz-g1') || s.includes('fz_g1') || s.includes('panasonic') || s.includes('toughpad')) {
      return 'Panasonic_Toughpad_FZG1';
    }
    if (s.includes('dell') || s.includes('3001') || s.includes('ad5593')) {
      return 'Dell_Edge_Gateway_3001';
    }
    if (s.includes('karbon')) {
      return 'Karbon_300';
    }
    if (s.includes('rpi') || s.includes('raspberry') || s.includes('bcm')) {
      return 'Rpi_Gpio';
    }
    if (s.includes('generic') || s.includes('optiplex') || s.includes('x86')) {
      return 'Generic_Linux_X86';
    }
    return '';
  },

  activeEquipmentBoard(boardOverride = null) {
    if (boardOverride) {
      const ov = this.resolveEquipmentBoardName(boardOverride);
      if (ov) return ov;
    }
    if (this.activeTab === 'hal' && this.halSubView === 'driver') {
      const fromHal = this.resolveEquipmentBoardName((this.halForm && this.halForm.name) || this.selHal);
      if (fromHal) return fromHal;
    }
    const curProfId = this.activeHalProfileId();
    const fromState = this.resolveEquipmentBoardName(curProfId);
    if (fromState) return fromState;
    return curProfId || 'Generic_Linux_X86';
  },

  async setActiveEquipmentBoard(board, syncBackend = true) {
    const profileKey = this.normalizeHalProfileKey(board);
    this.halIoTargetProfile = profileKey;
    this.selectedHwProfile = profileKey;
    this.halSettingsSelectedProfile = profileKey;
    if (this.state && this.state.hal_io) {
      this.state.hal_io.mode = profileKey;
      this.state.hal_io.active_profile = profileKey;
    }
    if (syncBackend && typeof this.canEdit === 'function' && this.canEdit() && typeof this.apiPost === 'function') {
      try {
        const res = await this.apiPost('/api/hal/io/provision_target', { target: profileKey });
        if (res && res.ok && res.hal_io) {
          this.state.hal_io = res.hal_io;
        }
      } catch (e) {}
    }
    if (typeof this.broadcastStudioUpdate === 'function') {
      this.broadcastStudioUpdate('equipment_changed', { board: profileKey, profile: profileKey });
    }
  },

  equipmentHalProfile(boardOverride = null) {
    const key = this.activeEquipmentBoard(boardOverride);
    return this.equipmentCapabilityRegistry[key] || this.equipmentCapabilityRegistry.Generic_Linux_X86;
  },

  equipmentHalCallGroups(boardOverride = null) {
    const curId = boardOverride ? this.normalizeHalProfileKey(boardOverride) : this.activeHalProfileId();
    if (!curId || curId === 'NONE') {
      return [
        {
          id: 'unconfigured_hal',
          title: 'UNCONFIGURED HOST HAL (NONE)',
          subtitle: 'Open Settings ⚙ -> Hardware Board Manager and click ⚡ Initialize Hardware to unlock board I/O calls',
          tone: 'amber',
          calls: [
            { label: 'hal.profile()', code: 'hal.profile()', desc: 'Inspect active appliance hardware constant ("NONE" when unconfigured)' }
          ]
        }
      ];
    }
    const regKey = this.resolveEquipmentBoardName(curId);
    if (regKey && this.equipmentCapabilityRegistry[regKey]) {
      const baseGroups = this.equipmentCapabilityRegistry[regKey].groups || [];
      return baseGroups;
    }
    // Dynamic custom / downloaded .d HAL profile cartridge
    const customEntry = this.halProfilesList().find(p => p.id === curId);
    const customSnips = (customEntry && Array.isArray(customEntry.sdk_snippets)) ? customEntry.sdk_snippets : [];
    const fallbackGroups = (this.equipmentCapabilityRegistry.Generic_Linux_X86 && this.equipmentCapabilityRegistry.Generic_Linux_X86.groups)
      ? [...this.equipmentCapabilityRegistry.Generic_Linux_X86.groups]
      : [];
    if (customSnips.length > 0) {
      return [
        {
          id: 'custom_cartridge_sdk',
          title: `${curId} CARTRIDGE SDK`,
          subtitle: (customEntry && customEntry.title) || 'Custom .d HAL Cartridge',
          tone: 'amber',
          calls: customSnips.map(s => ({
            label: s.label || s.code || 'hal.profile()',
            code: s.code || s.label || 'hal.profile()',
            desc: s.desc || `${curId} custom SDK call`
          }))
        },
        ...fallbackGroups
      ];
    }
    return fallbackGroups;
  },

  equipmentHalFlatCalls(boardOverride = null) {
    const groups = this.equipmentHalCallGroups(boardOverride);
    const out = [];
    groups.forEach(g => {
      (g.calls || []).forEach(c => {
        out.push({ ...c, groupId: g.id, groupTitle: g.title, tone: g.tone });
      });
    });
    return out;
  },

  insertEquipmentHalCall(callObj, asNewLine = false) {
    if (!callObj) return;
    const code = typeof callObj === 'string' ? callObj : (callObj.code || '');
    if (!code) return;
    if (typeof this.insertSnippet === 'function') {
      this.insertSnippet(code, asNewLine);
    }
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(code);
      }
    } catch (e) {}
    if (typeof this.showToast === 'function') {
      this.showToast(`✓ Inserted: ${code}`, 'cyan');
    }
  },

  onHalLangChange() {
    const lang = (this.halForm.lang || 'DLANG').toUpperCase();
    if (halCM) {
      halCM.setOption('mode', 'text/x-c++src');
      const cur = (halCM.getValue() || '').trim();
      if (!cur || cur.startsWith("print(f'[HAL]")) {
        if (lang === 'DLANG') {
          halCM.setValue(`// Native Dlang Shared Library (.so) FFI Driver (ldc2 -O3 -release -shared)\nextern(C) double compute_pid(double setpoint, double pv, double kp) {\n    double err = setpoint - pv;\n    double outVal = err * kp;\n    if (outVal > 100.0) return 100.0;\n    if (outVal < 0.0) return 0.0;\n    return outVal;\n}\n`);
        } else {
          halCM.setValue(`// Native C++17 Shared Library (.so) FFI Driver (g++ -O3 -shared -fPIC)\nextern "C" double compute_pid(double setpoint, double pv, double kp) {\n    double err = setpoint - pv;\n    double outVal = err * kp;\n    if (outVal > 100.0) outVal = 100.0;\n    if (outVal < 0.0) outVal = 0.0;\n    return outVal;\n}\n`);
        }
      }
      setTimeout(() => halCM.refresh(), 20);
    }
  },

  selectHal(h, fromInit = false) {
    if (!h) return;
    this.selHal = h.name;
    if (!fromInit) {
      this.halSubView = 'driver';
    }
    let exported = h.exported_funcs || [];
    if ((!exported || !exported.length) && h.exported_funcs_json) {
      try { exported = JSON.parse(h.exported_funcs_json); } catch (e) { exported = []; }
    }
    let lang = (h.lang || 'DLANG').toUpperCase();
    if (lang === 'PYTHON') lang = 'DLANG';
    this.halForm = {
      name: h.name,
      original_name: h.name,
      lang: lang,
      signature: h.signature || '(double setpoint, double pv, double kp)',
      hw_target: h.hw_target || 'KARBON_DIO',
      description: h.description || '',
      so_path: h.so_path || '',
      so_size_bytes: h.so_size_bytes || 0,
      latency_us: h.latency_us || 0,
      exported_funcs: exported,
      compiler_output: h.compiler_output || '',
      last_status: h.last_status || 'READY',
      last_output: h.last_output || 'READY'
    };
    this.halTestFunc = (exported && exported[0] && exported[0].name) ? exported[0].name : '';
    if (halCM) {
      halCM.setOption('mode', 'text/x-c++src');
      halCM.setValue(h.code || '');
      halCM.clearHistory();
      setTimeout(() => halCM.refresh(), 20);
    }
  },

  newHal(defaultLang = 'DLANG') {
    this.selHal = '';
    this.halSubView = 'driver';
    const lang = (defaultLang || 'DLANG').toUpperCase() === 'CPP' ? 'CPP' : 'DLANG';
    const defaultDlang = `// Native Dlang Shared Library (.so) FFI Driver
// Compiled via: ldc2 -O3 -release -shared -link-defaultlib-shared --relocation-model=pic
extern(C) double compute_pid(double setpoint, double pv, double kp) {
    double error = setpoint - pv;
    double outVal = error * kp;
    if (outVal > 100.0) return 100.0;
    if (outVal < 0.0) return 0.0;
    return outVal;
}
`;
    const defaultCpp = `// Native C++17 Shared Library (.so) FFI Driver
// Compiled via: g++ -O3 -shared -fPIC -std=c++17
#include <cmath>

extern "C" double compute_pid(double setpoint, double pv, double kp) {
    double error = setpoint - pv;
    double out = error * kp;
    if (out > 100.0) out = 100.0;
    if (out < 0.0) out = 0.0;
    return std::round(out * 100.0) / 100.0;
}
`;
    this.halForm = {
      name: '',
      original_name: '',
      lang: lang,
      signature: '(double setpoint, double pv, double kp)',
      hw_target: 'KARBON_DIO',
      description: 'Compiled native .so shared library callable from Dlang/C++ Function Blocks',
      so_path: '',
      so_size_bytes: 0,
      latency_us: 0,
      exported_funcs: [],
      compiler_output: '',
      last_status: 'NEW',
      last_output: 'NEW'
    };
    if (halCM) {
      halCM.setOption('mode', 'text/x-c++src');
      halCM.setValue(lang === 'DLANG' ? defaultDlang : defaultCpp);
      setTimeout(() => halCM.refresh(), 20);
    }
  },

  async saveHal() {
    if (!this.halForm.name) return this.showToast("Enter a HAL driver name.", "warn");
    const res = await this.apiPost('/api/hal/save', {
      ...this.halForm,
      code: halCM ? halCM.getValue() : ''
    });
    if (res && res.driver) {
      this.selectHal(res.driver, true);
    }
    if (res && res.ok) {
      this.selHal = this.halForm.name.toLowerCase();
      this.halForm.original_name = this.selHal;
      const us = res.latency_us ? ` (${res.latency_us} µs)` : '';
      this.showToast(`Compiled & loaded hal.${this.selHal}${us}`, "emerald");
    } else if (res && res.error) {
      if (res.compiler_output) {
        this.halForm.compiler_output = res.compiler_output;
      }
      this.showToast("Compiler Warning / Error — inspect output console below", "error");
    }
  },

  async testHalDriver() {
    const targetName = (this.selHal || this.halForm.name || '').trim().toLowerCase();
    if (!targetName) return this.showToast("Save or select a HAL driver first.", "warn");
    const res = await this.apiPost('/api/hal/test', {
      name: targetName,
      func: this.halTestFunc || undefined,
      args: this.halTestArgs
    });
    if (res && res.ok) {
      if (res.driver) {
        this.halForm.last_output = res.output || `Returned: ${res.result}`;
        this.halForm.latency_us = res.latency_us || res.driver.latency_us || 0;
        if (res.compiler_output) this.halForm.compiler_output = res.compiler_output;
      }
      this.showToast(`HAL FFI Result: ${res.result} (${res.latency_us || 0} µs)`, "emerald");
    } else if (res && res.error) {
      this.showToast(res.error, "error");
    }
  },

  selectHwPort(rtype, ident, notes) {
    this.halSubView = 'ports';
    this.allocForm = { resource_type: rtype, identifier: ident, assigned_role: '', notes: notes || '' };
  },

  async saveAlloc() {
    if (!this.allocForm.identifier) return;
    const res = await this.apiPost('/api/allocation/save', this.allocForm);
    if (!res.ok && res.error) return this.showToast(res.error, "error");
    this.allocForm = { resource_type: 'ETHERNET_NIC', identifier: '', assigned_role: '', notes: '' };
  },

  insertSnippet(snippet, asNewLine = false) {
    if (!this.canEdit()) return;
    const isHalEditor = (this.activeTab === 'hal' && typeof halCM !== 'undefined' && halCM);
    const cm = isHalEditor ? halCM : (typeof blockCM !== 'undefined' ? blockCM : null);
    if (!cm) return;
    const doc = cm.getDoc();
    const pos = (!isHalEditor && typeof lastCursor !== 'undefined' && lastCursor) ? lastCursor : doc.getCursor();
    if (asNewLine) {
      const line = doc.getLine(pos.line) || "";
      const targetPos = { line: pos.line, ch: line.length };
      const textToInsert = (line.trim() ? "\n" : "") + snippet + (snippet.endsWith("\n") ? "" : "\n");
      doc.setSelection(targetPos, targetPos);
      doc.replaceSelection(textToInsert, 'end');
    } else {
      doc.setSelection(pos, pos);
      doc.replaceSelection(snippet, 'end');
    }
    if (!isHalEditor && typeof lastCursor !== 'undefined') {
      lastCursor = doc.getCursor();
    }
    cm.focus();
  },

  restoreRev(r) {
    if (blockCM && this.canEdit()) {
      blockCM.setValue(r.code);
      this.centerSubTab = 'code';
    }
  },

  async postNote() {
    if (!this.noteText.trim()) return;
    const bname = this.noteScope === 'PROJECT_GLOBAL' ? 'PROJECT_GLOBAL' : (this.selBlock || 'PROJECT_GLOBAL');
    const res = await this.apiPost('/api/note/save', { block_name: bname, note_text: this.noteText });
    if (!res.ok && res.error) return this.showToast(res.error, "error");
    this.noteText = '';
  },

  async execTerm(cmdOverride = null) {
    const raw = cmdOverride !== null ? cmdOverride : (this.termInput || '');
    const cmd = String(raw).trim();
    if (!cmd) return;
    if (cmdOverride === null) this.termInput = '';
    if (!Array.isArray(this.state.terminal_lines)) this.state.terminal_lines = [];
    const cwdLabel = this.state.term_cwd || '/opt/MechStudio';
    this.state.terminal_lines.push(`${cwdLabel}$ ${cmd}`);
    const scrollTerm = () => {
      setTimeout(() => {
        const outEl = document.getElementById('web-terminal-output');
        if (outEl) outEl.scrollTop = outEl.scrollHeight;
      }, 25);
    };
    scrollTerm();
    const res = await this.apiPost('/api/terminal/exec', { cmd, sudo_pass: this.sudoPass || '' });
    if (res && res.error) {
      this.showToast(res.error, "error");
    }
    if (res && res.cwd) {
      this.state.term_cwd = res.cwd;
    }
    if (res && res.output && Array.isArray(this.state.terminal_lines)) {
      const outLines = String(res.output).split('\n');
      const lastLine = this.state.terminal_lines[this.state.terminal_lines.length - 1] || '';
      if (!outLines.some(l => l && lastLine.includes(l))) {
        outLines.forEach(l => this.state.terminal_lines.push(l));
      }
    }
    scrollTerm();
  },

  beckhoffStatus() {
    const bk = (this.state && this.state.hal_io && this.state.hal_io.beckhoff)
      || (this.state && this.state.system_hw && this.state.system_hw.beckhoff);
    if (bk && typeof bk === 'object') return bk;
    return {
      ccat_detected: false,
      ccat_pci_bdf: '0000:01:00.0 (SIM)',
      ccat_vendor_device: '0x15ec:0x5000',
      ccat_bar0: '0xdf000000..0xdf01ffff',
      ccat_bar2: '0xdf020000..0xdf02ffff',
      ecat_iface: 'ccat0 (E-Bus)',
      ecat_mac: 'none',
      rail_mode: 'SIMULATED',
      rail_state: 'SIM',
      rail_count: 4,
      lcd_line1: 'MECH STUDIO RT  ',
      lcd_line2: 'CX2030 OP   004S',
      lcd_backlight: true,
      lcd_custom_override: false,
      nav_key: 'NONE',
      ecat_tx_frames: 0,
      ecat_rx_frames: 0,
      leds: { pwr: true, tc: true, hdd: false, fb1: true, fb2: false, us24: true, up24: true, la: true, kbus_run: true, kbus_err: false },
      slices: []
    };
  },

  beckhoffSlices() {
    const st = this.beckhoffStatus();
    return Array.isArray(st.slices) ? st.slices : [];
  },

  async scanBeckhoffSideRail() {
    const res = await this.apiPost('/api/hal/beckhoff/scan', {});
    if (res && res.ok) {
      if (res.hal_io && this.state) this.state.hal_io = res.hal_io;
      else if (res.beckhoff && this.state && this.state.hal_io) this.state.hal_io.beckhoff = res.beckhoff;
      this.showToast(`✓ Scanned Beckhoff CX2030 Side Rail (${(res.beckhoff && res.beckhoff.rail_count) || 4} slices)`, 'cyan');
    }
  },

  async sendBeckhoffLcd() {
    const l1 = String(this.beckhoffLcdLine1Input || '').slice(0, 16);
    const l2 = String(this.beckhoffLcdLine2Input || '').slice(0, 16);
    const res = await this.apiPost('/api/hal/beckhoff/lcd', { line1: l1, line2: l2, reset: false });
    if (res && res.ok && res.beckhoff && this.state && this.state.hal_io) {
      this.state.hal_io.beckhoff = res.beckhoff;
      this.showToast('✓ Updated CX2100-0004 2x16 LCD Display', 'green');
    }
  },

  async resetBeckhoffLcd() {
    const res = await this.apiPost('/api/hal/beckhoff/lcd', { reset: true });
    if (res && res.ok && res.beckhoff && this.state && this.state.hal_io) {
      this.state.hal_io.beckhoff = res.beckhoff;
      this.showToast('✓ Restored CX2100-0004 LCD to Auto Telemetry', 'cyan');
    }
  },

  async pressBeckhoffNav(keyDir) {
    const dir = String(keyDir || 'NONE').toUpperCase();
    const res = await this.apiPost('/api/hal/beckhoff/nav', { key: dir });
    if (res && res.ok && res.beckhoff && this.state && this.state.hal_io) {
      this.state.hal_io.beckhoff = res.beckhoff;
    }
  },

  rpiStatus() {
    const rpi = (this.state && this.state.hal_io && this.state.hal_io.rpi)
      || (this.state && this.state.system_hw && this.state.system_hw.rpi);
    if (rpi && typeof rpi === 'object' && Array.isArray(rpi.pins) && rpi.pins.length === 40) {
      return rpi;
    }
    return {
      initialized: false,
      rpi_mode: 'SIMULATED',
      board_model: 'Raspberry Pi 5 Model B Rev 1.0 (Simulated 40-Pin J8)',
      chip_dev: '/dev/gpiochip4 (sim)',
      chip_label: 'pinctrl-rp1 (Simulated)',
      chip_lines: 54,
      soc_temp_c: 42.5,
      soc_temp_f: 108.5,
      i2c1_bus_present: false,
      ads1115_online: false,
      ad5593r_online: false,
      pwm_chip_path: '/sys/class/pwm/pwmchip0',
      pwm_hw_online: false,
      pwm_channels: [
        { channel: 0, ao_point: 'AO_0', bcm_pin: 12, phys_pin: 32, duty_pct: 0.0 },
        { channel: 1, ao_point: 'AO_1', bcm_pin: 13, phys_pin: 33, duty_pct: 0.0 }
      ],
      w1_sensors: [
        { index: 0, ai_point: 'AI_1', sensor_id: '28-01204f8a9c01', online: true, temp_f: 68.5, temp_c: 20.3 },
        { index: 1, ai_point: 'AI_2', sensor_id: '28-01204f8a9c02', online: true, temp_f: 124.2, temp_c: 51.2 },
        { index: 2, ai_point: 'AI_3', sensor_id: '', online: false, temp_f: 0.0, temp_c: 0.0 },
        { index: 3, ai_point: 'AI_4', sensor_id: '', online: false, temp_f: 0.0, temp_c: 0.0 }
      ],
      i2c_adc: [
        { channel: 0, ai_point: 'AI_5', volts: 3.30 },
        { channel: 1, ai_point: 'AI_6', volts: 2.50 },
        { channel: 2, ai_point: 'AI_7', volts: 1.65 },
        { channel: 3, ai_point: 'AI_8', volts: 0.85 }
      ],
      pins: []
    };
  },

  rpiHeaderRows() {
    const st = this.rpiStatus();
    const pins = Array.isArray(st.pins) ? st.pins : [];
    const rows = [];
    for (let i = 0; i < 20; i++) {
      const oddPin = pins[i * 2] || { phys_pin: i * 2 + 1, bcm_pin: -1, name: `Pin ${i * 2 + 1}`, role: 'GND', mode: 'GND', state: 0, mapped_channel: '', configurable: false };
      const evenPin = pins[i * 2 + 1] || { phys_pin: i * 2 + 2, bcm_pin: -1, name: `Pin ${i * 2 + 2}`, role: 'GND', mode: 'GND', state: 0, mapped_channel: '', configurable: false };
      rows.push({ row: i + 1, odd: oddPin, even: evenPin });
    }
    return rows;
  },

  rpiPinRoleBadgeClass(role) {
    const r = String(role || '').toUpperCase();
    if (r === '3V3') return 'bg-orange-500/20 text-orange-300 border-orange-500/40';
    if (r === '5V') return 'bg-red-500/20 text-red-300 border-red-500/40';
    if (r === 'GND') return 'bg-slate-800 text-slate-400 border-slate-600';
    if (r === 'I2C1') return 'bg-blue-500/20 text-blue-300 border-blue-500/40';
    if (r === '1WIRE') return 'bg-cyan-500/20 text-cyan-300 border-cyan-500/40';
    if (r === 'GPIO_OUT') return 'bg-amber-500/20 text-amber-300 border-amber-500/40';
    if (r === 'GPIO_IN') return 'bg-emerald-500/20 text-emerald-300 border-emerald-500/40';
    return 'bg-purple-500/20 text-purple-300 border-purple-500/40';
  },

  async toggleRpiHeaderPin(pinObj) {
    if (!pinObj || !pinObj.configurable) return;
    const res = await this.apiPost('/api/hal/rpi/pin', {
      bcm_pin: pinObj.bcm_pin,
      phys_pin: pinObj.phys_pin,
      toggle: true
    });
    if (res && res.ok) {
      if (res.hal_io && this.state) this.state.hal_io = res.hal_io;
      else if (res.rpi && this.state && this.state.hal_io) this.state.hal_io.rpi = res.rpi;
      this.showToast(`✓ BCM ${pinObj.bcm_pin} (Pin ${pinObj.phys_pin}) -> ${res.state ? 'HIGH (1)' : 'LOW (0)'}`, 'green');
    }
  },

  async setRpiHeaderPinMode(pinObj, newMode) {
    if (!pinObj || !pinObj.configurable) return;
    const res = await this.apiPost('/api/hal/rpi/pin', {
      bcm_pin: pinObj.bcm_pin,
      phys_pin: pinObj.phys_pin,
      mode: newMode
    });
    if (res && res.ok) {
      if (res.hal_io && this.state) this.state.hal_io = res.hal_io;
      else if (res.rpi && this.state && this.state.hal_io) this.state.hal_io.rpi = res.rpi;
      this.showToast(`✓ BCM ${pinObj.bcm_pin} (Pin ${pinObj.phys_pin}) mode set to ${res.mode || newMode}`, 'cyan');
    }
  },

  async setRpiPwmDuty(ch, dutyVal) {
    const duty = Math.max(0.0, Math.min(100.0, parseFloat(dutyVal) || 0.0));
    const res = await this.apiPost('/api/hal/rpi/pin', {
      pwm_channel: ch,
      duty_pct: duty
    });
    if (res && res.ok) {
      if (res.hal_io && this.state) this.state.hal_io = res.hal_io;
      else if (res.rpi && this.state && this.state.hal_io) this.state.hal_io.rpi = res.rpi;
      this.showToast(`✓ RPi PWM${ch} (AO_${ch}) duty set to ${duty.toFixed(1)}%`, 'amber');
    }
  },

  initResizers() {
    const leftPane = document.getElementById('pane-left'), rightPane = document.getElementById('pane-right'), rightTop = document.getElementById('pane-right-top');
    const resL = document.getElementById('resizer-left'), resR = document.getElementById('resizer-right'), resH = document.getElementById('resizer-right-h');
    if (resL && leftPane) {
      resL.addEventListener('mousedown', (e) => {
        e.preventDefault();
        const move = (ev) => { leftPane.style.width = Math.min(520, Math.max(230, ev.clientX)) + 'px'; if (blockCM) blockCM.refresh(); };
        const up = () => { window.removeEventListener('mousemove', move); window.removeEventListener('mouseup', up); };
        window.addEventListener('mousemove', move); window.addEventListener('mouseup', up);
      });
    }
    if (resR && rightPane) {
      resR.addEventListener('mousedown', (e) => {
        e.preventDefault();
        const move = (ev) => { rightPane.style.width = Math.min(660, Math.max(280, window.innerWidth - ev.clientX)) + 'px'; if (blockCM) blockCM.refresh(); };
        const up = () => { window.removeEventListener('mousemove', move); window.removeEventListener('mouseup', up); };
        window.addEventListener('mousemove', move); window.addEventListener('mouseup', up);
      });
    }
    if (resH && rightPane && rightTop) {
      resH.addEventListener('mousedown', (e) => {
        e.preventDefault();
        const rect = rightPane.getBoundingClientRect();
        const move = (ev) => { rightTop.style.height = Math.min(rect.height - 140, Math.max(150, ev.clientY - rect.top)) + 'px'; };
        const up = () => { window.removeEventListener('mousemove', move); window.removeEventListener('mouseup', up); };
        window.addEventListener('mousemove', move); window.addEventListener('mouseup', up);
      });
    }
  }
};
