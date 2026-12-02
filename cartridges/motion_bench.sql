-- Sanitized Mech-Studio v1.2.1 Motion Bench Cartridge Blueprint (motion_bench.sql)
-- Compiled deterministically into /usr/share/mech/cartridges/motion-bench.sqlite
-- during scripts/build_deb.sh. Contains ZERO live tokens, passwords, or WireGuard keys.
-- Pre-populates MOTION.ECAT.* and MOTION.AXIS0.* tags plus a complete :12001 Operator
-- Jog, Position, Telemetry, and ECR60 IN3-IN6 / OUT1-OUT2 Control Panel.

PRAGMA journal_mode = DELETE;
PRAGMA synchronous = FULL;

CREATE TABLE IF NOT EXISTS sys_kv (
    key TEXT PRIMARY KEY,
    val TEXT,
    value TEXT,
    updated_at TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS sys_families (
    name TEXT PRIMARY KEY,
    description TEXT
);

CREATE TABLE IF NOT EXISTS sys_globals (
    name TEXT NOT NULL,
    var_type TEXT,
    value_str TEXT,
    persistent INTEGER DEFAULT 1,
    description TEXT,
    updated_at TEXT,
    initial_value TEXT DEFAULT '',
    stale_timeout_ms INTEGER DEFAULT 0,
    family TEXT NOT NULL DEFAULT 'GENERAL',
    access_scope TEXT DEFAULT 'private',
    writer_owner TEXT NOT NULL DEFAULT 'ANY',
    bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED',
    bob_min_tier INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (family, name)
);

CREATE TABLE IF NOT EXISTS plc_tasks (
    task_name TEXT PRIMARY KEY,
    interval_ms REAL,
    display_unit TEXT DEFAULT 'ms',
    schedule_at TEXT DEFAULT '06:00 AM',
    priority INTEGER DEFAULT 10,
    enabled INTEGER DEFAULT 1,
    description TEXT DEFAULT '',
    last_cycle_ms REAL DEFAULT 0.0,
    cycle_count INTEGER DEFAULT 0,
    last_run TEXT DEFAULT 'NEVER',
    max_consec_faults INTEGER DEFAULT 3,
    consec_faults INTEGER DEFAULT 0,
    on_fault_block TEXT DEFAULT 'NONE',
    overrun_count INTEGER DEFAULT 0,
    status TEXT DEFAULT 'READY',
    cpu_core INTEGER DEFAULT -1,
    owned_families TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS logic_blocks (
    name TEXT PRIMARY KEY,
    block_type TEXT DEFAULT 'DLANG',
    family TEXT DEFAULT 'GENERAL',
    category TEXT DEFAULT 'GENERAL',
    parent_block TEXT DEFAULT '',
    params_spec TEXT DEFAULT '',
    task_name TEXT DEFAULT 'NONE',
    task_order INTEGER DEFAULT 10,
    trigger_mode TEXT DEFAULT 'NONE',
    enabled INTEGER DEFAULT 1,
    description TEXT DEFAULT '',
    code TEXT DEFAULT '',
    current_rev INTEGER DEFAULT 1,
    last_author TEXT DEFAULT 'admin',
    last_run TEXT DEFAULT '',
    last_status TEXT DEFAULT 'READY',
    last_output TEXT DEFAULT '',
    last_duration_ms REAL DEFAULT 0.0,
    run_count INTEGER DEFAULT 0,
    params_json TEXT DEFAULT '[]',
    compiled_blob BLOB,
    abi_tag TEXT DEFAULT '',
    params TEXT DEFAULT '',
    compiled_sig TEXT DEFAULT '',
    block_id TEXT DEFAULT '',
    allow_remote_rpc INTEGER DEFAULT 0,
    faulted INTEGER DEFAULT 0,
    last_error TEXT DEFAULT '',
    bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED',
    bob_min_tier INTEGER NOT NULL DEFAULT 1,
    bob_require_confirm INTEGER NOT NULL DEFAULT 0,
    bob_spoken_alias TEXT NOT NULL DEFAULT '',
    execution_class TEXT NOT NULL DEFAULT 'MACHINE_ACTUATION'
);

CREATE TABLE IF NOT EXISTS sys_users (
    username TEXT PRIMARY KEY,
    password_hash TEXT,
    salt TEXT,
    role TEXT DEFAULT 'OPERATOR',
    theme TEXT DEFAULT 'dark',
    created_at TEXT,
    last_login TEXT,
    failed_attempts INTEGER DEFAULT 0,
    max_attempts INTEGER DEFAULT 5,
    locked INTEGER DEFAULT 0
);

CREATE TABLE IF NOT EXISTS sys_devices (
    name TEXT PRIMARY KEY,
    protocol TEXT,
    address TEXT,
    port INTEGER,
    api_key TEXT DEFAULT '',
    headers_json TEXT DEFAULT '{}',
    description TEXT DEFAULT '',
    last_status TEXT DEFAULT 'READY'
);

CREATE TABLE IF NOT EXISTS sys_hmi (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    config_json TEXT DEFAULT '',
    title TEXT DEFAULT 'MECH STUDIO // MOTION BENCH HMI',
    base_w INTEGER DEFAULT 1024,
    base_h INTEGER DEFAULT 600,
    tabs_json TEXT DEFAULT '[]',
    widgets_json TEXT DEFAULT '[]',
    layout_cleared INTEGER DEFAULT 0,
    updated_at TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS sys_webapps (
    app_id TEXT PRIMARY KEY,
    title TEXT DEFAULT 'MECH STUDIO // MOTION BENCH HMI',
    port INTEGER DEFAULT 12001,
    enabled INTEGER DEFAULT 1,
    serve_mode TEXT DEFAULT 'CANVAS_WEB_HMI',
    auth_mode TEXT DEFAULT 'OPEN',
    poll_ms INTEGER DEFAULT 125,
    active_tab INTEGER DEFAULT 0,
    html_code TEXT DEFAULT '',
    css_code TEXT DEFAULT '',
    js_code TEXT DEFAULT '',
    files_json TEXT DEFAULT '{}',
    updated_at TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS axis_config (
    name TEXT PRIMARY KEY,
    enabled_cfg INTEGER NOT NULL DEFAULT 1,
    motion_axis_idx INTEGER NOT NULL DEFAULT 0,
    units TEXT NOT NULL DEFAULT 'in',
    pulses_per_unit REAL NOT NULL DEFAULT 10000.0,
    invert_dir INTEGER NOT NULL DEFAULT 0,
    in_pos_deadband REAL NOT NULL DEFAULT 0.002,
    pull_in_dir INTEGER NOT NULL DEFAULT 0,
    pull_in_dist REAL NOT NULL DEFAULT 0.25,
    soft_min REAL NOT NULL DEFAULT 0.0,
    soft_max REAL NOT NULL DEFAULT 96.0,
    default_vel REAL NOT NULL DEFAULT 2.0,
    max_vel REAL NOT NULL DEFAULT 10.0,
    default_accel REAL NOT NULL DEFAULT 10.0,
    max_accel REAL NOT NULL DEFAULT 50.0,
    default_decel REAL NOT NULL DEFAULT 10.0,
    max_decel REAL NOT NULL DEFAULT 50.0,
    pin_home_tag TEXT NOT NULL DEFAULT '',
    pin_home_invert INTEGER NOT NULL DEFAULT 0,
    pin_lim_neg_tag TEXT NOT NULL DEFAULT '',
    pin_lim_neg_invert INTEGER NOT NULL DEFAULT 0,
    pin_lim_pos_tag TEXT NOT NULL DEFAULT '',
    pin_lim_pos_invert INTEGER NOT NULL DEFAULT 0,
    pin_estop_tag TEXT NOT NULL DEFAULT '',
    pin_estop_invert INTEGER NOT NULL DEFAULT 0,
    require_homing INTEGER NOT NULL DEFAULT 0,
    home_dir INTEGER NOT NULL DEFAULT -1,
    home_search_vel REAL NOT NULL DEFAULT 0.75,
    home_latch_vel REAL NOT NULL DEFAULT 0.15,
    home_offset REAL NOT NULL DEFAULT 0.0,
    drive_steps_per_rev REAL NOT NULL DEFAULT 10000.0,
    gear_ratio_num REAL NOT NULL DEFAULT 1.0,
    gear_ratio_den REAL NOT NULL DEFAULT 1.0,
    lead_per_rev REAL NOT NULL DEFAULT 1.0,
    motor_current_ma INTEGER NOT NULL DEFAULT 0,
    mech_calc_enabled INTEGER NOT NULL DEFAULT 0,
    bus_id TEXT NOT NULL DEFAULT 'ECAT',
    follow_master_axis TEXT NOT NULL DEFAULT '',
    follow_ratio_num REAL NOT NULL DEFAULT 1.0,
    follow_ratio_den REAL NOT NULL DEFAULT 1.0,
    drive_mode TEXT NOT NULL DEFAULT 'CIA402',
    pos_feedback_tag TEXT NOT NULL DEFAULT '',
    pos_feedback_scale REAL NOT NULL DEFAULT 1.0,
    pos_feedback_offset REAL NOT NULL DEFAULT 0.0,
    extend_out_tag TEXT NOT NULL DEFAULT '',
    retract_out_tag TEXT NOT NULL DEFAULT '',
    fast_out_tag TEXT NOT NULL DEFAULT '',
    prop_out_tag TEXT NOT NULL DEFAULT '',
    in_pos_band REAL NOT NULL DEFAULT 0.015,
    approach_window REAL NOT NULL DEFAULT 0.250,
    stall_timeout_ms INTEGER NOT NULL DEFAULT 2000,
    prop_kp REAL NOT NULL DEFAULT 25.0,
    owner_block TEXT NOT NULL DEFAULT '',
    pwm_out_tag TEXT NOT NULL DEFAULT '',
    fwd_out_tag TEXT NOT NULL DEFAULT '',
    rev_out_tag TEXT NOT NULL DEFAULT '',
    brake_out_tag TEXT NOT NULL DEFAULT '',
    min_pwm_pct REAL NOT NULL DEFAULT 12.0,
    max_pwm_pct REAL NOT NULL DEFAULT 100.0,
    dir_deadtime_ms INTEGER NOT NULL DEFAULT 25
);

CREATE TABLE IF NOT EXISTS equipment_bundles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    bundle_name TEXT NOT NULL UNIQUE,
    bundle_kind TEXT NOT NULL,
    sub_mode TEXT NOT NULL DEFAULT '',
    sheet_name TEXT NOT NULL DEFAULT 'Main Sheet',
    canvas_x REAL NOT NULL DEFAULT 760,
    canvas_y REAL NOT NULL DEFAULT 140,
    pins_json TEXT NOT NULL DEFAULT '{}',
    params_json TEXT NOT NULL DEFAULT '{}',
    enabled INTEGER NOT NULL DEFAULT 1,
    owner_block TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS safety_interlocks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL UNIQUE,
    enabled INTEGER NOT NULL DEFAULT 1,
    cause_tag TEXT NOT NULL,
    cause_op TEXT NOT NULL DEFAULT '==',
    cause_val REAL NOT NULL DEFAULT 1.0,
    effect_target TEXT NOT NULL,
    safe_val REAL NOT NULL DEFAULT 0.0,
    latch_on_trip INTEGER NOT NULL DEFAULT 0,
    message TEXT NOT NULL DEFAULT '',
    sort_order INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS fsm_machines (
    name TEXT PRIMARY KEY,
    enabled INTEGER NOT NULL DEFAULT 1,
    task_name TEXT NOT NULL DEFAULT '',
    initial_state TEXT NOT NULL DEFAULT 'IDLE',
    fault_state TEXT NOT NULL DEFAULT 'FAULT',
    reset_tag TEXT NOT NULL DEFAULT '',
    start_tag TEXT NOT NULL DEFAULT '',
    stop_tag TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS fsm_states (
    machine_name TEXT NOT NULL,
    state_name TEXT NOT NULL,
    state_id INTEGER NOT NULL DEFAULT 0,
    is_fault_state INTEGER NOT NULL DEFAULT 0,
    entry_actions_json TEXT NOT NULL DEFAULT '[]',
    dwell_min_ms INTEGER NOT NULL DEFAULT 0,
    timeout_ms INTEGER NOT NULL DEFAULT 5000,
    timeout_fault_state TEXT NOT NULL DEFAULT 'FAULT',
    timeout_msg TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (machine_name, state_name),
    CHECK (is_fault_state = 1 OR state_id = 0 OR timeout_ms > 0)
);

CREATE TABLE IF NOT EXISTS fsm_transitions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    machine_name TEXT NOT NULL,
    from_state TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 10,
    cond_tag TEXT NOT NULL DEFAULT '',
    cond_op TEXT NOT NULL DEFAULT '==',
    cond_val REAL NOT NULL DEFAULT 1.0,
    cond2_tag TEXT NOT NULL DEFAULT '',
    cond2_op TEXT NOT NULL DEFAULT '==',
    cond2_val REAL NOT NULL DEFAULT 1.0,
    to_state TEXT NOT NULL,
    note TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS flight_recorder (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    timestamp TEXT,
    fault_source TEXT,
    fault_message TEXT,
    snapshot_json TEXT
);

CREATE TABLE IF NOT EXISTS fsm_flight_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    seq INTEGER NOT NULL DEFAULT 0,
    ts_ns INTEGER NOT NULL DEFAULT 0,
    wall_time TEXT NOT NULL DEFAULT '',
    machine_name TEXT NOT NULL DEFAULT '',
    event_kind INTEGER NOT NULL DEFAULT 0,
    from_state INTEGER NOT NULL DEFAULT 0,
    to_state INTEGER NOT NULL DEFAULT 0,
    trigger_tag TEXT NOT NULL DEFAULT '',
    fault_code INTEGER NOT NULL DEFAULT 0,
    trigger_val REAL NOT NULL DEFAULT 0.0,
    label TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS patchbay_nodes (
    node_id TEXT PRIMARY KEY,
    node_type TEXT NOT NULL,
    pos_x REAL NOT NULL,
    pos_y REAL NOT NULL,
    meta_json TEXT NOT NULL DEFAULT '{}',
    sheet_name TEXT NOT NULL DEFAULT 'Main Sheet'
);

INSERT INTO axis_config (name, enabled_cfg, motion_axis_idx, units, pulses_per_unit, invert_dir, in_pos_deadband, pull_in_dir, pull_in_dist, soft_min, soft_max, default_vel, max_vel, default_accel, max_accel, default_decel, max_decel) VALUES
    ('BACKSTOP', 1, 0, 'in', 10000.0, 0, 0.002, 0, 0.25, 0.0, 96.0, 2.0, 10.0, 10.0, 50.0, 10.0, 50.0);

INSERT INTO sys_kv (key, val, value) VALUES
    ('cartridge_blueprint', 'motion-bench-v1.4.0', 'motion-bench-v1.4.0'),
    ('schema_format', 'MECH_STUDIO_FHS_V1_2', 'MECH_STUDIO_FHS_V1_2'),
    ('phase4_clean_scrub_v1', '1', '1'),
    ('phase5_clean_scrub_v2', '1', '1'),
    ('pass3_demo_proc_scrub_v2', '1', '1'),
    ('axis_config_seeded_v1', '1', '1');

INSERT INTO sys_families (name, description) VALUES
    ('GENERAL', 'Default application global tag family'),
    ('SYSTEM',  'Core PLC runtime telemetry & diagnostics'),
    ('MOTION',  'CiA 402 EtherCAT & closed-loop motion axis tags'),
    ('AXIS',    'Declarative Setpoint-Chasing Axis Supervisor tags');

INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope) VALUES
    ('plc_ready',          'bool',  'true',  1, 'Motion bench blueprint readiness flag',                 '00:00:00', 'true',  0, 'SYSTEM',  'read_only'),
    ('DemoMode',           'bool',  'false', 0, 'Explicit gate for axis0_bench_demo cyclic automation',  '00:00:00', 'false', 0, 'GENERAL', 'read_write'),
    ('ECAT.Heartbeat',     'int',   '0',     0, 'EtherCAT cyclic master monotonic heartbeat',            '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('ECAT.BusUp',         'bool',  'false', 0, 'EtherCAT bus in OPERATIONAL state with valid WKC',      '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('ECAT.SlaveCount',    'int',   '0',     0, 'Discovered EtherCAT slave count',                       '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('ECAT.WkcExpected',   'int',   '0',     0, 'Expected EtherCAT working counter',                     '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('ECAT.WkcActual',     'int',   '0',     0, 'Actual EtherCAT working counter',                       '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('ECAT.CycleJitterUs', 'float', '0.0',   0, '1 kHz cyclic master wake jitter (us)',                  '00:00:00', '0.0',   0, 'MOTION', 'read_only'),

    ('AXIS0.ManualLease',   'bool',  'false', 0, 'Manual bench override lease (FB_Axis yields cyclic writes while true)', '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.Enable',        'bool',  'false', 0, 'CiA 402 axis enable command (0x0006->0x0007->0x000F)', '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.FaultReset',    'bool',  'false', 0, 'Rising-edge CiA 402 fault reset (0x0080)',             '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.JogFwd',        'bool',  'false', 0, 'Profile Velocity forward jog',                         '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.JogRev',        'bool',  'false', 0, 'Profile Velocity reverse jog',                         '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.MoveAbs',       'bool',  'false', 0, 'Rising-edge Profile Position move trigger',            '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.Home',          'bool',  'false', 0, 'Rising-edge CiA 402 Homing trigger',                   '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.QuickStop',     'bool',  'false', 0, 'Active-high Quick Stop override (0x0002)',             '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.Mode',          'int',   '3',     0, 'CiA 402 0x6060 mode (1=PP, 3=PV, 6=HM, 8=CSP)',        '00:00:00', '3',     0, 'MOTION', 'read_write'),
    ('AXIS0.TargetPos',     'float', '0',      0, 'Target position (pulses, 0x607A)',                     '00:00:00', '0',      0, 'MOTION', 'read_write'),
    ('AXIS0.JogVel',        'float', '2000',   0, 'Jog speed magnitude (pulses/s, 0x60FF)',               '00:00:00', '2000',   0, 'MOTION', 'read_write'),
    ('AXIS0.ProfileVel',    'float', '20000',  0, 'Profile move speed (pulses/s, 0x6081)',                '00:00:00', '20000',  0, 'MOTION', 'read_write'),
    ('AXIS0.Accel',         'float', '100000', 0, 'Profile acceleration (pulses/s^2, 0x6083)',            '00:00:00', '100000', 0, 'MOTION', 'read_write'),
    ('AXIS0.Decel',         'float', '100000', 0, 'Profile deceleration (pulses/s^2, 0x6084)',            '00:00:00', '100000', 0, 'MOTION', 'read_write'),
    ('AXIS0.DoutMask',      'int',   '0',     0, 'Digital output bitmask (bit0=OUT1, bit1=OUT2)',        '00:00:00', '0',     0, 'MOTION', 'read_write'),
    ('AXIS0.Out1Cmd',       'bool',  'false', 0, 'ECR60 OUT1 command toggle',                            '00:00:00', 'false', 0, 'MOTION', 'read_write'),
    ('AXIS0.Out2Cmd',       'bool',  'false', 0, 'ECR60 OUT2 command toggle',                            '00:00:00', 'false', 0, 'MOTION', 'read_write'),

    ('AXIS0.Statusword',    'int',   '0',     0, 'CoE 0x6041 raw CiA 402 Statusword',                    '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('AXIS0.Ready',         'bool',  'false', 0, 'CiA 402 Ready to Switch On',                           '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.Enabled',       'bool',  'false', 0, 'CiA 402 Operation Enabled (0x0027)',                   '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.Fault',         'bool',  'false', 0, 'CiA 402 Fault state active',                           '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.TargetReached', 'bool',  'false', 0, 'CiA 402 Statusword bit 10 Target Reached',             '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.ErrorCode',     'int',   '0',     0, 'CoE 0x603F drive error code',                          '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('AXIS0.ActualPos',     'float', '0',     0, 'CoE 0x6064 actual position (pulses)',                  '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('AXIS0.ActualVel',     'float', '0',     0, 'CoE 0x606C actual velocity (pulses/s)',                '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('AXIS0.DinMask',       'int',   '0',     0, 'CoE 0x60FD normalized IN1-IN6 bitmask',                '00:00:00', '0',     0, 'MOTION', 'read_only'),
    ('AXIS0.In3',           'bool',  'false', 0, 'ECR60 Digital Input IN3',                              '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.In4',           'bool',  'false', 0, 'ECR60 Digital Input IN4',                              '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.In5',           'bool',  'false', 0, 'ECR60 Digital Input IN5',                              '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.In6',           'bool',  'false', 0, 'ECR60 Digital Input IN6',                              '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.Out1',          'bool',  'false', 0, 'ECR60 Digital Output OUT1 state',                      '00:00:00', 'false', 0, 'MOTION', 'read_only'),
    ('AXIS0.Out2',          'bool',  'false', 0, 'ECR60 Digital Output OUT2 state',                      '00:00:00', 'false', 0, 'MOTION', 'read_only');

INSERT INTO plc_tasks (task_name, interval_ms, display_unit, priority, enabled, description, owned_families) VALUES
    ('motion_scan_10ms', 10.0, 'ms', 10, 1, '100 Hz deterministic motion coordination scan', 'MOTION');

INSERT INTO logic_blocks (name, block_type, family, category, task_name, task_order, trigger_mode, enabled, description, code) VALUES
    ('axis0_bench_demo', 'DLANG', 'MOTION', 'MOTION', 'motion_scan_10ms', 10, 'CYCLIC', 0,
     'Sample @nogc FB_Axis + FB_PID motion block (enable in Studio :12000 for automated reciprocation)',
'static FB_Axis axis0;
static FB_PID  trimPid = FB_PID(1.2, 0.4, 0.02, 0.01, -500.0, 500.0, 2.0);
static bool    initialized = false;

if (!initialized) {
    axis0.bind(0);
    initialized = true;
}

axis0.poll();
// Gate automated reciprocation/IO mirroring behind explicit DemoMode && !ManualLease
if (g.GENERAL.DemoMode && axis0.BusUp && !axis0.ManualLease) {
    axis0.setOutputs(axis0.Out1, axis0.In3);
}
');

INSERT INTO sys_webapps (app_id, title, port, enabled, serve_mode, auth_mode, poll_ms, active_tab) VALUES
    ('default_portal', 'MECH STUDIO // MOTION BENCH (ECR60 AXIS 0)', 12001, 1, 'CANVAS_WEB_HMI', 'OPEN', 125, 0);

INSERT INTO sys_hmi (id, title, base_w, base_h, tabs_json, widgets_json, config_json, layout_cleared, updated_at) VALUES (
    1,
    'MECH STUDIO // MOTION BENCH (ECR60 AXIS 0)',
    1024,
    600,
    '["AXIS 0 BENCH", "ECAT BUS & DIO"]',
    '[
      {"id":"w_bus_up",    "type":"custom_led",        "tab_index":0, "label":"ECAT BUS UP",       "watch_global":"MOTION.ECAT.BusUp",          "write_global":"",                        "x":16,  "y":74,  "w":190, "h":72,  "color":"#3fb950"},
      {"id":"w_ax_rdy",    "type":"custom_led",        "tab_index":0, "label":"READY (0x06)",      "watch_global":"MOTION.AXIS0.Ready",         "write_global":"",                        "x":216, "y":74,  "w":190, "h":72,  "color":"#58a6ff"},
      {"id":"w_ax_en_led", "type":"custom_led",        "tab_index":0, "label":"ENABLED (0x0F)",    "watch_global":"MOTION.AXIS0.Enabled",       "write_global":"",                        "x":416, "y":74,  "w":190, "h":72,  "color":"#3fb950"},
      {"id":"w_ax_tr",     "type":"custom_led",        "tab_index":0, "label":"IN POSITION",       "watch_global":"MOTION.AXIS0.TargetReached", "write_global":"",                        "x":616, "y":74,  "w":190, "h":72,  "color":"#d2a8ff"},
      {"id":"w_ax_flt",    "type":"custom_led",        "tab_index":0, "label":"DRIVE FAULT",       "watch_global":"MOTION.AXIS0.Fault",         "write_global":"",                        "x":816, "y":74,  "w":192, "h":72,  "color":"#f85149"},

      {"id":"w_act_pos",   "type":"custom_readout",    "tab_index":0, "label":"ACTUAL POSITION",   "watch_global":"MOTION.AXIS0.ActualPos",     "write_global":"", "unit":"pulses",       "x":16,  "y":156, "w":350, "h":92,  "color":"#58a6ff", "min_val":-10000000, "max_val":10000000},
      {"id":"w_act_vel",   "type":"custom_readout",    "tab_index":0, "label":"ACTUAL VELOCITY",   "watch_global":"MOTION.AXIS0.ActualVel",     "write_global":"", "unit":"pulse/s",      "x":378, "y":156, "w":350, "h":92,  "color":"#3fb950", "min_val":-250000,   "max_val":250000},
      {"id":"w_err_code",  "type":"custom_readout",    "tab_index":0, "label":"ERROR CODE (0x603F)","watch_global":"MOTION.AXIS0.ErrorCode",    "write_global":"", "unit":"",             "x":740, "y":156, "w":268, "h":92,  "color":"#d29922", "min_val":0,         "max_val":65535, "warn_val":1},

      {"id":"w_enable",    "type":"gui_toggle_slider", "tab_index":0, "label":"SERVO ENABLE",      "watch_global":"MOTION.AXIS0.Enable",        "write_global":"MOTION.AXIS0.Enable",     "x":16,  "y":258, "w":240, "h":96,  "color":"#3fb950", "on_label":"ARMED", "off_label":"SAFE"},
      {"id":"w_flt_rst",   "type":"gui_button",        "tab_index":0, "label":"FAULT RESET",       "watch_global":"MOTION.AXIS0.FaultReset",    "write_global":"MOTION.AXIS0.FaultReset", "x":268, "y":258, "w":180, "h":96,  "color":"#d29922", "set_value":"1", "release_value":"0", "pulse_ms":220},
      {"id":"w_jog_rev",   "type":"gui_button",        "tab_index":0, "label":"JOG REV (-)",       "watch_global":"MOTION.AXIS0.JogRev",        "write_global":"MOTION.AXIS0.JogRev",     "x":460, "y":258, "w":180, "h":96,  "color":"#58a6ff", "set_value":"1", "release_value":"0", "momentary":true},
      {"id":"w_jog_fwd",   "type":"gui_button",        "tab_index":0, "label":"JOG FWD (+)",       "watch_global":"MOTION.AXIS0.JogFwd",        "write_global":"MOTION.AXIS0.JogFwd",     "x":652, "y":258, "w":180, "h":96,  "color":"#58a6ff", "set_value":"1", "release_value":"0", "momentary":true},
      {"id":"w_qstop",     "type":"gui_toggle_slider", "tab_index":0, "label":"QUICK STOP",        "watch_global":"MOTION.AXIS0.QuickStop",     "write_global":"MOTION.AXIS0.QuickStop",  "x":844, "y":258, "w":164, "h":96,  "color":"#f85149", "on_label":"HALT",  "off_label":"RUN"},

      {"id":"w_tgt_pos",   "type":"gui_spinner",       "tab_index":0, "label":"TARGET POSITION",   "watch_global":"MOTION.AXIS0.TargetPos",     "write_global":"MOTION.AXIS0.TargetPos",  "x":16,  "y":364, "w":300, "h":96,  "color":"#58a6ff", "unit":"pulses", "min_val":-10000000, "max_val":10000000, "step_val":1000},
      {"id":"w_go_pos",    "type":"gui_button",        "tab_index":0, "label":"GO TO TARGET",      "watch_global":"MOTION.AXIS0.MoveAbs",       "write_global":"MOTION.AXIS0.MoveAbs",    "x":326, "y":364, "w":185, "h":96,  "color":"#3fb950", "set_value":"1", "release_value":"0", "pulse_ms":220},
      {"id":"w_zero_pos",  "type":"gui_button",        "tab_index":0, "label":"ZERO HERE (0x06)",  "watch_global":"MOTION.AXIS0.Home",          "write_global":"MOTION.AXIS0.Home",       "x":521, "y":364, "w":185, "h":96,  "color":"#d2a8ff", "set_value":"1", "release_value":"0", "pulse_ms":220},
      {"id":"w_jog_vel",   "type":"gui_spinner",       "tab_index":0, "label":"JOG SPEED",         "watch_global":"MOTION.AXIS0.JogVel",        "write_global":"MOTION.AXIS0.JogVel",     "x":716, "y":364, "w":292, "h":96,  "color":"#d2a8ff", "unit":"pulse/s","min_val":50,        "max_val":250000,   "step_val":1000},

      {"id":"w_in3",       "type":"custom_led",        "tab_index":0, "label":"ECR60 IN3",         "watch_global":"MOTION.AXIS0.In3",           "write_global":"",                        "x":16,  "y":472, "w":157, "h":112, "color":"#58a6ff"},
      {"id":"w_in4",       "type":"custom_led",        "tab_index":0, "label":"ECR60 IN4",         "watch_global":"MOTION.AXIS0.In4",           "write_global":"",                        "x":183, "y":472, "w":157, "h":112, "color":"#58a6ff"},
      {"id":"w_in5",       "type":"custom_led",        "tab_index":0, "label":"ECR60 IN5",         "watch_global":"MOTION.AXIS0.In5",           "write_global":"",                        "x":350, "y":472, "w":157, "h":112, "color":"#58a6ff"},
      {"id":"w_in6",       "type":"custom_led",        "tab_index":0, "label":"ECR60 IN6",         "watch_global":"MOTION.AXIS0.In6",           "write_global":"",                        "x":517, "y":472, "w":157, "h":112, "color":"#58a6ff"},
      {"id":"w_out1",      "type":"custom_led",        "tab_index":0, "label":"ECR60 OUT1",        "watch_global":"MOTION.AXIS0.Out1",          "write_global":"",                        "x":684, "y":472, "w":157, "h":112, "color":"#3fb950"},
      {"id":"w_out2",      "type":"custom_led",        "tab_index":0, "label":"ECR60 OUT2",        "watch_global":"MOTION.AXIS0.Out2",          "write_global":"",                        "x":851, "y":472, "w":157, "h":112, "color":"#3fb950"},

      {"id":"w_t1_hb",     "type":"custom_readout",    "tab_index":1, "label":"ECAT HEARTBEAT",    "watch_global":"MOTION.ECAT.Heartbeat",      "write_global":"", "unit":"cycles",       "x":16,  "y":74,  "w":238, "h":92,  "color":"#3fb950"},
      {"id":"w_t1_slaves", "type":"custom_readout",    "tab_index":1, "label":"SLAVE COUNT",       "watch_global":"MOTION.ECAT.SlaveCount",     "write_global":"", "unit":"drives",       "x":266, "y":74,  "w":238, "h":92,  "color":"#58a6ff"},
      {"id":"w_t1_wkc",    "type":"custom_readout",    "tab_index":1, "label":"WORKING COUNTER",   "watch_global":"MOTION.ECAT.WkcActual",      "write_global":"", "unit":"WKC",          "x":516, "y":74,  "w":238, "h":92,  "color":"#3fb950"},
      {"id":"w_t1_jit",    "type":"custom_readout",    "tab_index":1, "label":"CYCLE JITTER",      "watch_global":"MOTION.ECAT.CycleJitterUs",  "write_global":"", "unit":"us",           "x":766, "y":74,  "w":242, "h":92,  "color":"#d2a8ff"},

      {"id":"w_t1_pvel",   "type":"gui_spinner",       "tab_index":1, "label":"PROFILE VELOCITY",  "watch_global":"MOTION.AXIS0.ProfileVel",    "write_global":"MOTION.AXIS0.ProfileVel", "x":16,  "y":180, "w":320, "h":96,  "color":"#58a6ff", "unit":"pulse/s","min_val":100,      "max_val":250000,  "step_val":2000},
      {"id":"w_t1_acc",    "type":"gui_spinner",       "tab_index":1, "label":"ACCELERATION",      "watch_global":"MOTION.AXIS0.Accel",         "write_global":"MOTION.AXIS0.Accel",      "x":348, "y":180, "w":320, "h":96,  "color":"#3fb950", "unit":"p/s2",   "min_val":1000,     "max_val":1000000, "step_val":10000},
      {"id":"w_t1_dec",    "type":"gui_spinner",       "tab_index":1, "label":"DECELERATION",      "watch_global":"MOTION.AXIS0.Decel",         "write_global":"MOTION.AXIS0.Decel",      "x":680, "y":180, "w":328, "h":96,  "color":"#d29922", "unit":"p/s2",   "min_val":1000,     "max_val":1000000, "step_val":10000},

      {"id":"w_t1_o1_cmd", "type":"gui_toggle_slider", "tab_index":1, "label":"DRIVE OUT1 CMD",    "watch_global":"MOTION.AXIS0.Out1Cmd",       "write_global":"MOTION.AXIS0.Out1Cmd",    "x":16,  "y":292, "w":320, "h":96,  "color":"#3fb950"},
      {"id":"w_t1_o2_cmd", "type":"gui_toggle_slider", "tab_index":1, "label":"DRIVE OUT2 CMD",    "watch_global":"MOTION.AXIS0.Out2Cmd",       "write_global":"MOTION.AXIS0.Out2Cmd",    "x":348, "y":292, "w":320, "h":96,  "color":"#3fb950"},
      {"id":"w_t1_home",   "type":"gui_button",        "tab_index":1, "label":"ZERO HERE (0x06)",  "watch_global":"MOTION.AXIS0.Home",          "write_global":"MOTION.AXIS0.Home",       "x":680, "y":292, "w":328, "h":96,  "color":"#d2a8ff", "set_value":"1", "release_value":"0", "pulse_ms":220},

      {"id":"w_t1_man",    "type":"gui_toggle_slider", "tab_index":1, "label":"MANUAL OVERRIDE",   "watch_global":"MOTION.AXIS0.ManualLease",   "write_global":"MOTION.AXIS0.ManualLease","x":16,  "y":404, "w":480, "h":96,  "color":"#d29922", "on_label":"MANUAL", "off_label":"PLC"},
      {"id":"w_t1_sw",     "type":"custom_readout",    "tab_index":1, "label":"STATUSWORD (0x6041)","watch_global":"MOTION.AXIS0.Statusword",   "write_global":"", "unit":"",             "x":510, "y":404, "w":498, "h":96,  "color":"#58a6ff", "min_val":0,        "max_val":65535}
    ]',
    '',
    0,
    '00:00:00'
);

CREATE TABLE IF NOT EXISTS bob_paired_nodes (
    node_id TEXT PRIMARY KEY,
    node_alias TEXT NOT NULL DEFAULT '',
    hmac_secret_hex TEXT NOT NULL,
    paired_at TEXT NOT NULL DEFAULT '',
    last_seen_ms INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS host_url_presets (
    preset_key TEXT PRIMARY KEY,
    target_url TEXT NOT NULL,
    spoken_alias TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS host_app_allowlist (
    app_key TEXT PRIMARY KEY,
    exec_path TEXT NOT NULL,
    args_json TEXT NOT NULL DEFAULT '[]',
    spoken_alias TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS autonomous_rules (
    rule_id TEXT PRIMARY KEY,
    rule_name TEXT NOT NULL DEFAULT '',
    rule_kind TEXT NOT NULL DEFAULT 'SCHEDULE_WINDOW',
    day_mask INTEGER NOT NULL DEFAULT 127,
    start_minute INTEGER NOT NULL DEFAULT 0,
    end_minute INTEGER NOT NULL DEFAULT 0,
    cond_tag TEXT NOT NULL DEFAULT '',
    cond_op TEXT NOT NULL DEFAULT '==',
    cond_val REAL NOT NULL DEFAULT 1.0,
    target_tag TEXT NOT NULL,
    on_value TEXT NOT NULL DEFAULT 'true',
    off_value TEXT NOT NULL DEFAULT 'false',
    enabled INTEGER NOT NULL DEFAULT 1,
    source_node TEXT NOT NULL DEFAULT '',
    last_applied_state INTEGER NOT NULL DEFAULT -1,
    updated_at TEXT NOT NULL DEFAULT ''
);

INSERT OR IGNORE INTO host_url_presets (preset_key, target_url, spoken_alias, description) VALUES
    ('youtube', 'https://www.youtube.com', 'youtube|open youtube|video', 'Open YouTube in active desktop browser'),
    ('studio_hmi', 'http://127.0.0.1:12001', 'operator hmi|web hmi|hmi', 'Open local Mech-Studio Operator Web HMI'),
    ('studio_ide', 'http://127.0.0.1:12000', 'studio ide|control plane|cockpit', 'Open local Mech-Studio Engineering IDE');

INSERT OR IGNORE INTO host_app_allowlist (app_key, exec_path, args_json, spoken_alias, description) VALUES
    ('terminal', '/usr/bin/x-terminal-emulator', '[]', 'terminal|console', 'Launch desktop terminal emulator'),
    ('files', '/usr/bin/xdg-open', '["."]', 'files|file manager', 'Launch desktop file manager'),
    ('calculator', '/usr/bin/gnome-calculator', '[]', 'calculator|calc', 'Launch desktop calculator'),
    ('browser', '/usr/bin/xdg-open', '["https://www.youtube.com"]', 'browser|web browser', 'Launch default desktop web browser');

VACUUM;
